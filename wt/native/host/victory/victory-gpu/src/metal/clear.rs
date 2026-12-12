//! Clears of rectangles of a view.
//!
//! A whole-view clear is a render pass's load action (`exec`). D3D12 also
//! clears rectangles of a view, which Metal has no command for: here each
//! rectangle is a scissored triangle over the view that writes the clear
//! value, drawn by shaders written by hand for the purpose (they are the
//! backend's own, not translations of anything of the title's): colour
//! through a fragment function of the target's kind (float, unsigned or
//! signed integer), depth through the vertex position, stencil through the
//! stencil reference with a replace operation.

use std::collections::HashMap;
use std::ptr::NonNull;
use std::sync::{Mutex, OnceLock};

use objc2::rc::Retained;
use objc2::runtime::ProtocolObject;
use objc2_foundation::NSString;
use objc2_metal::{
    MTLClearColor, MTLCommandBuffer, MTLCommandEncoder, MTLCompareFunction, MTLDepthStencilDescriptor, MTLDepthStencilState, MTLDevice,
    MTLLibrary, MTLLoadAction, MTLPixelFormat, MTLPrimitiveType, MTLRenderCommandEncoder, MTLRenderPassDescriptor,
    MTLRenderPipelineDescriptor, MTLRenderPipelineState, MTLScissorRect, MTLStencilDescriptor, MTLStencilOperation,
    MTLStoreAction, MTLViewport,
};

use super::Host;
use super::format::{self, Class};
use super::record::Rect;
use super::textures::Target;

const SHADERS: &str = r#"
#include <metal_stdlib>
using namespace metal;

struct ClearParameters {
    uint4 color;
    float depth;
};

struct ClearCorner {
    float4 position [[position]];
};

// One triangle over the viewport, at the clear depth.
vertex ClearCorner xh_clear_vertex(uint id [[vertex_id]], constant ClearParameters &parameters [[buffer(0)]]) {
    float2 p = float2((id << 1) & 2, id & 2);
    ClearCorner out;
    out.position = float4(p * 2.0 - 1.0, parameters.depth, 1.0);
    return out;
}

fragment float4 xh_clear_float(constant ClearParameters &parameters [[buffer(0)]]) {
    return as_type<float4>(parameters.color);
}
fragment uint4 xh_clear_uint(constant ClearParameters &parameters [[buffer(0)]]) {
    return parameters.color;
}
fragment int4 xh_clear_sint(constant ClearParameters &parameters [[buffer(0)]]) {
    return as_type<int4>(parameters.color);
}
"#;

#[repr(C)]
#[derive(Clone, Copy)]
struct Parameters {
    color: [u32; 4],
    depth: f32,
    _pad: [f32; 3],
}

// D3D clear colors arrive as floats even for integer render targets. Encode once
// at the destination precision; in particular +infinity is the far-depth sentinel.
fn color_words(format: MTLPixelFormat, color: [f32; 4]) -> [u32; 4] {
    use MTLPixelFormat as P;
    match format {
        P::R32Uint | P::RG32Uint | P::RGBA32Uint => color.map(|x| x as u32),
        P::R16Uint | P::RG16Uint | P::RGBA16Uint => color.map(|x| u32::from(x as u16)),
        P::R8Uint | P::RG8Uint | P::RGBA8Uint => color.map(|x| u32::from(x as u8)),
        P::RGB10A2Uint => std::array::from_fn(|i| (color[i] as u32).min(if i == 3 { 3 } else { 1023 })),
        P::R32Sint | P::RG32Sint | P::RGBA32Sint => color.map(|x| x as i32 as u32),
        P::R16Sint | P::RG16Sint | P::RGBA16Sint => color.map(|x| i32::from(x as i16) as u32),
        P::R8Sint | P::RG8Sint | P::RGBA8Sint => color.map(|x| i32::from(x as i8) as u32),
        _ => color.map(f32::to_bits),
    }
}

pub(super) fn load_color(format: MTLPixelFormat, color: [f32; 4]) -> MTLClearColor {
    let [red, green, blue, alpha] = if format::signed(format) {
        color_words(format, color).map(|x| f64::from(x as i32))
    } else if format::integer(format) {
        color_words(format, color).map(f64::from)
    } else {
        color.map(f64::from)
    };
    MTLClearColor { red, green, blue, alpha }
}

/// A Metal clear descriptor can lose the low bits of UINT_MAX if the driver
/// narrows it to float. Only these saturated 32-bit channels need a typed draw.
pub(super) fn needs_uint_draw(format: MTLPixelFormat, color: [f32; 4]) -> bool {
    let channels = match format {
        MTLPixelFormat::R32Uint => 1,
        MTLPixelFormat::RG32Uint => 2,
        MTLPixelFormat::RGBA32Uint => 4,
        _ => return false,
    };
    color[..channels].iter().any(|&v| v >= u32::MAX as f32)
}

