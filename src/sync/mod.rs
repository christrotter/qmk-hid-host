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

pub(crate) mod client;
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
use crate::layer_file::{self, HomeBase, Names, FACTORY_FILE, LAYERS_FILE, NAMES_FILE};
use crate::layers::{self, KeyboardLayers, LayersClient, KEYBOARD_FILE, OVERLAY_FILE, STATUS_FILE};
use crate::firmware::FirmwareSync;
use crate::pedal_layers::{self, PedalLayersClient};
use crate::profiles::CustomKeycodes;
use merge::{decide, merge_history, merge_layers, merge_overlay, merge_profiles, resolve_layers, resolve_overlay, resolve_profiles, Action, Conflict};
use serde_json::Value;
use store::{ConflictView, Decision, Incoming, Progress, PullInfo, Status, Store};

pub use client::{crc32, FILES_TYPE};
// for firmware.rs, which writes its status and backups the same way
pub(crate) use store::write_atomic as write_file;

pub(crate) fn now() -> String {
    Store::now()
}

// the host files that travel with the keyboard. Not the ones rebuilt from the keyboard or the apps
// (keyboard-keycodes.json, shortcuts-cache.json, layers-status.json), wled-sleep.json (state of this Mac's WLED), or
// backups. layers.bin is built for the keyboard (layers_task), not synced. layers.json is synced too, with a keyboard
// that has it (files()); layers-factory.json and layer-names.json are only pulled (pull_layer_names)
const FILES: &[&str] = &["profiles.json", "profiles-history.json", "qmk-hid-host.json", OVERLAY_FILE];
// the decision that takes the keyboard's newer layers.json into the repo at home base (store::Incoming)
const BRING_IN: &str = "(bring in)";
// the factory file this Mac had before the keyboard's last new one, the base of the factory merge
const PREVIOUS_FACTORY: &str = "layers-factory.previous.json";

// a keyboard with the layer file (firmware 5.18.0, _IDENT layers 3): layers.json is the source, layers.bin is built
// from every cell of it, and the overlay is moved into it (layers-on-keyboard.md). An older one keeps the overlay
fn layer_file_supported() -> bool {
    matches!(crate::ident::IDENTS.support(crate::ident::LAYERS), crate::ident::Support::Has(v) if v >= 3)
}

fn parse(data: &[u8]) -> Option<Value> {
    serde_json::from_slice(data).ok()
}
const PROFILES: &str = "profiles.json";
const HISTORY: &str = "profiles-history.json";
const HISTORY_LIMIT: usize = 5; // versions per profile; the menu-bar app's ProfileHistory.limit matches
const WHOLE_FILE: &str = "(whole file)";

const TICK: Duration = Duration::from_millis(500); // how often the files are checked for changes
// how often this Mac's layers.json is looked at (its mtime and size) for a save to send as a live edit (firmware 5.21.0;
// the firmware's live-layer-edits.md): the files still go on TICK and DEBOUNCE
const LIVE_TICK: Duration = Duration::from_millis(100);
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

// at home base, the keyboard's newer layers.json, waiting for Bring Them In
struct Held {
    local_crc: u32, // this Mac's copy when it was held; if it changes, the sync merges instead
    keyboard: Vec<u8>,
    meta: Meta,
    cells: Vec<String>,
    layers: Vec<String>,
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
    // with the layer file: what layers.bin was last built from (the keyboard's layers.json, layer-names.json and the
    // factory file, by checksum), and the build sent again because the keyboard lost or couldn't use it, once per build
    built_from: Option<(u32, u32, u32)>,
    resent_from: Option<(u32, u32, u32)>,
    sent_at: Option<Instant>, // when layers.bin was last sent: the keyboard's status isn't taken as lost until it's had time
    names_pulled: bool,     // the factory and names files were checked since the keyboard connected
    not_taken: Vec<String>, // the last factory merge's changes not taken, because the layer file had changed those cells
    pedals: PedalsSync,
    info: Option<layers::Info>, // the keyboard's last LAYERS_INFO, as layers-status.json last said
    live: LiveSync,
}

// live edits (firmware 5.21.0): a save's changed cells, sent the moment this Mac's layers.json changes, compared with
// the layers.json the keyboard shows (its layers.bin's, or the last live edit's)
#[derive(Default)]
struct LiveSync {
    stamp: Option<(std::time::SystemTime, u64)>, // layers.json's mtime and size when last looked at
    from: Option<(u32, Vec<[u8; 6]>)>,           // the layers.json the keyboard shows, by crc-32, as cells
    target: Option<u32>,                          // the last live edit's layers.json, until a layers.bin is built from it
    number: u8,                                   // the last batch's
    last: Option<Value>,                          // the last live edit, for layers-status.json
}

// the pedals' layer block (pedal_layers.rs): built from the pedal parts of the keyboard's layers.json, written when the
// pedals' differs. A build is keyed by what it's made from: the keyboard's layers.json and layer-names.json (by crc),
// the keyboard's layout id and the pedals'
type PedalsKey = (u32, u32, u32, u32);

// the pedals' own keycodes by name, in their numbers' order
fn pedal_keycode_names(keycodes: Option<&CustomKeycodes>) -> Vec<String> {
    let mut named: Vec<(&String, &u16)> = keycodes.map(|k| k.iter().collect()).unwrap_or_default();
    named.sort_by_key(|(_, v)| **v);
    named.into_iter().map(|(n, _)| n.clone()).collect()
}

struct PedalsSync {
    client: PedalLayersClient,
    keycodes: Option<(u32, CustomKeycodes)>, // the pedals' own keycodes, and the pedals' layout id they were asked under
    built_from: Option<PedalsKey>,
    block: Option<pedal_layers::Block>,
    errors: Vec<String>,
    sent_for: Option<PedalsKey>,   // the build last written
    resent_for: Option<PedalsKey>, // the build written again because the pedals didn't take it, once per build
    sent_at: Option<Instant>,
    status: Value, // layers-status.json's pedals
}

