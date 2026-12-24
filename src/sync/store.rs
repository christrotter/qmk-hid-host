// This Mac's side of the sync, in a sync/ folder next to the config:
//   sync/state.json             this Mac's name for the keyboard's writer field, and its id
//   sync/boards/<serial>/       one board's own (the firmware's multiple-boards.md), so a second board is never
//                               compared against the first one's base:
//     state.json                per file the checksum and keyboard generation at the last sync with it
//     base/<file>               each file's bytes as of the last sync: the base a three-way merge compares against
//   sync/snapshots/<file>/<t>   this Mac's copy from just before a pull or merge overwrote it, newest SNAPSHOTS kept
// Before boards had their own, state.json held the files and sync/base/ the bases: the first board used while it's
// the only one of its kind plugged in takes them over (use_board)
// and, for the menu-bar app, next to the config:
//   sync-status.json            what the sync is doing, and any conflict waiting for a decision
//   sync-decision.json          written by the menu-bar app: which side to keep for each conflict
//   sync-request.json           written by the menu-bar app's Sync Now: compare every file at the next tick
// layers.json's copy on this Mac can live elsewhere: in the firmware repo at home base (set_local_path)

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

const SNAPSHOTS: usize = 5;

#[derive(Serialize, Deserialize, Default, Clone)]
pub struct FileState {
    pub crc: u32,
    pub generation: u32,
}

#[derive(Serialize, Deserialize, Default)]
pub struct State {
    // up to 8 ascii characters, sent with each write so another Mac can say where a file came from. not synced, so each
    // Mac keeps its own; edit it here to rename this Mac
    pub machine: String,
    // this Mac's random id, for layers.json's homeBase (layers-on-keyboard.md): names can repeat, this doesn't
    #[serde(default)]
    pub id: String,
    pub files: BTreeMap<String, FileState>,
}

#[derive(Serialize, Default, Clone)]
pub struct ConflictView {
    pub file: String,
    pub name: String, // the profile, "(version)" for a top-level setting, or "(whole file)"
    pub keyboard_writer: String,
    pub keyboard_mtime: u32,
    pub local: String,    // this Mac's side as text (pretty json), empty if it deleted the profile
    pub keyboard: String, // the keyboard's side, the same way
}

// the last time this host pulled a file, kept in every status so it isn't lost behind the files synced after it
#[derive(Serialize, Default, Clone)]
pub struct PullInfo {
    pub file: String,
    pub from: String, // the writer of the keyboard's copy
    pub at: String,   // local time
}

// sync-status.json, for the menu-bar app's status line and conflict dialog
#[derive(Serialize, Default, Clone)]
pub struct Status {
    pub state: String, // "idle", "syncing", "synced", "pulled", "conflict", "no-storage", "offline", "error"
    pub detail: String,
    pub at: String,    // when this status was written, local time
    pub conflicts: Vec<ConflictView>,
    pub last_pull: Option<PullInfo>,
    pub progress: Option<Progress>, // while a pass is moving files: its bytes so far and in all, for the editor's save bar
    pub incoming: Option<Incoming>, // at home base: the keyboard's layers.json is newer, waiting for Bring Them In
}

// the keyboard brought layers home: its layers.json changed since this Mac's last sync and this Mac's didn't. At home
// base it isn't pulled into the repo until the user says so: sync-decision.json {"file": "layers.json",
// "keep_keyboard": ["(bring in)"]}, or "keep_keyboard": [] to put this Mac's back on the keyboard instead. Until then
// this Mac's layer saves wait
#[derive(Serialize, Default, Clone)]
pub struct Incoming {
    pub file: String,
    pub writer: String,      // the keyboard's copy's writer: a Mac's name, or "firmware" (a reseed or LAYERS_RESET)
    pub mtime: u32,
    pub cells: Vec<String>,  // the cells it changed, layer.part.row.column
    pub layers: Vec<String>, // the layers they're on
}

#[derive(Serialize, Default, Clone, Copy)]
pub struct Progress {
    pub done: u64,
    pub total: u64,
}

#[derive(Deserialize)]
pub struct Decision {
    pub file: String,
    pub keep_keyboard: Vec<String>, // conflict names to take from the keyboard; the rest keep this Mac's side
}

// a board's own part of the state, in sync/boards/<serial>/state.json
#[derive(Serialize, Deserialize, Default)]
struct BoardState {
    files: BTreeMap<String, FileState>,
}

