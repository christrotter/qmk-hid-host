// The Bootloader tab's host side (the firmware's bootloader.md, step 4): keeping a board's settings and files before
// its flash and wipe, the factory wipe itself, and putting them back. The app runs the walkthrough (DFU, dfu-util, the
// cable moves); this side does the HID work, on one board named by its USB serial.
//
// A run is about one board. The app writes bootloader-run.json next to the config while it's on, and rewrites it every
// few seconds: {"serials": [the halves' USB serials it's working on], "live_board": bool}. A file older than RUN_STALE
// is a run the app left behind. While a board is in a run:
//   - the file sync leaves it alone (sync/mod.rs, as for a flash run): a wiped board's re-seeded factory layers.json
//     mustn't be taken for an edit and pulled over this Mac's copy, and nothing of ours may land mid-wipe
//   - requests from bootloader-request.json may go to it. A request for any other board is refused, and so is one for
//     a board the host is using (boards.rs: the active board, the connected one, the one picked in Settings) unless
//     the run and the request both say "live_board": the user's rule (2026-12-22) is never to wipe the wrong board
//
// Requests reach the board on a handle of their own (direct.rs), so a bench board the host only tells it's inactive
// can be worked on. One at a time, on this module's thread. Each is {"id", "action", "serial", ...}:
//   - info: both halves' identities, as INFO gives them
//   - pull: the connected half's settings and schema, and every file the host wrote (a file written by "firmware" is
//     one the image seeds, and a new image seeds its own), into bootloader-backups/<serial>/<time>/: manifest.json and
//     files/. Keeps the newest BACKUPS_KEPT per serial
//   - wipe {"this_half"?}: the factory wipe (firmware 5.42.0; both halves 5.43.0 unless this_half), then waits for the
//     board to come back and checks each half says it wiped
//   - push-files {"backup"}: puts a pull's files back, with their own times and writers, once the storage is up
//   - write-settings {"writes": [{"offset", "hex"}], "then_reboot"?}: as firmware-request.json's, read back after
// bootloader-status.json says what's running ("state": "running", "step") and how the last request ended ("ok",
// "error", "result"). Each request and its outcome go to the host's log as "bootloader: ..." lines.

use std::path::{Component, Path, PathBuf};
use std::time::{Duration, Instant, SystemTime};

use serde_json::{json, Value};

use crate::config::config_dir;
use crate::direct::{Direct, Kind, Link};
use crate::firmware::{backup_json, parse_writes, FirmwareClient, Identity};
use crate::sync::client::{crc32, Client as FileClient, STATE_READY, STATE_STRESSING};

pub const RUN_FILE: &str = "bootloader-run.json";
pub const REQUEST_FILE: &str = "bootloader-request.json";
pub const STATUS_FILE: &str = "bootloader-status.json";
pub const BACKUP_DIR: &str = "bootloader-backups";
const MANIFEST: &str = "manifest.json";
const MANIFEST_FORMAT: u64 = 1;
/// a run file this old is one the app left behind (it rewrites it every 5 s)
const RUN_STALE: Duration = Duration::from_secs(30);
const POLL: Duration = Duration::from_millis(250);
/// after a wipe: the half's reset and boot (seen 2 s), and the other half's first sync with it (seen 0.5 s more)
const BACK_TIMEOUT: Duration = Duration::from_secs(20);
const OTHER_TIMEOUT: Duration = Duration::from_secs(15);
const RESET_WAIT: Duration = Duration::from_millis(1500);
/// the file system mounts after the boot (seen within 15 s of a wipe; a format and the layers' seeding come first)
const STORAGE_TIMEOUT: Duration = Duration::from_secs(30);
const BACKUPS_KEPT: usize = 10; // per serial
/// the writer the firmware gives the files it seeds from its image (layers_seed.c)
const FIRMWARE_WRITER: &str = "firmware";
/// the factory wipe's firmware: this half (5.42.0), both halves (5.43.0)
const WIPE_VERSION: [u8; 3] = [5, 42, 0];
const WIPE_BOTH_VERSION: [u8; 3] = [5, 43, 0];

/// A run, as the app's run file has it.
#[derive(Debug, PartialEq)]
pub struct Run {
    pub serials: Vec<String>,
    pub live_board: bool,
}

/// The run file's contents, if it's fresh. A time in the future (a clock change) counts as fresh, as flash_run.rs's does
pub(crate) fn parse_run(data: &[u8], modified: SystemTime, now: SystemTime) -> Option<Run> {
    if now.duration_since(modified).is_ok_and(|age| age >= RUN_STALE) {
        return None;
    }
    let v: Value = serde_json::from_slice(data).ok()?;
    let serials: Vec<String> = v["serials"].as_array()?.iter().filter_map(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).map(str::to_ascii_uppercase).collect();
    if serials.is_empty() {
        return None;
    }
    Some(Run { serials, live_board: v["live_board"].as_bool() == Some(true) })
}