#[cfg(test)]
#[test]
fn clear_values_follow_attachment_precision() {
    let c = [f32::INFINITY, -1.0, f32::NAN, 3.75];
    assert_eq!(color_words(MTLPixelFormat::R32Uint, c), [u32::MAX, 0, 0, 3]);
    assert!(needs_uint_draw(MTLPixelFormat::R32Uint, c));
    assert!(!needs_uint_draw(MTLPixelFormat::R32Uint, [0.0, f32::INFINITY, 0.0, 0.0]));
    assert!(!needs_uint_draw(MTLPixelFormat::R16Uint, c));
    assert_eq!(load_color(MTLPixelFormat::R32Uint, c).red, 4294967295.0);
    assert_eq!(color_words(MTLPixelFormat::RGB10A2Uint, c), [1023, 0, 0, 3]);
    assert_eq!(load_color(MTLPixelFormat::R16Sint, c).green, -1.0);
    assert!(load_color(MTLPixelFormat::R32Float, c).red.is_infinite());
}

type Pipeline = Retained<ProtocolObject<dyn MTLRenderPipelineState>>;

struct Clears {
    library: Retained<ProtocolObject<dyn MTLLibrary>>,
    /// By attachment format, sample count and whether it is the depth
    /// pipeline.
    pipelines: Mutex<HashMap<(usize, u32, bool), Option<Pipeline>>>,
    /// By the clear's flags (1 depth, 2 stencil).
    depth_states: [Option<Retained<ProtocolObject<dyn MTLDepthStencilState>>>; 4],
}
// SAFETY: libraries, pipeline states and depth-stencil states are
// immutable and free-threaded.
unsafe impl Send for Clears {}
// SAFETY: as above.
unsafe impl Sync for Clears {}

fn clears(host: &Host) -> Option<&'static Clears> {
    static CLEARS: OnceLock<Option<Clears>> = OnceLock::new();
    CLEARS
        .get_or_init(|| {
            let library = host
                .device
                .newLibraryWithSource_options_error(&NSString::from_str(SHADERS), None)
                .map_err(|e| {
                    tracing::error!(error = %e.localizedDescription(), "the clear pass's own shaders do not compile");
                    #[cfg(test)]
                    eprintln!("{}", e.localizedDescription());
                })
                .ok()?;
            let depth_states = std::array::from_fn(|flags| {
                let descriptor = MTLDepthStencilDescriptor::new();
                descriptor.setDepthCompareFunction(MTLCompareFunction::Always);
                descriptor.setDepthWriteEnabled(flags & 1 != 0);
                if flags & 2 != 0 {
                    let stencil = MTLStencilDescriptor::new();
                    stencil.setStencilCompareFunction(MTLCompareFunction::Always);
                    stencil.setDepthStencilPassOperation(MTLStencilOperation::Replace);
                    stencil.setDepthFailureOperation(MTLStencilOperation::Replace);
                    stencil.setWriteMask(0xff);
                    descriptor.setFrontFaceStencil(Some(&stencil));
                    descriptor.setBackFaceStencil(Some(&stencil));
                }
                host.device.newDepthStencilStateWithDescriptor(&descriptor)
            });
            Some(Clears { library, pipelines: Mutex::new(HashMap::new()), depth_states })
        })
        .as_ref()
}

impl Clears {
    fn pipeline(&self, host: &Host, target: &Target, depth: bool) -> Option<Pipeline> {
        let key = (target.format.0, target.texture.samples, depth);
        let mut pipelines = self.pipelines.lock().unwrap_or_else(|e| e.into_inner());
        pipelines
            .entry(key)
            .or_insert_with(|| {
                let function = |name: &str| self.library.newFunctionWithName(&NSString::from_str(name));
                let descriptor = MTLRenderPipelineDescriptor::new();
                descriptor.setVertexFunction(function("xh_clear_vertex").as_deref());
                descriptor.setRasterSampleCount(target.texture.samples as usize);
                if depth {
                    descriptor.setDepthAttachmentPixelFormat(target.format);
                    if target.texture.format.class == Class::DepthStencil {
                        descriptor.setStencilAttachmentPixelFormat(target.format);
                    }
                } else {
                    let fragment = match target.format {
                        f if !format::integer(f) => "xh_clear_float",
                        f if format::signed(f) => "xh_clear_sint",
                        _ => "xh_clear_uint",
                    };
                    descriptor.setFragmentFunction(function(fragment).as_deref());
                    // SAFETY: attachment 0 exists.
                    unsafe { descriptor.colorAttachments().objectAtIndexedSubscript(0) }.setPixelFormat(target.format);
                }
                host.device
                    .newRenderPipelineStateWithDescriptor_error(&descriptor)
                    .map_err(|e| {
                        tracing::warn!(format = ?target.format, depth, error = %e.localizedDescription(), "no pipeline to clear rectangles of this format");
                    })
                    .ok()
            })
            .clone()
    }
}

