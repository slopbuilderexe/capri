# Capri

Native Apple Silicon Metal runtime (`xhost`) and macOS SwiftUI launcher (`Capri.app`).

## Requirements

- Apple Silicon Mac (macOS 15+)
- Xcode or Xcode Command Line Tools (`swift`, `codesign`, `iconutil`)
- Rust toolchain (`rustup`, target `aarch64-apple-darwin`)
- Optional: Apple Metal Shader Converter (`libmetalirconverter.dylib`) at `/usr/local/lib/libmetalirconverter.dylib` (automatically embedded into `Capri.app` if present)

## Automated Build (`Capri.app`)

Build `xhost`, compile the SwiftUI launcher, bundle runtime assets, sign, and verify `Capri.app` in one command:

```bash
./build_capri.sh
```

### Common Options

```bash
# Build and install directly into /Applications/Capri.app
./build_capri.sh --install

# Rebuild only the SwiftUI launcher using the existing xhost binary
./build_capri.sh --skip-xhost

# Clean SwiftPM cache, build with release profile, and create Capri.app.zip
./build_capri.sh --clean --profile release --zip

# Copy the resulting bundle to a custom path
./build_capri.sh --out ~/Downloads/Capri.app
```

## Project Layout

- `build_capri.sh` — Automated end-to-end `Capri.app` builder
- `Launcher/` — macOS SwiftUI launcher (`CapriLauncher`) and `build_app.sh` packager
- `wt/native/host/` — Rust native Metal runtime (`xhost`, `victory-gpu`, `victory-shader`, etc.)
- `analysis/shaders/` — Native Metal shader kernels
- `CHANGELOG.md` — Recent graphics, shader, and frame-generation changes