pub struct Store {
    dir: PathBuf,    // the config folder
    sync: PathBuf,   // its sync/ folder
    board: Option<PathBuf>, // the board in use's folder, sync/boards/<serial>/; None until a board connects
    legacy: BTreeMap<String, FileState>, // state.json's files from before boards had their own, until one takes them
    // the files' part is the board's (board/state.json); the rest is this Mac's (sync/state.json)
    pub state: State,
    elsewhere: HashMap<String, PathBuf>, // files whose copy on this Mac isn't in the config folder
}

// 16 hex digits, from the clock, the process and this Mac's name: random enough to tell two Macs apart
fn new_id(machine: &str) -> String {
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0).hash(&mut h);
    std::process::id().hash(&mut h);
    machine.hash(&mut h);
    format!("{:016x}", h.finish())
}

pub(crate) fn write_atomic(path: &Path, data: &[u8]) -> std::io::Result<()> {
    let tmp = path.with_extension("tmp");
    std::fs::write(&tmp, data)?;
    std::fs::rename(&tmp, path)
}

// this Mac's computer name as up to 8 ascii letters and digits: the first 5 and the last 3, so "Chris's MacBook Pro" and
// "Chris's Mac mini" come out as "ChrisPro" and "Chrisini"
fn default_machine() -> String {
    let name = std::process::Command::new("scutil")
        .args(["--get", "ComputerName"])
        .output()
        .ok()
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .unwrap_or_default();
    let ascii: Vec<char> = name.chars().filter(|c| c.is_ascii_alphanumeric()).collect();
    match ascii.len() {
        0 => "mac".to_string(),
        n if n <= 8 => ascii.iter().collect(),
        n => ascii[..5].iter().chain(ascii[n - 3..].iter()).collect(),
    }
}

impl Store {
    pub fn open(dir: PathBuf) -> Self {
        let sync = dir.join("sync");
        let _ = std::fs::create_dir_all(sync.join("base"));
        let mut state: State = std::fs::read(sync.join("state.json")).ok().and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default();
        if state.machine.is_empty() {
            state.machine = default_machine();
        }
        if state.id.is_empty() {
            state.id = new_id(&state.machine);
        }
        let legacy = std::mem::take(&mut state.files);
        let store = Store { dir, sync, board: None, legacy, state, elsewhere: HashMap::new() };
        store.save_state();
        store
    }

    /// The board connected is this one (its usb serial): its own state and bases from here on. `alone`: it's the only
    /// board of its kind plugged in, so the state from before boards had their own can only be this one's
    /// `board` is its board id (boards.rs), `serial` the half with the cable's, the same until the board id is known
    pub fn use_board(&mut self, board_id: &str, serial: &str, alone: bool) {
        let folder = if board_id.is_empty() { "NOSERIAL".to_string() } else { crate::boards::folder_name(board_id) };
        let board = self.sync.join(crate::boards::BOARDS_DIR).join(&folder);
        if self.board.as_ref() == Some(&board) {
            return;
        }
        if !board.exists() {
            // a board first kept under one of its halves' serials (before 5.48.0, or before its id was known) takes
            // that folder: the half's serial's own first, then any other serial seen for it
            let mut from: Vec<String> = vec![crate::boards::folder_name(serial)];
            from.extend(crate::boards::serials_of(board_id));
            for old in from.iter().filter(|f| !f.is_empty() && **f != folder) {
                let old_dir = self.sync.join(crate::boards::BOARDS_DIR).join(old);
                if old_dir.join("state.json").exists() {
                    match std::fs::rename(&old_dir, &board) {
                        Ok(()) => tracing::info!("sync: board {old}'s state is board {folder}'s (its left half)"),
                        Err(e) => tracing::warn!("sync: couldn't move {} to {}: {e}", old_dir.display(), board.display()),
                    }
                    break;
                }
            }
        }
        let legacy_base = self.sync.join("base");
        let has_legacy = !self.legacy.is_empty() || std::fs::read_dir(&legacy_base).is_ok_and(|mut d| d.next().is_some());
        if !board.exists() && has_legacy && alone {
            // the single board's state becomes this board's
            let _ = std::fs::create_dir_all(&board);
            if legacy_base.exists() {
                if let Err(e) = std::fs::rename(&legacy_base, board.join("base")) {
                    tracing::warn!("sync: couldn't move sync/base to {}: {e}", board.display());
                }
            }
            let previous = self.sync.join("layers-factory.previous.json");
            if previous.exists() {
                let _ = std::fs::rename(&previous, board.join("layers-factory.previous.json"));
            }
            self.state.files = std::mem::take(&mut self.legacy);
            tracing::info!("sync: the state from before boards had their own is board {folder}'s");
        } else {
            let state: BoardState = std::fs::read(board.join("state.json")).ok().and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default();
            self.state.files = state.files;
            if !board.exists() {
                tracing::info!("sync: board {folder} is new to this Mac: no base, so its first sync pushes or merges and never pulls without one");
            }
        }
        let _ = std::fs::create_dir_all(board.join("base"));
        tracing::info!("sync: using board {folder}'s state");
        self.board = Some(board);
        self.save_state();
    }