/// The part of `rect` inside a view `w` by `h`; `None` if there is none.
fn scissor(rect: &Rect, (w, h): (u32, u32)) -> Option<MTLScissorRect> {
    let clamp = |v: i32, most: u32| v.clamp(0, most as i32) as usize;
    let (left, right) = (clamp(rect.left, w), clamp(rect.right, w));
    let (top, bottom) = (clamp(rect.top, h), clamp(rect.bottom, h));
    (left < right && top < bottom).then_some(MTLScissorRect { x: left, y: top, width: right - left, height: bottom - top })
}

fn draw(encoder: &ProtocolObject<dyn MTLRenderCommandEncoder>, size: (u32, u32), parameters: Parameters, rects: &[Rect]) {
    encoder.setViewport(MTLViewport {
        originX: 0.0,
        originY: 0.0,
        width: f64::from(size.0),
        height: f64::from(size.1),
        znear: 0.0,
        zfar: 1.0,
    });
    // SAFETY: Metal copies the parameters at the calls.
    unsafe {
        encoder.setVertexBytes_length_atIndex(NonNull::from(&parameters).cast(), size_of::<Parameters>(), 0);
        encoder.setFragmentBytes_length_atIndex(NonNull::from(&parameters).cast(), size_of::<Parameters>(), 0);
    }
    for rect in rects.iter().filter_map(|r| scissor(r, size)) {
        encoder.setScissorRect(rect);
        // SAFETY: one triangle from the vertex id alone.
        unsafe { encoder.drawPrimitives_vertexStart_vertexCount(MTLPrimitiveType::Triangle, 0, 3) };
    }
}

/// Clears `rects` of a colour view to `color`; false if it could not be
/// encoded (nothing is cleared then).
pub(crate) fn color(host: &Host, commands: &ProtocolObject<dyn MTLCommandBuffer>, target: &Target, color: [f32; 4], rects: &[Rect]) -> bool {
    let Some(pipeline) = clears(host).and_then(|c| c.pipeline(host, target, false)) else {
        return false;
    };
    let pass = MTLRenderPassDescriptor::new();
    // SAFETY: attachment 0 exists.
    let attachment = unsafe { pass.colorAttachments().objectAtIndexedSubscript(0) };
    attachment.setTexture(Some(&target.view));
    attachment.setLevel(target.level as usize);
    attachment.setSlice(target.slice as usize);
    attachment.setDepthPlane(target.plane as usize);
    attachment.setLoadAction(MTLLoadAction::Load);
    attachment.setStoreAction(MTLStoreAction::Store);
    let Some(encoder) = commands.renderCommandEncoderWithDescriptor(&pass) else {
        return false;
    };
    encoder.setRenderPipelineState(&pipeline);
    draw(&encoder, target.size(), Parameters { color: color_words(target.format, color), depth: 0.0, _pad: [0.0; 3] }, rects);
    encoder.endEncoding();
    true
}

/// Clears `rects` of a depth view: depth (flag 1) and stencil (flag 2).
pub(crate) fn depth(
    host: &Host,
    commands: &ProtocolObject<dyn MTLCommandBuffer>,
    target: &Target,
    flags: u32,
    depth: f32,
    stencil: u8,
    rects: &[Rect],
) -> bool {
    let has_stencil = target.texture.format.class == Class::DepthStencil;
    let flags = if has_stencil { flags & 3 } else { flags & 1 };
    let Some(clears) = clears(host) else { return false };
    let (Some(pipeline), Some(state)) = (clears.pipeline(host, target, true), clears.depth_states[flags as usize].as_ref()) else {
        return false;
    };
    let pass = MTLRenderPassDescriptor::new();
    let attachment = pass.depthAttachment();
    attachment.setTexture(Some(&target.view));
    attachment.setLevel(target.level as usize);
    attachment.setSlice(target.slice as usize);
    attachment.setLoadAction(MTLLoadAction::Load);
    attachment.setStoreAction(MTLStoreAction::Store);
    if has_stencil {
        let attachment = pass.stencilAttachment();
        attachment.setTexture(Some(&target.view));
        attachment.setLevel(target.level as usize);
        attachment.setSlice(target.slice as usize);
        attachment.setLoadAction(MTLLoadAction::Load);
        attachment.setStoreAction(MTLStoreAction::Store);
    }
    let Some(encoder) = commands.renderCommandEncoderWithDescriptor(&pass) else {
        return false;
    };
    encoder.setRenderPipelineState(&pipeline);
    encoder.setDepthStencilState(Some(state));
    encoder.setStencilReferenceValue(u32::from(stencil));
    draw(&encoder, target.size(), Parameters { color: [0; 4], depth: depth.clamp(0.0, 1.0), _pad: [0.0; 3] }, rects);
    encoder.endEncoding();
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rectangles_are_clamped_to_the_view() {
        let s = scissor(&Rect { left: -4, top: 2, right: 100, bottom: 10 }, (64, 32)).unwrap();
        assert_eq!((s.x, s.y, s.width, s.height), (0, 2, 64, 8));
        assert!(scissor(&Rect { left: 70, top: 0, right: 90, bottom: 10 }, (64, 32)).is_none());
        assert!(scissor(&Rect { left: 5, top: 5, right: 5, bottom: 9 }, (64, 32)).is_none());
    }
}
