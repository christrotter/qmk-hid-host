// Keeps this Mac's host files and the keyboard's copies in step (keyboard files phase 4a; the design is the firmware's
// keyboard-files.md, "Host"). The keyboard keeps the files on its SPI flash, so they travel with it to another Mac.
//
// On connect, each file is compared three ways: this Mac's copy, the keyboard's, and the base (both sides' copy at this
// Mac's last sync). Whichever side changed wins; if both did, profiles.json merges per profile and the history file
// combines, and anything left over waits for the user (sync-status.json / sync-decision.json, shown by the menu-bar
// app). Between connects, a file that changed here is backed up DEBOUNCE after its last change.
//
// Runs on its own thread. Each request waits for its reply, so only one file packet is ever queued, and an app
// profile push waits behind at most one of them.

mod client;
pub mod merge;
mod store;

use std::cell::RefCell;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::mpsc;
use std::time::{Duration, Instant};

use tokio::sync::broadcast;

use crate::providers::_base::Provider;
use client::{Client, Error, Meta};
use crate::layers::{self, KeyboardLayers, LayersClient, KEYBOARD_FILE, OVERLAY_FILE, STATUS_FILE};
use crate::firmware::FirmwareSync;
use crate::profiles::CustomKeycodes;
use merge::{decide, merge_history, merge_overlay, merge_profiles, resolve_overlay, resolve_profiles, Action, Conflict};
use store::{ConflictView, Decision, Progress, PullInfo, Status, Store};

pub use client::{crc32, FILES_TYPE};
// for firmware.rs, which writes its status and backups the same way
pub(crate) use store::write_atomic as write_file;

pub(crate) fn now() -> String {
    Store::now()
}

// the host files that travel with the keyboard. Not the ones rebuilt from the keyboard or the apps
// (keyboard-keycodes.json, shortcuts-cache.json, layers-status.json), wled-sleep.json (state of this Mac's WLED), or
// backups. layers.bin is built from layers-overlay.json for the keyboard (layers_task), not synced
const FILES: &[&str] = &["profiles.json", "profiles-history.json", "qmk-hid-host.json", OVERLAY_FILE];
const PROFILES: &str = "profiles.json";
const HISTORY: &str = "profiles-history.json";
const HISTORY_LIMIT: usize = 5; // versions per profile; the menu-bar app's ProfileHistory.limit matches
const WHOLE_FILE: &str = "(whole file)";

const TICK: Duration = Duration::from_millis(500); // how often the files are checked for changes
// a changed file is backed up this long after its last change. the menu-bar app writes profiles.json and its history
// within milliseconds of each other, so they still go in one sync
const DEBOUNCE: Duration = Duration::from_millis(1500);
// after no reply or an error, the next try waits RETRY_FIRST, doubling with each failure in a row up to RETRY_MAX. a
// keyboard that's briefly busy or still mounting after a replug is tried again in a second; one that keeps failing (an
// older firmware that never answers, a failing chip) isn't asked, or written to, every second
const RETRY_FIRST: Duration = Duration::from_secs(1);
const RETRY_MAX: Duration = Duration::from_secs(30);
// packets between checks, mid-push, that this Mac's copy hasn't changed again; a changed one drops the push (each check
// reads and checksums the file, a few KB)
const RECHECK_EVERY: usize = 10;
// how often a transfer's progress is written to sync-status.json, which the App Profiles editor reads after a save
const PROGRESS_EVERY: Duration = Duration::from_millis(150);
// how often the keyboard is asked how its layers overlay is doing, for layers-status.json; and how long after a failed
// build or push of layers.bin it's tried again
const LAYERS_INFO_EVERY: Duration = Duration::from_secs(5);
const LAYERS_RETRY: Duration = Duration::from_secs(5);

enum Event {
    Connected,
    Disconnected,
}

pub struct SyncProvider {
    events: mpsc::Sender<Event>,
}