    pub fn save_state(&self) {
        let shared = State { machine: self.state.machine.clone(), id: self.state.id.clone(), files: self.legacy.clone() };
        if let Ok(json) = serde_json::to_vec_pretty(&shared) {
            if let Err(e) = write_atomic(&self.sync.join("state.json"), &json) {
                tracing::warn!("sync: couldn't save sync/state.json: {e}");
            }
        }
        if let Some(board) = &self.board {
            let own = BoardState { files: self.state.files.clone() };
            if let Ok(json) = serde_json::to_vec_pretty(&own) {
                if let Err(e) = write_atomic(&board.join("state.json"), &json) {
                    tracing::warn!("sync: couldn't save {}/state.json: {e}", board.display());
                }
            }
        }
    }

    pub fn has_board(&self) -> bool {
        self.board.is_some()
    }

    // the board's bases, or none before a board is in use
    fn base(&self, file: &str) -> Option<PathBuf> {
        self.board.as_ref().map(|b| b.join("base").join(file))
    }

    pub fn local_path(&self, file: &str) -> PathBuf {
        self.elsewhere.get(file).cloned().unwrap_or_else(|| self.dir.join(file))
    }

    // where this Mac keeps its copy of file, when that's not the config folder
    pub fn set_local_path(&mut self, file: &str, path: PathBuf) {
        if path == self.dir.join(file) {
            self.elsewhere.remove(file);
        } else {
            self.elsewhere.insert(file.to_string(), path);
        }
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    // a file of the sync's own, in the board's folder (sync/ before a board is in use)
    pub fn sync_path(&self, name: &str) -> PathBuf {
        self.board.as_ref().unwrap_or(&self.sync).join(name)
    }

    // removes this Mac's copy, keeping it as a snapshot first
    pub fn remove_local(&self, file: &str, reason: &str) -> std::io::Result<()> {
        if let Some(old) = self.read_local(file) {
            self.snapshot(file, &old, reason);
            std::fs::remove_file(self.local_path(file))?;
        }
        Ok(())
    }

    // the file is gone from both sides: no base, nothing synced
    pub fn forget(&mut self, file: &str) {
        if let Some(base) = self.base(file) {
            let _ = std::fs::remove_file(base);
        }
        self.state.files.remove(file);
        self.save_state();
    }

    pub fn read_local(&self, file: &str) -> Option<Vec<u8>> {
        std::fs::read(self.local_path(file)).ok()
    }

    pub fn read_base(&self, file: &str) -> Option<Vec<u8>> {
        std::fs::read(self.base(file)?).ok()
    }

    // both sides now hold these bytes
    pub fn set_synced(&mut self, file: &str, data: &[u8], crc: u32, generation: u32) {
        match self.base(file) {
            Some(base) => {
                if let Err(e) = write_atomic(&base, data) {
                    tracing::warn!("sync: couldn't save the base of {file}: {e}");
                }
            }
            None => tracing::warn!("sync: no board in use, so the base of {file} isn't kept"),
        }
        self.state.files.insert(file.to_string(), FileState { crc, generation });
        self.save_state();
    }

    // replaces this Mac's copy, keeping the old one as a snapshot first
    pub fn replace_local(&self, file: &str, data: &[u8], reason: &str) -> std::io::Result<()> {
        if let Some(old) = self.read_local(file) {
            if old == data {
                return Ok(());
            }
            self.snapshot(file, &old, reason);
        }
        write_atomic(&self.local_path(file), data)
    }

    fn snapshot(&self, file: &str, data: &[u8], reason: &str) {
        let folder = self.sync.join("snapshots").join(file);
        let _ = std::fs::create_dir_all(&folder);
        let name = format!("{}-{reason}", chrono::Local::now().format("%Y%m%d-%H%M%S"));
        if let Err(e) = std::fs::write(folder.join(&name), data) {
            tracing::warn!("sync: couldn't snapshot {file}: {e}");
            return;
        }
        // names start with the time, so sorting them sorts by age
        let mut all: Vec<PathBuf> = std::fs::read_dir(&folder).map(|d| d.filter_map(|e| e.ok().map(|e| e.path())).collect()).unwrap_or_default();
        all.sort();
        for old in all.iter().take(all.len().saturating_sub(SNAPSHOTS)) {
            let _ = std::fs::remove_file(old);
        }
    }

    pub fn unix_now() -> u32 {
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as u32).unwrap_or(0)
    }