pub fn current_run() -> Option<Run> {
    let path = config_dir().join(RUN_FILE);
    let modified = path.metadata().ok()?.modified().ok()?;
    parse_run(&std::fs::read(&path).ok()?, modified, SystemTime::now())
}

/// Whether a Bootloader run is working on this board (its USB serial): the file sync leaves it alone meanwhile.
pub fn claimed(serial: &str) -> bool {
    current_run().is_some_and(|r| r.serials.iter().any(|s| s.eq_ignore_ascii_case(serial)))
}

/// Why a request may not go to this board, or None if it may. `in_use`: the boards the host uses (boards::in_use)
pub(crate) fn refuse(serial: &str, run: Option<&Run>, in_use: &[String], request_live: bool) -> Option<String> {
    let Some(run) = run else {
        return Some(format!("no Bootloader run is on ({RUN_FILE} is missing or older than {} s)", RUN_STALE.as_secs()));
    };
    if !run.serials.iter().any(|s| s.eq_ignore_ascii_case(serial)) {
        return Some(format!("{serial} isn't one of this run's boards ({})", run.serials.join(", ")));
    }
    if in_use.iter().any(|s| s.eq_ignore_ascii_case(serial)) && !(run.live_board && request_live) {
        return Some(format!("{serial} is the board the host is using: the run and the request must both say live_board"));
    }
    None
}

/// A file's name as stored in a pull's files/: its index and the name with anything but [A-Za-z0-9._-] made "_", so a
/// name from the keyboard can't leave the folder
pub(crate) fn stored_name(index: usize, name: &str) -> String {
    let safe: String = name.chars().map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') { c } else { '_' }).collect();
    let safe = safe.trim_start_matches('.');
    format!("{index:02}-{safe}")
}

/// A pull's folder from a request's "backup": relative to the config folder, under bootloader-backups/, no "..".
pub(crate) fn backup_folder(dir: &Path, rel: &str) -> Result<PathBuf, String> {
    let rel = Path::new(rel);
    let inside = rel.components().all(|c| matches!(c, Component::Normal(_))) && rel.starts_with(BACKUP_DIR);
    if !inside {
        return Err(format!("\"backup\" must be a folder under {BACKUP_DIR}/, as a pull names it"));
    }
    Ok(dir.join(rel))
}

fn open(kinds: &[Kind], serial: &str) -> Result<Link, String> {
    Ok(Link::direct(Direct::open(kinds, serial)?))
}

fn connected_half(fw: &mut FirmwareClient) -> Result<Identity, String> {
    fw.info(0).filter(|i| i.known).ok_or_else(|| "the board didn't describe its firmware (older than 5.12.0, or not running it)".to_string())
}

fn files_err(e: crate::sync::client::Error) -> String {
    format!("the board's files: {e}")
}

/// Starts the thread that takes the app's requests.
pub fn start(kinds: Vec<Kind>) {
    std::thread::spawn(move || {
        let dir = config_dir();
        loop {
            std::thread::sleep(POLL);
            let Some(request) = take_request(&dir) else { continue };
            let id = request.get("id").cloned().unwrap_or(Value::Null);
            let action = request["action"].as_str().unwrap_or("").to_string();
            let serial = request["serial"].as_str().unwrap_or("").to_string();
            tracing::info!("bootloader: {action} on {serial}");
            let started = crate::sync::now();
            let mut progress = |step: &str| {
                write_status(&dir, json!({"id": id, "action": action, "serial": serial, "state": "running", "step": step, "started": started}));
            };
            progress("starting");
            let result = act(&kinds, &dir, &request, &action, &mut progress);
            match &result {
                Ok(_) => tracing::info!("bootloader: {action} on {serial} done"),
                Err(e) => tracing::warn!("bootloader: {action} on {serial} failed: {e}"),
            }
            let (ok, error, result) = match result {
                Ok(v) => (true, Value::Null, v),
                Err(e) => (false, Value::String(e), Value::Null),
            };
            write_status(&dir, json!({"id": id, "action": action, "serial": serial, "state": "done", "ok": ok, "error": error, "result": result, "started": started, "at": crate::sync::now()}));
        }
    });
}

