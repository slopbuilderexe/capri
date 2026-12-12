import AppKit
import CoreGraphics

/// What Capri knows of this Mac's screen, and the sizes it offers for the game's picture.
///
/// The game puts out one picture size (`XH_TITLE_OUTPUT`, 1920x1080 without it), renders at a
/// fraction of it (`XH_TITLE_RENDER_SCALE`) and shows it in a window or full screen
/// (`XH_WINDOW_MODE`). A picture with the screen's own shape fills the screen in full screen;
/// any other shape is shown whole with bars.
enum DisplayInfo {
    /// The game's own output size, used when none is chosen.
    static let defaultOutput = (width: 1920, height: 1080)

    struct Screen {
        /// The panel's own pixels (its native mode), e.g. 2560x1664.
        var panel: (width: Int, height: Int)
        /// The area a full-screen window gets, in the panel's pixels: the panel less the strip
        /// beside the camera housing, where there is one.
        var fullScreen: (width: Int, height: Int)
    }

    /// The main screen now, or nil where there is none (a session without a display).
    static func mainScreen() -> Screen? {
        guard let screen = NSScreen.main else { return nil }
        let frame = screen.frame.size
        guard frame.width > 0, frame.height > 0 else { return nil }
        var panel = (width: Int((frame.width * screen.backingScaleFactor).rounded()),
                     height: Int((frame.height * screen.backingScaleFactor).rounded()))
        if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
           let native = nativeMode(of: CGDirectDisplayID(number.uint32Value)) {
            panel = native
        }
        let top = screen.safeAreaInsets.top
        let usable = max(frame.height - top, 1)
        let full = (width: panel.width, height: even(Double(panel.height) * Double(usable / frame.height)))
        return Screen(panel: panel, fullScreen: full)
    }