impl SyncProvider {
    pub fn new(host_to_device: broadcast::Sender<Vec<u8>>, _device_to_host: broadcast::Sender<Vec<u8>>, config_dir: PathBuf) -> Box<dyn Provider> {
        let (events, rx) = mpsc::channel();
        let layers = LayersSync::new(host_to_device.clone());
        let firmware = FirmwareSync::new(host_to_device.clone(), config_dir.clone());
        std::thread::spawn(move || Worker::new(Client::new(host_to_device), Store::open(config_dir), layers, firmware).run(rx));
        Box::new(SyncProvider { events })
    }
}

impl Provider for SyncProvider {
    // providers restart whenever a device connects; the worker itself keeps running
    fn start(&self) {
        let _ = self.events.send(Event::Connected);
    }
    fn stop(&self) {
        let _ = self.events.send(Event::Disconnected);
    }
}

// one file's part of a sync, decided before anything moves
struct Plan {
    file: &'static str,
    local: Option<Vec<u8>>,
    meta: Option<Meta>,
    action: Action,
}

// a merge waiting for the user
struct Pending {
    file: String,
    local_crc: u32,         // this Mac's copy when the merge was worked out; if it changes, the merge starts again
    merged: serde_json::Value, // profiles.json only: the merge with this Mac's side in each conflict
    conflicts: Vec<Conflict>,
    keyboard: Vec<u8>,
    keyboard_meta: Meta,
}

// the layers overlay's side of the worker: what the keyboard said about its layers on this connect, and what was last
// built and pushed from layers-overlay.json
struct LayersSync {
    client: LayersClient,
    host_to_device: broadcast::Sender<Vec<u8>>,
    generation: u16,
    asked: bool,                        // the keyboard was asked about its layers since it connected
    keyboard: Option<(KeyboardLayers, CustomKeycodes)>, // None: it didn't answer (firmware older than 5.11.0)
    built: Option<Option<u32>>,         // layers-overlay.json's checksum (None: no file) when layers.bin was last made from it
    built_entries: usize,
    errors: Vec<String>,
    info_at: Option<Instant>,
    retry_at: Option<Instant>,
    status: Option<serde_json::Value>,  // what layers-status.json says, without its time
    resent: Option<u32>,                // the build sent again because the keyboard said its copy was damaged, once per build
    resend: bool,                       // send the next build even if the keyboard's checksum matches it
}

impl LayersSync {
    fn new(host_to_device: broadcast::Sender<Vec<u8>>) -> Self {
        let seed = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.subsec_nanos()).unwrap_or(0);
        LayersSync {
            client: LayersClient::new(host_to_device.clone()),
            host_to_device,
            generation: (seed >> 8) as u16,
            asked: false,
            keyboard: None,
            built: None,
            built_entries: 0,
            errors: vec![],
            info_at: None,
            retry_at: None,
            status: None,
            resent: None,
            resend: false,
        }
    }

    // a keyboard disconnected: the next one is asked again, and gets layers.bin built for it
    fn reset(&mut self) {
        self.asked = false;
        self.keyboard = None;
        self.built = None;
        self.info_at = None;
        self.retry_at = None;
    }
}

struct Worker {
    client: Client,
    layers: LayersSync,
    firmware: FirmwareSync,
    store: Store,
    connected: bool,
    check_all: bool,             // compare every file at the next chance (after a connect)
    retry_at: Option<Instant>,   // after a failure, nothing is tried before this
    retry_wait: Duration,        // the wait after the next failure
    seen: HashMap<String, (Option<u32>, Instant)>, // each file's checksum and when it was first seen that way
    pending: Option<Pending>,
    last_pull: Option<PullInfo>,
    pass: Option<Progress>,                 // while a pass moves files: bytes moved by its finished transfers, and in all
    last_status: RefCell<(String, String)>, // written again without the progress when the pass ends
}