    pub fn now() -> String {
        chrono::Local::now().format("%Y-%m-%dT%H:%M:%S").to_string()
    }

    pub fn write_status(&self, status: &Status) {
        let mut status = status.clone();
        status.at = Self::now();
        if let Ok(json) = serde_json::to_vec_pretty(&status) {
            let _ = write_atomic(&self.dir.join("sync-status.json"), &json);
        }
    }

    // the menu-bar app's Sync Now, taken (and removed) once; its contents don't matter
    pub fn take_sync_request(&self) -> bool {
        let path = self.dir.join("sync-request.json");
        path.exists() && std::fs::remove_file(&path).is_ok()
    }

    // the menu-bar app's answer to a conflict, taken (and removed) once
    pub fn take_decision(&self) -> Option<Decision> {
        let path = self.dir.join("sync-decision.json");
        let data = std::fs::read(&path).ok()?;
        let _ = std::fs::remove_file(&path);
        match serde_json::from_slice(&data) {
            Ok(d) => Some(d),
            Err(e) => {
                tracing::warn!("sync: ignoring sync-decision.json: {e}");
                None
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fresh(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("qmk-hid-host-test-boards-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("sync/base")).unwrap();
        dir
    }

    // a sync/ from before boards had their own: one file synced, its base kept
    fn legacy(dir: &Path) {
        std::fs::write(dir.join("sync/base/profiles.json"), b"old base").unwrap();
        let state = r#"{"machine": "mac", "id": "0123456789abcdef", "files": {"profiles.json": {"crc": 7, "generation": 3}}}"#;
        std::fs::write(dir.join("sync/state.json"), state).unwrap();
    }

    #[test]
    fn the_only_board_takes_over_the_old_state() {
        let dir = fresh("adopt");
        legacy(&dir);
        let mut store = Store::open(dir.clone());
        assert_eq!(store.read_base("profiles.json"), None, "no board yet, so no base");
        store.use_board("4c0041", "4c0041", true);
        assert_eq!(store.read_base("profiles.json").as_deref(), Some(&b"old base"[..]));
        assert_eq!(store.state.files.get("profiles.json").map(|f| f.crc), Some(7));
        assert!(dir.join("sync/boards/4C0041/base/profiles.json").exists());
        assert!(!dir.join("sync/base").exists());
        // the Mac's own part stays shared, and the files left it
        let shared: State = serde_json::from_slice(&std::fs::read(dir.join("sync/state.json")).unwrap()).unwrap();
        assert_eq!(shared.id, "0123456789abcdef");
        assert!(shared.files.is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_board_beside_another_starts_with_no_base() {
        let dir = fresh("beside");
        legacy(&dir);
        let mut store = Store::open(dir.clone());
        store.use_board("DEV", "DEV", false);
        assert_eq!(store.read_base("profiles.json"), None);
        assert!(store.state.files.is_empty());
        // the old state waits for the board it was
        store.set_synced("layers.json", b"x", 1, 1);
        let mut again = Store::open(dir.clone());
        again.use_board("MAIN", "MAIN", true);
        assert_eq!(again.read_base("profiles.json").as_deref(), Some(&b"old base"[..]));
        assert_eq!(again.read_base("layers.json"), None, "the dev board's base stays the dev board's");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_board_kept_under_its_right_half_moves_to_its_board_id() {
        let dir = fresh("moved");
        let mut store = Store::open(dir.clone());
        store.use_board("RIGHT", "RIGHT", true);
        store.set_synced("profiles.json", b"kept", 4, 1);
        // the halves' ids come in: the board is its left half's
        store.use_board("LEFT", "RIGHT", true);
        assert_eq!(store.read_base("profiles.json").as_deref(), Some(&b"kept"[..]));
        assert!(dir.join("sync/boards/LEFT/state.json").exists());
        assert!(!dir.join("sync/boards/RIGHT").exists());
        // the cable moved to the left half: the same board
        let mut again = Store::open(dir.clone());
        again.use_board("LEFT", "LEFT", true);
        assert_eq!(again.state.files.get("profiles.json").map(|f| f.crc), Some(4));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn each_board_keeps_its_own_base() {
        let dir = fresh("own");
        let mut store = Store::open(dir.clone());
        store.use_board("A", "A", true);
        store.set_synced("profiles.json", b"a's", 1, 1);
        store.use_board("B", "B", false);
        assert_eq!(store.read_base("profiles.json"), None);
        store.set_synced("profiles.json", b"b's", 2, 1);
        store.use_board("A", "A", false);
        assert_eq!(store.read_base("profiles.json").as_deref(), Some(&b"a's"[..]));
        assert_eq!(store.state.files.get("profiles.json").map(|f| f.crc), Some(1));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