    /// The display's native mode in pixels: the mode flagged native, else the one with the
    /// most pixels of the screen's present shape.
    private static func nativeMode(of display: CGDirectDisplayID) -> (width: Int, height: Int)? {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode], !modes.isEmpty else { return nil }
        let nativeFlag: UInt32 = 0x0200_0000 // kDisplayModeNativeFlag
        if let native = modes.filter({ $0.ioFlags & nativeFlag != 0 }).max(by: { $0.pixelWidth < $1.pixelWidth }) {
            return (native.pixelWidth, native.pixelHeight)
        }
        return modes.max(by: { $0.pixelWidth < $1.pixelWidth }).map { ($0.pixelWidth, $0.pixelHeight) }
    }

    private static func even(_ value: Double) -> Int {
        let n = Int(value.rounded())
        return max(n - n % 2, 2)
    }

    /// The value of `XH_TITLE_OUTPUT` that leaves the choice to the game's host: this Mac's
    /// full-screen shape at the game's own 1080 lines.
    static let screenValue = "screen"

    /// What `screen` comes to on this Mac, worked out as the host does (1080 lines, as wide as
    /// the full-screen area's shape makes them, even), or nil without a screen.
    static func screenOutput() -> (width: Int, height: Int)? {
        guard let screen = NSScreen.main else { return nil }
        let frame = screen.frame.size
        let usable = frame.height - max(screen.safeAreaInsets.top, 0)
        guard frame.width >= 1, usable >= 1 else { return nil }
        let width = Int((1080.0 * Double(frame.width) / Double(usable) / 2).rounded()) * 2
        return (min(max(width, 640), 7680), 1080)
    }

    /// The sizes offered for the game's picture: the automatic one (this Mac's screen shape),
    /// its own 1920x1080, the usual 16:9 sizes, and sizes with the shape of this Mac's
    /// full-screen area (the largest is that area itself).
    static let outputOptions: [EnvOption] = {
        var options: [EnvOption] = []
        var seen: Set<String> = ["1920x1080"]
        if let auto = screenOutput() {
            let note = auto.width == 1920 ? "this Mac's screen is 16:9" : "fills this Mac's screen"
            options.append(EnvOption(value: screenValue, label: "Automatic — \(auto.width)x\(auto.height), \(note)"))
            seen.insert("\(auto.width)x\(auto.height)")
        }
        options.append(EnvOption(value: "", label: "1920x1080 — 16:9 (the game's own)"))
        func add(_ w: Int, _ h: Int, _ note: String) {
            let value = "\(w)x\(h)"
            guard w >= 640, h >= 360, w <= 7680, h <= 4320, !seen.contains(value) else { return }
            seen.insert(value)
            options.append(EnvOption(value: value, label: "\(value) — \(note)"))
        }
        if let screen = mainScreen() {
            let (fw, fh) = screen.fullScreen
            let shape = Double(fh) / Double(fw)
            // (A screen that is 16:9 itself adds nothing the list below does not have.)
            if abs(shape - 9.0 / 16.0) > 0.005 {
                add(fw - fw % 2, fh, "this Mac's screen, every pixel")
                for w in [2880, 2560, 2240, 1920, 1680, 1440, 1280] where w < fw {
                    add(w, even(Double(w) * shape), "this Mac's screen shape")
                }
            } else {
                add(fw - fw % 2, fh, "this Mac's screen")
            }
        }
        add(1280, 720, "16:9")
        add(1600, 900, "16:9")
        add(2560, 1440, "16:9")
        add(3840, 2160, "16:9 (4K)")
        return options
    }()

    /// `outputOptions` guaranteed to include `current` so a stored resolution (e.g. from another
    /// display or an explicit `WxH` string) never loses its Picker selection across restarts.
    static func outputOptions(including current: String) -> [EnvOption] {
        var list = outputOptions
        if !list.contains(where: { $0.value == current }) {
            let label = current.isEmpty ? "1920x1080 — 16:9 (the game's own)" : "\(current) — saved"
            list.append(EnvOption(value: current, label: label))
        }
        return list
    }

    /// The picture size a stored `XH_TITLE_OUTPUT` value stands for.
    static func outputSize(_ value: String) -> (width: Int, height: Int) {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value == screenValue { return screenOutput() ?? defaultOutput }
        let parts = value.split(separator: "x", omittingEmptySubsequences: false)
        guard parts.count == 2, let w = Int(parts[0].trimmingCharacters(in: .whitespaces)),
              let h = Int(parts[1].trimmingCharacters(in: .whitespaces)),
              (640...7680).contains(w), (360...4320).contains(h),
              w.isMultiple(of: 2), h.isMultiple(of: 2) else { return defaultOutput }
        return (w, h)
    }

    /// The scale a stored `XH_TITLE_RENDER_SCALE` value stands for (empty: the game's own 2/3).
    static func renderScale(_ value: String) -> Double {
        guard let v = Double(value.trimmingCharacters(in: .whitespaces)), v >= 0.25, v <= 1.0 else { return 2.0 / 3.0 }
        return v
    }

    enum MetalFXProfile: String, CaseIterable {
        case custom, ultraQuality, quality, balanced, performance, ultraPerformance

        static let key = "CAPRI_METALFX_PROFILE"

        var label: String {
            switch self {
            case .custom: return "Custom"
            case .ultraQuality: return "Ultra Quality"
            case .quality: return "Quality"
            case .balanced: return "Balanced"
            case .performance: return "Performance"
            case .ultraPerformance: return "Ultra Performance"
            }
        }

        /// Input size as a fraction of output in each dimension.
        var scale: Double? {
            switch self {
            case .custom: return nil
            case .ultraQuality: return 1 / 1.3
            case .quality: return 1 / 1.5
            case .balanced: return 1 / 1.7
            case .performance: return 1 / 2.0
            case .ultraPerformance: return 1 / 3.0
            }
        }

        static func active(in values: [String: String]) -> MetalFXProfile {
            guard (values["XH_GPU_UPSCALER"] ?? "metalfx") == "metalfx" else { return .custom }
            return MetalFXProfile(rawValue: values[key] ?? "") ?? .custom
        }
    }

    /// Largest Series S internal size exercised successfully by play_presets.sh.
    /// Keep the output resolution when the upscaler can bridge the difference.
    struct RenderPlan {
        let output: (width: Int, height: Int)
        let maxScale: Double
        let scale: Double
    }

    static func renderPlan(output requested: (width: Int, height: Int), console: String,
                           native: Bool, requestedScale: Double) -> RenderPlan {
        let mode = console.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let seriesX = mode == "0x64" || mode == "64"
        let scale = native ? 1 : requestedScale
        if seriesX { return RenderPlan(output: requested, maxScale: 1, scale: scale) }
        let minScale = native ? 1.0 : 0.25
        let fit = min(1, 1344 / (Double(requested.width) * minScale),
                      756 / (Double(requested.height) * minScale))
        let output = (width: max(640, Int(Double(requested.width) * fit) / 2 * 2),
                      height: max(360, Int(Double(requested.height) * fit) / 2 * 2))
        let limit = min(1, 1344 / Double(output.width), 756 / Double(output.height))
        let maxScale = floor(limit * 100 + 1e-9) / 100
        return RenderPlan(output: output, maxScale: maxScale, scale: min(scale, maxScale))
    }

    static func renderPlan(_ values: [String: String]) -> RenderPlan {
        renderPlan(output: outputSize(values["XH_TITLE_OUTPUT"] ?? ""),
                   console: values["XH_CONSOLE_MODE"] ?? "0x60",
                   native: isNative(values["XH_GPU_UPSCALER"] ?? ""),
                   requestedScale: MetalFXProfile.active(in: values).scale ?? renderScale(values["XH_TITLE_RENDER_SCALE"] ?? ""))
    }

    /// Resolve launcher profiles into the numeric values the native runtime accepts.
    static func applyRenderPlan(to env: inout [String: String]) {
        let plan = renderPlan(env)
        let selected = MetalFXProfile.active(in: env)
        env.removeValue(forKey: MetalFXProfile.key)
        if plan.output != outputSize(env["XH_TITLE_OUTPUT"] ?? "") {
            env["XH_TITLE_OUTPUT"] = "\(plan.output.width)x\(plan.output.height)"
        }
        if selected != .custom || plan.scale != renderScale(env["XH_TITLE_RENDER_SCALE"] ?? "") {
            env["XH_TITLE_RENDER_SCALE"] = String(plan.scale)
        }
    }

    /// The size the game renders at inside, for an output and a scale.
    static func renderSize(output: (width: Int, height: Int), scale: Double) -> (width: Int, height: Int) {
        (Int(Float(output.width) * Float(scale)), Int(Float(output.height) * Float(scale)))
    }

    /// Whether the stored upscaler value means no upscaler: the game renders at its output's size.
    static func isNative(_ upscaler: String) -> Bool { upscaler == "native" }
}
