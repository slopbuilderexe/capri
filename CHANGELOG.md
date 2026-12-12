# Capri Changelog

All notable changes ported from `larp-amd-main` and `larpcity/larp` into Capri (`xhost` / `victory-gpu` + `Capri.app` SwiftUI Launcher) for Apple Silicon (M4 16 GB).

## Unreleased

### Added

- Added five MetalFX resolution profiles to Play and Settings. The launcher shows the effective resolution and preserves the manual scale under Custom.
- Shader preparation now estimates time remaining from completed pipeline descriptions.

- Record unique Metal pipeline descriptions as the game creates them and prepare the saved catalog before play. The launcher reports prepared and failed entries against the number discovered for that game.

- Added the Metal Quality preset and an in-game performance monitor. F9 toggles native and displayed FPS, frame timing, CPU and memory during play.

### Fixed

- Packaged Play and shader preparation use the embedded Metal Shader Converter even when a saved setting points to a system copy. The default packager verifies the beta 4 converter before embedding it.
- On texture pools of 2048 MiB or less, Capri now spreads texture upgrades across frames when gameplay repeatedly misses the 15 FPS target.

- If Metal rejects a bundled compute kernel during warm-up or gameplay, Capri retries with the translated shader for that pipeline and reports both errors if the retry fails.

- At native frame intervals of 100 ms or longer, MVFG generates one recent pose and defaults to at most 16 ms of intentional pacing delay for the real frame. Frame generation uses wall time even when display pacing is disabled.

- Keep descriptor copies and background scans from claiming material textures as GPU-written. Track streamed Metal texture heaps and fence block-compressed texture copies before subsequent encoders sample baked materials.

- Shader conversion fallbacks now use cache entries specific to the converter build, preserving native AIR shader hits across converter upgrades. Capri can package the macOS Metal Shader Converter from the mounted GPTK 4.0 beta 4 image and resolves the declared entry point of single-stage DXIL shaders.

- Pipeline preparation now builds the native Metal kernels used for supported 64-lane compute shaders. The AIR compiler preserves vertex-to-fragment bindings when a fragment reads only the integer portion of a mixed register. Rejected render variants now report the underlying error.

- Frame generation now spaces presentations from GPU completion using the native frame interval. With the frame pacer on, game time follows the monotonic clock and delayed generated frames yield to new native frames.

- Read material stencil flags from the bound texture view in checkerboard and distant ray-traced shadows.
- Continue tracing and reconstructing distant shadows from the near and far scenes when the optional light-leak scene has yet to build.

- Refresh cached material views when a GPU bake replaces their texture. Pending mip changes now preserve the baked clothing and skin textures.

- Prepare saved pipeline descriptions even when a previous discovery run exited early. Empty catalogs use 1080p Quality for discovery so a 4K gameplay setting cannot trigger the opening’s FSR size error during warm-up.

- RCAS sharpening now saves the full 0.05 slider increment. MetalFX retains temporal history across eligible dynamic resolution changes within the device’s supported range.

- Shader preparation now checks whether xhost can open an empty pipeline catalog. Optimized release builds are recognized even when the compiler omits the command name from the binary’s text.

- Fixed the default Shift sprint binding and integer render-target clears used by depth-of-field passes. Keyboard Sprint Mode supports both left-stick and A-button control layouts.

- Fresh FEXCore builds use the bundled fmt and xxHash archives expected by Cargo and no longer require an M4-specific compiler target.

- The in-game phone's depth remap can now run when its bound input resolves to a separate scene texture. The renderer preserves depth for missing or placeholder inputs and logs changes in that decision.

### Changed

- Reuse completed Metal texture fingerprint buffers (up to 256 KiB idle) and stop searching texture heaps at the first exact fit during streaming. Idle texture upload scratch buffers are released earlier under memory pressure, including the final warm buffer at critical pressure.

- Play now reuses successful per-pipeline preparations across launches. New descriptions, changed render-pass variants and previous failures are queued. A manual full pass refreshes the history.

- Coalesce repeated texture notifications as they arrive. Sliced heap walks share an immutable set per frame, and the log reports both received and unique notifications.

- Added an opt-in 15 FPS target with real-frame timing, adaptive background texture work and a 720p launcher preset.

- Texture streaming now distinguishes descriptor maintenance from actual draws, limits per-frame detail changes, and credits available space before reducing texture detail. MetalFX retains long motion vectors during fast pans.

- MetalFX temporal upscaling uses compatible reactive masks and discards stale history on abrupt camera changes. Presentation sharpening limits color overshoot at edges.

- Texture fingerprint batches share one Metal allocation for input and readback. Scene upscaling and sharpening keep samples inside the active image to prevent padding from bleeding into its edges.

