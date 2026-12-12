# Capri

Native Apple Silicon Metal runtime (`xhost`) and macOS SwiftUI launcher (`Capri.app`).

## Install a packaged app

Capri runs on an Apple Silicon Mac with macOS 15 or later. If you have a packaged `Capri.app.zip`, unzip it in Finder, drag `Capri.app` into Applications, then open it. A complete bundle includes the native runtime and shader converter. If you downloaded GitHub’s **Source code (zip)**, follow the build instructions below.

## Build from source on a fresh Mac

Run the commands in a native ARM64 Terminal on the Mac where you plan to use Capri.

### 1. Install the build tools

Install Xcode with Swift 6 or newer and the macOS SDK. Open Xcode once to complete its first-launch setup. If your Mac is using a different developer directory, select the Xcode installation first.

```bash
sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
uname -m
xcrun swift --version
xcrun --sdk macosx --show-sdk-path
```

The architecture should be `arm64`. Install Homebrew and rustup using their official installers, then open a new Terminal and install the remaining dependencies. [Homebrew](https://brew.sh/) · [rustup](https://rustup.rs/)

```bash
brew install cmake ninja python
rustup toolchain install stable
rustup target add aarch64-apple-darwin --toolchain stable
rustc +stable --version
```

For **Game Porting Toolkit 4.0 beta 4**, mount the downloaded disk image before building Capri. The packager extracts Apple’s ARM64-compatible macOS Metal Shader Converter from the mounted volume and embeds it in the app. You can eject the image after packaging. The native AIR renderer uses the converter for shaders that need the DXIL fallback. [Apple Game Porting Toolkit](https://developer.apple.com/games/game-porting-toolkit/)

If the image is unmounted, the default build can use the installed converter at `/usr/local/lib/libmetalirconverter.dylib` only when its checksum matches beta 4. Packaged Play and shader preparation use the embedded dylib. A `compiler key` line ending in `/usr/bin/metal` identifies Apple’s separate Metal compiler. To choose a specific version, set `XH_METALIRCONVERTER` to the full path of its macOS dylib before building.

### 2. Clone Capri and build FEXCore

```bash
git clone https://github.com/slopbuilderexe/capri.git
cd capri
zsh wt/native/host/fexbridge/build-fexcore.sh "$PWD/.fexcore" 4
```

The helper fetches the pinned FEX revision and its required submodules, applies Capri’s macOS patches, and builds the static libraries with four parallel jobs. The first build needs internet access for FEX and the Rust dependencies. Keep `.fexcore/` for subsequent builds. Rerun the helper after changes to the FEX patches or build configuration.

### 3. Build, verify, and open Capri

From the same `capri` directory, run

```bash
./build_capri.sh
open ./Capri.app
```

The builder finds `.fexcore/` automatically, builds the Rust host for `aarch64-apple-darwin` with the `fast` profile, compiles the SwiftUI launcher in release mode, packages the Metal kernels, ad-hoc signs the app, and verifies its signature. The finished app is at the repository root. To check the bundle yourself, run

```bash
codesign --verify --deep --strict ./Capri.app
./Capri.app/Contents/Resources/Runtime/xhost --shader-fingerprint
```

| Build option | Result |
| --- | --- |
| `./build_capri.sh --install` | Builds and replaces `/Applications/Capri.app`. |
| `./build_capri.sh --profile release --zip` | Builds the release-profile runtime and creates `Capri.app.zip` at the repository root. |
| `./build_capri.sh --skip-xhost` | Repackages the launcher using an existing host built with the selected profile. |
| `./build_capri.sh --clean` | Clears the launcher’s SwiftPM build cache before rebuilding. |
| `./build_capri.sh --help` | Lists the build options, including custom output paths. |

### 4. Set up the first run

1. In the launcher, choose your own extracted game folder. Select the directory containing the game executable, the `.rpf` archives, and the populated `data/` directory. Game files are supplied separately.
2. Review the launcher’s folder checks and resolve any missing required files. Use the bundled runtime for this build.
3. Apply **Presets → This Mac** and select **Play**. In Lit mode, Capri prepares discovered pipelines automatically before the game starts. Later launches reuse successful preparations. See [Shader warm-up](#shader-warm-up) for the progress counts and retry options.

### Common build problems

| Symptom | What to check |
| --- | --- |
| FEX headers or static libraries are missing during the Rust build | Complete step 2 first. If you built FEXCore in another directory, export `FEX_SPIKE_DIR` pointing to the directory containing both `src/FEX/` and `build/`. |
| The builder cannot find `xhost` after Cargo finishes | If you set `CARGO_TARGET_DIR`, set `XH_BIN` to the resulting executable, for example `export XH_BIN="$CARGO_TARGET_DIR/aarch64-apple-darwin/fast/xhost"` for the default profile. |
| The launcher reports a missing shader converter | Verify the dylib path in step 1, then rebuild the bundle. |

## Hardware presets

Open **Presets → This Mac** in Play or Settings to apply the recommendation for the detected Apple silicon Mac. New configurations start with this profile. Existing installations keep their saved values until you choose a preset.

Capri uses the Mac model, chip generation, GPU width and unified memory to choose render scale, texture limits, shader workers and memory budgets. A MacBook Air has a lower sustained workload target than a MacBook Pro with the same chip. All gameplay presets enable Metal ray tracing. Frame generation starts off and switching presets preserves your choice. Wireframe is available under Render View.

Choose **Play → Presets → Metal Quality** for a roughly 1280×720 scene reconstructed to 1920×1080 with temporal MetalFX, Metal ray tracing and mild sharpening. This preset prioritizes detail and can lower native FPS. You can toggle frame generation separately.

Use **Play → MetalFX Profile** to change just the scene resolution. **Custom** uses your saved render scale. The named profiles request the following percentage of the output width and height. The Play screen shows the effective size after the console limit.

| MetalFX profile | Requested scale | Scene at 1920×1080 output, Series S |
| --- | ---: | ---: |
| Ultra Quality | 77% | 1344×756 (capped) |
| Quality | 67% | 1280×720 |
| Balanced | 59% | 1129×635 |
| Performance | 50% | 960×540 |
| Ultra Performance | 33% | 640×360 |

For fine detail, start with **Quality**. If GPU frame time is high, try **Balanced** in the same scene. Tune edge contrast separately with **Settings → RCAS Sharpening** in increments of 0.05. Changing the MetalFX profile keeps your ray tracing and frame generation selections.

Press **F9** during play (**Fn+F9** on keyboards that use media keys) to show or hide the performance monitor. **Native** counts game frames and **Shown** counts presentations, including generated frames. The monitor also shows average native frame time, GPU time, process CPU usage and RAM. Set its startup state with **In-Game Performance Monitor** in Settings.

On Macs with limited unified memory, Capri reuses shared buffers for texture change checks and releases idle texture upload buffers as GPU memory pressure rises. This happens automatically at your chosen texture quality. To compare performance between builds, use the same scene, render scale and MetalFX profile, and compare **Native** FPS and frame time.

MVFG treats the selected multiplier as a maximum. When the latest or smoothed native frame interval reaches 100 ms, it generates one frame near the newest pose and schedules the real frame at most 16 ms later by default. The selected multiplier resumes when both intervals recover. Frame generation uses real time for the game clock with display pacing on or off. Input still updates at the native game rate.

With the default gameplay bindings, hold **Shift** while moving with **WASD** to sprint. Release Shift and press it again while moving to send another left-stick click. If your in-game layout uses A for sprint, select **Settings → Keyboard Sprint Mode → Tap A repeatedly** or **Hold A** to match. You can rebind **Sprint** in the launcher.

Select **Native 15 FPS Target** to render at 640×360 with Metal ray tracing and upscale to 1280×720. Selecting it turns frame generation off. The runtime reduces background texture work after three late world frames and restores it after eight frames at or below 60 ms. The game log reports how many real world frames met the 66.7 ms target.

With a texture pool of 2048 MiB or less, three consecutive gameplay frames over 66.7 ms also slow background texture upgrades in other presets. Visible textures can take longer to reach full detail during fast movement. Normal streaming resumes after eight consecutive gameplay frames at or below 60 ms, or on returning to the front end.

On Series S, the launcher sizes internal render targets within 1344×756, the largest dimensions validated by the project’s gameplay runs. At 1080p output the maximum scale is 70%. At 1280×720 output it is 100%. With upscaling disabled, the launcher fits the output itself within those internal dimensions. These are starting settings for tuning, and performance varies by game scene.

## Shader warm-up

With **Prepare Discovered Pipelines Before Play** enabled (the default for Lit play), press **Play**. Capri first asks the runtime to prepare the saved catalog on Metal. If the catalog is empty, it runs the opening with a scratch save at 1920×1080 output and Quality render scale, as required by the opening’s FSR shader tables. Even if the opening exits early, Capri prepares any descriptions it saved. Normal gameplay uses your selected display settings and records new descriptions for the next launch.

Play uses incremental preparation by default. The first pass with this version builds a per-pipeline history. Later launches reuse successful entries for the same runtime, Metal device and settings, and check new descriptions, changed render-pass variants and previous failures. The progress card shows how many were already prepared, how many were checked this run and how many failed. Repeated submissions of the same shader stages, root layout and graphics state count once. Each graphics pipeline must build its declared and previously observed render-pass variants to count as prepared. The total depends on what this installation has encountered.

During preparation, each worker reuses recently verified shader containers across pipeline descriptions. After at least five seconds of progress, the launcher estimates the remaining time from the observed processing rate. It hides the estimate if progress stalls.

Play continues automatically when every entry succeeds. If preparation stops or Metal refuses an entry, the summary lets you retry or play anyway. Failure reasons and pipeline identifiers are in `Warmup/warmup.log` in Capri’s data folder. **Settings → Run Full Preparation** rechecks every description and refreshes its history. Catalogs and their shader containers stay in the local shader cache.

## Record a graphics issue

1. In **Play**, enable **Record Test Run (Shots + Stats)** before launching. Reproduce the issue and exit the game.
2. Open **Collect Data** and choose the recorded session marked **Screenshots Available**. For intermittent flicker, choose **Screenshot Packaging → Raw Original BMP/PNG Files** to include every captured frame.
3. Select **Collect & Create Zip**. The archive is saved in `collected_runs/` under your selected game folder. The original recording is in `analysis/host/launcher_runs/` under the same folder.

## Project Layout

- `build_capri.sh` — Automated end-to-end `Capri.app` builder
- `Launcher/` — macOS SwiftUI launcher (`CapriLauncher`) and `build_app.sh` packager
- `wt/native/host/` — Rust native Metal runtime (`xhost`, `victory-gpu`, `victory-shader`, etc.)
- `analysis/shaders/` — Native Metal shader kernels
- `CHANGELOG.md` — Recent graphics, shader, and frame-generation changes
