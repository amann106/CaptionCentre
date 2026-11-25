//! File-mailbox bridge to the CaptionCentre Lua server that runs inside
//! DaVinci Resolve.
//!
//! Resolve 21.1.2+ sandboxes the Lua state that runs Workspace > Scripts
//! scripts: `io`, `ffi`, `require`, `loadfile`, `dofile`, `os.execute`,
//! `fusion:SavePrefs` and the `bmd` file helpers are gone. What remains is
//! `fusion:OpenFile(path, mode)` with `ReadLine` / `WriteLine`, which is enough
//! for a line-based mailbox in both directions:
//!
//! * App -> Lua: we write `request.txt` to a temp file and rename it into place,
//!   so Lua never sees a half-written request. Lua reads it line by line and
//!   decodes the JSON with dkjson. Nothing in the request is ever executed as
//!   Lua code.
//! * Lua -> App: Lua writes `ack.txt` (request picked up) and `response.txt`.
//!   Lua cannot rename files, so a reader can catch either file half-written;
//!   every message therefore ends with a `CCEND <id>` line and is only accepted
//!   once that line is present and the body parses.
//!
//! Message format (one item per line, `\n` or `\r\n` endings):
//!
//! ```text
//! CCREQ 1 <id> <chunks>      CCRESP 1 <id> <chunks>      CCACK 1 <id>
//! <chunk 1>                  <chunk 1>                   CCEND <id>
//! ...                        ...
//! CCEND <id>                 CCEND <id>
//! ```
//!
//! Request chunks are pieces of the compact JSON text (which never contains a
//! raw newline), split at UTF-8 character boundaries and concatenated by Lua.
//! Response chunks are ASCII: Lua escapes every byte >= 0x80 as a `\uE0xx`
//! private-use marker, because strings from Resolve's API are ANSI code-page
//! bytes on Windows while strings we sent are UTF-8; `restore_json_strings`
//! maps the markers back and decodes each string on its own.
//!
//! The mailbox directory is `<data_local_dir>/com.captioncentre.app/resolve-bridge`
//! (LOCALAPPDATA on Windows). The installed launcher has this path baked in
//! (ANSI-safe, see resolve_scripts.rs) so the Lua side never rebuilds it.
//!
//! Requests are serialised behind a mutex because the mailbox holds a single
//! request file at a time.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use once_cell::sync::Lazy;
use serde::Deserialize;
use serde_json::json;
use tokio::sync::Mutex;

/// Matched by the frontend (src/contexts/ResolveContext.tsx) — change both together.
pub(crate) const RESOLVE_OFFLINE_MESSAGE: &str = "DaVinci Resolve is not running or the CaptionCentre bridge is unavailable. \
     Open DaVinci Resolve and run Workspace → Scripts → CaptionCentre \
     (once per Resolve session).";

/// Returned instead of `RESOLVE_OFFLINE_MESSAGE` when the bridge answered
/// recently but did not pick up this request within `MAX_BUSY_WAIT`: Resolve
/// is running but its UI thread (which every Lua `fusion:` call goes through)
/// is tied up. The frontend shows it as-is and must not treat it as offline.
pub(crate) const RESOLVE_BUSY_MESSAGE: &str = "DaVinci Resolve is busy and didn't answer. \
     Wait until Resolve has finished what it is doing, then try again.";

pub(crate) const APP_DATA_DIR_NAME: &str = "com.captioncentre.app";
pub(crate) const REQUEST_FILE: &str = "request.txt";
pub(crate) const ACK_FILE: &str = "ack.txt";
pub(crate) const RESPONSE_FILE: &str = "response.txt";

/// Largest piece of request JSON per line. Lua reads one line per bound
/// `ReadLine` call (each marshalled through Resolve's UI queue), so lines are
/// kept long enough that even a large subtitle list is a few dozen calls.
const REQUEST_CHUNK_BYTES: usize = 32 * 1024;

/// How long to wait for the Lua side to ack a fresh request before declaring
/// the bridge offline. The loop polls every 50 ms.
const ACK_TIMEOUT: Duration = Duration::from_secs(2);
const POLL_INTERVAL: Duration = Duration::from_millis(40);

/// While a previous handler is still running (Rust timed out on it but Lua
/// kept going — it has no cancellation), a new request sits in the mailbox
/// unacked: the loop is busy, not dead. `request_in_flight` detects that
/// state and extends the ack deadline by this much, refreshed every time the
/// evidence is still present.
const BUSY_HOLD: Duration = Duration::from_secs(10);

/// An acked-but-unanswered request older than this is an abandoned leftover
/// from a previous run, not a live handler — don't let it mask a dead bridge.
/// Request ids encode their creation time (`unix_millis * 1000 + counter`).
const BUSY_ACK_MAX_AGE_MS: u64 = 120_000;

/// Absolute cap on how long `request_in_flight` may postpone the offline
/// verdict: the same evidence is left behind by a bridge that died
/// mid-handler, so extending without a ceiling would mask a dead bridge.
const MAX_BUSY_WAIT: Duration = Duration::from_secs(60);