fn take_request(dir: &Path) -> Option<Value> {
    let path = dir.join(REQUEST_FILE);
    let data = std::fs::read(&path).ok()?;
    let _ = std::fs::remove_file(&path);
    Some(serde_json::from_slice(&data).unwrap_or_else(|e| json!({"action": "unreadable", "error": e.to_string()})))
}

fn write_status(dir: &Path, status: Value) {
    if let Err(e) = crate::sync::write_file(&dir.join(STATUS_FILE), &serde_json::to_vec_pretty(&status).unwrap_or_default()) {
        tracing::warn!("bootloader: couldn't write {STATUS_FILE}: {e}");
    }
}

fn act(kinds: &[Kind], dir: &Path, request: &Value, action: &str, progress: &mut dyn FnMut(&str)) -> Result<Value, String> {
    if let Some(e) = request["error"].as_str() {
        return Err(format!("{REQUEST_FILE}: {e}"));
    }
    let serial = request["serial"].as_str().map(str::trim).filter(|s| !s.is_empty()).ok_or("the request needs \"serial\"")?.to_ascii_uppercase();
    if let Some(why) = refuse(&serial, current_run().as_ref(), &crate::boards::in_use(), request["live_board"].as_bool() == Some(true)) {
        return Err(why);
    }
    match action {
        "info" => info(kinds, &serial),
        "pull" => pull(kinds, dir, &serial, progress),
        "wipe" => wipe(kinds, &serial, request["this_half"].as_bool() == Some(true), progress),
        "push-files" => push_files(kinds, dir, &serial, request["backup"].as_str().ok_or("push-files needs \"backup\"")?, progress),
        "write-settings" => write_settings(kinds, &serial, request),
        other => Err(format!("unknown action {other:?}")),
    }
}

fn info(kinds: &[Kind], serial: &str) -> Result<Value, String> {
    let mut fw = FirmwareClient::with_link(open(kinds, serial)?);
    let this = connected_half(&mut fw)?;
    let other = fw.info(1);
    Ok(json!({"this": this.to_json(), "other": other.map(|o| o.to_json())}))
}

fn pull(kinds: &[Kind], dir: &Path, serial: &str, progress: &mut dyn FnMut(&str)) -> Result<Value, String> {
    let link = open(kinds, serial)?;
    let mut fw = FirmwareClient::with_link(link.clone());
    let this = connected_half(&mut fw)?;
    let other = fw.info(1);
    progress("reading the settings");
    let schema = fw.schema(this.schema_count).ok_or("couldn't read the settings schema")?;
    let settings = fw.read_settings(this.settings_size)?;
    progress("listing the files");
    let mut files = FileClient::with_link(link);
    let state = files.info().map_err(files_err)?.state;
    if state != STATE_READY && state != STATE_STRESSING {
        return Err(format!("the board's file system isn't ready (state {state})"));
    }
    let names = files.list().map_err(files_err)?;

    let taken = crate::sync::now();
    let stamp = chrono::Local::now().format("%Y%m%d-%H%M%S").to_string();
    let board_rel = format!("{BACKUP_DIR}/{}", crate::boards::folder_name(serial));
    let rel = format!("{board_rel}/{stamp}");
    let folder = dir.join(&rel);
    std::fs::create_dir_all(folder.join("files")).map_err(|e| format!("couldn't make {rel}: {e}"))?;
    let (mut kept, mut skipped) = (vec![], vec![]);
    for (index, name) in names.iter().enumerate() {
        let meta = files.meta(name).map_err(files_err)?.ok_or_else(|| format!("{name} went missing while it was read"))?;
        if meta.writer == FIRMWARE_WRITER {
            skipped.push(json!({"name": name, "writer": meta.writer, "size": meta.size}));
            continue;
        }
        progress(&format!("reading {name}"));
        let data = files.get(name, &meta, &mut |_| {}).map_err(|e| format!("reading {name}: {e}"))?;
        let stored = stored_name(index, name);
        crate::sync::write_file(&folder.join("files").join(&stored), &data).map_err(|e| format!("couldn't keep {name}: {e}"))?;
        kept.push(json!({"name": name, "stored": stored, "size": meta.size, "crc": meta.crc, "mtime": meta.mtime, "generation": meta.generation, "writer": meta.writer}));
    }
    let manifest = json!({
        "format": MANIFEST_FORMAT,
        "serial": serial,
        "taken": taken,
        "this": this.to_json(),
        "other": other.map(|o| o.to_json()),
        "settings": backup_json(&this, &schema, &settings, &taken),
        "files": kept,
        "skipped": skipped,
    });
    crate::sync::write_file(&folder.join(MANIFEST), &serde_json::to_vec_pretty(&manifest).unwrap_or_default()).map_err(|e| format!("couldn't write {rel}/{MANIFEST}: {e}"))?;
    prune(&dir.join(&board_rel));
    tracing::info!("bootloader: kept {serial}'s settings ({} bytes) and {} files as {rel}; {} seeded by the firmware left out", settings.len(), kept.len(), skipped.len());
    Ok(json!({"backup": rel, "settings_bytes": settings.len(), "files": kept.len(), "skipped": skipped.len()}))
}

