//! Installs the Resolve launcher (`Utility/CaptionCentre.lua`) into the user's
//! Resolve Scripts folder.
//!
//! Resolve 21.1.2+ removed `loadfile` from the Workspace > Scripts Lua state,
//! so the launcher carries every Lua module inside itself:
//! `scripts/resolve-bundle.js` (run by `build:tauri-prep`) embeds them into
//! `resources/CaptionCentre.bundled.lua`, and this module substitutes the
//! per-install paths into that file. Templates use `[[__CC_*__]]`
//! placeholders; we substitute raw bytes and write only when content differs.
//!
//! The bridge only ever runs from Workspace > Scripts > CaptionCentre: a loop
//! started through `fusion:Execute()` holds Fusion's shared script executor
//! for the whole session (see
//! `Resolve-Integration/docs/resident-bridge-fusion-regression.md`).
//!
//! CaptionCentre never touches official AutoSubs files: everything written or
//! removed here is named CaptionCentre.
//!
//! Release builds only: a dev build must not install the production launcher
//! next to the `CaptionCentre (Dev).lua` that `npm run setup-resolve` writes.
//! main.rs guards the call with `cfg!(debug_assertions)`.

// In dev builds only the unit tests call into this module — main.rs skips the
// install call entirely.
#![cfg_attr(debug_assertions, allow(dead_code))]

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde::Serialize;

use crate::resolve_bridge::{fusion_support_dir, mailbox_dir};

/// Bundled launcher produced by `scripts/resolve-bundle.js`.
const BUNDLED_LAUNCHER: &str = "CaptionCentre.bundled.lua";
/// File name in Resolve's Scripts/Utility folder (also the menu label).
pub(crate) const LAUNCHER_FILE_NAME: &str = "CaptionCentre.lua";

const RESOURCES_PLACEHOLDER: &[u8] = b"[[__CC_RESOURCES_FOLDER__]]";
const EXECUTABLE_PLACEHOLDER: &[u8] = b"[[__CC_APP_EXECUTABLE__]]";
// Unlike the path placeholders this one is a bare Lua expression in the
// template, so an unsubstituted copy reads it as a nil global and the
// launcher reports the missing mailbox instead of guessing a path.
const MAILBOX_PLACEHOLDER: &[u8] = b"__CC_MAILBOX_DIR__";

/// Emitted with a [`ScriptInstallStatus`] whenever the startup install (or a
/// retry) finishes. Matched by the frontend
/// (src/components/dialogs/resolve-script-install-notice.tsx).
pub(crate) const SCRIPT_INSTALL_STATUS_EVENT: &str = "resolve-script-install-status";

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ScriptInstallState {
    /// Not attempted (dev builds never install the production launcher).
    NotRun,
    /// Resolve's support folder does not exist: Resolve is not installed or
    /// has never been opened. Not a failure; the install runs once it exists.
    WaitingForResolve,
    Installed,
    Failed,
}

/// Result of the last launcher install, for the in-app notice.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ScriptInstallStatus {
    pub state: ScriptInstallState,
    /// Why it failed (`Failed` only).
    pub error: Option<String>,
    /// The folder the launcher goes into (Resolve's Scripts/Utility).
    pub scripts_folder: Option<String>,
}

static LAST_STATUS: Mutex<ScriptInstallStatus> = Mutex::new(ScriptInstallStatus {
    state: ScriptInstallState::NotRun,
    error: None,
    scripts_folder: None,
});

/// Resolve's Scripts/Utility folder, where the launcher is written.
fn utility_dir(support: &Path) -> PathBuf {
    support.join("Fusion").join("Scripts").join("Utility")
}

fn status_for(result: &Result<(), String>) -> ScriptInstallStatus {
    ScriptInstallStatus {
        state: if result.is_ok() { ScriptInstallState::Installed } else { ScriptInstallState::Failed },
        error: result.as_ref().err().cloned(),
        scripts_folder: fusion_support_dir().map(|s| utility_dir(&s).display().to_string()),
    }
}

fn set_status(status: ScriptInstallStatus) {
    if let Ok(mut last) = LAST_STATUS.lock() {
        *last = status;
    }
}

fn current_status() -> ScriptInstallStatus {
    LAST_STATUS.lock().map(|s| s.clone()).unwrap_or(ScriptInstallStatus {
        state: ScriptInstallState::NotRun,
        error: None,
        scripts_folder: None,
    })
}

/// Record an install result, log a failure and tell the frontend.
fn record_result<R: tauri::Runtime>(app: &tauri::AppHandle<R>, result: &Result<(), String>) -> ScriptInstallStatus {
    use tauri::Emitter;
    if let Err(e) = result {
        tracing::warn!("resolve script install failed: {e}");
    }
    let status = status_for(result);
    set_status(status.clone());
    let _ = app.emit(SCRIPT_INSTALL_STATUS_EVENT, &status);
    status
}