/// A missed ack counts as "busy", not "offline", when the bridge proved it
/// was alive (acked or answered one of our requests) within this window.
const RECENTLY_ALIVE_MS: u64 = 10 * 60 * 1000;

/// How long a request waits for its ack before giving up. `Short` keeps the
/// plain `ACK_TIMEOUT` offline verdict (the background timeline poll and the
/// app's own bounded probes, so they never hold `REQUEST_LOCK` for long);
/// `BusyAware` waits up to `MAX_BUSY_WAIT` when the bridge was alive recently.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AckPatience {
    Short,
    BusyAware,
}

/// Unix millis of the last ack or response received from the Lua loop; 0
/// means never in this app run.
static LAST_ALIVE_MS: AtomicU64 = AtomicU64::new(0);

fn mark_bridge_alive() {
    LAST_ALIVE_MS.store(unix_millis(), Ordering::Relaxed);
}

/// Whether a request whose ack deadline just passed should keep waiting as
/// "Resolve is busy" instead of failing as "bridge offline".
fn should_wait_busy(patience: AckPatience, last_alive_ms: u64, now_ms: u64) -> bool {
    patience == AckPatience::BusyAware
        && last_alive_ms != 0
        && now_ms.saturating_sub(last_alive_ms) <= RECENTLY_ALIVE_MS
}

/// Serialises mailbox requests: only one request file exists at a time.
static REQUEST_LOCK: Lazy<Mutex<()>> = Lazy::new(|| Mutex::new(()));
static REQUEST_COUNTER: AtomicU64 = AtomicU64::new(0);

/// True from the moment an ExportAudio request is sent until a response says
/// the export is over (see `export_activity_after`). While it is true, closing
/// the app first sends CancelExport so the Lua side stops the render and
/// restores the user's audio tracks, In/Out marks, page and render settings.
/// The Lua side also restores on its own when a render ends unwatched, so
/// this is the fast path, not the only one.
static EXPORT_MAY_BE_ACTIVE: AtomicBool = AtomicBool::new(false);

#[derive(Debug, Deserialize)]
pub struct ResolveBridgeArgs {
    /// Arbitrary JSON object to send as the request body.
    pub payload: serde_json::Value,
    /// True for the frontend's background timeline poll: it keeps the short
    /// ack timeout so it never holds the request lock while Resolve is busy.
    #[serde(default, rename = "backgroundPoll")]
    pub background_poll: bool,
    /// Optional override of the default request timeout (seconds). Defaults
    /// to 180 seconds because `ExportAudio` etc. can stall Resolve's
    /// scripting API for many seconds before returning.
    #[serde(default, rename = "timeoutSecs")]
    pub timeout_secs: Option<u64>,
}

fn unix_millis() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Unique request id, always a decimal string on both sides.
fn next_request_id() -> String {
    let counter = REQUEST_COUNTER.fetch_add(1, Ordering::Relaxed) % 1000;
    (unix_millis() * 1000 + counter).to_string()
}

/// `<data_local_dir>/com.captioncentre.app/resolve-bridge`, matching the launcher.
pub(crate) fn mailbox_dir() -> Result<PathBuf, String> {
    dirs::data_local_dir()
        .map(|d| d.join(APP_DATA_DIR_NAME).join("resolve-bridge"))
        .ok_or_else(|| "could not determine the local data directory".to_string())
}

/// Per-user Resolve support directory — the parent of `Fusion/Scripts`, where
/// resolve_scripts.rs installs the launcher. None when Resolve's layout can't
/// be determined.
pub(crate) fn fusion_support_dir() -> Option<PathBuf> {
    #[cfg(target_os = "windows")]
    {
        // %APPDATA% (Roaming)\Blackmagic Design\DaVinci Resolve\Support
        std::env::var_os("APPDATA")
            .map(PathBuf::from)
            .map(|p| p.join("Blackmagic Design").join("DaVinci Resolve").join("Support"))
    }
    #[cfg(target_os = "macos")]
    {
        dirs::home_dir().map(|p| {
            p.join("Library")
                .join("Application Support")
                .join("Blackmagic Design")
                .join("DaVinci Resolve")
        })
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        dirs::home_dir().map(|p| p.join(".local").join("share").join("DaVinciResolve"))
    }
}

/// Largest index `<= max` that is a char boundary of `s`.
fn floor_char_boundary(s: &str, max: usize) -> usize {
    if max >= s.len() {
        return s.len();
    }
    let mut i = max;
    while !s.is_char_boundary(i) {
        i -= 1;
    }
    i
}

/// Build the request file text (see the module docs for the format).
fn encode_request(id: &str, body: &str) -> String {
    debug_assert!(!body.contains('\n') && !body.contains('\r'));
    let mut chunks = Vec::new();
    let mut rest = body;
    while !rest.is_empty() {
        let mut end = floor_char_boundary(rest, REQUEST_CHUNK_BYTES);
        if end == 0 {
            // A single char wider than the chunk size cannot happen with a
            // 32 KiB chunk; guard anyway so we never loop forever.
            end = rest.chars().next().map(char::len_utf8).unwrap_or(rest.len());
        }
        chunks.push(&rest[..end]);
        rest = &rest[end..];
    }
    let mut out = String::with_capacity(body.len() + 64 + chunks.len());
    out.push_str(&format!("CCREQ 1 {} {}\n", id, chunks.len()));
    for chunk in &chunks {
        out.push_str(chunk);
        out.push('\n');
    }
    out.push_str(&format!("CCEND {}\n", id));
    out
}

