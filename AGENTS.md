# 🤖 Agent's Lay of the Land (AGENTS.md)

> **Note:** This document is primarily intended for AI agents working on the CaptionCentre codebase. For general documentation, see the [main README](README.md), [Contributing Guide](CONTRIBUTING.md), or [App README](AutoSubs-App/README.md).

CaptionCentre (a Windows and macOS (beta) fork of [AutoSubs](https://github.com/tmoroney/auto-subs), MIT; the `AutoSubs-App/` folder keeps its upstream name) is a local-first desktop application that generates accurate, timestamped, and speaker-labeled subtitles from audio or video files. It runs standalone or integrates directly with DaVinci Resolve through a local file-mailbox bridge.

---

## 🧭 System Topology

CaptionCentre uses a local-first **Tauri v2 (Rust + React)** app communicating with DaVinci Resolve via a local bridge:

```mermaid
flowchart TD
    ReactFE[React Frontend] <-->|Tauri IPC| RustBE[Rust Backend Core]
    RustBE <-->|Local Crate Calls| AICrates[transcription-engine & diarize]
    RustBE <-->|File Mailbox| Resolve[DaVinci Resolve Lua Script]
```

---

## ⚠️ High-Context & Tricky Architecture Details

### 1. The DaVinci Resolve Bridge (File Mailbox)
* **Why not sockets**: External scripting (connecting to Resolve from outside) is a Studio-only feature, so the free edition cannot use it. The fuscript start-server scripts were removed for that reason. The Lua state that runs Workspace > Scripts scripts is also sandboxed. On Resolve 21.2 `io`, `ffi`, `package`, `require`, `loadfile`, `dofile`, `os.execute`, `fusion:SavePrefs` and `bmd.readdir` are all nil, so the old `ljsocket` HTTP server on port 56002 is gone for good. Lua code must never touch those globals.
* **What is left**: `fusion:OpenFile(path, mode)` with `ReadLine` and `WriteLine` (writes always go through `WriteLine`, because `file:Write` writes nothing on 21.x). That is enough for a line-based mailbox in both directions.
* **App to Lua**: [resolve_bridge.rs](AutoSubs-App/src-tauri/src/resolve_bridge.rs) writes `request.txt` to a temp file and renames it into `<data_local_dir>/com.captioncentre.app/resolve-bridge` (`%LOCALAPPDATA%\com.captioncentre.app\resolve-bridge` on Windows). The request is a `CCREQ` header line, chunks of compact JSON, and a `CCEND` line. The Lua loop in [autosubs_core.lua](AutoSubs-App/src-tauri/resources/modules/autosubs_core.lua) reads it line by line and decodes it with `dkjson`. Nothing in a request is ever run as Lua code.
* **Lua to app**: Lua writes `ack.txt` (request picked up) and `response.txt`. Lua cannot rename files, so Rust only accepts a message once its `CCEND <id>` line is present and the body parses. Response bytes of 0x80 and above travel as `\uE0xx` markers, because Resolve returns ANSI strings on Windows. The file format is documented at the top of `resolve_bridge.rs`.
* **Module loading**: `require` and `loadfile` do not exist. The Resolve launcher carries every Lua module inside itself ([resolve-bundle.js](AutoSubs-App/scripts/resolve-bundle.js), run by `npm run bundle-resolve` and by `build:tauri-prep`). [bootstrap.lua](AutoSubs-App/src-tauri/resources/modules/bootstrap.lua) provides `CaptionCentre_require` (compiles a module from the bundle with `load`), platform detection and the line-based file I/O (`CaptionCentre_io`).
* **Script install owned by the app**: release builds write `Utility/CaptionCentre.lua` into the user's Resolve Scripts folder at startup ([resolve_scripts.rs](AutoSubs-App/src-tauri/src/resolve_scripts.rs)) from the bundled launcher, filling in the `[[__CC_*__]]` placeholders and writing only when the content changes. It also deletes the `AutoSubs.scriptlib` that upstream 3.10.0 installed. The NSIS installer drops the launcher at install time by running the app with `--install-resolve-scripts`. Dev builds skip all of this: `npm run setup-resolve` writes `CaptionCentre (Dev).lua` instead, so the Scripts menu can show both "CaptionCentre" and "CaptionCentre (Dev)".
* **Manual start, resident afterwards**: the user runs Workspace > Scripts > CaptionCentre once per Resolve session. The loop then stays up after the app closes, and the app never stops it. **Never run a long-lived loop via `fusion:Execute`** (upstream 3.10.0 did, from a startup scriptlib): that state shares Fusion's script executor with macro control scripts (`BTNCS_Execute`, `INPS_ExecuteOnChange`), `comp:Execute` and the Console, and `bmd.wait` does not yield it, so every scripted macro control went dead and Fusion text fields lost focus for the whole session. The Scripts-menu state does not have this problem. See [resident-bridge-fusion-regression.md](Resolve-Integration/docs/resident-bridge-fusion-regression.md).
* **The Resolve script cannot open the app**: `bmd.openfileexternal` is gone, `os` only has `clock/date/difftime/getenv/time/tmpname`, `fusion:Execute("!Py3: ...")` returns ok but runs nothing, and UI Manager windows are a Studio feature that triggers the upgrade nag. Don't retry these routes. Instead, **Open from Resolve** ([resolve_launcher.rs](AutoSubs-App/src-tauri/src/resolve_launcher.rs)) is a watcher outside Resolve. The production launcher writes `launch-request.txt` into the mailbox folder (only when `opts.open_app`, so the Dev script never opens the installed app). The app binary running as `--resolve-watcher` (started at login from an HKCU Run value, and on every app start) sees the file change and opens or focuses the app. It is on by default. The Settings toggle writes a `resolve-launcher-disabled` marker. The Windows installer runs `--stop-resolve-watcher` before its "app is running" check.
* **One loop at a time**: launchers check liveness with `bridge_alive()`, which writes a unique `Probe` token into in-memory Fusion prefs (`Global.CaptionCentreBridge.*`) and waits for the loop to echo it into `ProbeAck`. These prefs are never saved to disk. The idle loop writes no prefs on purpose: every bound `fusion:` call is marshaled through Resolve's UI event queue, and a queued prefs event landing during shutdown teardown crashed Resolve in `FusionApp::PrefsChanged`. The winner claims `Owner` with a unique token (last-writer-wins after a settle window), and a running loop that sees a foreign `Owner` exits. Both launch scripts use `mode = "manual"` (takeover: set `Stop`, wait for the old loop to clear it, start fresh). A loop exits when `Stop` differs from the value it read at startup. Each mailbox request is claimed through `Claim`, so two briefly-coexisting loops cannot handle the same request twice.
* **Documentation**: See [Resolve-Integration/README.md](Resolve-Integration/README.md).

### 2. Local AI Execution & Cargo Features
* **Engines**: Transcription is handled by `whisper-rs` (C++ bindings) and `transcribe-rs` (ONNX via `ort` for Moonshine/Parakeet). Diarization is a custom Pyannote port in Rust ([diarize](AutoSubs-App/src-tauri/crates/diarize)).
* **Platform Features** (macOS is built and tested only by `.github/workflows/mac-build.yml`, never with Resolve; Linux is inherited from AutoSubs and unsupported): Acceleration requires explicit Cargo features during compile-time:
  * **macOS (Apple Silicon)**: `--features mac-aarch` (Metal + CoreML).
  * **Windows**: `--features windows` (Vulkan + DirectML).
  * **Linux**: `--features linux` (Vulkan).
* **How to Run/Build**: Dev and build commands inside `AutoSubs-App/` pass these flags automatically:
  * **Unified Dev Mode**: `npm run dev` (cross-platform OS & architecture detector).
  * **Targeted Dev Mode**: `npm run dev:mac:arm64`, `npm run dev:mac:x86_64`, `npm run dev:win`, or `npm run dev:linux`.
  * **Build Production**: `npm run build:mac:arm64` (Mac ARM), `npm run build:mac:x86_64` (Mac Intel), `npm run build:win` (Windows), or `npm run build:linux` (Linux).



### 3. DaVinci Resolve Sandboxing
* Resolve's Lua engine is heavily sandboxed (see section 1): no `io`, `ffi`, `package`, `require`, `loadfile`, `os.execute` or `bmd.readdir`. File I/O therefore happens on the Rust side, except the mailbox lines read and written with `fusion:OpenFile`; paths from `os.getenv` are ANSI-codepage bytes on Windows, which is what `fusion:OpenFile` expects — don't convert them.
* **No Fusion rendering from scripts on 21.x.** `Composition:RunScript` is nil, `comp:Execute`/`fusion:Execute` scripts do not start while the bridge is inside a request, and `Composition:Render` (blocking or `Wait = false`) segfaults Resolve in `Fusion::Operator::AddRequest`. Preview thumbnails therefore come from `Project:ExportCurrentFrameAsStill` on the timeline ([extract_frame](AutoSubs-App/src-tauri/resources/modules/autosubs_core.lua)); do not reintroduce a Saver/`Render` path.
* **Fusion Macro**: The animated caption macro is stored at [Resolve-Integration/autosubs-macro.setting](Resolve-Integration/autosubs-macro.setting). See [Resolve-Integration/README.md](Resolve-Integration/README.md) for editing instructions and workflow.

### 3b. Caption styles: two kinds, two owners

CaptionCentre sends captions either as its own bundled Fusion macro (animated, word by word, styled by a preset the app stores) or as any Text+ / Fusion title already in the user's media pool (styled in Resolve). Nearly every caption bug comes from code that handles one and forgets the other.

Two files own that difference, and new code belongs in them rather than beside them:

* **[modules/caption_style.lua](AutoSubs-App/src-tauri/resources/modules/caption_style.lua)** — which kind a comp holds, how text and word timings go in, how preset values are read and written, how a speaker's colour is applied. `AddSubtitles`, `BatchApplyStyle` and `GeneratePreview` all call into it; they used to carry three copies of the branch and had already drifted apart.
* **[src/lib/caption-style.ts](AutoSubs-App/src/lib/caption-style.ts)** — the `CaptionStyle` union that is the single answer to "what will Send put on the timeline", plus what to send for it.

Two rules worth knowing before changing anything here:

* **The look is edited in Fusion, never mirrored in React.** The macro's inspector is the editing UI and Resolve's viewer is the only thing that can play the animation. The app owns the preset *library* (name, thumbnail, import/export, per speaker colour) and nothing else. A control added to the macro must not need a second implementation in the app.
* **Unknown preset keys are skipped, and that is the whole compatibility story.** `SetInputValues` only applies keys the installed macro declares in `InputKeys`, so presets degrade across macro versions on their own. There is no preset versioning and no migration; do not add one.

See [Resolve-Integration/docs/caption-styles.md](Resolve-Integration/docs/caption-styles.md) for the full picture.

### 5. Error Propagation Across the Boundary
* **The Gotcha**: Because transcription and diarization run fully locally across multiple sub-crates, native C/C++ exceptions and ONNX load errors can easily crash the backend.
* **The Rule**: All internal crate errors must bubble up explicitly as standard Rust `Result<T, String>` or `eyre::Result` types, which Tauri command handlers serialize into rejected JS promises so the React UI can gracefully display error dialogs.

### 6. UI Copy & Translations (i18n)

All user-facing strings live in `AutoSubs-App/src/i18n/locales/<lang>/translation.json` across **8 locales**: `de`, `en`, `es`, `fr`, `ja`, `ko`, `ru`, `zh`.

* **Never add an English-only key.** Every new key must land in all 8 files in the same change, or the other locales silently fall back to the raw key. The same goes for deletions — when UI is removed, strip the orphaned keys from all 8.
* **Length is a hard constraint, and it applies per language.** Settings rows use `ItemDescription` ([item.tsx](AutoSubs-App/src/components/ui/item.tsx)), which combines `text-balance` with `line-clamp-*`. Two failure modes follow:
  * Past roughly **60 characters** the row wraps, and because of `text-balance` it does *not* fill the first line — it splits into two evenly-sized short lines, which looks broken rather than merely long.
  * Past the `line-clamp` limit the text is silently truncated with an ellipsis, losing information entirely.
* **Budget**: descriptions ≤ **60 characters**, titles ≤ **25 characters** — measured in *every* locale, not just English.
* **Translate to fit, not literally.** `de`, `es`, `fr` and `ru` routinely run 20–30% longer than English, so a comfortable 50-char English string becomes a wrapping 65-char German one. Shorten the wording for those locales instead of preserving English sentence structure; a terser phrasing that fits beats a faithful one that wraps.
* **No em dashes (`—`) or en dashes (`–`) in UI strings.** Use a comma, a period, or parentheses.
* **Write for non-technical video editors.** Prefer the plain-language name over the technical one (the DTW toggle is labelled "Whisper Word Refinement", not "Dynamic Time Warping"). Jargon in a settings row is a bug.
* **When one string references another feature, use that locale's own title** for it, not the English name.
* **Edit all 8 files with a script**, not one at a time — it is the only reliable way to keep them in sync. Preserve the existing format: 2-space indent, `ensure_ascii=False`, trailing newline.

Check the budget before considering the work done:

```bash
cd AutoSubs-App && python3 -c "
import json, glob
for f in sorted(glob.glob('src/i18n/locales/*/translation.json')):
    lang = f.split('/')[-2]
    def walk(o, p=''):
        if isinstance(o, dict):
            for k, v in o.items(): walk(v, f'{p}.{k}')
        elif isinstance(o, str):
            if len(o) > 60: print(f'{lang} {len(o):4} {p}')
            if '—' in o or '–' in o: print(f'{lang} DASH {p}')
    walk(json.load(open(f, encoding='utf-8')))
"
```

Long-form strings (dialog bodies, error messages, onboarding) legitimately exceed 60 characters — the budget applies to compact UI: settings rows, toggle descriptions, buttons, badges, and menu items.

---

## ⚡ Development Cheatsheet

Always install dependencies inside `AutoSubs-App/` and compile using these target-specific flags:

| Action | Working Directory | Command |
| :--- | :--- | :--- |
| **Run Dev Mode (Auto)** | `AutoSubs-App/` | `npm run dev` |
| **Run Dev (Linux/Win)** | `AutoSubs-App/` | `npm run dev:linux` / `npm run dev:win` |
| **Build Web Assets** | `AutoSubs-App/` | `npm run build:web` |
| **Build Windows installer** | `AutoSubs-App/` | `npm run build:win` (use a short `CARGO_TARGET_DIR` such as a top-level folder, to avoid Windows path-length limits; fetch dependencies first with `tools\fetch-windows-deps.ps1`) |
| **Install Resolve dev launcher** | `AutoSubs-App/` | `npm run setup-resolve` (re-run after editing any Lua module) |
| **Rebuild caption template** | `AutoSubs-App/` | `npm run build-caption-template`, run the script in Resolve, then `npm run build-caption-template -- finalize` |
| **Regenerate licence notices** | `AutoSubs-App/` | `npm run notices` |
| **Syntax-check Lua** | repo root | `luajit -bl AutoSubs-App/src-tauri/resources/modules/autosubs_core.lua /dev/null` |

`luac` is usually not installed — use `luajit -bl <file> /dev/null` to parse without executing (the files reference Resolve's globals at load time, so they cannot simply be run). `luajit` also matches Resolve's embedded LuaJIT runtime, unlike stock `lua`.

---

## Related Documentation

- **[Main README](README.md)** - Installation and general usage
- **[Contributing Guide](CONTRIBUTING.md)** - Development setup and contribution workflow
- **[App README](AutoSubs-App/README.md)** - Technical architecture and code organization
- **[CLI Guide](CLI.md)** - Command-line interface reference
- **[Resolve Integration](Resolve-Integration/README.md)** - DaVinci Resolve integration architecture and development
- **Test helpers** - `AutoSubs-App/tests/bridge_harness/` (runs the real launcher under LuaJIT with a mock Resolve) and `AutoSubs-App/tests/mock_resolve_test.lua` (Lua module tests against a mock Resolve)
- **[Caption Styles](Resolve-Integration/docs/caption-styles.md)** - the two caption kinds, presets, and the Fusion editing round trip
