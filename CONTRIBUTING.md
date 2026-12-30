
# Contributing to CaptionCentre

CaptionCentre is a Windows fork of [AutoSubs](https://github.com/tmoroney/auto-subs) by Tom Moroney (MIT). Thank you for considering contributing to CaptionCentre! <br>
I welcome contributions from everyone. I will try to review any pull requests as soon possible 😊

## Documentation

- **[CLI Guide](CLI.md)** - Command-line interface reference
- **[App README](AutoSubs-App/README.md)** - Technical architecture and code organization
- **[Resolve Integration](Resolve-Integration/README.md)** - DaVinci Resolve integration architecture and development
- **[AGENTS.md](AGENTS.md)** - AI agent context with architecture gotchas and bridge details
- **Test helpers** - `AutoSubs-App/tests/bridge_harness/` (runs the real launcher under LuaJIT with a mock Resolve) and `AutoSubs-App/tests/mock_resolve_test.lua` (Lua module tests against a mock Resolve)

## Dev Setup

1. Clone the repo.
2. Navigate to the app directory and install dependencies:
   ```bash
   cd AutoSubs-App
   npm install
   ```

3. (Optional) For **DaVinci Resolve** integration during development, run:
   ```bash
   npm run setup-resolve
   ```
   This generates a self-contained `CaptionCentre (Dev).lua` launcher in your Resolve Scripts folder, detecting the right path for your platform. Every Lua module under `src-tauri/resources/modules/` is embedded in the launcher, and the path of the mailbox folder is baked in.

   Open it from Resolve via **Workspace → Scripts → CaptionCentre (Dev)**. This starts the Lua bridge in dev mode, without opening the app window. The app talks to the bridge through a folder of files, `%LOCALAPPDATA%\com.captioncentre.app\resolve-bridge` on Windows. (The installed app uses **Workspace → Scripts → CaptionCentre**.)

   The bridge stays running after you close the app window. Run the script again to restart it.

   Because the modules are embedded, edits to the Lua under `src-tauri/resources/` (for example `modules/autosubs_core.lua`) only take effect after you re-run `npm run setup-resolve` and then run "CaptionCentre (Dev)" again in Resolve. There is no need to rebuild the app.

   Resolve's free edition has no external scripting, so there is no server to start from a terminal. The sandbox limits are explained in [AGENTS.md](AGENTS.md).

4. Start the app in dev mode:
   ```bash
   npm run dev
   ```
   This automatically detects your platform and architecture (macOS ARM/Intel, Windows, Linux) and passes the correct Cargo feature flags to Tauri.

   If you only want to run the React frontend without the Rust backend:
   ```bash
   npm run dev:frontend
   ```

### Platform-Specific Build Commands

`npm run build:win` is the build that is tested with Resolve. macOS installers are built and tested by the **Mac build** workflow (`.github/workflows/mac-build.yml`). To build on a Mac yourself, first run `tools/build-mac-ffmpeg.sh` and copy `src-tauri/.cargo/config.macos.toml` over `config.toml` (don't commit that copy). The Linux commands are left over from upstream.

The app uses platform-specific Cargo features for AI acceleration:

- **macOS (Apple Silicon)**: `--features mac-aarch` (Metal + CoreML)
- **macOS (Intel)**: `--features mac-x86_64` (Metal)
- **Windows**: `--features windows` (Vulkan + DirectML)
- **Linux**: `--features linux` (Vulkan)

These are passed automatically by the npm scripts:

| Command | Purpose |
|---|---|
| `npm run dev` | Auto-detect platform and run dev mode |
| `npm run dev:mac:arm64` | macOS Apple Silicon dev mode |
| `npm run dev:mac:x86_64` | macOS Intel dev mode |
| `npm run dev:win` | Windows dev mode |
| `npm run dev:linux` | Linux dev mode |
| `npm run build:mac:arm64` | Build for macOS Apple Silicon |
| `npm run build:mac:x86_64` | Build for macOS Intel |
| `npm run build:win` | Build for Windows |
| `npm run build:linux` | Build for Linux |
| `npm run setup-resolve` | Install the "CaptionCentre (Dev)" launcher in Resolve |
| `npm run build-caption-template` | Rebuild the caption template (maintainers, see the Resolve integration README) |
| `npm run notices` | Regenerate the third-party licence notices |

### Windows Prerequisites

In addition to the standard Tauri prerequisites, Windows builds require:

1. **LLVM** — needed by `bindgen` to generate FFI bindings:
   ```powershell
   winget install LLVM.LLVM
   ```
   Then set the environment variable: `LIBCLANG_PATH=C:\Program Files\LLVM\bin`

2. **Vulkan SDK** — needed for GPU-accelerated transcription via Whisper:
   Download from [vulkan.lunarg.com](https://vulkan.lunarg.com/sdk/home#windows) and install. The installer sets `VULKAN_SDK` automatically.

3. **Short Cargo target directory** — the Vulkan shader build generates deeply nested paths that exceed Windows' 260-character limit. The repo's `src-tauri/.cargo/config.toml` sets the target directory to `C:\t`, so make sure `C:\t` can be created. You can override it with the `CARGO_TARGET_DIR` environment variable.

4. **Pinned dependencies** — ONNX Runtime, DirectML, the VC++ runtime copies and the ffmpeg sidecar are downloaded and checked against pinned SHA-256 values by a script. Run it once, from the repo root:
   ```powershell
   powershell -ExecutionPolicy Bypass -File tools\fetch-windows-deps.ps1
   ```
   Files land in `vendor-cache\`, which git ignores.

Backend code lives under `AutoSubs-App/src-tauri/` (the folder keeps its upstream name). CaptionCentre is based on [AutoSubs](https://github.com/tmoroney/auto-subs); for a breakdown of the shared codebase, see the **[AutoSubs DeepWiki](https://deepwiki.com/tmoroney/auto-subs)**.

For detailed information about the DaVinci Resolve integration (architecture, file mailbox bridge, Lua script, Fusion macro system, and development workflow), see [Resolve-Integration/README.md](Resolve-Integration/README.md).

---

## Getting Started

### Fork and Clone the Repository

1. Fork the repository by clicking the "Fork" button at the top right of the repository page.
2. Clone your forked repository to your local machine:
   ```sh
   git clone https://github.com/YOUR-USERNAME/CaptionCentre.git
   ```
3. Navigate to the cloned directory:
   ```sh
   cd CaptionCentre
   ```

### Create a Branch

Create a new branch for your work. Use a descriptive name for your branch (e.g., `fix-bug-123` or `add-new-feature`):
```sh
git checkout -b my-branch-name
```

### Install Dependencies

Ensure you have the necessary dependencies installed (guide in the readme.md)

### Making Changes

1. Make sure your changes follow the project's coding style and guidelines.
2. Write clear and concise commit messages.
3. Test your changes thoroughly.

### Commit and Push Your Changes

1. Add and commit your changes:
   ```sh
   git add .
   git commit -m "A brief description of your changes"
   ```
2. Push your changes to your fork:
   ```sh
   git push origin my-branch-name
   ```

## Submitting a Pull Request

1. Navigate to your fork on GitHub.
2. Click the "Compare & pull request" button.
3. Provide a clear and detailed description of your changes.
4. Submit the pull request.

## Review Process

1. Your pull request will be reviewed by me (the repository maintainer).
2. Ensure you address any feedback and make the necessary changes.
3. Once your pull request is approved, it will be merged into the `main` branch.

## Getting Help

If you need any help, feel free to open an issue on GitHub and I will try to get back to you.

---

Thank you for your contributions and for helping improve CaptionCentre!