/// A complete message read from `ack.txt` / `response.txt`.
#[derive(Debug, PartialEq)]
struct Message {
    kind: String,
    id: String,
    body: String,
}

/// Parse a Lua-written message. Returns None while the file is incomplete
/// (no matching `CCEND` line yet) or malformed, so the caller keeps polling.
/// Anything after the `CCEND` line is ignored: if a platform's `OpenFile`
/// write mode ever failed to truncate, older trailing bytes stay harmless.
fn parse_message(text: &str) -> Option<Message> {
    let mut lines = text.split('\n').map(|l| l.strip_suffix('\r').unwrap_or(l));
    let header = lines.next()?;
    let mut parts = header.split(' ');
    let kind = parts.next()?;
    if parts.next()? != "1" {
        return None;
    }
    let id = parts.next()?;
    if id.is_empty() || !id.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let chunk_count: usize = match kind {
        "CCACK" => 0,
        "CCRESP" => parts.next()?.parse().ok()?,
        _ => return None,
    };
    let mut body = String::new();
    for _ in 0..chunk_count {
        body.push_str(lines.next()?);
    }
    let end = lines.next()?;
    if end != format!("CCEND {}", id) {
        return None;
    }
    Some(Message {
        kind: kind.to_string(),
        id: id.to_string(),
        body,
    })
}

fn read_message(path: &Path) -> Option<Message> {
    // Bytes, not a strict UTF-8 read: everything Lua writes is ASCII, and a
    // lossy decode keeps a corrupted file from looking like an I/O error.
    let bytes = fs::read(path).ok()?;
    parse_message(&String::from_utf8_lossy(&bytes))
}

/// Base of the `\uE0xx` private-use markers the Lua side writes for every
/// byte >= 0x80 in a response (see `bridge_respond` in autosubs_core.lua).
const BYTE_MARKER_BASE: u32 = 0xE000;

fn is_byte_marker(c: char) -> bool {
    (BYTE_MARKER_BASE..=BYTE_MARKER_BASE + 0xFF).contains(&(c as u32))
}

/// Rebuild a JSON string's original bytes from its markers, then decode the
/// whole string: UTF-8 first (values the app sent get echoed back), else the
/// system ANSI code page (strings Resolve's API returns — names, paths — on
/// Windows). Decoding per string means a multi-byte DBCS char is handed to
/// `MultiByteToWideChar` whole instead of byte-at-a-time.
fn restore_json_string(s: &str) -> String {
    if !s.chars().any(is_byte_marker) {
        return s.to_owned();
    }
    let mut bytes = Vec::with_capacity(s.len());
    for c in s.chars() {
        let cp = c as u32;
        if (BYTE_MARKER_BASE..=BYTE_MARKER_BASE + 0xFF).contains(&cp) {
            bytes.push((cp - BYTE_MARKER_BASE) as u8);
        } else {
            let mut buf = [0u8; 4];
            bytes.extend_from_slice(c.encode_utf8(&mut buf).as_bytes());
        }
    }
    match String::from_utf8(bytes) {
        Ok(text) => text,
        Err(e) => ansi_to_string(e.as_bytes()),
    }
}

/// Apply `restore_json_string` to every string in a parsed response,
/// including object keys (they can carry names).
fn restore_json_strings(value: &mut serde_json::Value) {
    match value {
        serde_json::Value::String(s) => *s = restore_json_string(s),
        serde_json::Value::Array(items) => items.iter_mut().for_each(restore_json_strings),
        serde_json::Value::Object(map) => {
            for (key, mut val) in std::mem::take(map) {
                restore_json_strings(&mut val);
                map.insert(restore_json_string(&key), val);
            }
        }
        _ => {}
    }
}

/// Decode ANSI code-page bytes as a string. Non-Windows builds never see
/// ANSI payloads; lossy keeps the response usable.
#[cfg(target_os = "windows")]
fn ansi_to_string(bytes: &[u8]) -> String {
    use windows_sys::Win32::Globalization::{MultiByteToWideChar, CP_ACP};
    // One UTF-16 unit per input byte is the worst case (DBCS pairs use one).
    let mut wide = vec![0u16; bytes.len()];
    let written = unsafe {
        MultiByteToWideChar(
            CP_ACP,
            0,
            bytes.as_ptr(),
            bytes.len() as i32,
            wide.as_mut_ptr(),
            wide.len() as i32,
        )
    };
    if written > 0 {
        String::from_utf16_lossy(&wide[..written as usize])
    } else {
        String::from_utf8_lossy(bytes).into_owned()
    }
}