// writes a transfer's progress into the status every PROGRESS_EVERY; offset is how far the transfer has got
fn progress_reporter(store: &Store, mut status: Status, pass: Option<Progress>) -> impl FnMut(usize) + '_ {
    let mut last: Option<Instant> = None;
    move |offset| {
        let Some(pass) = pass else { return };
        if last.is_some_and(|t| t.elapsed() < PROGRESS_EVERY) {
            return;
        }
        last = Some(Instant::now());
        status.progress = Some(Progress { done: (pass.done + offset as u64).min(pass.total), total: pass.total });
        store.write_status(&status);
    }
}

fn file_mtime(path: &std::path::Path) -> u32 {
    std::fs::metadata(path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as u32)
        .unwrap_or(0)
}

// when a file changed, from its mtime: a save made during a sync is only noticed once it ends, and is already old by
// then, so it shouldn't wait the whole DEBOUNCE again
fn changed_at(path: &std::path::Path, now: Instant) -> Instant {
    let age = std::fs::metadata(path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| std::time::SystemTime::now().duration_since(t).ok())
        .unwrap_or(Duration::ZERO);
    now.checked_sub(age).unwrap_or(now)
}

fn pretty(value: &serde_json::Value) -> Vec<u8> {
    serde_json::to_vec_pretty(value).unwrap_or_default()
}

impl Worker {
    fn new(client: Client, store: Store, layers: LayersSync, firmware: FirmwareSync) -> Self {
        Worker {
            client,
            layers,
            firmware,
            store,
            connected: false,
            check_all: false,
            retry_at: None,
            retry_wait: RETRY_FIRST,
            seen: HashMap::new(),
            pending: None,
            last_pull: None,
            pass: None,
            last_status: RefCell::new((String::new(), String::new())),
        }
    }

    fn status(&self, state: &str, detail: String) {
        *self.last_status.borrow_mut() = (state.to_string(), detail.clone());
        self.store.write_status(&self.status_value(state, detail));
    }

    fn status_value(&self, state: &str, detail: String) -> Status {
        let conflicts = self.pending.as_ref().map(|p| self.conflict_views(p)).unwrap_or_default();
        let state = if conflicts.is_empty() { state } else { "conflict" };
        Status { state: state.to_string(), detail, conflicts, last_pull: self.last_pull.clone(), progress: self.pass, ..Default::default() }
    }

    // a transfer finished: its bytes count towards the pass
    fn moved(&mut self, bytes: usize) {
        if let Some(pass) = &mut self.pass {
            pass.done = (pass.done + bytes as u64).min(pass.total);
        }
    }

    fn conflict_views(&self, p: &Pending) -> Vec<ConflictView> {
        let text = |v: &Option<serde_json::Value>| v.as_ref().and_then(|v| serde_json::to_string_pretty(v).ok()).unwrap_or_default();
        p.conflicts
            .iter()
            .map(|c| {
                // a whole-file conflict shows both files as they are
                let (local, keyboard) = if c.name == WHOLE_FILE {
                    let local = self.store.read_local(&p.file).unwrap_or_default();
                    (String::from_utf8_lossy(&local).into_owned(), String::from_utf8_lossy(&p.keyboard).into_owned())
                } else {
                    (text(&c.local), text(&c.keyboard))
                };
                ConflictView {
                    file: p.file.clone(),
                    name: c.name.clone(),
                    keyboard_writer: p.keyboard_meta.writer.clone(),
                    keyboard_mtime: p.keyboard_meta.mtime,
                    local,
                    keyboard,
                }
            })
            .collect()
    }

    fn pulled(&mut self, file: &str, from: &str) {
        self.last_pull = Some(PullInfo { file: file.to_string(), from: from.to_string(), at: Store::now() });
        self.status("pulled", format!("{file} from {from}"));
    }