- Show when the startup shader queue has drained, report refused descriptions separately, and finish after a quiet period even when a title submits fewer than 95,000 descriptions.

- Shader preparation detects older selected runtimes and uses the bundled progress-reporting runtime when available.

- Headless shader warm-up processes pipeline descriptions at creation and reports completed and refused preparations. Active compilation can continue beyond seven minutes.

## [2026-12-08] — MVFG Artifact Fixes & Gun-Aim / Mission Shader Glitch Fixes

### Fixed
- **MVFG Async Capture Race (Frame-Mismatch Ghosting & Warping):** Replaced the 2-slot `depth_pair`/`motion_pair` + single `captured` state in `metal/framegen.rs` with a **4-slot FIFO capture ring (`CAPTURE_RING = 4`)** so `XH_GPU_ASYNC=24` replay frames can never overwrite the previous or active frame's depth/motion textures before `PresentX` reads them.
- **MVFG Dynamic Resolution Subrect (`up.render`) & Display-Size Motion Vectors:** Updated `metal/mvfg.rs` (`effective_render_size`, `effective_vscale`) to use the active render subrect `up.render` instead of raw backing texture dimensions, scale display-space motion vectors (`context_flags & (1 << 1)`) into render pixels, and clamp extreme outlier/NaN motion vectors (`0.35 * max(rsz)`).
- **ADS / Weapon-Aim FOV Snap & Stall Discontinuity Guard:** Added `is_discontinuity` in `metal/framegen.rs` to automatically suppress interpolation and reset history on explicit resets, sudden FOV snaps (`|Δfov| > 0.12 rad`, e.g., aiming down sights), and long stalls (`dt > 350 ms`).
- **Gun-Pull / Mission Depth-Prepass Shader Glitching:** Removed `lineardepth` / `depthprepass` from `every_frame_name` async skipping in `metal/pipeline.rs` so `PS_LinearDepth*` prepasses always compile synchronously (<3 ms from cache) instead of leaving depth-buffer holes that break opaque `Equal`/`GreaterEqual` depth tests and MVFG/MetalFX reprojection.

### Verification
- **Unit & Metal GPU Tests (`victory-gpu`):** 24/24 passed on Apple M4, including new tests for DRS subrect & display-motion scaling (`metal::mvfg::tests::drs_render_subrect_and_display_motion_scale_are_handled`) and ADS FOV-snap / stall discontinuity detection (`metal::framegen::tests::discontinuity_detects_reset_fov_snap_and_long_stalls`).

## [2026-12-07] — FPS, Multi-Frame Generation, Shader Prewarming & Memory Management

### Added
- **Native Metal 2× / 3× / 4× Motion-Vector Frame Generation (`LARP MVFG`)**
  - Ported `larpcity/larp`'s `mvfg.hlsl` to native Metal Shading Language in `wt/native/host/victory/victory-gpu/src/metal/mvfg.rs` (all 7 compute passes: nearest-depth dilation + 17-tap edge disambiguation, atomic log-depth scatter, 7-level hole-filling motion pyramid, and bidirectional motion-compensated resolve with shadow/subtitle protection).
  - Extended `XH_GPU_FRAMEGEN` in `metal/framegen.rs` and `metal/present.rs` to support `metalfx` (Apple 2×), `mvfg2x` (`t = 1/2`), `mvfg3x` (`t = 1/3, 2/3`), and `mvfg4x` (`t = 1/4, 2/4, 3/4`) with ping-pong depth/motion capture, HUD-clean 4K Plane 1 compositing on every generated frame, and a multi-frame `xh-fg-pacer` queue (`VecDeque`) that drops stale intermediate frames if the next real frame arrives early.
- **Zero-Overhead FidelityFX RCAS Sharpening & Exposure EV**
  - Added 5-tap contrast-adaptive sharpening (`XH_GPU_SHARPEN`, `0.0–1.0`) and Exposure EV offset (`XH_GPU_EXPOSURE_EV`, `-2.0` to `+2.0`) directly inside `metal/present.rs::xh_present_plane` (applies to the 3D scene only, never the 4K HUD, with zero extra render pass).
- **Unified GPU Memory Budget Controller (`cardmem`)**
  - Ported `cardmem` (`Figures`, `target = budget - max(budget/16, 256 MiB)`, `reserve`, `Pressure::{Normal, High, Critical}`, 50 ms load hold, `scaled_idle_frames`, `spare_empty_heaps_per_bucket`) into `metal/budget.rs` with `XH_GPU_CARD_BUDGET_MB`.
  - Wired pressure-scaled idle purging and proactive LRU texture eviction (`evict_textures_under_pressure`) into `metal/stats.rs` and `metal/heaps.rs`.