impl PedalsSync {
    fn new(host_to_device: broadcast::Sender<Vec<u8>>) -> Self {
        PedalsSync {
            client: PedalLayersClient::new(host_to_device),
            keycodes: None,
            built_from: None,
            block: None,
            errors: vec![],
            sent_for: None,
            resent_for: None,
            sent_at: None,
            status: serde_json::json!({"status": "offline"}),
        }
    }

    fn reset(&mut self) {
        self.keycodes = None;
        self.built_from = None;
        self.sent_for = None;
        self.status = serde_json::json!({"status": "offline"});
    }
}

impl LayersSync {
    fn new(host_to_device: broadcast::Sender<Vec<u8>>) -> Self {
        let seed = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.subsec_nanos()).unwrap_or(0);
        let pedals = PedalsSync::new(host_to_device.clone());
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
            built_from: None,
            resent_from: None,
            sent_at: None,
            names_pulled: false,
            not_taken: vec![],
            pedals,
            info: None,
            live: LiveSync { number: (seed >> 3) as u8, ..Default::default() },
        }
    }

    // a keyboard disconnected: the next one is asked again, and gets layers.bin built for it
    fn reset(&mut self) {
        self.asked = false;
        self.keyboard = None;
        self.built = None;
        self.info_at = None;
        self.retry_at = None;
        self.built_from = None;
        self.names_pulled = false;
        self.pedals.reset();
        self.live.from = None; // a keyboard's live edits are gone with its power
        self.live.target = None;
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
    held: Option<Held>,
    home: HomeBase,
    recheck: bool, // compare every file again after this pass (this Mac stopped being the home base mid-pass)
    last_pull: Option<PullInfo>,
    paused: bool, // a flash run is on: no file sync, layers or pedal block until it's over (issue 48)
    // while paused: the keyboard's files have answered since it connected (issue 51). The app's run waits for it before
    // flash-other.swift stages the other half's image, since the usb half mounts its storage 3-8 s after it enumerates
    files_ready: bool,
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

// a merged file as it's written: layers.json as gen-layers.py lays it out, so the repo's diff is the cells that changed
fn encode(file: &str, value: &Value) -> Vec<u8> {
    if file == LAYERS_FILE {
        layer_file::format(value)
    } else {
        pretty(value)
    }
}

impl Worker {
    fn new(client: Client, mut store: Store, layers: LayersSync, firmware: FirmwareSync) -> Self {
        let home = HomeBase::read(store.dir());
        store.set_local_path(LAYERS_FILE, home.layers_path(store.dir()));
        tracing::info!("layers: this Mac is {}; its layers.json is {}", if home.home { "the home base" } else { "away" }, store.local_path(LAYERS_FILE).display());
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
            held: None,
            home,
            recheck: false,
            last_pull: None,
            paused: false,
            files_ready: false,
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
        let incoming = self.held.as_ref().map(|h| Incoming {
            file: LAYERS_FILE.to_string(),
            writer: h.meta.writer.clone(),
            mtime: h.meta.mtime,
            cells: h.cells.clone(),
            layers: h.layers.clone(),
        });
        Status { state: state.to_string(), detail, conflicts, last_pull: self.last_pull.clone(), progress: self.pass, incoming, ..Default::default() }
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
        let mut ticked: Option<Instant> = None;
        loop {
            let event = rx.recv_timeout(LIVE_TICK);
            // a save shown on the keyboard before anything else this pass, the file sync after its DEBOUNCE
            self.live_task();
            if matches!(event, Err(mpsc::RecvTimeoutError::Timeout)) && ticked.is_some_and(|t| t.elapsed() < TICK) {
                continue;
            }
            ticked = Some(Instant::now());
            match event {
                Ok(Event::Connected) => {
                    self.connected = true;
                    self.pick_board();
                    self.files_ready = false;
                    self.check_all = true;
                    self.held = None; // asked again: the keyboard may have changed while it was away
                    self.retry_at = None;
                    self.retry_wait = RETRY_FIRST;
                }
                Ok(Event::Disconnected) => {
                    self.connected = false;
                    self.files_ready = false;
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

    // the board connected, for its own sync state (store.rs's use_board) and settings backups: the device with the
    // keyboard's files, by its usb serial (the firmware's multiple-boards.md)
    // keyed by its board id (the left half's serial, boards.rs) once the firmware has been asked for it, so moving the
    // cable keeps the board's state; checked every tick, since a right half alone learns its board only once the
    // halves have swapped ids, and then the state moves to the board's
    fn pick_board(&mut self) {
        if let Some((serial, alone)) = crate::boards::files_board() {
            if !self.firmware.board_asked() {
                return;
            }
            let board = crate::boards::board_of(&serial);
            self.store.use_board(&board, &serial, alone);
            self.firmware.set_board(&serial);
        }
    }

    // the synced files: FILES, and layers.json with a keyboard that keeps it
    fn files(&self) -> Vec<&'static str> {
        let mut files = FILES.to_vec();
        if layer_file_supported() {
            files.push(LAYERS_FILE);
        }
        files
    }

    // the home base switch, from home-base.json (layer_file::HomeBase): read every tick, so the app's switch applies
    // without a restart. A change moves this Mac's layers.json and compares every file again
    fn refresh_home_base(&mut self) {
        let home = HomeBase::read(self.store.dir());
        if home == self.home {
            return;
        }
        self.switch_home_base(home);
    }

    fn switch_home_base(&mut self, home: HomeBase) {
        let path = home.layers_path(self.store.dir());
        tracing::info!("layers: this Mac is {} now; its layers.json is {}", if home.home { "the home base" } else { "away" }, path.display());
        self.home = home;
        self.store.set_local_path(LAYERS_FILE, path);
        // away, the cache starts as the copy both sides had at the last sync, so an old cache isn't taken for an edit.
        // (at home base the repo's file is this Mac's copy, edits and all)
        if !self.home.home {
            if let Some(base) = self.store.read_base(LAYERS_FILE) {
                if let Err(e) = self.store.replace_local(LAYERS_FILE, &base, "away") {
                    tracing::warn!("layers: couldn't write the away copy of {LAYERS_FILE}: {e}");
                }
            }
        }
        self.seen.remove(LAYERS_FILE);
        self.held = None;
        self.check_all = true;
    }

    fn tick(&mut self) {
        let now = Instant::now();
        self.refresh_home_base();
        // note when each file last changed here, for the debounce
        for file in self.files() {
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
        // a flash run (the app's Build & Flash, flash_run.rs): nothing through the keyboard's files while it's on.
        // flash-other.swift stages the other half's image through the keyboard's one write slot, and a BEGIN of ours
        // (layers.bin after the new image's factory file, a backup) replaces its open write (issue 48). Every file is
        // compared once it's over
        // a Bootloader run on this board (bootloader.rs) the same way: a wiped board's re-seeded factory layers.json
        // mustn't be taken for an edit and pulled over this Mac's copy, and nothing of ours may land mid-wipe
        let bootloader_run = crate::boards::files_board().is_some_and(|(serial, _)| crate::bootloader::claimed(&serial));
        // and a board picked in Build & Flash's Board popup (boards.rs): it's there to be flashed, not synced with, so none
        // of this Mac's files go to it and none of its come back (it had another Mac's, 2026-12-24)
        let flash_pick = crate::boards::flash_pick_in_effect();
        if crate::providers::flash_run::flash_run_active() || bootloader_run || flash_pick {
            if !self.paused {
                self.paused = true;
                let why = if bootloader_run {
                    "the Bootloader tab's run on this board"
                } else if flash_pick {
                    "the board picked in Build & Flash"
                } else {
                    "the flash run"
                };
                tracing::info!("sync: paused for {why}");
                self.status(
                    "paused",
                    if bootloader_run {
                        "the Bootloader tab is working on this board"
                    } else if flash_pick {
                        "Build & Flash has picked another board"
                    } else {
                        "a firmware flash is under way"
                    }
                    .to_string(),
                );
                let info = self.layers.info.clone();
                self.write_layers_status(info.as_ref());
            }
            // only INFO, which opens no write, and only until the storage answers: the app starts flash-other.swift
            // once it has, so none of ours is in flight during its staging (issue 51)
            if self.connected && !self.files_ready {
                if let Ok(i) = self.client.info() {
                    if i.state == client::STATE_READY || i.state == client::STATE_STRESSING {
                        self.files_ready = true;
                        tracing::info!("sync: the keyboard's files are ready (paused for the flash run)");
                        let info = self.layers.info.clone();
                        self.write_layers_status(info.as_ref());
                    }
                }
            }
            return;
        }
        if self.paused {
            self.paused = false;
            tracing::info!("sync: the flash run or Bootloader run is over; checking every file");
            self.check_all = true;
            self.retry_at = None;
            self.retry_wait = RETRY_FIRST;
            self.status(if self.connected { "syncing" } else { "offline" }, "after the flash".to_string());
            let info = self.layers.info.clone();
            self.write_layers_status(info.as_ref());
        }
        if self.connected {
            self.pick_board(); // the board's ident or id may have come in late
        }
        // no file of a board is compared until it's known which board it is: another's base would be the wrong one
        if !self.connected || !self.store.has_board() || self.retry_at.is_some_and(|t| now < t) {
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
            if decision.file == LAYERS_FILE && self.held.is_some() {
                self.bring_in(decision)?;
            } else {
                self.apply_decision(decision)?;
            }
        }
        let due: Vec<&str> = self
            .files()
            .into_iter()
            .filter(|f| {
                // held for Bring Them In: this Mac's saves wait until it's answered
                if *f == LAYERS_FILE && self.held.is_some() && !self.check_all {
                    return false;
                }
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
        // the firmware's own files first, so the factory file is there to merge layers.json against
        if layer_file_supported() && (self.check_all || !self.layers.names_pulled) {
            self.pull_layer_names()?;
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
        self.check_all = std::mem::take(&mut self.recheck);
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
            // at home base the keyboard's newer layers.json waits for Bring Them In, unless another Mac took over
            Action::Pull if file == LAYERS_FILE && self.home.home && local.is_some() => self.hold(local.unwrap(), meta.unwrap())?,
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
        let mut base = self.store.read_base(file).and_then(|d| parse(&d));
        let local_crc = crc32(&local);
        let (l, k) = (parse(&local), parse(&keyboard));
        if file == LAYERS_FILE {
            if k.as_ref().is_some_and(|k| self.handed_over(k)) {
                self.recheck = true; // this Mac is away now: sync again from its cache
                return Ok(());
            }
            // no sync yet: what both started from is the factory file, so only cells both sides changed are asked about
            if base.is_none() {
                base = std::fs::read(self.store.dir().join(FACTORY_FILE)).ok().and_then(|d| parse(&d));
            }
        }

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
            (LAYERS_FILE, Some(l), Some(k)) => {
                let m = merge_layers(base.as_ref(), &l, &k);
                (m.value, m.conflicts)
            }
            // qmk-hid-host.json, or something that isn't json: one side or the other, whole
            _ => (serde_json::Value::Null, vec![Conflict { name: WHOLE_FILE.to_string(), local: None, keyboard: None }]),
        };
        if conflicts.is_empty() {
            return self.finish_merge(file, &encode(file, &merged));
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
        } else if p.file == LAYERS_FILE {
            resolve_layers(&mut merged, &p.conflicts, &keep);
        } else {
            resolve_profiles(&mut merged, &p.conflicts, &keep);
        }
        let merged = encode(&p.file, &merged);
        self.client.sync_begin(merged.len() as u32, 0);
        let result = self.finish_merge(&p.file, &merged);
        self.end_sync(&result);
        result
    }

    // ---- the layer file (layers-on-keyboard.md): a keyboard with firmware 5.18.0 or later

    // layers-factory.json and layer-names.json, which the keyboard writes from its firmware image: pulled whenever the
    // keyboard's differ from this Mac's cache, never pushed. A new factory file is then merged into layers.json
    fn pull_layer_names(&mut self) -> Result<(), Error> {
        let mut new_factory = None;
        for file in [FACTORY_FILE, NAMES_FILE] {
            let Some(meta) = self.client.meta(file)? else { continue };
            let path = self.store.dir().join(file);
            let have = std::fs::read(&path).ok();
            if have.as_deref().map(crc32) == Some(meta.crc) {
                continue;
            }
            let data = self.client.get(file, &meta, &mut |_| {})?;
            if file == FACTORY_FILE {
                if let Some(old) = &have {
                    let _ = store::write_atomic(&self.store.sync_path(PREVIOUS_FACTORY), old);
                }
                new_factory = Some((have, data.clone()));
            }
            store::write_atomic(&path, &data).map_err(|e| Error::Status(4, format!("couldn't write {file}: {e}")))?;
            tracing::info!("layers: pulled {file} from the keyboard ({} bytes)", data.len());
        }
        self.layers.names_pulled = true;
        if let Some((old, new)) = new_factory {
            // the factory file before this one: this Mac's, else the keyboard's previous version of it
            let old = match old {
                Some(old) => Some(old),
                None => match self.client.meta_version(FACTORY_FILE, 1)? {
                    Some(m) => Some(self.client.get_version(FACTORY_FILE, 1, &m, &mut |_| {})?),
                    None => None,
                },
            };
            self.merge_factory(old, new)?;
        }
        Ok(())
    }

    // a new factory file merged into the keyboard's layers.json, the current file winning (layer_file::factory_merge),
    // when it has to be (layer_file::factory_merges: firmware from before templates, or other layers).
    // When this Mac's copy is the keyboard's, both get the result; otherwise only the keyboard, and the sync merges it
    // with this Mac's copy
    fn merge_factory(&mut self, old: Option<Vec<u8>>, new: Vec<u8>) -> Result<(), Error> {
        let Some(new) = parse(&new) else {
            tracing::warn!("layers: the keyboard's {FACTORY_FILE} isn't json; not merged");
            return Ok(());
        };
        let Some(meta) = self.client.meta(LAYERS_FILE)? else { return Ok(()) }; // the firmware seeds one at mount
        let current_bytes = self.client.get(LAYERS_FILE, &meta, &mut |_| {})?;
        let Some(current) = parse(&current_bytes) else {
            tracing::warn!("layers: the keyboard's {LAYERS_FILE} isn't json; the new factory file isn't merged into it");
            return Ok(());
        };
        if !layer_file::factory_merges(&current, &new) {
            // a template's image with the board's layers: the board stays on its version until Settings' Upgrade
            self.layers.not_taken.clear();
            let version = new.get(layer_file::TEMPLATE).and_then(|t| t.get("version")).and_then(|v| v.as_str()).unwrap_or("?");
            tracing::info!("layers: a new factory file (template {version}); the board keeps its own version: Upgrade in Settings takes it");
            return Ok(());
        }
        let m = layer_file::factory_merge(old.as_deref().and_then(parse).as_ref(), &current, &new);
        self.layers.not_taken = m.not_taken.clone();
        if !m.left_out.is_empty() {
            tracing::warn!("layers: the new firmware has no place for {} cells of {LAYERS_FILE}, left out: {}", m.left_out.len(), m.left_out.join(", "));
        }
        let (taken, _) = layer_file::changed_cells(&current, &m.doc);
        tracing::info!("layers: a new factory file: {} cells take its defaults, {} of its changes not taken (changed here)", taken.len(), m.not_taken.len());
        if taken.is_empty() && m.left_out.is_empty() {
            return Ok(());
        }
        let out = layer_file::format(&m.doc);
        let in_sync = self.store.read_local(LAYERS_FILE).as_deref().map(crc32) == Some(meta.crc);
        if in_sync {
            self.store.replace_local(LAYERS_FILE, &out, "factory").map_err(|e| Error::Status(4, format!("couldn't write {LAYERS_FILE}: {e}")))?;
            self.seen.insert(LAYERS_FILE.to_string(), (Some(crc32(&out)), Instant::now()));
            self.client.sync_begin(out.len() as u32, 0);
            let result = self.push(LAYERS_FILE, &out);
            self.end_sync(&result);
            return result;
        }
        let machine = self.store.state.machine.clone();
        self.client.put(LAYERS_FILE, &out, Store::unix_now(), &machine, &mut |_| true)?;
        Ok(())
    }

    // another Mac became the home base: the keyboard's layers.json names it, and didn't at this Mac's last sync. This
    // Mac turns away (HomeBase::hand_over); its repo is left as it is
    fn handed_over(&mut self, keyboard: &Value) -> bool {
        if !self.home.home {
            return false;
        }
        let Some(theirs) = layer_file::home_base_of(keyboard) else { return false };
        if theirs.get("id").and_then(|i| i.as_str()) == Some(self.store.state.id.as_str()) {
            return false;
        }
        let base = self.store.read_base(LAYERS_FILE).and_then(|d| parse(&d));
        if base.as_ref().and_then(layer_file::home_base_of) == Some(theirs) {
            return false; // not new: this Mac was made the home base with another one named (the app warns about that)
        }
        let name = theirs.get("name").and_then(|n| n.as_str()).unwrap_or("another Mac").to_string();
        tracing::info!("layers: {name} became the home base; this Mac is away now and its repo isn't changed any more");
        let theirs = theirs.clone();
        let mut home = self.home.clone();
        home.hand_over(self.store.dir(), &theirs);
        self.switch_home_base(home);
        true
    }

    // at home base, the keyboard's layers.json changed and this Mac's didn't: say what changed, and wait for Bring
    // Them In (store::Incoming)
    fn hold(&mut self, local: Vec<u8>, meta: Meta) -> Result<(), Error> {
        let keyboard = {
            let status = self.status_value("syncing", format!("{LAYERS_FILE} from the keyboard"));
            let mut report = progress_reporter(&self.store, status, self.pass);
            self.client.get(LAYERS_FILE, &meta, &mut report)?
        };
        self.moved(keyboard.len());
        let k = parse(&keyboard);
        if k.as_ref().is_some_and(|k| self.handed_over(k)) {
            self.recheck = true;
            return Ok(());
        }
        let (cells, layers) = match (parse(&local), &k) {
            (Some(l), Some(k)) => layer_file::changed_cells(&l, k),
            _ => (vec![], vec![]),
        };
        tracing::info!(
            "layers: the keyboard's {LAYERS_FILE} (from {}) changed {} cells on {}; waiting for Bring Them In",
            meta.writer,
            cells.len(),
            layers.join(", ")
        );
        let detail = format!("{} changed {} cells; bring them into the repo?", meta.writer, cells.len());
        self.held = Some(Held { local_crc: crc32(&local), keyboard, meta, cells, layers });
        self.status("incoming", detail);
        Ok(())
    }

    // the answer to a held layers.json: Bring Them In ("(bring in)") writes the keyboard's into the repo, a snapshot of
    // the repo's first; nothing named keeps this Mac's, as a conflict's unnamed sides do, and puts it back on the
    // keyboard (after a LAYERS_RESET at home base, say)
    fn bring_in(&mut self, decision: Decision) -> Result<(), Error> {
        let Some(held) = self.held.take() else { return Ok(()) };
        self.stale(LAYERS_FILE, Some(held.local_crc))?; // changed here since: the next pass merges instead
        if !decision.keep_keyboard.iter().any(|n| n == BRING_IN) {
            let local = self.store.read_local(LAYERS_FILE).unwrap_or_default();
            tracing::info!("sync: keeping this Mac's {LAYERS_FILE}; putting it back on the keyboard");
            self.client.sync_begin(local.len() as u32, 0);
            let result = self.push(LAYERS_FILE, &local);
            self.end_sync(&result);
            return result;
        }
        self.store
            .replace_local(LAYERS_FILE, &held.keyboard, "bring-in")
            .map_err(|e| Error::Status(4, format!("couldn't write {LAYERS_FILE}: {e}")))?;
        self.store.set_synced(LAYERS_FILE, &held.keyboard, held.meta.crc, held.meta.generation);
        self.seen.insert(LAYERS_FILE.to_string(), (Some(held.meta.crc), Instant::now()));
        tracing::info!("sync: brought {} cells of {LAYERS_FILE} into {}", held.cells.len(), self.store.local_path(LAYERS_FILE).display());
        self.pulled(LAYERS_FILE, &held.meta.writer);
        Ok(())
    }

    // a layer-file keyboard's layers.bin: built from every cell of its layers.json (format 2), sent when the keyboard's
    // differs, sent again once if the keyboard lost it or can't use it; every LAYERS_INFO_EVERY, and at once when the
    // layers.json it was built from changed. Moves the old overlay into layers.json first
    fn layer_file_task(&mut self, now: Instant, keyboard: &KeyboardLayers, custom: &CustomKeycodes) {
        let synced = self.store.state.files.get(LAYERS_FILE).map(|s| s.crc);
        let rebuilt = self.layers.built_from.is_some_and(|b| Some(b.0) != synced);
        let due = rebuilt || self.layers.info_at.is_none_or(|t| now.duration_since(t) >= LAYERS_INFO_EVERY);
        if !due {
            return;
        }
        self.layers.info_at = Some(now);
        if let Err(e) = self.layer_file_step(keyboard, custom) {
            tracing::warn!("layers: {e}; trying again in {}s", LAYERS_RETRY.as_secs());
            self.layers.retry_at = Some(now + LAYERS_RETRY);
        }
    }

    fn layer_file_step(&mut self, keyboard: &KeyboardLayers, custom: &CustomKeycodes) -> Result<(), Error> {
        let mut info = self.layers.client.info();
        if info.as_ref().is_some_and(|i| i.layout_id != keyboard.layout_id) {
            self.layers.reset(); // reflashed without a replug: ask again and rebuild
            return Ok(());
        }
        let Some(mut meta) = self.client.meta(LAYERS_FILE)? else {
            self.write_layers_status(info.as_ref()); // the firmware seeds one at mount
            return Ok(());
        };
        let synced = self.store.state.files.get(LAYERS_FILE).map(|s| s.crc);
        let waiting = self.held.is_some() || self.pending.as_ref().is_some_and(|p| p.file == LAYERS_FILE);
        if synced != Some(meta.crc) && !waiting {
            // changed on the keyboard since the last sync (LAYERS_RESET, or the firmware reseeded it): sync it first
            tracing::info!("layers: the keyboard's {LAYERS_FILE} changed (from {}); syncing it", meta.writer);
            self.check_all = true;
            self.layers.info_at = None;
            return Ok(());
        }
        if self.migrate(&meta)? {
            meta = self.client.meta(LAYERS_FILE)?.ok_or(Error::Status(1, format!("{LAYERS_FILE} went missing")))?;
        }
        let names_bytes = std::fs::read(self.store.dir().join(NAMES_FILE)).ok();
        let factory_bytes = std::fs::read(self.store.dir().join(FACTORY_FILE)).ok();
        let Some(names_bytes) = names_bytes else {
            self.layers.errors = vec![format!("no {NAMES_FILE} from the keyboard yet")];
            self.write_layers_status(info.as_ref());
            return Ok(());
        };
        let key = (meta.crc, crc32(&names_bytes), factory_bytes.as_deref().map_or(0, crc32));
        let status = info.as_ref().map(|i| i.status);
        // the keyboard has no layers.bin, or one it can't use, though this is what was sent: send it once more
        let lost = self.layers.built_from == Some(key)
            && self.layers.sent_at.is_none_or(|t| t.elapsed() >= LAYERS_INFO_EVERY)
            && matches!(status, Some(layers::STATUS_NONE | layers::STATUS_STALE | layers::STATUS_DAMAGED | 3))
            && self.layers.resent_from != Some(key);
        if self.layers.built_from != Some(key) || lost {
            if lost {
                tracing::warn!("layers: the keyboard's {KEYBOARD_FILE} is {}; sending it again", layers::STATUS_NAMES[status.unwrap() as usize]);
                self.layers.resent_from = Some(key);
                self.layers.resend = true;
            }
            let doc = self.keyboard_layers_doc(&meta)?;
            let names = Names::parse(&parse(&names_bytes).unwrap_or_default());
            let factory = factory_bytes.as_deref().and_then(parse);
            // format 3, the cells that differ from the factory file, to a keyboard that reads it (firmware 5.22.0)
            use crate::ident::{Support, IDENTS, LAYERS};
            let sparse = matches!(IDENTS.support(LAYERS), Support::Has(v) if v >= layers::SPARSE_FROM_IDENT);
            let sparse = factory_bytes.as_deref().filter(|_| sparse).map(crc32);
            let built = layers::compile_layers(&doc, factory.as_ref(), &names, keyboard, custom, meta.crc, sparse);
            crate::custom_keycodes::publish(&doc, &names, keyboard, custom);
            for e in &built.errors {
                tracing::warn!("layers: left out {e}");
            }
            self.layers.errors = built.errors.clone();
            self.layers.built_entries = built.entries;
            // what live edits are compared with: this, unless a live edit since is newer than it
            // (or after a merge: the keyboard's file is this Mac's now, though not the live edit's)
            let local = self.store.read_local(LAYERS_FILE).map(|d| crc32(&d));
            let live = &mut self.layers.live;
            if live.target.is_none_or(|t| t == meta.crc) || local == Some(meta.crc) {
                // every cell, as a live edit's are compared: in format 3 a cell back to its factory value is missing
                let every = if sparse.is_some() { layers::compile_layers(&doc, factory.as_ref(), &names, keyboard, custom, meta.crc, None) } else { built.clone() };
                live.from = Some((meta.crc, layers::entries(&every)));
                live.target = None;
            }
            let have = self.client.meta(KEYBOARD_FILE)?;
            if self.layers.resend || !have.as_ref().is_some_and(|m| m.crc == crc32(&built.data) && m.size as usize == built.data.len()) {
                self.layers.resend = false;
                let machine = self.store.state.machine.clone();
                self.client.put(KEYBOARD_FILE, &built.data, Store::unix_now(), &machine, &mut |_| true)?;
                tracing::info!("layers: put {KEYBOARD_FILE} on the keyboard ({} cells, from {LAYERS_FILE} {:08x})", built.entries, meta.crc);
                self.layers.sent_at = Some(Instant::now());
                info = self.layers.client.info();
            } else {
                // a put whose Commit reply came too late can have landed anyway: say so, as the put would have
                tracing::info!("layers: the keyboard already has {KEYBOARD_FILE} ({} cells, from {LAYERS_FILE} {:08x})", built.entries, meta.crc);
            }
            self.layers.built_from = Some(key);
        }
        if let Err(e) = self.pedals_step(keyboard, &meta, &names_bytes) {
            tracing::warn!("pedal layers: {e}");
        }
        self.write_layers_status(info.as_ref());
        Ok(())
    }

    // the keyboard's layers.json: the sync's base when that's what the keyboard has, else read from it
    fn keyboard_layers_doc(&mut self, meta: &Meta) -> Result<Value, Error> {
        let doc = match self.store.read_base(LAYERS_FILE).filter(|b| crc32(b) == meta.crc) {
            Some(b) => b,
            None => self.client.get(LAYERS_FILE, meta, &mut |_| {})?,
        };
        parse(&doc).ok_or(Error::Status(3, format!("the keyboard's {LAYERS_FILE} isn't json")))
    }

    // the pedals' layer block (the pedals' layers-on-pedals.md, phase 4), each time the keyboard's layers.bin is
    // checked: built from the keyboard's layers.json when that, its names or either layout id changes, and written when
    // the pedals' block differs (sent again once if they don't take it). Only to pedals with the block (_IDENT pedal
    // layers 2, the pedals' 1.5.0)
    fn pedals_step(&mut self, keyboard: &KeyboardLayers, meta: &Meta, names_bytes: &[u8]) -> Result<(), Error> {
        use crate::ident::{Support, IDENTS, PEDAL_LAYERS};
        match IDENTS.support(PEDAL_LAYERS) {
            Support::Has(v) if v >= 2 => {}
            Support::Has(_) => {
                self.layers.pedals.status = serde_json::json!({"status": "unsupported", "why": "the pedals' firmware is older than 1.5.0"});
                return Ok(());
            }
            Support::Missing(_) | Support::Unknown => {
                self.layers.pedals.status = serde_json::json!({"status": "offline"});
                return Ok(());
            }
        }
        let offline = || serde_json::json!({"status": "offline", "why": "the pedals didn't answer"});
        let Some(mut info) = self.layers.pedals.client.info() else {
            self.layers.pedals.status = offline();
            return Ok(());
        };
        if self.layers.pedals.keycodes.as_ref().map(|k| k.0) != Some(info.layout_id) {
            let Some(keycodes) = self.layers.pedals.client.keycodes() else {
                self.layers.pedals.status = offline();
                return Ok(());
            };
            self.layers.pedals.keycodes = Some((info.layout_id, keycodes));
        }
        let key = (meta.crc, crc32(names_bytes), keyboard.layout_id, info.layout_id);
        if self.layers.pedals.built_from != Some(key) {
            let doc = self.keyboard_layers_doc(meta)?;
            let names = Names::parse(&parse(names_bytes).unwrap_or_default());
            let p = &mut self.layers.pedals;
            let custom = p.keycodes.as_ref().map(|k| &k.1).unwrap();
            match pedal_layers::compile(&doc, &names, keyboard, custom, info.layout_id, info.format) {
                Ok(block) => {
                    for e in &block.errors {
                        tracing::warn!("pedal layers: transparent {e}");
                    }
                    p.errors = block.errors.clone();
                    p.block = Some(block);
                }
                Err(e) => {
                    tracing::warn!("pedal layers: {e}; nothing sent");
                    p.errors = vec![e];
                    p.block = None;
                }
            }
            p.built_from = Some(key);
        }
        let p = &mut self.layers.pedals;
        let matches = |info: &pedal_layers::Info, block: &pedal_layers::Block| {
            info.crc == block.crc() && info.keyboard_layout_id == keyboard.layout_id && info.status != pedal_layers::STATUS_DAMAGED
        };
        if let Some(block) = &p.block {
            let waited = p.sent_at.is_none_or(|t| t.elapsed() >= LAYERS_INFO_EVERY);
            let due = !matches(&info, block) && !info.pending && (p.sent_for != Some(key) || (waited && p.resent_for != Some(key)));
            if due {
                if p.sent_for == Some(key) {
                    tracing::warn!("pedal layers: the pedals didn't take the block (status {}); sending it again", info.status);
                    p.resent_for = Some(key);
                }
                p.sent_for = Some(key);
                p.sent_at = Some(Instant::now());
                match p.client.write(&block.data) {
                    Ok(()) => tracing::info!(
                        "pedal layers: wrote the block to the pedals ({} cells, {} bytes, from {LAYERS_FILE} {:08x})",
                        block.cells,
                        block.data.len(),
                        meta.crc
                    ),
                    Err(e) => tracing::warn!("pedal layers: writing the block: {e}"),
                }
                info = p.client.info().unwrap_or(info);
            }
        }
        let applied = p.block.as_ref().is_some_and(|b| matches(&info, b));
        let status = match info.status {
            1 if info.keyboard_layout_id != keyboard.layout_id => "other-keyboard",
            1 if !applied => "stale",
            s => pedal_layers::STATUS_NAMES.get(s as usize).copied().filter(|n| !n.is_empty()).unwrap_or("unknown"),
        };
        p.status = serde_json::json!({
            "status": status,
            "applied": applied,
            "built": p.block.as_ref().map_or(0, |b| b.cells),
            "errors": p.errors,
            "block": format!("{:08x}", info.crc),
            "other_foot": (["unknown", "same", "different"][info.other_foot.min(2) as usize]),
            "pending": info.pending,
            // the pedals' own keycodes, for the app's keycode search on a pedal
            "keycodes": pedal_keycode_names(p.keycodes.as_ref().map(|k| &k.1)),
        });
        Ok(())
    }

    // the old overlay (layers-overlay.json) moved into layers.json, which keeps the same effective layers: its cells
    // written into this Mac's layers.json (the repo's at home base) and pushed, then the overlay deleted from both
    // sides; sync/snapshots keeps it. Only once both sides agree on both files, so nothing lands on an out-of-date
    // copy. The menu-bar app still saves base-layer edits as an overlay until it edits layers.json itself (phase 4);
    // each one is moved in the same way
    fn migrate(&mut self, meta: &Meta) -> Result<bool, Error> {
        let Some(overlay) = self.store.read_local(OVERLAY_FILE) else { return Ok(false) };
        let local = self.store.read_local(LAYERS_FILE);
        let synced = |f: &str| self.store.state.files.get(f).map(|s| s.crc);
        let agreed = synced(OVERLAY_FILE) == Some(crc32(&overlay)) && local.as_deref().map(crc32) == Some(meta.crc) && synced(LAYERS_FILE) == Some(meta.crc);
        if !agreed || self.pending.is_some() || self.held.is_some() {
            return Ok(false);
        }
        let Some(names) = std::fs::read(self.store.dir().join(NAMES_FILE)).ok().and_then(|d| parse(&d)) else { return Ok(false) };
        let (Some(doc), Some(overlay_doc)) = (local.as_deref().and_then(parse), parse(&overlay)) else {
            tracing::warn!("layers: {OVERLAY_FILE} or {LAYERS_FILE} isn't json; not moved");
            return Ok(false);
        };
        let (out, left_out) = layer_file::apply_overlay(&doc, &overlay_doc, &Names::parse(&names));
        for e in &left_out {
            tracing::warn!("layers: not moved into {LAYERS_FILE}: {e}");
        }
        let (changed, _) = layer_file::changed_cells(&doc, &out);
        let out = layer_file::format(&out);
        tracing::info!(
            "layers: moving {OVERLAY_FILE} into {} ({} cells change); the overlay is kept in sync/snapshots",
            self.store.local_path(LAYERS_FILE).display(),
            changed.len()
        );
        if out != local.unwrap_or_default() {
            self.store.replace_local(LAYERS_FILE, &out, "overlay").map_err(|e| Error::Status(4, format!("couldn't write {LAYERS_FILE}: {e}")))?;
            self.seen.insert(LAYERS_FILE.to_string(), (Some(crc32(&out)), Instant::now()));
            self.client.sync_begin(out.len() as u32, 0);
            let result = self.push(LAYERS_FILE, &out);
            self.end_sync(&result);
            result?;
        }
        self.client.delete(OVERLAY_FILE)?;
        self.store.remove_local(OVERLAY_FILE, "moved").map_err(|e| Error::Status(4, format!("couldn't remove {OVERLAY_FILE}: {e}")))?;
        self.store.forget(OVERLAY_FILE);
        self.seen.remove(OVERLAY_FILE);
        Ok(true)
    }

    // live edits (firmware 5.21.0, the firmware's live-layer-edits.md): every LIVE_TICK, a look at this Mac's layers.json;
    // when it changed, its cells that differ from what the keyboard shows go to the keyboard at once as a live edit,
    // which both halves show until the layers.bin built from it reaches them. The files go as before
    fn live_task(&mut self) {
        if !self.connected || !layer_file_supported() {
            return;
        }
        let path = self.store.local_path(LAYERS_FILE);
        let stamp = std::fs::metadata(&path).ok().and_then(|m| Some((m.modified().ok()?, m.len())));
        if stamp == self.layers.live.stamp {
            return;
        }
        self.layers.live.stamp = stamp;
        match self.live_step() {
            Ok(None) => {}
            Ok(Some(last)) => {
                self.layers.live.last = Some(last);
                let info = self.layers.info.clone();
                self.write_layers_status(info.as_ref());
            }
            Err(why) => tracing::warn!("layers: no live edit: {why}"),
        }
    }

    // a live edit for this Mac's layers.json if it changed; what happened, for layers-status.json
    fn live_step(&mut self) -> Result<Option<Value>, String> {
        use crate::ident::{Support, IDENTS, LAYERS};
        let Some((from_crc, from)) = self.layers.live.from.clone() else { return Ok(None) }; // no layers.bin built yet
        let Some(bytes) = self.store.read_local(LAYERS_FILE) else { return Ok(None) };
        let target = crc32(&bytes);
        if target == from_crc {
            return Ok(None);
        }
        // at home base, while the keyboard's own changes wait for Bring Them In, saves wait too
        if self.held.is_some() || self.pending.as_ref().is_some_and(|p| p.file == LAYERS_FILE) {
            return Ok(None);
        }
        if !matches!(IDENTS.support(LAYERS), Support::Has(v) if v >= layers::LIVE_FROM_IDENT) {
            return Ok(None); // older firmware, or no _IDENT answer: the files alone
        }
        let Some((keyboard, custom)) = self.layers.keyboard.clone() else { return Ok(None) };
        let doc = parse(&bytes).ok_or(format!("this Mac's {LAYERS_FILE} isn't json"))?;
        let names = std::fs::read(self.store.dir().join(NAMES_FILE)).ok().and_then(|b| parse(&b)).ok_or(format!("no {NAMES_FILE}"))?;
        let names = Names::parse(&names);
        let factory = std::fs::read(self.store.dir().join(FACTORY_FILE)).ok().and_then(|b| parse(&b));
        let started = Instant::now();
        let new = layers::entries(&layers::compile_layers(&doc, factory.as_ref(), &names, &keyboard, &custom, target, None));
        crate::custom_keycodes::publish(&doc, &names, &keyboard, &custom);
        let cells = layers::live_cells(&from, &new);
        if cells.is_empty() {
            self.layers.live.from = Some((target, new)); // nothing the keyboard shows changed (a pedal cell, the format)
            return Ok(None);
        }
        if cells.len() > layers::LIVE_MAX_CELLS {
            tracing::info!("layers: {} cells changed, more than a live edit takes ({}); the files bring them", cells.len(), layers::LIVE_MAX_CELLS);
            return Ok(Some(serde_json::json!({"cells": cells.len(), "result": "too-many", "at": Store::now()})));
        }
        let live = &mut self.layers.live;
        live.number = live.number % 255 + 1;
        let batch = layers::LiveBatch { number: live.number, target, base: from_crc, layout_id: keyboard.layout_id, cells };
        let result = self.layers.client.live(&batch);
        let ms = started.elapsed().as_millis() as u64;
        let result = match result {
            Ok(r) => {
                let name = layers::LIVE_RESULTS.get(r as usize).copied().unwrap_or("unknown");
                if r == layers::LIVE_OK {
                    tracing::info!("layers: live edit {}: {} cells on the keyboard in {ms} ms ({LAYERS_FILE} {target:08x} over {from_crc:08x})", batch.number, batch.cells.len());
                    self.layers.live.from = Some((target, new));
                    self.layers.live.target = Some(target);
                } else {
                    tracing::warn!("layers: live edit {}: the keyboard said {name}; the files bring it", batch.number);
                }
                name.to_string()
            }
            Err(why) => {
                tracing::warn!("layers: live edit {}: {why}; the files bring it", batch.number);
                "no-reply".to_string()
            }
        };
        Ok(Some(serde_json::json!({"batch": batch.number, "cells": batch.cells.len(), "result": result, "ms": ms, "at": Store::now()})))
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
        if layer_file_supported() {
            return self.layer_file_task(now, &keyboard, &custom);
        }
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
        self.layers.info = info.cloned();
        let keyboard = match (&self.layers.keyboard, info) {
            _ if self.paused => "paused",
            (None, _) if self.connected => "unsupported",
            (None, _) | (_, None) => "offline",
            (Some(_), Some(i)) => layers::STATUS_NAMES.get(i.status as usize).copied().unwrap_or("unknown"),
        };
        let status = serde_json::json!({
            "keyboard": keyboard,
            // while paused for a flash run: whether the keyboard's files have answered since it connected (issue 51)
            "files_ready": self.paused.then_some(self.files_ready),
            "applied": info.map_or(0, |i| i.entries),
            "built": self.layers.built_entries,
            "errors": self.layers.errors,
            // the layers-overlay.json this is about (its mtime), so the app can tell a save the host hasn't seen yet
            "source_mtime": file_mtime(&self.store.local_path(OVERLAY_FILE)),
            // what layers.bin is built from: layers.json with a keyboard that keeps one (firmware 5.18.0), else the overlay
            "source": if layer_file_supported() { LAYERS_FILE } else { OVERLAY_FILE },
            "home_base": self.home.home,
            "layers_path": self.store.local_path(LAYERS_FILE).to_string_lossy(),
            "factory_not_taken": self.layers.not_taken,
            // the keyboard's layers.json the last layers.bin was built from, by crc-32, for the app's "on the keyboard"
            "built_from": self.layers.built_from.map(|b| format!("{:08x}", b.0)),
            // the pedals' layer block, from the same layers.json (pedal_layers.rs)
            "pedals": self.layers.pedals.status,
            // live edits (firmware 5.21.0): `target` is the layers.json the last one was from, by crc-32, until a
            // layers.bin is built from it (the app's "on the keyboard now"); `batches` and `newest` the keyboard's
            "live": {
                "target": self.layers.live.target.map(|t| format!("{t:08x}")),
                "batches": info.map_or(0, |i| i.live_batches),
                "newest": info.map_or(0, |i| i.live_newest),
                "last": self.layers.live.last,
            },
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
