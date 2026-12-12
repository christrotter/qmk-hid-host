// This Mac's side of the sync, in a sync/ folder next to the config:
//   sync/state.json             this Mac's name for the keyboard's writer field, and per file the checksum and keyboard
//                               generation at the last sync
//   sync/base/<file>            each file's bytes as of the last sync: the base a three-way merge compares against
//   sync/snapshots/<file>/<t>   this Mac's copy from just before a pull or merge overwrote it, newest SNAPSHOTS kept
// and, for the menu-bar app, next to the config:
//   sync-status.json            what the sync is doing, and any conflict waiting for a decision
//   sync-decision.json          written by the menu-bar app: which side to keep for each conflict
//   sync-request.json           written by the menu-bar app's Sync Now: compare every file at the next tick

use std::collections::BTreeMap;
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

pub struct Store {
    dir: PathBuf,    // the config folder
    sync: PathBuf,   // its sync/ folder
    pub state: State,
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
        let store = Store { dir, sync, state };
        store.save_state();
        store
    }

    pub fn save_state(&self) {
        if let Ok(json) = serde_json::to_vec_pretty(&self.state) {
            if let Err(e) = write_atomic(&self.sync.join("state.json"), &json) {
                tracing::warn!("sync: couldn't save sync/state.json: {e}");
            }
        }
    }

    pub fn local_path(&self, file: &str) -> PathBuf {
        self.dir.join(file)
    }

    pub fn read_local(&self, file: &str) -> Option<Vec<u8>> {
        std::fs::read(self.local_path(file)).ok()
    }

    pub fn read_base(&self, file: &str) -> Option<Vec<u8>> {
        std::fs::read(self.sync.join("base").join(file)).ok()
    }

    // both sides now hold these bytes
    pub fn set_synced(&mut self, file: &str, data: &[u8], crc: u32, generation: u32) {
        if let Err(e) = write_atomic(&self.sync.join("base").join(file), data) {
            tracing::warn!("sync: couldn't save the base of {file}: {e}");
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