/// The last install result, so a frontend that loads after the install
/// finished still shows its notice.
#[tauri::command]
pub fn resolve_script_install_status() -> ScriptInstallStatus {
    current_status()
}

/// The notice's "Try again": runs the startup install once more and returns
/// the new result. Dev builds and machines without Resolve's folder return the
/// current status unchanged.
#[tauri::command]
pub async fn retry_resolve_script_install(app: tauri::AppHandle) -> ScriptInstallStatus {
    if cfg!(debug_assertions) || !fusion_support_dir().is_some_and(|p| p.is_dir()) {
        return current_status();
    }
    let handle = app.clone();
    let result = tauri::async_runtime::spawn_blocking(move || install(&handle, false))
        .await
        .unwrap_or_else(|e| Err(format!("install task failed: {e}")));
    record_result(&app, &result)
}

/// Entry point from Tauri setup. Never fails the app: a failure is logged,
/// kept for [`resolve_script_install_status`] and sent to the frontend as
/// [`SCRIPT_INSTALL_STATUS_EVENT`], which shows the user a notice.
pub fn install_resolve_scripts(app: &tauri::AppHandle) {
    // Resolve creates its per-user support dir on first launch, which can
    // happen after CaptionCentre starts — wait for it rather than skipping
    // script installation for the whole session. We still never create the
    // tree ourselves, so on machines without Resolve this thread just sleeps.
    if !fusion_support_dir().is_some_and(|p| p.is_dir()) {
        set_status(ScriptInstallStatus {
            state: ScriptInstallState::WaitingForResolve,
            error: None,
            scripts_folder: None,
        });
    }
    while !fusion_support_dir().is_some_and(|p| p.is_dir()) {
        std::thread::sleep(std::time::Duration::from_secs(5));
    }
    record_result(app, &install(app, false));
}

/// Installer-time entry point (`captioncentre --install-resolve-scripts`,
/// invoked by the Windows installer). Unlike the startup path this creates the
/// Scripts tree when Resolve hasn't run yet — the user just chose to install
/// CaptionCentre, so pre-seeding is wanted — and returns failures instead of
/// only logging.
pub fn install_resolve_scripts_now<R: tauri::Runtime>(
    app: &tauri::AppHandle<R>,
) -> Result<(), String> {
    install(app, true)
}

fn install<R: tauri::Runtime>(app: &tauri::AppHandle<R>, create_tree: bool) -> Result<(), String> {
    use tauri::Manager;

    // The support dir only exists when Resolve is installed — not our business
    // to create the whole tree for a user without Resolve, unless an installer
    // asked us to pre-seed it.
    let support = fusion_support_dir()
        .ok_or_else(|| "could not determine Resolve support directory".to_string())?;
    if !support.is_dir() && !create_tree {
        return Ok(());
    }
    let utility = utility_dir(&support);

    let resource_dir = app
        .path()
        .resource_dir()
        .map_err(|e| format!("resource_dir: {e}"))?;
    // Tolerate both `resource_dir/resources` and a flat layout.
    let resources_folder = [resource_dir.join("resources"), resource_dir.clone()]
        .into_iter()
        .find(|p| p.join(BUNDLED_LAUNCHER).is_file())
        .ok_or_else(|| format!("{BUNDLED_LAUNCHER} not found under {}", resource_dir.display()))?;

    let app_executable = app_executable_path()
        .ok_or_else(|| "could not determine app executable path".to_string())?;

    let resources_bytes = lua_path_bytes(&resources_folder);
    let executable_bytes = lua_path_bytes(&app_executable);
    // Baked in so the Lua side never rebuilds the mailbox path from
    // LOCALAPPDATA, which is mangled when the profile isn't representable in
    // the ANSI code page.
    let dir = mailbox_dir()?;
    // GetShortPathNameW can only shorten a path that exists, and the 8.3 name
    // is the fallback when the profile isn't ANSI-safe.
    fs::create_dir_all(&dir).map_err(|e| format!("create {}: {e}", dir.display()))?;
    let mailbox_expr = lua_long_string(&lua_path_bytes(&dir));

    write_template(
        &resources_folder.join(BUNDLED_LAUNCHER),
        &utility.join(LAUNCHER_FILE_NAME),
        &resources_bytes,
        &executable_bytes,
        &mailbox_expr,
    )
}