#[cfg(not(target_os = "windows"))]
fn ansi_to_string(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

/// Turn a complete response body into the JSON text handed to the frontend.
/// None means the body is not valid JSON (keep polling: we may have read a
/// file another writer was replacing).
fn decode_response_body(body: &str) -> Option<String> {
    let mut json: serde_json::Value = serde_json::from_str(body).ok()?;
    restore_json_strings(&mut json);
    serde_json::to_string(&json).ok()
}

/// True when the mailbox shows the Lua loop alive but busy: an ack for a
/// different, still-recent request id with no matching response yet — i.e. a
/// handler is in flight. This happens when a caller's timeout fired while its
/// handler kept running; the loop picks our request up when it finishes. A
/// very old acked-but-unanswered id is an abandoned leftover, not evidence of
/// life.
fn request_in_flight(ack: Option<&Message>, response: Option<&Message>, id: &str) -> bool {
    let Some(ack) = ack else {
        return false;
    };
    if ack.id == id {
        return false;
    }
    let Ok(encoded) = ack.id.parse::<u64>() else {
        return false;
    };
    if unix_millis().saturating_sub(encoded / 1000) > BUSY_ACK_MAX_AGE_MS {
        return false;
    }
    !response.is_some_and(|r| r.id == ack.id)
}

/// If the payload carries a string `filePath`, read that file and attach the
/// parsed JSON as `subtitleData` (the sandboxed Lua side cannot read arbitrary
/// files reliably).
fn attach_subtitle_data(payload: &mut serde_json::Value) -> Result<(), String> {
    let file_path = match payload.get("filePath").and_then(|v| v.as_str()) {
        Some(p) => p.to_string(),
        None => return Ok(()),
    };
    let text = fs::read_to_string(&file_path)
        .map_err(|e| format!("could not read subtitle file {}: {}", file_path, e))?;
    let data: serde_json::Value = serde_json::from_str(&text)
        .map_err(|e| format!("could not parse subtitle file {}: {}", file_path, e))?;
    payload["subtitleData"] = data;
    Ok(())
}

fn remove_with_retry(path: &Path) {
    // Retry a few times: on Windows the delete fails while Lua still has the
    // file open for a ReadLine/WriteLine.
    for _ in 0..5 {
        if fs::remove_file(path).is_ok() || !path.exists() {
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// Sends an arbitrary JSON payload to the Resolve Lua server and returns the
/// raw response body. Used internally for version probes and hot-reload
/// requests; the command below is the public frontend-facing entry point.
pub async fn send_resolve_payload(
    payload: serde_json::Value,
    timeout: Duration,
    patience: AckPatience,
) -> Result<String, String> {
    let _guard = REQUEST_LOCK.lock().await;

    let func = request_func(&payload);
    if func == "ExportAudio" {
        // Set before sending: a response that never arrives may still mean
        // Resolve started the export.
        EXPORT_MAY_BE_ACTIVE.store(true, Ordering::SeqCst);
    }
    let result = send_locked(payload, timeout, patience).await;
    if let Some(active) = export_activity_after(&func, &result) {
        EXPORT_MAY_BE_ACTIVE.store(active, Ordering::SeqCst);
    }
    result
}

/// What a bridge response says about a running audio export: `Some(true)` an
/// export is running, `Some(false)` none is, `None` this response does not
/// tell (other requests, transport errors).
fn export_activity_after(func: &str, result: &Result<String, String>) -> Option<bool> {
    let body: serde_json::Value = serde_json::from_str(result.as_ref().ok()?).ok()?;
    let flag = |key: &str| body.get(key).and_then(|v| v.as_bool());
    match func {
        "ExportAudio" => Some(flag("started") == Some(true)),
        "GetExportProgress" => (flag("active") == Some(false)).then_some(false),
        "CancelExport" => {
            let nothing_running = body
                .get("message")
                .and_then(|m| m.as_str())
                .is_some_and(|m| m.starts_with("No export in progress"));
            (flag("success") == Some(true) || nothing_running).then_some(false)
        }
        _ => None,
    }
}

/// True when an audio export the app started in Resolve may still be running.
pub fn export_may_be_active() -> bool {
    EXPORT_MAY_BE_ACTIVE.load(Ordering::SeqCst)
}

/// Called when the app is closing during an audio export: ask Resolve to stop
/// the render and put the user's project back. Bounded, so a busy or closed
/// Resolve never keeps the app from exiting; if it does not get through, the
/// Lua side restores by itself once the render ends.
pub async fn cancel_export_before_exit() {
    let request = send_resolve_payload(
        json!({"func": "CancelExport"}),
        Duration::from_secs(4),
        AckPatience::Short,
    );
    match tokio::time::timeout(Duration::from_secs(5), request).await {
        Ok(Ok(body)) => tracing::info!(response = %clip_for_log(&body), "cancelled the audio export before exit"),
        Ok(Err(e)) => tracing::warn!(error = %clip_for_log(&e), "could not cancel the audio export before exit"),
        Err(_) => tracing::warn!("timed out cancelling the audio export before exit"),
    }
}

async fn send_locked(
    mut payload: serde_json::Value,
    timeout: Duration,
    patience: AckPatience,
) -> Result<String, String> {
    let dir = mailbox_dir()?;
    fs::create_dir_all(&dir)
        .map_err(|e| format!("could not create mailbox directory {}: {}", dir.display(), e))?;
    let request_path = dir.join(REQUEST_FILE);
    // Drop any stale request left over from a previous app run.
    remove_with_retry(&request_path);

    attach_subtitle_data(&mut payload)?;

    let id = next_request_id();
    // serde_json escapes control characters, so compact output has no raw
    // newline — the request body always fits the line format.
    let body = serde_json::to_string(&payload)
        .map_err(|e| format!("could not serialize resolve payload: {}", e))?;
    let text = encode_request(&id, &body);

    // Write-then-rename so Lua never sees a half-written request.
    let tmp_path = dir.join("request.tmp");
    fs::write(&tmp_path, text.as_bytes())
        .map_err(|e| format!("could not write mailbox request: {}", e))?;
    fs::rename(&tmp_path, &request_path)
        .map_err(|e| format!("could not publish mailbox request: {}", e))?;

    let result = wait_for_response(&dir, &id, timeout, patience).await;
    remove_with_retry(&request_path);
    result
}

/// Delete a leftover request (e.g. the Exit written just before the app quit)
/// so a freshly launched Lua loop can't replay it. Called once at app startup.
pub fn clear_stale_request() {
    if let Ok(dir) = mailbox_dir() {
        for name in [REQUEST_FILE, "request.tmp"] {
            let _ = fs::remove_file(dir.join(name));
        }
    }
}

async fn wait_for_response(
    dir: &Path,
    id: &str,
    timeout: Duration,
    patience: AckPatience,
) -> Result<String, String> {
    let ack_path = dir.join(ACK_FILE);
    let response_path = dir.join(RESPONSE_FILE);

    let deadline = Instant::now() + timeout;
    let busy_cap = Instant::now() + MAX_BUSY_WAIT;
    let mut ack_deadline = Instant::now() + ACK_TIMEOUT;
    let mut acked = false;
    // Set once the ack deadline passed on a bridge that was alive recently.
    let mut busy_waiting = false;

    loop {
        let response = read_message(&response_path).filter(|m| m.kind == "CCRESP");
        if let Some(resp) = response.as_ref().filter(|m| m.id == id) {
            if let Some(body) = decode_response_body(&resp.body) {
                mark_bridge_alive();
                return Ok(body);
            }
        }
        if !acked {
            let ack = read_message(&ack_path).filter(|m| m.kind == "CCACK");
            if ack.as_ref().is_some_and(|m| m.id == id) {
                acked = true;
                mark_bridge_alive();
                if busy_waiting {
                    tracing::info!("resolve bridge: Resolve picked the request up after a busy wait");
                }
            } else if request_in_flight(ack.as_ref(), response.as_ref(), id) {
                // The loop is busy inside an earlier handler; our request is
                // next in line. Keep waiting, but never past busy_cap (and
                // never shorten a busy wait already granted).
                ack_deadline = ack_deadline.max((Instant::now() + BUSY_HOLD).min(busy_cap));
            }
        }

        let now = Instant::now();
        if now >= deadline {
            return Err(format!(
                "DaVinci Resolve did not respond within {} seconds. \
                 It may be busy or unresponsive — try again, or run \
                 Workspace → Scripts → CaptionCentre in Resolve again.",
                timeout.as_secs()
            ));
        }
        if !acked && now >= ack_deadline {
            if busy_waiting {
                tracing::warn!(
                    waited_secs = MAX_BUSY_WAIT.as_secs(),
                    "resolve bridge: Resolve stayed busy and never picked the request up; giving up"
                );
                return Err(RESOLVE_BUSY_MESSAGE.to_string());
            }
            if should_wait_busy(patience, LAST_ALIVE_MS.load(Ordering::Relaxed), unix_millis()) {
                // Resolve answered recently, so it is running; its UI thread
                // is just tied up. Keep waiting up to MAX_BUSY_WAIT in total.
                busy_waiting = true;
                ack_deadline = busy_cap;
                tracing::warn!(
                    max_wait_secs = MAX_BUSY_WAIT.as_secs(),
                    "resolve bridge: no ack yet but the bridge was alive recently; waiting for a busy Resolve"
                );
            } else {
                return Err(RESOLVE_OFFLINE_MESSAGE.to_string());
            }
        }
        tokio::time::sleep(POLL_INTERVAL).await;
    }
}

/// Sends `args.payload` through the mailbox to the Resolve Lua server and
/// returns the raw response body. Errors are returned as strings so the
/// frontend sees them as rejected invoke promises.
#[tauri::command]
pub async fn resolve_bridge(args: ResolveBridgeArgs) -> Result<String, String> {
    let timeout = Duration::from_secs(args.timeout_secs.unwrap_or(180));
    let func = request_func(&args.payload);
    let patience = if args.background_poll {
        AckPatience::Short
    } else {
        AckPatience::BusyAware
    };
    let result = send_resolve_payload(args.payload, timeout, patience).await;
    log_bridge_outcome(&func, args.background_poll, &result);
    result
}

/// The request name (`func`) of a bridge payload, for log lines.
fn request_func(payload: &serde_json::Value) -> String {
    payload
        .get("func")
        .and_then(|v| v.as_str())
        .unwrap_or("<no func>")
        .to_string()
}

/// Longest error text copied into one log line; `detail` can hold a whole
/// Lua traceback.
const LOG_ERROR_MAX_CHARS: usize = 600;

fn clip_for_log(s: &str) -> String {
    if s.chars().count() <= LOG_ERROR_MAX_CHARS {
        return s.to_string();
    }
    let mut out: String = s.chars().take(LOG_ERROR_MAX_CHARS).collect();
    out.push('…');
    out
}

/// The failure a Lua handler reported inside a successful bridge response, in
/// the shapes `throwIfError` in src/api/resolve-api.ts understands:
/// `{ error: "short", detail?, code? }` or `{ error: true, message, detail? }`,
/// either at the top level or nested under `result` (AddSubtitles).
/// Returns `None` for a response that reports no error.
fn response_error(body: &str) -> Option<String> {
    let value: serde_json::Value = serde_json::from_str(body).ok()?;
    let error_of = |obj: &serde_json::Value| -> Option<String> {
        let err = obj.get("error")?;
        let short = match err {
            serde_json::Value::String(s) if !s.is_empty() => s.clone(),
            serde_json::Value::Bool(true) => obj
                .get("message")
                .and_then(|m| m.as_str())
                .unwrap_or("Resolve reported an error")
                .to_string(),
            _ => return None,
        };
        let mut text = short;
        if let Some(code) = obj.get("code").and_then(|c| c.as_str()).filter(|c| !c.is_empty()) {
            text.push_str(&format!(" [code={code}]"));
        }
        if let Some(detail) = obj.get("detail").and_then(|d| d.as_str()).filter(|d| !d.is_empty()) {
            text.push_str(&format!(" (detail: {detail})"));
        }
        Some(text)
    };
    error_of(&value).or_else(|| value.get("result").and_then(error_of))
}

/// Write failed bridge requests to the app log so "Copy Logs & Report"
/// carries the cause. Two kinds of failure:
///
/// * transport errors (bridge offline, timeout, mailbox I/O): `Err`;
/// * errors a Lua handler reported in its response body (for example
///   AddSubtitles' "Template not found"): `Ok` with an `error` field.
///
/// The one thing not logged is "bridge offline" for the background timeline
/// poll: the frontend polls every few seconds while Resolve is disconnected,
/// so logging it would fill the log with the same line.
fn log_bridge_outcome(func: &str, background_poll: bool, result: &Result<String, String>) {
    match result {
        Err(e) => {
            if background_poll && e == RESOLVE_OFFLINE_MESSAGE {
                tracing::trace!(func, "resolve bridge: offline (timeline poll)");
            } else {
                tracing::warn!(func, error = %clip_for_log(e), "resolve bridge request failed");
            }
        }
        Ok(body) => {
            if let Some(err) = response_error(body) {
                tracing::warn!(func, error = %clip_for_log(&err), "resolve bridge: Resolve reported an error");
            }
            if func == "AddSubtitles" {
                if let Some(report) = caption_removal_report(body) {
                    tracing::info!(func, report = %clip_for_log(&report), "resolve bridge: caption removal per track");
                }
            }
        }
    }
}

/// The "Remove and send" report AddSubtitles attaches as
/// `result.captionRemoval` ({ tracksBefore, tracksAfter, tracks: [{ index,
/// clipsDeleted, itemsLeft, deleteTrackResult }] }), as compact JSON for one
/// log line. `None` when the send removed nothing (no report).
fn caption_removal_report(body: &str) -> Option<String> {
    let value: serde_json::Value = serde_json::from_str(body).ok()?;
    let report = value.get("result")?.get("captionRemoval")?;
    Some(report.to_string())
}

/// Queries the Resolve server for its version. Returns `None` if the server
/// is reachable but does not report a version.
pub async fn resolve_server_version() -> Result<Option<String>, String> {
    let body = send_resolve_payload(json!({"func": "GetVersion"}), Duration::from_secs(2), AckPatience::Short).await?;
    let parsed: serde_json::Value = serde_json::from_str(&body)
        .map_err(|e| format!("invalid JSON from Resolve server: {}", e))?;
    Ok(parsed
        .get("version")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string()))
}

/// Asks the running Resolve server to reload itself from the freshly installed
/// launcher. The server writes its response before it reloads, so this
/// returns as soon as the request completes.
pub async fn reload_resolve_server() -> Result<(), String> {
    send_resolve_payload(json!({"func": "ReloadServer"}), Duration::from_secs(3), AckPatience::Short).await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn response_error_finds_lua_failures() {
        // AddSubtitles nests its result; this is the real "Template not found" shape.
        let nested = r#"{"message":"Job completed","result":{"error":"Template not found","detail":"no clip named X","code":null}}"#;
        assert_eq!(
            response_error(nested).as_deref(),
            Some("Template not found (detail: no clip named X)")
        );
        // Legacy `{ error: true, message }` shape (GetExportProgress).
        let legacy = r#"{"error":true,"message":"Export failed","detail":""}"#;
        assert_eq!(response_error(legacy).as_deref(), Some("Export failed"));
        // Top-level string error with a code.
        let coded = r#"{"error":"Clips blocked","code":"clips_blocked"}"#;
        assert_eq!(response_error(coded).as_deref(), Some("Clips blocked [code=clips_blocked]"));
        // Successes and non-objects report nothing.
        assert_eq!(response_error(r#"{"message":"Job completed","result":{"ok":true}}"#), None);
        assert_eq!(response_error(r#"{"error":false}"#), None);
        assert_eq!(response_error(r#"{"error":""}"#), None);
        assert_eq!(response_error(r#"[{"name":"Subtitle"}]"#), None);
        assert_eq!(response_error("not json"), None);
    }

    #[test]
    fn export_activity_follows_export_responses() {
        let ok = |s: &str| Ok::<String, String>(s.to_string());
        assert_eq!(export_activity_after("ExportAudio", &ok(r#"{"started":true,"pid":"j"}"#)), Some(true));
        assert_eq!(export_activity_after("ExportAudio", &ok(r#"{"error":true,"message":"x"}"#)), Some(false));
        // A lost response leaves the flag as it was (set before sending).
        assert_eq!(export_activity_after("ExportAudio", &Err("timeout".into())), None);
        assert_eq!(export_activity_after("GetExportProgress", &ok(r#"{"active":true,"progress":40}"#)), None);
        assert_eq!(
            export_activity_after("GetExportProgress", &ok(r#"{"active":false,"completed":true}"#)),
            Some(false)
        );
        assert_eq!(export_activity_after("CancelExport", &ok(r#"{"success":true}"#)), Some(false));
        assert_eq!(
            export_activity_after("CancelExport", &ok(r#"{"success":false,"message":"No export in progress to cancel"}"#)),
            Some(false)
        );
        assert_eq!(
            export_activity_after("CancelExport", &ok(r#"{"success":false,"message":"Failed to cancel export: x"}"#)),
            None
        );
        assert_eq!(export_activity_after("GetTimelineInfo", &ok(r#"{"active":false}"#)), None);
    }

    #[test]
    fn caption_removal_report_reads_the_nested_report() {
        let body = r#"{"message":"Job completed","result":{"ok":true,"captionRemoval":{"tracksBefore":3,"tracksAfter":3,"tracks":[{"index":2,"clipsDeleted":3,"itemsLeft":0,"deleteTrackResult":"true"}]}}}"#;
        let report = caption_removal_report(body).unwrap();
        assert!(report.contains("\"deleteTrackResult\":\"true\""));
        assert!(report.contains("\"tracksAfter\":3"));
        assert_eq!(caption_removal_report(r#"{"message":"Job completed","result":{"ok":true}}"#), None);
        assert_eq!(caption_removal_report("not json"), None);
    }

    #[test]
    fn request_func_reads_the_payload_name() {
        assert_eq!(request_func(&json!({"func": "AddSubtitles"})), "AddSubtitles");
        assert_eq!(request_func(&json!({})), "<no func>");
    }

    fn resp(id: &str, chunks: &[&str]) -> String {
        let mut s = format!("CCRESP 1 {} {}\r\n", id, chunks.len());
        for c in chunks {
            s.push_str(c);
            s.push_str("\r\n");
        }
        s.push_str(&format!("CCEND {}\r\n", id));
        s
    }

    #[test]
    fn encode_request_single_and_chunked() {
        assert_eq!(
            encode_request("42", "{\"a\":1}"),
            "CCREQ 1 42 1\n{\"a\":1}\nCCEND 42\n"
        );
        assert_eq!(encode_request("7", ""), "CCREQ 1 7 0\nCCEND 7\n");

        // Large body with multibyte characters straddling chunk boundaries:
        // chunks must split on char boundaries and concatenate back exactly.
        let body = format!("{{\"t\":\"{}\"}}", "é日😀x".repeat(20_000));
        let text = encode_request("9", &body);
        let lines: Vec<&str> = text.lines().collect();
        let n: usize = lines[0].rsplit(' ').next().unwrap().parse().unwrap();
        assert!(n > 1);
        assert_eq!(lines.len(), n + 2);
        assert!(lines[1..=n].iter().all(|l| l.len() <= REQUEST_CHUNK_BYTES));
        assert_eq!(lines[1..=n].concat(), body);
        assert_eq!(lines[n + 1], "CCEND 9");
    }

    #[test]
    fn parse_message_accepts_only_complete_messages() {
        let full = resp("5", &["{\"ok\":", "true}"]);
        let m = parse_message(&full).unwrap();
        assert_eq!((m.kind.as_str(), m.id.as_str(), m.body.as_str()), ("CCRESP", "5", "{\"ok\":true}"));

        // Every strict prefix is incomplete -> keep polling.
        for cut in 0..full.len() - 2 {
            assert!(parse_message(&full[..cut]).is_none(), "prefix {cut} accepted");
        }
        // Trailing bytes after CCEND (a non-truncating overwrite) are ignored.
        let with_tail = format!("{}older-junk\r\nmore", full);
        assert_eq!(parse_message(&with_tail).unwrap().body, "{\"ok\":true}");
        // Mismatched end id, wrong version, non-numeric id are rejected.
        assert!(parse_message("CCRESP 1 5 1\n{}\nCCEND 6\n").is_none());
        assert!(parse_message("CCRESP 2 5 1\n{}\nCCEND 5\n").is_none());
        assert!(parse_message("CCRESP 1 x5 1\n{}\nCCEND x5\n").is_none());
        // Ack messages.
        let ack = parse_message("CCACK 1 77\nCCEND 77\n").unwrap();
        assert_eq!((ack.kind.as_str(), ack.id.as_str()), ("CCACK", "77"));
        assert!(parse_message("CCACK 1 77\n").is_none());
    }

    #[test]
    fn decode_response_body_restores_escaped_bytes() {
        // The Lua side escapes every byte >= 0x80 as \uE0xx. UTF-8 bytes
        // decode back to UTF-8; ANSI bytes fall back to the ANSI decode
        // (chars on Windows, U+FFFD elsewhere).
        let doc = "{\"a\":\"caf\\uE0C3\\uE0A9\",\"b\":\"\\uE0C0\\uE0D1\\uE0D2\"}";
        let text = decode_response_body(doc).unwrap();
        let parsed: serde_json::Value = serde_json::from_str(&text).unwrap();
        assert_eq!(parsed["a"], "caf\u{e9}");
        assert!(parsed["b"].is_string());
        // Unmarked non-ASCII strings pass through untouched.
        assert_eq!(restore_json_string("caf\u{e9}"), "caf\u{e9}");
        // Not JSON -> keep polling.
        assert!(decode_response_body("{\"a\":").is_none());
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn ansi_bytes_decode_as_code_page() {
        // 0xE9 is "é" in Windows-1252 (the code page on English/Western
        // European systems); on other code pages it still decodes to one char.
        let doc = "{\"name\":\"Caf\\uE0E9\"}";
        let parsed: serde_json::Value =
            serde_json::from_str(&decode_response_body(doc).unwrap()).unwrap();
        assert_eq!(parsed["name"].as_str().unwrap().chars().count(), 4);
    }

    #[test]
    fn request_in_flight_detects_busy_loop() {
        let msg = |kind: &str, id: &str| Message {
            kind: kind.into(),
            id: id.into(),
            body: String::new(),
        };
        let busy_id = (unix_millis() * 1000).to_string();
        let ours = "999";
        // Acked by the loop, no response yet: a handler is running.
        assert!(request_in_flight(Some(&msg("CCACK", &busy_id)), None, ours));
        // A response for that id means the handler finished.
        assert!(!request_in_flight(
            Some(&msg("CCACK", &busy_id)),
            Some(&msg("CCRESP", &busy_id)),
            ours
        ));
        // Our own ack is not "someone else is busy".
        assert!(!request_in_flight(Some(&msg("CCACK", ours)), None, ours));
        // An acked-but-unanswered request from long ago is a leftover.
        let old_id = ((unix_millis() - 600_000) * 1000).to_string();
        assert!(!request_in_flight(Some(&msg("CCACK", &old_id)), None, ours));
        // No ack at all is not evidence of life.
        assert!(!request_in_flight(None, Some(&msg("CCRESP", "1")), ours));
    }

    #[test]
    fn mailbox_round_trip_through_files() {
        let dir = std::env::temp_dir().join(format!("cc-bridge-test-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join(RESPONSE_FILE);
        // Half-written file (as Lua leaves it mid-WriteLine) is ignored...
        fs::write(&path, "CCRESP 1 12 2\r\n{\"a\":\r\n").unwrap();
        assert!(read_message(&path).is_none());
        // ...and accepted once complete.
        fs::write(&path, resp("12", &["{\"a\":", "1}"])).unwrap();
        assert_eq!(read_message(&path).unwrap().body, "{\"a\":1}");
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn missed_ack_is_busy_only_for_a_recently_alive_bridge() {
        let now = 1_000_000_000_000u64;
        // Alive a minute ago, no ack: the busy wait is chosen.
        assert!(should_wait_busy(AckPatience::BusyAware, now - 60_000, now));
        // Never alive in this run: offline after the short ack timeout.
        assert!(!should_wait_busy(AckPatience::BusyAware, 0, now));
        // Alive too long ago: offline.
        assert!(!should_wait_busy(AckPatience::BusyAware, now - RECENTLY_ALIVE_MS - 1, now));
        // The background poll always keeps the short path.
        assert!(!should_wait_busy(AckPatience::Short, now - 60_000, now));
    }

    #[tokio::test]
    async fn unacked_short_request_is_offline_after_ack_timeout() {
        let dir = std::env::temp_dir().join(format!("cc-bridge-offline-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        // Short patience: the offline verdict never depends on LAST_ALIVE_MS,
        // which other tests in this process may set.
        let start = Instant::now();
        let result = wait_for_response(&dir, "1", Duration::from_secs(30), AckPatience::Short).await;
        let waited = start.elapsed();
        assert_eq!(result.unwrap_err(), RESOLVE_OFFLINE_MESSAGE);
        assert!(waited >= ACK_TIMEOUT && waited < ACK_TIMEOUT + Duration::from_secs(2));
        fs::remove_dir_all(&dir).unwrap();
    }
}