// the newest BACKUPS_KEPT pulls of a board (their folders are named by time, so they sort)
fn prune(board: &Path) {
    let mut pulls: Vec<PathBuf> = std::fs::read_dir(board).map(|rd| rd.filter_map(|e| Some(e.ok()?.path())).filter(|p| p.join(MANIFEST).exists()).collect()).unwrap_or_default();
    pulls.sort();
    for old in pulls.iter().take(pulls.len().saturating_sub(BACKUPS_KEPT)) {
        let _ = std::fs::remove_dir_all(old);
    }
}

fn wipe(kinds: &[Kind], serial: &str, this_half: bool, progress: &mut dyn FnMut(&str)) -> Result<Value, String> {
    {
        let mut fw = FirmwareClient::with_link(open(kinds, serial)?);
        let this = connected_half(&mut fw)?;
        let needs = if this_half { WIPE_VERSION } else { WIPE_BOTH_VERSION };
        if this.version < needs {
            return Err(format!("the {} half runs {}, and the factory wipe{} needs {}.{}.{}", this.side(), this.version_string(), if this_half { "" } else { " of both halves" }, needs[0], needs[1], needs[2]));
        }
        progress(if this_half { "wiping this half" } else { "wiping both halves" });
        fw.factory_wipe(!this_half)?;
    } // the handle is dropped before the reset

    progress("waiting for the board to come back");
    let start = Instant::now();
    std::thread::sleep(RESET_WAIT);
    let (mut fw, this) = loop {
        if start.elapsed() >= BACK_TIMEOUT {
            return Err(format!("the board didn't come back within {} s of the wipe", BACK_TIMEOUT.as_secs()));
        }
        if let Ok(link) = open(kinds, serial) {
            let mut fw = FirmwareClient::with_link(link);
            if let Some(i) = fw.info(0).filter(|i| i.known) {
                break (fw, i);
            }
        }
        std::thread::sleep(Duration::from_millis(500));
    };
    if this.wipe_failed {
        return Err(format!("the {} half says its wipe failed", this.side()));
    }
    if !this.wiped {
        return Err(format!("the {} half came back without saying it wiped", this.side()));
    }
    if this_half {
        return Ok(json!({"wiped": [this.side()], "back_after_ms": start.elapsed().as_millis() as u64}));
    }
    progress("waiting for the other half");
    let other_start = Instant::now();
    let other = loop {
        if let Some(o) = fw.info(1).filter(|o| o.known) {
            break o;
        }
        if other_start.elapsed() >= OTHER_TIMEOUT {
            return Err(format!("the other half didn't answer within {} s of the wipe", OTHER_TIMEOUT.as_secs()));
        }
        std::thread::sleep(Duration::from_millis(500));
    };
    if other.wipe_failed || !other.wiped {
        return Err(format!("the {} half {}", other.side(), if other.wipe_failed { "says its wipe failed" } else { "came back without saying it wiped" }));
    }
    Ok(json!({"wiped": [this.side(), other.side()], "back_after_ms": start.elapsed().as_millis() as u64}))
}

