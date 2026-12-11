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

Install Apple’s **Metal Shader Converter** before packaging to include shader translation in the app. The packager looks for `/usr/local/lib/libmetalirconverter.dylib`. If you installed it elsewhere, set `XH_METALIRCONVERTER` to the full path of the dylib in the same terminal. [Metal Shader Converter](https://developer.apple.com/metal/shader-converter/)

```bash
# This should print “Converter found” before you package the app.
test -r "${XH_METALIRCONVERTER:-/usr/local/lib/libmetalirconverter.dylib}" && echo "Converter found"
```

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
3. Apply **Presets → This Mac**. To warm the shader cache before playing, run shader preparation. Select **Play** to start the game.

### Common build problems

| Symptom | What to check |
| --- | --- |
| FEX headers or static libraries are missing during the Rust build | Complete step 2 first. If you built FEXCore in another directory, export `FEX_SPIKE_DIR` pointing to the directory containing both `src/FEX/` and `build/`. |
| The builder cannot find `xhost` after Cargo finishes | If you set `CARGO_TARGET_DIR`, set `XH_BIN` to the resulting executable, for example `export XH_BIN="$CARGO_TARGET_DIR/aarch64-apple-darwin/fast/xhost"` for the default profile. |
| The launcher reports a missing shader converter | Verify the dylib path in step 1, then rebuild the bundle. |

## Hardware presets

Open **Presets → This Mac** in Play or Settings to apply the recommendation for the detected Apple silicon Mac. New configurations start with this profile. Existing installations keep their saved values until you choose a preset.

Capri uses the Mac model, chip generation, GPU width and unified memory to choose render scale, texture limits, shader workers and memory budgets. A MacBook Air has a lower sustained workload target than a MacBook Pro with the same chip. All gameplay presets enable Metal ray tracing. Frame generation starts off and switching presets preserves your choice. Wireframe is available under Render View.

Select **Native 15 FPS Target** to render at 640×360 with Metal ray tracing and upscale to 1280×720. Selecting it turns frame generation off. The runtime reduces background texture work after three late world frames and restores it after eight frames at or below 60 ms. The game log reports how many real world frames met the 66.7 ms target.

On Series S, the launcher sizes internal render targets within 1344×756, the largest dimensions validated by the project’s gameplay runs. At 1080p output the maximum scale is 70%. At 1280×720 output it is 100%. With upscaling disabled, the launcher fits the output itself within those internal dimensions. These are starting settings for tuning, and performance varies by game scene.

## Shader warm-up

Run shader preparation from the launcher with a game folder selected. The headless
runtime prepares each pipeline description submitted by the title, including compute
pipelines and graphics pipelines using their declared and previously observed
render-pass formats. The progress count includes unsupported descriptions, which
are also reported separately. Repeated submissions count again.

The bar tracks submissions received in the current pass. Once those are processed,
the launcher allows 45 quiet seconds for the next batch and at least two minutes
for startup and scripted inputs. Seven minutes without progress while work is
outstanding or before the first submission ends an incomplete pass. Cached
shader translations can be reused across starts. Levels and attachment formats
that the title only introduces later can still require compilation during play.

## Project Layout

- `build_capri.sh` — Automated end-to-end `Capri.app` builder
- `Launcher/` — macOS SwiftUI launcher (`CapriLauncher`) and `build_app.sh` packager
- `wt/native/host/` — Rust native Metal runtime (`xhost`, `victory-gpu`, `victory-shader`, etc.)
- `analysis/shaders/` — Native Metal shader kernels
- `CHANGELOG.md` — Recent graphics, shader, and frame-generation changes