fn write_template(
    template_path: &Path,
    target: &Path,
    resources_bytes: &[u8],
    executable_bytes: &[u8],
    mailbox_expr: &[u8],
) -> Result<(), String> {
    let template = fs::read(template_path)
        .map_err(|e| format!("read {}: {e}", template_path.display()))?;

    let content = substitute(template, resources_bytes, executable_bytes);
    // Unlike the paths above, this replacement is a whole Lua expression —
    // a `[[...]]` string or `nil` — not just path bytes.
    let content = replace_all(content, MAILBOX_PLACEHOLDER, &mailbox_expr);

    if let Ok(existing) = fs::read(target) {
        if existing == content {
            return Ok(());
        }
    }

    if let Some(parent) = target.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("create {}: {e}", parent.display()))?;
    }

    // tmp + rename so Resolve never reads a half-written launcher.
    let tmp = target.with_extension("captioncentre-tmp");
    fs::write(&tmp, &content).map_err(|e| format!("write {}: {e}", tmp.display()))?;
    fs::rename(&tmp, target).map_err(|e| format!("rename to {}: {e}", target.display()))?;

    tracing::info!("installed Resolve script {}", target.display());
    Ok(())
}

/// Byte-level placeholder substitution. Paths are injected as Lua long-string
/// bytes, so this must run on the raw template bytes — never UTF-8 strings.
fn substitute(template: Vec<u8>, resources: &[u8], executable: &[u8]) -> Vec<u8> {
    replace_all(
        replace_all(template, RESOURCES_PLACEHOLDER, &lua_long_string(resources)),
        EXECUTABLE_PLACEHOLDER,
        &lua_long_string(executable),
    )
}

/// Wrap raw path bytes in a Lua long bracket so the `[[__CC_*__]]`
/// placeholders keep their string delimiters after substitution. Backslashes
/// need no escaping inside long strings.
fn lua_long_string(bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(bytes.len() + 4);
    out.extend_from_slice(b"[[");
    out.extend_from_slice(bytes);
    out.extend_from_slice(b"]]");
    out
}

fn replace_all(haystack: Vec<u8>, needle: &[u8], replacement: &[u8]) -> Vec<u8> {
    if needle.is_empty() {
        return haystack;
    }
    let mut out = Vec::with_capacity(haystack.len());
    let mut rest = haystack.as_slice();
    while let Some(pos) = find_subslice(rest, needle) {
        out.extend_from_slice(&rest[..pos]);
        out.extend_from_slice(replacement);
        rest = &rest[pos + needle.len()..];
    }
    out.extend_from_slice(rest);
    out
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack
        .windows(needle.len())
        .position(|w| w == needle)
}

/// The path the Lua side receives as `app_executable`. On macOS that's the
/// `.app` bundle, not the inner `Contents/MacOS/<bin>` Mach-O.
fn app_executable_path() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    bundle_root(&exe).or(Some(exe))
}

/// Walk `<name>.app/Contents/MacOS/<bin>` up to the `.app`. Identity elsewhere.
pub(crate) fn bundle_root(exe: &Path) -> Option<PathBuf> {
    #[cfg(target_os = "macos")]
    {
        // exe = Foo.app/Contents/MacOS/foo -> parent=MacOS, ..=Contents, ..=Foo.app
        let bundle = exe.parent()?.parent()?.parent()?;
        if bundle.extension().and_then(|e| e.to_str()) == Some("app") {
            return Some(bundle.to_path_buf());
        }
    }
    let _ = exe;
    None
}

/// Bytes the Lua side can hand to `fusion:OpenFile`: Resolve's narrow file
/// APIs on Windows need ANSI code-page bytes, not UTF-8.
fn lua_path_bytes(p: &Path) -> Vec<u8> {
    #[cfg(target_os = "windows")]
    {
        return windows_lua_path_bytes(p);
    }
    #[cfg(not(target_os = "windows"))]
    {
        use std::os::unix::ffi::OsStrExt;
        p.as_os_str().as_bytes().to_vec()
    }
}