fn push_files(kinds: &[Kind], dir: &Path, serial: &str, rel: &str, progress: &mut dyn FnMut(&str)) -> Result<Value, String> {
    let folder = backup_folder(dir, rel)?;
    let manifest: Value = std::fs::read(folder.join(MANIFEST)).ok().and_then(|d| serde_json::from_slice(&d).ok()).ok_or_else(|| format!("no readable {rel}/{MANIFEST}"))?;
    if manifest["format"].as_u64() != Some(MANIFEST_FORMAT) {
        return Err(format!("{rel}/{MANIFEST} is format {}, not {MANIFEST_FORMAT}", manifest["format"]));
    }
    let entries = manifest["files"].as_array().cloned().unwrap_or_default();
    // every file read and checked before anything is written
    let mut planned = vec![];
    for f in &entries {
        let (name, stored) = (f["name"].as_str().unwrap_or(""), f["stored"].as_str().unwrap_or(""));
        if name.is_empty() || stored.is_empty() || stored.contains('/') {
            return Err(format!("{rel}/{MANIFEST} has a file without a name"));
        }
        let data = std::fs::read(folder.join("files").join(stored)).map_err(|e| format!("{rel}: {name}: {e}"))?;
        if f["crc"].as_u64() != Some(crc32(&data) as u64) {
            return Err(format!("{rel}: {name} doesn't match its checksum"));
        }
        planned.push((name.to_string(), data, f["mtime"].as_u64().unwrap_or(0) as u32, f["writer"].as_str().unwrap_or("").to_string()));
    }

    let mut files = FileClient::with_link(open(kinds, serial)?);
    progress("waiting for the board's files");
    let start = Instant::now();
    loop {
        match files.info() {
            Ok(i) if i.state == STATE_READY || i.state == STATE_STRESSING => break,
            _ if start.elapsed() >= STORAGE_TIMEOUT => return Err(format!("the board's file system wasn't ready within {} s", STORAGE_TIMEOUT.as_secs())),
            _ => std::thread::sleep(Duration::from_millis(500)),
        }
    }
    for (name, data, mtime, writer) in &planned {
        progress(&format!("writing {name}"));
        files.put(name, data, *mtime, writer, &mut |_| true).map_err(|e| format!("writing {name}: {e}"))?;
        let meta = files.meta(name).map_err(files_err)?.ok_or_else(|| format!("{name} wasn't there after it was written"))?;
        if meta.crc != crc32(data) {
            return Err(format!("{name} read back with the wrong checksum"));
        }
    }
    let from = manifest["serial"].as_str().unwrap_or("");
    tracing::info!("bootloader: put {} files from {rel} back on {serial}{}", planned.len(), if from.eq_ignore_ascii_case(serial) { String::new() } else { format!(" (taken from {from})") });
    Ok(json!({"pushed": planned.len(), "from": from}))
}

fn write_settings(kinds: &[Kind], serial: &str, request: &Value) -> Result<Value, String> {
    let planned = parse_writes(&request["writes"])?;
    let mut fw = FirmwareClient::with_link(open(kinds, serial)?);
    let this = connected_half(&mut fw)?;
    let back = fw.write_checked(this.settings_size, &planned)?;
    if request["then_reboot"].as_bool() == Some(true) {
        fw.reboot()?;
    }
    Ok(json!({"side": this.side(), "settings": crate::firmware::hex(&back)}))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run(serials: &[&str], live: bool) -> Run {
        Run { serials: serials.iter().map(|s| s.to_string()).collect(), live_board: live }
    }

    #[test]
    fn a_fresh_run_file_is_read() {
        let now = SystemTime::now();
        let data = br#"{"serials": ["4c004200aa", " "], "live_board": true}"#;
        assert_eq!(parse_run(data, now, now), Some(run(&["4C004200AA"], true)));
        assert_eq!(parse_run(data, now - Duration::from_secs(31), now), None);
        assert_eq!(parse_run(data, now + Duration::from_secs(60), now), Some(run(&["4C004200AA"], true)));
        assert_eq!(parse_run(br#"{"serials": []}"#, now, now), None);
        assert_eq!(parse_run(b"not json", now, now), None);
    }

    #[test]
    fn only_the_runs_boards_and_never_the_live_one_by_accident() {
        let live = vec!["LIVE".to_string()];
        assert!(refuse("BENCH", None, &live, false).is_some());
        assert!(refuse("OTHER", Some(&run(&["BENCH"], false)), &live, false).is_some());
        assert_eq!(refuse("bench", Some(&run(&["BENCH"], false)), &live, false), None);
        assert!(refuse("LIVE", Some(&run(&["LIVE"], false)), &live, true).is_some());
        assert!(refuse("LIVE", Some(&run(&["LIVE"], true)), &live, false).is_some());
        assert_eq!(refuse("LIVE", Some(&run(&["LIVE"], true)), &live, true), None);
    }

    #[test]
    fn stored_names_stay_in_the_folder() {
        assert_eq!(stored_name(3, "layers.json"), "03-layers.json");
        assert_eq!(stored_name(12, "../x/y"), "12-_x_y");
    }

    #[test]
    fn backups_come_only_from_the_backup_folder() {
        let dir = Path::new("/cfg");
        assert_eq!(backup_folder(dir, "bootloader-backups/4C00/20261222-150000"), Ok(PathBuf::from("/cfg/bootloader-backups/4C00/20261222-150000")));
        assert!(backup_folder(dir, "bootloader-backups/../sync").is_err());
        assert!(backup_folder(dir, "/etc").is_err());
        assert!(backup_folder(dir, "sync/base").is_err());
    }
}