- **Bounded Background Metal Object Reaper (`XH_GPU_REAPER`)**
  - Added an E-core background reaper thread (`xh-reaper`, `sync_channel(64)`) in `metal/exec.rs` that notifies `BEHIND_CHANGED` before dropping retired Metal buffers, textures, and heaps off the main submission/present path.
- **Capri.app SwiftUI Launcher Controls & Presets**
  - Updated `Launcher/Sources/CapriLauncher/Models/EnvCatalog.swift` and `Views/PlayHubView.swift` with UI controls for:
    - **Frame Gen** picker (`Off`, `MetalFX 2x`, `MVFG 2x`, `MVFG 3x`, `MVFG 4x`) and live Play-button badges (`• FG 2x`, `• MVFG 3x`, `• MVFG 4x`)
    - **RCAS Sharpening** (`XH_GPU_SHARPEN`) and **Exposure EV** (`XH_GPU_EXPOSURE_EV`) sliders
    - **GPU Card Budget (MB)** (`XH_GPU_CARD_BUDGET_MB`), **P-Core Load Boost** (`XH_GPU_PREWARM_BOOST`), **Background Metal Reaper** (`XH_GPU_REAPER`), and **Title GI** (`XH_TITLE_GI`)
  - Added **30+ FPS Mission Mode (RCAS + LARP MVFG 3x)** and **M4 16GB RT Fast (256x + RCAS + 2x FG)** presets.

### Changed & Improved
- **Persistent Shader Prewarmer (`drawn-pipelines.list`) Enabled by Default**
  - Updated `metal/drawn.rs::resolve_list_path` so unset or `XH_GPU_DRAWN_LIST=1` automatically resolves to `<XH_SHADER_METAL_CACHE>/drawn-pipelines.list` (`0` disables), and raised `XH_GPU_DRAWN_PREBUILD_MAX` default from `6,000` to `10,000`.
- **P-Core Loading Boost & Urgent Mission Shader Boost**
  - Added `XH_GPU_PREWARM_BOOST=1` (default on when `XH_QOS_SPLIT=1`) in `metal/pipeline.rs` to boost shader prewarm workers to P-cores during loading screens (`!world_started()`).
  - Flipped `XH_GPU_URGENT_BOOST` default to ON (when `XH_QOS_SPLIT=1`) so brand-new mid-mission shaders compile immediately on P-cores instead of E-cores.
- **Memory-Pressure-Aware Prebuild Pacing**
  - Ported `larpcity/larp`'s headroom pause (`drawn_commit_headroom_low`) into `metal/pipeline.rs::allow_prebuild_pop` and `metal/budget.rs`: once gameplay starts, background `drawn-pipelines.list` prebuilds pause automatically under `Pressure::Critical` and resume via `wake_workers()` when pressure drops.
- **Expanded Async Mission Shader Classification (`every_frame_name`)**
  - Expanded `metal/pipeline.rs::every_frame_name` (weapons, vehicles, foliage, water, glass, cloth, hair, eye, terrain, forward, transparent, gbuffer) to eliminate mid-mission main-thread shader compilation hitches while keeping `BAKES` and character decoration shaders strictly synchronous.
- **Empty `MTLHeap` Hysteresis**
  - Added 1-spare-empty-heap-per-bucket retention under `Pressure::Normal` (`0` spares under `High`/`Critical`) in `metal/textures.rs::trim_empty_heaps` (`select_empty_heaps_to_retire`) to prevent heap create/destroy thrashing.

### Fixed
- **Black Characters / Missing Shaders & Pipeline Queue Starvation**
  - Kept `XH_GPU_PREWARM_COMPUTE=0` and `XH_GPU_PIPELINE_ARCHIVE=0` by default (preventing ~600 unused `CS_RaytracingResolve*` variants from clogging `jobs.3`, overflowing `MTLBinaryArchive`, and starving character/material shaders).
- **Mid-Mission Stutters**
  - Eliminated main-thread first-draw shader stalls during gameplay (verified 100% cache hit rate `3900/3900` and `first_draw_made_on_the_replay=0` in `2026-12-07_19-30_lit-nort-512x_solar-falcon`).

### Verification
- **Unit & Metal GPU Tests (`victory-gpu`):** 22/22 passed on Apple M4 (`metal::mvfg`, `metal::framegen`, `metal::pipeline`, `metal::budget`, `metal::present`, `metal::drawn`, `metal::textures`), including real-GPU centroid verification for MetalFX 2× (`t = 0.5`) and LARP MVFG 3× (`t = 1/3, 2/3`).
- **Build & Codesign:** Rebuilt `arm64` `xhost` (`--profile fast`, zero Homebrew dylib dependencies) and `CapriLauncher` (`release`), packaged `Capri.app`, and verified with `codesign --verify --verbose`.