#[cfg(target_os = "windows")]
fn windows_lua_path_bytes(p: &Path) -> Vec<u8> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Globalization::{
        WideCharToMultiByte, CP_ACP, WC_NO_BEST_FIT_CHARS,
    };
    use windows_sys::Win32::Storage::FileSystem::GetShortPathNameW;

    // resource_dir() hands us verbatim \\?\C:\... paths on Windows. Resolve's
    // narrow file APIs (fopen, bmd.fileexists) may not understand the prefix,
    // and our install paths are well under MAX_PATH — drop it.
    const BS: u16 = b'\\' as u16;
    let mut wide: Vec<u16> = p.as_os_str().encode_wide().collect();
    if wide.starts_with(&[BS, BS, b'?' as u16, BS]) {
        wide.drain(..4);
        if wide.starts_with(&[b'U' as u16, b'N' as u16, b'C' as u16, BS]) {
            wide.drain(..3);
            wide.insert(0, BS); // \\?\UNC\server -> \\server
        }
    }
    let wide: Vec<u16> = wide.into_iter().chain(Some(0)).collect();

    unsafe {
        // 1) ANSI code page, flagging any character that had to be approximated.
        let mut used_default = 0i32;
        let needed = WideCharToMultiByte(
            CP_ACP,
            WC_NO_BEST_FIT_CHARS,
            wide.as_ptr(),
            -1,
            std::ptr::null_mut(),
            0,
            std::ptr::null(),
            &mut used_default,
        );
        if needed > 0 {
            let mut buf = vec![0u8; needed as usize];
            let mut flag = 0i32;
            WideCharToMultiByte(
                CP_ACP,
                WC_NO_BEST_FIT_CHARS,
                wide.as_ptr(),
                -1,
                buf.as_mut_ptr(),
                needed,
                std::ptr::null(),
                &mut flag,
            );
            if flag == 0 {
                buf.truncate(needed as usize - 1); // drop NUL
                return buf;
            }
        }

        // 2) 8.3 short path — always ASCII when it exists.
        let needed = GetShortPathNameW(wide.as_ptr(), std::ptr::null_mut(), 0);
        if needed > 0 {
            let mut buf = vec![0u16; needed as usize];
            let len = GetShortPathNameW(wide.as_ptr(), buf.as_mut_ptr(), needed);
            if len > 0 {
                buf.truncate(len as usize);
                if let Ok(s) = String::from_utf16(&buf) {
                    if s.is_ascii() {
                        return s.into_bytes();
                    }
                }
            }
        }
    }

    // 3) Last resort: UTF-8. Resolve may misread it on non-UTF-8 code pages.
    tracing::warn!(
        "path {} is not representable in the ANSI code page; Resolve may fail to load the bridge scripts",
        p.display()
    );
    p.to_string_lossy().as_bytes().to_vec()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn install_status_reports_failures_with_the_reason() {
        let failed = status_for(&Err("write C:/x: Access is denied. (os error 5)".into()));
        assert_eq!(failed.state, ScriptInstallState::Failed);
        assert_eq!(failed.error.as_deref(), Some("write C:/x: Access is denied. (os error 5)"));
        let ok = status_for(&Ok(()));
        assert_eq!(ok.state, ScriptInstallState::Installed);
        assert_eq!(ok.error, None);
        let json = serde_json::to_value(&failed).unwrap();
        assert_eq!(json["state"], "failed");
        assert!(json.get("scriptsFolder").is_some());
        assert_eq!(serde_json::to_value(ScriptInstallState::WaitingForResolve).unwrap(), "waitingForResolve");
    }

    #[test]
    fn substitute_replaces_both_placeholders() {
        let template =
            b"a = [[__CC_RESOURCES_FOLDER__]]\nb = [[__CC_APP_EXECUTABLE__]]\n".to_vec();
        let out = substitute(template, b"/res", b"C:\\app\\CaptionCentre.exe");
        assert_eq!(out, b"a = [[/res]]\nb = [[C:\\app\\CaptionCentre.exe]]\n".to_vec());
    }

    #[test]
    fn substitute_handles_repeated_and_absent_placeholders() {
        let template = b"[[__CC_RESOURCES_FOLDER__]]/x and [[__CC_RESOURCES_FOLDER__]]/y".to_vec();
        let out = substitute(template, b"R", b"E");
        assert_eq!(out, b"[[R]]/x and [[R]]/y".to_vec());
    }

    #[test]
    fn write_template_fills_mailbox_and_skips_identical_content() {
        let dir = std::env::temp_dir().join(format!("cc-scripts-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let template = dir.join("t.lua");
        fs::write(&template, b"local m = __CC_MAILBOX_DIR__\nlocal r = [[__CC_RESOURCES_FOLDER__]]\n").unwrap();
        let target = dir.join("Utility").join("CaptionCentre.lua");
        write_template(&template, &target, b"R", b"E", b"[[C:\\mb]]").unwrap();
        assert_eq!(fs::read(&target).unwrap(), b"local m = [[C:\\mb]]\nlocal r = [[R]]\n".to_vec());
        let stamp = fs::metadata(&target).unwrap().modified().unwrap();
        write_template(&template, &target, b"R", b"E", b"[[C:\\mb]]").unwrap();
        assert_eq!(fs::metadata(&target).unwrap().modified().unwrap(), stamp);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn lua_path_bytes_are_ascii_or_ansi_for_non_ascii_dirs() {
        let dir = std::env::temp_dir().join(format!("cc-\u{e9}\u{65e5}-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let bytes = lua_path_bytes(&dir);
        // The ANSI code page cannot represent the CJK char, so this must be
        // the 8.3 short name (ASCII) when short names are enabled.
        assert!(!bytes.is_empty());
        assert!(!bytes.windows(2).any(|w| w == b"]]"));
        fs::remove_dir_all(&dir).unwrap();
    }
}