    fn run(mut self, rx: mpsc::Receiver<Event>) {
        self.status("idle", "waiting for the keyboard".to_string());
        loop {
            match rx.recv_timeout(TICK) {
                Ok(Event::Connected) => {
                    self.connected = true;
                    self.check_all = true;
                    self.retry_at = None;
                    self.retry_wait = RETRY_FIRST;
                }
                Ok(Event::Disconnected) => {
                    self.connected = false;
                    self.layers.reset();
                    self.firmware.reset();
                    self.write_layers_status(None);
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Err(mpsc::RecvTimeoutError::Disconnected) => return,
            }
            self.tick();
        }
    }

    fn tick(&mut self) {
        let now = Instant::now();
        // note when each file last changed here, for the debounce
        for file in FILES {
            let crc = self.store.read_local(file).map(|d| crc32(&d));
            let entry = self.seen.entry(file.to_string()).or_insert((crc, now));
            if entry.0 != crc {
                *entry = (crc, changed_at(&self.store.local_path(file), now));
            }
        }
        // Sync Now: every file compared now, even while waiting after a failure
        if self.store.take_sync_request() {
            if self.connected {
                tracing::info!("sync: sync now requested");
                self.check_all = true;
                self.retry_at = None;
                self.retry_wait = RETRY_FIRST;
                self.status("syncing", "checking every file with the keyboard".to_string());
            } else {
                self.status("offline", "no keyboard connected".to_string());
            }
        }
        // Build & Flash (firmware.rs): between passes, so its requests never land mid-sync, and before the wait after a
        // failed one, so a flash isn't held up by a sync that keeps failing
        self.firmware.task(self.connected, now);
        if !self.connected || self.retry_at.is_some_and(|t| now < t) {
            return;
        }
        // every connected device answered _IDENT and none keeps files (the pedals alone): nothing to sync with (ident.rs)
        if let crate::ident::Support::Missing(why) = crate::ident::IDENTS.support(crate::ident::FILES) {
            if *self.last_status.borrow() != ("no-storage".to_string(), why.clone()) {
                tracing::info!("sync: {why}");
                self.status("no-storage", why);
            }
            return;
        }
        let result = self.work(now);
        match result {
            Ok(()) => {
                self.retry_at = None;
                self.retry_wait = RETRY_FIRST;
                // after the files, so a layers-overlay.json just pulled from the keyboard is what gets built
                self.layers_task(now);
            }
            // not a failure: the next pass, once the new save has settled, syncs the latest under a new SYNC_BEGIN
            Err(Error::Superseded) => {
                self.retry_at = None;
                self.retry_wait = RETRY_FIRST;
                tracing::info!("sync: a file changed again mid-sync; starting over with the latest");
                self.status("syncing", "changed again, starting over".to_string());
            }
            Err(e) => {
                let state = match &e {
                    Error::NoReply => "offline",
                    Error::Status(5, _) => "no-storage",
                    _ => "error",
                };
                tracing::warn!("sync: {e}; trying again in {}s", self.retry_wait.as_secs());
                self.status(state, e.to_string());
                self.retry_at = Some(now + self.retry_wait);
                self.retry_wait = (self.retry_wait * 2).min(RETRY_MAX);
            }
        }
    }

    fn work(&mut self, now: Instant) -> Result<(), Error> {
        if let Some(decision) = self.store.take_decision() {
            self.apply_decision(decision)?;
        }
        let due: Vec<&str> = FILES
            .iter()
            .copied()
            .filter(|f| {
                let (crc, since) = self.seen.get(*f).cloned().unwrap_or((None, now));
                // waiting for the user, unless this Mac's copy changed since (which starts the merge again)
                if let Some(p) = self.pending.as_ref().filter(|p| p.file == *f) {
                    return crc != Some(p.local_crc) && now.duration_since(since) >= DEBOUNCE;
                }
                if self.check_all {
                    return true;
                }
                // changed here since the last sync, and left alone for DEBOUNCE
                let synced = self.store.state.files.get(*f).map(|s| s.crc);
                crc.is_some() && crc != synced && now.duration_since(since) >= DEBOUNCE
            })
            .collect();
        if due.is_empty() {
            return Ok(());
        }
        let info = self.client.info()?;
        if info.state != client::STATE_READY && info.state != client::STATE_STRESSING {
            // mounting or testing just after boot (try again next tick), or failed
            if info.state == 5 {
                return Err(Error::Status(5, "the keyboard's file system failed; see its config page".to_string()));
            }
            return Ok(());
        }
        // decide every file first, so the keyboard can be told up front how much is about to move: its fins show the
        // whole sync as one progress bar
        let mut plans = Vec::new();
        for file in due {
            if self.pending.as_ref().is_some_and(|p| p.file == file) {
                self.pending = None; // this Mac's copy changed since: work the merge out again
            }
            plans.push(self.plan(file)?);
        }
        let push: usize = plans.iter().filter(|p| matches!(p.action, Action::Push | Action::Merge)).map(|p| p.local.as_ref().map_or(0, |l| l.len())).sum();
        let pull: usize = plans.iter().filter(|p| matches!(p.action, Action::Pull | Action::Merge)).map(|p| p.meta.as_ref().map_or(0, |m| m.size as usize)).sum();
        let moving = push + pull > 0;
        if moving {
            self.client.sync_begin(push as u32, pull as u32);
            self.pass = Some(Progress { done: 0, total: (push + pull) as u64 });
        }
        let mut result = Ok(());
        for plan in plans {
            result = self.sync_file(plan);
            if result.is_err() {
                break;
            }
        }
        if moving {
            self.pass = None;
            if result.is_ok() {
                // the last status said how the last file went, with the pass's progress; the pass is over
                let (state, detail) = self.last_status.borrow().clone();
                self.status(&state, detail);
            }
            self.end_sync(&result);
        }
        result?;
        self.check_all = false;
        tracing::debug!("sync: keyboard {} of {} KB used", info.used_kb, info.total_kb);
        Ok(())
    }

    // a dropped sync gets no SYNC_END: the next pass's SYNC_BEGIN restarts the fins' bar, rather than them showing it
    // done or failed. (should the next pass take more than 10 s to start, the keyboard counts it as failed)
    fn end_sync(&mut self, result: &Result<(), Error>) {
        if !matches!(result, Err(Error::Superseded)) {
            self.client.sync_end(result.is_ok());
        }
    }

    // this Mac's copy changed since the plan was made from it, so pushing, pulling or merging now would use or
    // overwrite an out-of-date copy
    fn stale(&self, file: &str, planned: Option<u32>) -> Result<(), Error> {
        if self.store.read_local(file).as_deref().map(crc32) != planned {
            return Err(Error::Superseded);
        }
        Ok(())
    }

    // what syncing one file will do, from this Mac's copy, the keyboard's checksum and the base
    fn plan(&mut self, file: &'static str) -> Result<Plan, Error> {
        let local = self.store.read_local(file);
        let local_crc = local.as_deref().map(crc32);
        let meta = self.client.meta(file)?;
        let base = self.store.state.files.get(file).map(|s| s.crc);
        let action = decide(local_crc, meta.as_ref().map(|m| m.crc), base);
        Ok(Plan { file, local, meta, action })
    }

    fn sync_file(&mut self, plan: Plan) -> Result<(), Error> {
        let Plan { file, local, meta, action } = plan;
        let local_crc = local.as_deref().map(crc32);
        let base = self.store.state.files.get(file).map(|s| s.crc);
        match action {
            Action::Nothing => {}
            Action::InSync => {
                let (local, meta) = (local.unwrap(), meta.unwrap());
                if base != local_crc {
                    self.store.set_synced(file, &local, meta.crc, meta.generation);
                }
                self.status("synced", format!("{file} is up to date"));
            }
            Action::Push => {
                self.stale(file, local_crc)?;
                self.push(file, &local.unwrap())?
            }
            Action::Pull => {
                let meta = meta.unwrap();
                let data = {
                    let status = self.status_value("syncing", format!("{file} from the keyboard"));
                    let mut report = progress_reporter(&self.store, status, self.pass);
                    self.client.get(file, &meta, &mut report)?
                };
                self.moved(data.len());
                self.stale(file, local_crc)?;
                self.store.replace_local(file, &data, "pull").map_err(|e| Error::Status(4, format!("couldn't write {file}: {e}")))?;
                self.store.set_synced(file, &data, meta.crc, meta.generation);
                tracing::info!("sync: pulled {file} from the keyboard (written by {})", meta.writer);
                if file == "qmk-hid-host.json" {
                    tracing::info!("sync: restart the host to use the pulled qmk-hid-host.json");
                }
                self.pulled(file, &meta.writer);
            }
            Action::Merge => {
                let meta = meta.unwrap();
                let keyboard = {
                    let status = self.status_value("syncing", format!("{file} from the keyboard"));
                    let mut report = progress_reporter(&self.store, status, self.pass);
                    self.client.get(file, &meta, &mut report)?
                };
                self.moved(keyboard.len());
                self.stale(file, local_crc)?;
                self.merge(file, local.unwrap(), keyboard, meta)?;
            }
        }
        Ok(())
    }

    fn push(&mut self, file: &str, data: &[u8]) -> Result<(), Error> {
        self.status("syncing", format!("{file} to the keyboard"));
        let mtime = file_mtime(&self.store.local_path(file));
        let machine = self.store.state.machine.clone();
        // drop the push if this Mac's copy changes under it: what's being sent is already out of date
        let (path, want) = (self.store.local_path(file), crc32(data));
        let generation = {
            let mut packets = 0usize;
            let mut report = progress_reporter(&self.store, self.status_value("syncing", format!("{file} to the keyboard")), self.pass);
            let mut unchanged = |offset: usize| {
                report(offset);
                packets += 1;
                packets % RECHECK_EVERY != 0 || std::fs::read(&path).ok().map(|d| crc32(&d)) == Some(want)
            };
            self.client.put(file, data, mtime, &machine, &mut unchanged)?
        };
        self.moved(data.len());
        self.store.set_synced(file, data, crc32(data), generation);
        tracing::info!("sync: backed up {file} to the keyboard ({} bytes, generation {generation})", data.len());
        self.status("synced", format!("{file} backed up"));
        Ok(())
    }

    // both sides changed: merge what can be, push the result, and hold any conflicts for the user
    fn merge(&mut self, file: &str, local: Vec<u8>, keyboard: Vec<u8>, meta: Meta) -> Result<(), Error> {
        let parse = |d: &[u8]| serde_json::from_slice::<serde_json::Value>(d).ok();
        let base = self.store.read_base(file).and_then(|d| parse(&d));
        let local_crc = crc32(&local);
        let (l, k) = (parse(&local), parse(&keyboard));

        let (merged, conflicts) = match (file, l, k) {
            (PROFILES, Some(l), Some(k)) => {
                let m = merge_profiles(base.as_ref(), &l, &k);
                (m.value, m.conflicts)
            }
            (HISTORY, Some(l), Some(k)) => (merge_history(base.as_ref(), &l, &k, HISTORY_LIMIT), vec![]),
            (OVERLAY_FILE, Some(l), Some(k)) => {
                let m = merge_overlay(base.as_ref(), &l, &k);
                (m.value, m.conflicts)
            }
            // qmk-hid-host.json, or something that isn't json: one side or the other, whole
            _ => (serde_json::Value::Null, vec![Conflict { name: WHOLE_FILE.to_string(), local: None, keyboard: None }]),
        };
        if conflicts.is_empty() {
            return self.finish_merge(file, &pretty(&merged));
        }
        tracing::info!("sync: {file} changed here and on {}; {} to decide", meta.writer, conflicts.iter().map(|c| c.name.as_str()).collect::<Vec<_>>().join(", "));
        self.pending = Some(Pending { file: file.to_string(), local_crc, merged, conflicts, keyboard, keyboard_meta: meta });
        self.status("conflict", format!("{file} changed here and on another Mac"));
        Ok(())
    }

    fn finish_merge(&mut self, file: &str, data: &[u8]) -> Result<(), Error> {
        self.store.replace_local(file, data, "merge").map_err(|e| Error::Status(4, format!("couldn't write {file}: {e}")))?;
        // what was just written is now this Mac's copy; don't take it for a fresh edit
        self.seen.insert(file.to_string(), (Some(crc32(data)), Instant::now()));
        self.push(file, data)
    }

    fn apply_decision(&mut self, decision: Decision) -> Result<(), Error> {
        let Some(p) = self.pending.take() else {
            tracing::warn!("sync: a decision for {} arrived, but nothing is waiting for one", decision.file);
            return Ok(());
        };
        if p.file != decision.file {
            tracing::warn!("sync: a decision for {} arrived, but {} is the one waiting", decision.file, p.file);
            self.pending = Some(p);
            return Ok(());
        }
        let keep = |name: &str| decision.keep_keyboard.iter().any(|n| n == name);
        if p.conflicts.iter().any(|c| c.name == WHOLE_FILE) {
            if keep(WHOLE_FILE) {
                self.store.replace_local(&p.file, &p.keyboard, "decision").map_err(|e| Error::Status(4, e.to_string()))?;
                self.store.set_synced(&p.file, &p.keyboard, p.keyboard_meta.crc, p.keyboard_meta.generation);
                self.seen.insert(p.file.clone(), (Some(p.keyboard_meta.crc), Instant::now()));
                self.pulled(&p.file, &p.keyboard_meta.writer);
                return Ok(());
            }
            let local = self.store.read_local(&p.file).unwrap_or_default();
            self.client.sync_begin(local.len() as u32, 0);
            let result = self.push(&p.file, &local);
            self.end_sync(&result);
            return result;
        }
        let mut merged = p.merged.clone();
        if p.file == OVERLAY_FILE {
            resolve_overlay(&mut merged, &p.conflicts, &keep);
        } else {
            resolve_profiles(&mut merged, &p.conflicts, &keep);
        }
        let merged = pretty(&merged);
        self.client.sync_begin(merged.len() as u32, 0);
        let result = self.finish_merge(&p.file, &merged);
        self.end_sync(&result);
        result
    }

    // the layers overlay: asks a newly connected keyboard about its layers, builds layers.bin from layers-overlay.json
    // whenever either changes and pushes it if the keyboard's differs, and keeps layers-status.json current for the
    // menu-bar app
    fn layers_task(&mut self, now: Instant) {
        if self.layers.retry_at.is_some_and(|t| now < t) {
            return;
        }
        if !self.layers.asked {
            self.layers.asked = true;
            // every connected device answered _IDENT and none has the overlay: don't ask (ident.rs)
            if let crate::ident::Support::Missing(why) = crate::ident::IDENTS.support(crate::ident::LAYERS) {
                tracing::info!("layers: {why}; no layers overlay");
                self.layers.keyboard = None;
                self.layers.built = None;
                self.write_layers_status(None);
                return;
            }
            let l = &mut self.layers;
            let info = l.client.info();
            let names = info.as_ref().and_then(|i| l.client.layers(i));
            let custom = names.as_ref().and_then(|_| crate::profiles::pusher::request_custom_keycodes(&l.host_to_device, &mut l.generation));
            match (names, custom) {
                (Some(names), Some(custom)) => {
                    tracing::info!("layers: the keyboard has layers {} (layout {:08x})", names.names.join(", "), names.layout_id);
                    l.keyboard = Some((names, custom));
                }
                _ => tracing::info!("layers: the keyboard didn't describe its layers (firmware older than 5.11.0?); no layers overlay"),
            }
            l.built = None;
        }
        let Some((keyboard, custom)) = self.layers.keyboard.clone() else {
            self.write_layers_status(None);
            return;
        };
        let local = self.store.read_local(OVERLAY_FILE);
        let local_crc = local.as_deref().map(crc32);
        if self.layers.built != Some(local_crc) {
            if let Err(e) = self.build_layers(local.as_deref(), &keyboard, &custom) {
                tracing::warn!("layers: {e}; trying again in {}s", LAYERS_RETRY.as_secs());
                self.layers.retry_at = Some(now + LAYERS_RETRY);
                return;
            }
            self.layers.built = Some(local_crc);
            self.layers.info_at = None; // ask how it went straight away
        }
        if self.layers.info_at.is_none_or(|t| now.duration_since(t) >= LAYERS_INFO_EVERY) {
            self.layers.info_at = Some(now);
            let info = self.layers.client.info();
            if info.as_ref().is_some_and(|i| i.layout_id != keyboard.layout_id) {
                self.layers.reset(); // reflashed without a replug: ask again and rebuild
                return;
            }
            // the keyboard couldn't read its copy, though it has the right checksum: write it again, once per build
            if info.as_ref().is_some_and(|i| i.status == layers::STATUS_DAMAGED) && self.layers.resent != local_crc {
                tracing::warn!("layers: the keyboard couldn't read its {KEYBOARD_FILE}; sending it again");
                self.layers.resent = local_crc;
                self.layers.resend = true;
                self.layers.built = None;
            }
            self.write_layers_status(info.as_ref());
        }
    }

    // builds layers.bin and puts it on the keyboard if what it has differs; deletes it once layers-overlay.json is gone
    fn build_layers(&mut self, local: Option<&[u8]>, keyboard: &KeyboardLayers, custom: &CustomKeycodes) -> Result<(), Error> {
        let have = self.client.meta(KEYBOARD_FILE)?;
        let Some(local) = local else {
            self.layers.errors.clear();
            self.layers.built_entries = 0;
            if have.is_some() {
                self.client.delete(KEYBOARD_FILE)?;
                tracing::info!("layers: no {OVERLAY_FILE}; removed {KEYBOARD_FILE} from the keyboard");
            }
            return Ok(());
        };
        let overlay: layers::Overlay = serde_json::from_slice(local).map_err(|e| Error::Status(3, format!("{OVERLAY_FILE}: {e}")))?;
        let built = layers::compile(&overlay, keyboard, custom);
        for e in &built.errors {
            tracing::warn!("layers: left out {e}");
        }
        self.layers.errors = built.errors;
        self.layers.built_entries = built.entries;
        if !self.layers.resend && have.as_ref().is_some_and(|m| m.crc == crc32(&built.data) && m.size as usize == built.data.len()) {
            return Ok(());
        }
        self.layers.resend = false;
        let mtime = file_mtime(&self.store.local_path(OVERLAY_FILE));
        let machine = self.store.state.machine.clone();
        self.client.put(KEYBOARD_FILE, &built.data, mtime, &machine, &mut |_| true)?;
        tracing::info!("layers: put {KEYBOARD_FILE} on the keyboard ({} cells)", built.entries);
        Ok(())
    }

    // layers-status.json, for the menu-bar app: what the keyboard is doing with the overlay, and what was built for it.
    // written only when it changes
    fn write_layers_status(&mut self, info: Option<&layers::Info>) {
        let keyboard = match (&self.layers.keyboard, info) {
            (None, _) if self.connected => "unsupported",
            (None, _) | (_, None) => "offline",
            (Some(_), Some(i)) => layers::STATUS_NAMES.get(i.status as usize).copied().unwrap_or("unknown"),
        };
        let status = serde_json::json!({
            "keyboard": keyboard,
            "applied": info.map_or(0, |i| i.entries),
            "built": self.layers.built_entries,
            "errors": self.layers.errors,
            // the layers-overlay.json this is about (its mtime), so the app can tell a save the host hasn't seen yet
            "source_mtime": file_mtime(&self.store.local_path(OVERLAY_FILE)),
        });
        if self.layers.status.as_ref() == Some(&status) {
            return;
        }
        self.layers.status = Some(status.clone());
        let mut out = status;
        out["at"] = serde_json::Value::String(Store::now());
        if let Ok(json) = serde_json::to_vec_pretty(&out) {
            if let Err(e) = store::write_atomic(&self.store.local_path(STATUS_FILE), &json) {
                tracing::warn!("layers: couldn't write {STATUS_FILE}: {e}");
            }
        }
    }
}
