# CaptionCentre DaVinci Resolve Integration

This document describes how CaptionCentre integrates with DaVinci Resolve: architecture, communication protocol, Lua script, Fusion macro, and development workflow. CaptionCentre is a Windows fork of [AutoSubs](https://github.com/tmoroney/auto-subs) by Tom Moroney (MIT), so some file names keep the upstream `autosubs` name.

## Quick Navigation

**What do you want to do?**

- **Set up development environment** → [Development Workflow](#development-workflow)
- **Change Resolve integration logic** → [Lua script](#lua-script-autosubs_corelua)
- **Modify the animated caption** → [Caption styles](docs/caption-styles.md)
- **Understand the architecture** → [Architecture](#architecture)

## Architecture

```mermaid
flowchart TD
    ReactFE[React Frontend] <-->|Tauri IPC| RustBE[Rust Backend]
    RustBE <-->|Tauri command| resolve_bridge[resolve_bridge.rs]
    resolve_bridge <-->|File mailbox| LuaServer[Lua bridge in Resolve]
    LuaServer <-->|Resolve API| Resolve[DaVinci Resolve]
    LuaServer <-->|Fusion API| Fusion[Fusion Page]
    Fusion <-->|Macro| Macro[autosubs-macro.setting]
```

- **React Frontend**: UI for timeline selection, export settings, subtitle preview
- **Rust Backend (`resolve_bridge.rs`)**: writes mailbox requests and polls the mailbox folder for the ack and response files
- **Lua bridge (`autosubs_core.lua`)**: file-mailbox loop running inside Resolve (Workspace > Scripts)
- **Fusion Macro (`autosubs-macro.setting`)**: Fusion template for animated captions with per-word highlighting

### Why the File Mailbox?

Two limits of Resolve's free edition shape the bridge:

- **No external scripting.** Connecting to Resolve from outside (the fuscript start-server route and its scripts) is a Studio-only feature. Those scripts were removed from this fork.
- **A sandboxed script state.** On Resolve 21.2 the Lua state that runs Workspace > Scripts scripts has no `io`, `ffi`, `package`, `require`, `loadfile`, `dofile`, `os.execute`, `fusion:SavePrefs` or `bmd.readdir`, so the old `ljsocket` HTTP server on port 56002 can no longer exist.

What remains is `fusion:OpenFile(path, mode)` with `ReadLine` and `WriteLine`, which is enough for a line-based mailbox. It is the only transport:

- **Rust → Lua**: `resolve_bridge.rs` writes `request.txt` to a temp file and renames it into the mailbox dir (`<data_local_dir>/com.captioncentre.app/resolve-bridge`, which is `%LOCALAPPDATA%\com.captioncentre.app\resolve-bridge` on Windows). A request is a `CCREQ` header line, chunks of compact JSON, and a `CCEND` line. The Lua loop reads it line by line and decodes it with `dkjson`. Nothing in a request is ever run as Lua.
- **Lua → Rust**: Lua writes `ack.txt` (request picked up) and `response.txt`, in the same line format. Lua cannot rename files, so Rust only accepts a message once its `CCEND <id>` line is present and the body parses. Response bytes of 0x80 and above travel as `\uE0xx` markers, because Resolve's strings are ANSI on Windows.

The full format is described at the top of `src-tauri/src/resolve_bridge.rs`.

The Lua side must not use `io`, `ffi`, `package`, `require`, `loadfile`, `os.execute` or `bmd.readdir` anywhere. Modules are compiled from a bundle embedded in the launcher, through `CaptionCentre_require` (see `modules/bootstrap.lua`). Write files with `WriteLine` only: `file:Write` writes nothing on 21.x.

### Resident server

The user starts the bridge once per Resolve session from Workspace → Scripts → CaptionCentre. From then on it is **resident**: it keeps running after the app closes (so reopening the app reconnects immediately) and the app never starts or stops it.

Upstream AutoSubs 3.10.0 tried a zero-click start: an `AutoSubs.scriptlib` in the Scripts root handed the bootstrap to `fusion:Execute()` at Resolve launch. That was removed upstream in 3.10.1, and the CaptionCentre app deletes any installed copy. A loop started with `fusion:Execute` holds Fusion's shared script executor until it returns (macro control scripts, `comp:Execute` and the Console all queue behind it, and `bmd.wait` does not yield it), so every scripted macro control stopped responding and Fusion text fields dropped focus for the whole session. **Never run a long-lived loop via `fusion:Execute`.** Details: [docs/resident-bridge-fusion-regression.md](docs/resident-bridge-fusion-regression.md).

In-memory prefs keys under `Global.CaptionCentreBridge.` coordinate launches (they are never saved to disk). A launch checks `bridge_alive()` before starting: it writes a unique `Probe` token and waits for the loop to echo it into `ProbeAck` (the loop polls prefs ~2x/sec). The idle loop deliberately writes **no** prefs: every bound `fusion:` call is marshaled through Resolve's UI event queue, and a queued prefs event landing during Resolve's shutdown teardown crashed the app in `FusionApp::PrefsChanged` — minimal traffic is the mitigation. The winner claims `Owner` with a unique token (last-writer-wins after a settle window), and a running loop that sees a foreign `Owner` exits. Both launch scripts (the shipped one and the dev one) use `mode = "manual"` (takeover: set `Stop`, wait up to 4 s for the old loop to exit and clear it, then start fresh), so running Workspace → Scripts → CaptionCentre is the "restart the bridge" path. A loop exits when `Stop` differs from the value it read at startup, so a takeover aimed at a loop busy in a Resolve call still lands when it resumes, and never kills the replacement. Each mailbox request is claimed via `Claim` before handling, so two briefly-coexisting loops can't run the same request twice.

## Communication Flow

```text
React Frontend
  → invoke('resolve_bridge', { payload, timeoutSecs })
  → Rust resolve_bridge.rs
  → write request.txt into the mailbox dir
  → Lua bridge (autosubs_core.lua) reads it with fusion:OpenFile
  → Resolve/Fusion API
  → Lua writes ack.txt + response.txt → Rust polls → body → Frontend JSON.parse()
```

On failure the Lua bridge returns:
```json
{ "error": "Short user-facing message", "detail": "Raw error", "func": "Failed function name" }
```

The frontend `throwIfError` helper in `resolve-api.ts` checks for this and throws a `ResolveApiError`.

## Development Workflow

### Setup

```bash
# In AutoSubs-App/
npm install
npm run setup-resolve   # installs "CaptionCentre (Dev)" in Resolve's Scripts menu
npm run dev             # starts the app in dev mode
```

`npm run setup-resolve` writes `CaptionCentre (Dev).lua` into Resolve's `Scripts/Utility` folder. The shipped app installs its own `CaptionCentre.lua` (from `src-tauri/resources/CaptionCentre.lua`) next to it, so both can exist. External scripting is Studio-only, so there is no server to start from a terminal.

### Using the Dev Launcher

1. Open DaVinci Resolve
2. Go to **Workspace → Scripts → CaptionCentre (Dev)**
3. The Lua bridge starts (no app window)
4. After editing files in `src-tauri/resources/modules/`, re-run `npm run setup-resolve` (the modules are embedded in the launcher), then run the script again in Resolve
5. Re-run `npm run setup-resolve` if you move the repository

### Key Lua Files

| File | Purpose |
|---|---|
| `modules/autosubs_core.lua` | Main server and Resolve API functions |
| `modules/caption_style.lua` | Everything that differs between the two caption kinds |
| `modules/bootstrap.lua` | Platform detection, `CaptionCentre_require` module shim, line-based file I/O, bridge handshake |
| `modules/font_fallback.lua` | Font fallback for non-Latin scripts |
| `modules/timecode.lua` | Pure-Lua timecode <-> frame conversion |

### Debugging

- **Lua**: Use `print()` — output appears in Resolve's Console (**Script → Console**)
- **Bridge**: Check Rust backend logs for `resolve_bridge` requests; the mailbox dir is `<data_local_dir>/com.captioncentre.app/resolve-bridge` and holds `request.txt`, `ack.txt` and `response.txt`
- **Sandbox probes**: `tools/bridge-probe/` lists what Resolve's script state still allows; `AutoSubs-App/tests/bridge_harness/` runs the real launcher under LuaJIT with a mock Resolve (`python -I tests/bridge_harness/run_bridge_test.py <luajit.exe>`); `tools/resolve-test/` adds a Scripts menu entry that opens a test project
- **Fusion**: Inspect tool inputs in the Fusion inspector or check node connections in the Flow view

### Common Issues

| Symptom | Fix |
|---|---|
| Server not responding | Confirm Resolve is running and the dev script was launched; delete a stale `request.txt` from the mailbox dir if one lingers |
| Macro not found | Verify `autosubs-macro.setting` is in the correct location and re-import if needed |
| Animation not working | Check KeyStretcherMod connection, verify animation length > 0 and the animation is enabled |

## Lua script (`autosubs_core.lua`)

### Server Startup

Both scripts are thin **launchers**. Each one compiles `bootstrap.lua` from the module bundle embedded in the launcher and calls it. That sets up module loading (`CaptionCentre_require`) and calls `AutoSubs:Init()`. All real logic lives in `autosubs_core.lua`; there is almost never a reason to edit the launchers.

- **Production** (`CaptionCentre.lua`): runs the bootstrap with `mode = "manual"` (restarts the resident bridge) and asks the "Open from Resolve" helper to open the app.
- **Development** (`CaptionCentre (Dev).lua`): same pattern with `dev_mode = true`, but it never opens the installed app.

### How the Launchers Are Generated

Neither launcher is hand-edited once installed:

- **Bundle**: `scripts/resolve-bundle.js` (`npm run bundle-resolve`, also part of `build:tauri-prep`) embeds every module in `src-tauri/resources/modules/` into `src-tauri/resources/CaptionCentre.bundled.lua`, because the Resolve script state cannot `require` or `loadfile` them.
- **Template**: `src-tauri/resources/CaptionCentre.lua` has `[[__CC_RESOURCES_FOLDER__]]` / `[[__CC_APP_EXECUTABLE__]]` placeholders, plus `__CC_MAILBOX_DIR__`, a bare expression the app substitutes with a `[[...]]` path (ANSI-safe, so Lua sees the mailbox). Unsubstituted, it reads as a nil global and the launcher prints an error instead of guessing a path.
- **App startup**: release builds run `resolve_scripts.rs`, which substitutes the real paths and writes `Utility/CaptionCentre.lua` into the user's Resolve Scripts folder, but only when the content differs. It also deletes an `AutoSubs.scriptlib` left by upstream 3.10.0. Dev builds skip all of this so the dev launcher is not shadowed.
- **Installer**: the NSIS hook runs the app with `--install-resolve-scripts` (the same Rust path), so the launcher is in place before the app first runs.
- **Windows**: Resolve's file APIs read narrow (ANSI) paths, so the baked bytes are the ANSI code page (falling back to the 8.3 short path, then UTF-8) rather than UTF-8.

`CaptionCentre (Dev).lua` follows the same pattern: `npm run setup-resolve` reads the template from `scripts/templates/CaptionCentre (Dev).lua`, embeds the modules, bakes in your repo's absolute path and the mailbox path, and writes the result to Resolve's Scripts folder.

### Exposed Functions

**Every function must be defined in two places:**

1. **`src/api/resolve-api.ts`** — TypeScript wrapper that calls `callResolve({ func: 'FunctionName', ...params })` and handles errors
2. **`modules/autosubs_core.lua`** — Lua handler that runs inside Resolve and does the actual work

Adding a function in only one place will silently do nothing (the call reaches the Lua bridge but finds no matching handler, or the frontend has no way to invoke it).

A typical pair looks like:

```ts
// resolve-api.ts
export async function jumpToTime(seconds: number) {
  return callResolve({ func: 'JumpToTime', seconds });
}
```

```lua
-- autosubs_core.lua, in the `handlers` table
JumpToTime = function(req)
    JumpToTime(req.seconds)
    return { message = "Jumped to time" }
end,
```

Handlers take the decoded request table rather than positional arguments, so a
field renamed on the TypeScript side arrives as `nil` instead of silently
shifting every argument after it. The return value is encoded as the response
body; a handler that stops or reloads the server returns a control table
(`{ quit = true }`) as its second result.

| Function | Description |
|---|---|
| `ExportAudio` | Exports timeline audio. Non-blocking — poll with `GetExportProgress`. |
| `GetExportProgress` | Returns export progress `{ active, progress, status }`. |
| `CancelExport` | Cancels the current audio export. |
| `Ping` / `GetVersion` | Liveness check and the running script's version. |
| `ReloadServer` / `Exit` | Reload or stop the bridge loop. |
| `GetTimelineInfo` | Returns current timeline metadata (frame rate, duration, tracks). |
| `GetTemplates` | Lists Fusion templates available in the media pool. |
| `FindTimelineCaptions` | Lists the caption clips already on the current timeline, per video track (asked before each send). |
| `AddSubtitles` | Adds subtitle clips to the timeline using the Fusion macro. |
| `GeneratePreview` | Exports a preview still of a subtitle clip from the timeline. |
| `BatchApplyStyle` | Restyles caption clips already on the timeline. |
| `OpenPresetEdit` | Opens a caption in Fusion for editing and keeps it open. |
| `SavePresetEdit` | Reads the open caption's values, renders its thumbnail, closes. |
| `CancelPresetEdit` | Closes the edit session without reading anything. |
| `JumpToTime` | Moves the playhead to a given time in seconds. |

For parameters and return shapes, the Lua handlers in `autosubs_core.lua` are the authoritative reference.


## Caption styles and the Fusion macro

The two kinds of caption, the preset format, and how a style is edited are
documented separately:

- [`docs/caption-styles.md`](docs/caption-styles.md) - the two caption kinds, the preset format, the macro, and the editing round trip
- [`docs/animation-system.md`](docs/animation-system.md) - how the macro implements its animations
- [`docs/maintainer-template-release.md`](docs/maintainer-template-release.md) - regenerating `caption-bin.drb` for a release

### Rebuilding the caption template (maintainers)

`AutoSubs-App/src-tauri/resources/caption-bin.drb` is what the app imports into a
project's media pool. The Lua server expects it to hold a bin named
**`CaptionCentre`** containing one Fusion title clip named
**`CaptionCentre Caption <version>`**, whose comp holds the macro root tool
**`CaptionCentre`** (wired to `MediaOut1`), where `<version>` is the string in
`modules/caption_template_version.lua`. All three names come from
`modules/caption_style.lua`. After any change to `autosubs-macro.setting`:

1. In `AutoSubs-App/`, run `npm run build-caption-template` (optionally
   `npm run build-caption-template -- --version cc-YYYY-MM-DD`; the default is
   `cc-<today>`). Resolve is not involved: the script rewrites the current
   `src-tauri/resources/caption-bin.drb` (or `--base <file.drb>`) into
   `AutoSubs-App/.caption-template-build/caption-bin.drb`. It names the bin and
   the template clip, puts the macro's tools in the clip's comp wired to
   `MediaOut1`, stamps the comp with `CaptionCentre.TemplateVersion`, gives
   every id in the file a fresh UUID, and then checks the result (names,
   macro token for token against `autosubs-macro.setting`, wiring, stamp).
2. Run `npm run build-caption-template -- finalize`. It checks the staged
   `.drb` again, replaces `src-tauri/resources/caption-bin.drb` (the previous
   one stays in the staging folder) and writes the version into
   `modules/caption_template_version.lua`. Commit both files together.
3. Test it once in Resolve: in a scratch project, let the app import the
   template (Send to Timeline), and check the captions look and animate as
   before.

The code is in `AutoSubs-App/scripts/caption-drb.mjs` (the rewrite and the
checks) and `AutoSubs-App/scripts/drb-codec.mjs` (the `.drb` format);
`npm test` runs their round-trip tests against the shipped file. See
[`docs/maintainer-template-release.md`](docs/maintainer-template-release.md)
for the file format and what in it is measured versus assumed.

The older route through Resolve is still available as
`npm run build-caption-template -- --in-resolve`: it bakes the macro into
**CaptionCentre - Build Caption Template.lua** in Resolve's `Scripts/Utility`
folder, to be run from **Workspace → Scripts** before `-- finalize`. It does
not work on Resolve 21.2, where `comp:Paste` adds nothing.

## Paths (Windows)

CaptionCentre is Windows-only, so these are the paths that matter:

- App data and mailbox: `%LOCALAPPDATA%\com.captioncentre.app\resolve-bridge`
- Scripts: `%APPDATA%\Blackmagic Design\DaVinci Resolve\Support\Fusion\Scripts\Utility\` (holds `CaptionCentre.lua`, `CaptionCentre (Dev).lua` and the template build script)
- Windows paths from `os.getenv` are ANSI-codepage bytes, which is what `fusion:OpenFile` expects. Do not convert them.

The macOS and Linux paths in `resolve_bridge.rs` and `setup-resolve-dev.js` are left over from upstream and are not tested here.

## API Reference

App-specific docs live here. General Resolve and Fusion reference text lives in `docs/resolve-reference/` at the repo root (Resolve 21.2 scripting and Fusion docs as text):

- `docs/caption-styles.md` - the two caption kinds, the preset format, and the editing round trip (app-specific)
- `docs/animation-system.md` - how the macro implements its animations (app-specific)
- `docs/maintainer-template-release.md` - regenerating `caption-bin.drb` (maintainers)
- `docs/resident-bridge-fusion-regression.md` - why the bridge only runs from the Scripts menu (historical record)
- `../docs/resolve-reference/` - Resolve scripting API, Fusion manual, Fuse and template guides

Blackmagic's documentation is limited and sometimes outdated. `autosubs_core.lua` is the most reliable reference for working Resolve API usage.

