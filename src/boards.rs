// More than one board of a kind plugged in at once (the firmware's multiple-boards.md, phase 1). A device entry in the
// config matches by USB product id and usage page, which every board of that kind shares; the USB serial (the chip's
// unique id, which QMK sends by default on ChibiOS) tells them apart. For each entry a watcher lists every matching
// device once a second and picks the one the host uses, its *active* board:
//   - the entry's `serial`, when the config sets one (Settings' Keyboard and Pedals rows), and only that one
//   - else the one already connected, while it's still there
//   - else the only one plugged in
//   - else the one this Mac synced with last (sync/boards/<serial>/), if it's plugged in
//   - else none: two or more and nothing to choose by, so the app asks
// The connect thread (keyboard.rs) opens only the active board. Every other matching board gets `_INACTIVE` (0x18)
// once a second on a small thread of its own, so its appsense cell says INACTIVE instead of looking broken; it gets
// nothing else, and none of its packets reach the host's channels. usb-devices.json, next to the config, lists them
// all for the menu-bar app.
//
// A board is two halves, and either can have the cable, so its USB serial changes when the cable moves. Its *board id*
// is its left half's chip id, written as that half's serial (phase 2, firmware 5.48.0's `_FIRMWARE` `FW_UID`): the
// host learns it from the board's reply, keeps every serial it has seen for a board in boards.json next to the
// config, and keys the sync state and the config's `serial` by it. A board it hasn't learned yet is its serial.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Duration;

use hidapi::HidApi;
use serde::Serialize;

use crate::config::{config_dir, Device};

/// `_INACTIVE` (0x18, host to keyboard, no data; firmware 5.41.0, `_IDENT` byte 19)
pub const INACTIVE_TYPE: u8 = 0x18;
const SOURCE_ID: [u8; 2] = [0xBA, 0xCE];
/// how often the watcher lists the devices, and an inactive board is told so: under the firmware's
/// UI_HEARTBEAT_TIMEOUT (2.5 s), as the heartbeat is
const EVERY: Duration = Duration::from_secs(1);
/// an inactive board without a known board id is asked for it every this many passes
const UID_ASK_EVERY: u32 = 5;
pub const DEVICES_FILE: &str = "usb-devices.json";
/// flash-board.json, next to the config: the board Build & Flash's Board popup has picked, `{"entry", "board",
/// "updated"}` (ms since the epoch), when it isn't the one the host uses. The host's own board stays as it is: picked.rs
/// talks to the picked one on a link of its own. The app rewrites it every few seconds while the pick is on another
/// board, and deletes it when it's back
pub const OVERRIDE_FILE: &str = "flash-board.json";
/// a flash-board.json older than this is left behind (the app quit): ignored
const OVERRIDE_FRESH: Duration = Duration::from_secs(15);
/// sync/boards/<board id>/: each board's own sync state (sync/store.rs)
pub const BOARDS_DIR: &str = "boards";
/// boards.json, next to the config: every serial seen, and the board it belongs to
pub const REGISTRY_FILE: &str = "boards.json";
/// `_FIRMWARE` (0x11) `FW_UID` (0x0B; firmware 5.48.0, `_IDENT` byte 4 at 2): both halves' chip ids
pub const FIRMWARE_TYPE: u8 = 0x11;
pub const UID_SUB: u8 = 0x0B;
pub const UID_FEATURE_VERSION: u8 = 2;
const UID_LEN: usize = 12;

/// One matching device on USB.
#[derive(Serialize, Clone, PartialEq, Debug)]
pub struct Seen {
    pub serial: String,
    pub product: String,
    /// the board it's a half of, once known (boards.json); else its serial
    pub board: String,
    /// "active" (the host uses it), "inactive" (told so), or "unusable" (it sends no serial, so it can't be told apart)
    pub state: String,
}

/// One device entry of the config, as usb-devices.json has it.
#[derive(Serialize, Clone, PartialEq, Debug)]
pub struct Entry {
    pub name: String,
    pub product_id: String,
    /// the entry's `serial` in the config, if set
    pub wanted: Option<String>,
    /// and the board it belongs to (boards.json), so the app shows a pick made by either half as its board
    pub wanted_board: Option<String>,
    /// every serial seen for that board, both halves once known: the Bootloader tab refuses them all
    pub wanted_serials: Vec<String>,
    /// the board Build & Flash's Board popup picked (flash-board.json), while it's fresh: picked.rs opens it on a link of
    /// its own, and the host's board stays as it is
    pub flash_pick: Option<String>,
    /// the board the host uses (the same as `active`; the app's popup marks it "(in use)"): its serial, and its board id
    pub default_active: Option<String>,
    pub default_board: Option<String>,
    /// the board the host uses, if any: its serial (the half with the cable)
    pub active: Option<String>,
    /// and its board id
    pub active_board: Option<String>,
    /// why none is, or how this one was picked
    pub reason: String,
    pub devices: Vec<Seen>,
}

/// How the active board was picked, or why none was.
#[derive(Debug, PartialEq)]
pub enum Choice {
    Open(String, &'static str),
    None(&'static str),
}

/// Picks the active board from the serials plugged in. `wanted` is the config's, `connected` the one open now,
/// `last_synced` the board this Mac synced with last. Serials compare without regard to case.
pub fn choose(present: &[String], wanted: Option<&str>, connected: Option<&str>, last_synced: Option<&str>) -> Choice {
    let find = |s: &str| present.iter().find(|p| p.eq_ignore_ascii_case(s)).cloned();
    if let Some(w) = wanted.filter(|w| !w.is_empty()) {
        return find(w).map_or(Choice::None("the board picked in Settings isn't plugged in"), |s| Choice::Open(s, "picked in Settings"));
    }
    if let Some(c) = connected.and_then(find) {
        return Choice::Open(c, "already connected");
    }
    match present.len() {
        0 => return Choice::None("none plugged in"),
        1 => return Choice::Open(present[0].clone(), "the only one plugged in"),
        _ => {}
    }
    if let Some(l) = last_synced.and_then(find) {
        return Choice::Open(l, "the one this Mac synced with last");
    }
    Choice::None("more than one plugged in: pick one in Settings")
}

/// A serial as a folder name: hex and nothing else, so it can't leave sync/boards/
pub fn folder_name(serial: &str) -> String {
    serial.chars().filter(|c| c.is_ascii_alphanumeric()).collect::<String>().to_ascii_uppercase()
}

/// A chip id as QMK's USB serial prints it: the 12 bytes in hex, then the 4 zero bytes of the rest of `hardware_id_t`
pub fn uid_serial(id: &[u8]) -> String {
    let mut s: String = id.iter().map(|b| format!("{b:02X}")).collect();
    s.push_str("00000000");
    s
}

/// Both halves, as an `FW_UID` reply gives them
#[derive(Debug, PartialEq, Clone)]
pub struct Halves {
    /// the half that answered (the one with the cable), as a serial
    pub this: String,
    /// the other half, once the halves have swapped ids
    pub other: Option<String>,
    pub this_left: bool,
}

impl Halves {
    /// the board id: the left half's serial, if it's known which that is
    pub fn board(&self) -> Option<String> {
        if self.this_left {
            Some(self.this.clone())
        } else {
            self.other.clone()
        }
    }
}

/// An `FW_UID` reply: [6] flags (0x01 the other's id known, 0x02 this half is the left), [7..18] this half's id,
/// [19..30] the other's. None if it isn't one, or the id is blank (a device that doesn't know the request)
pub fn parse_uids(r: &[u8]) -> Option<Halves> {
    if r.len() < 7 + 2 * UID_LEN || r[2] != FIRMWARE_TYPE || r[3] != UID_SUB {
        return None;
    }
    let this = &r[7..7 + UID_LEN];
    if this.iter().all(|b| *b == 0) {
        return None;
    }
    let other = &r[7 + UID_LEN..7 + 2 * UID_LEN];
    let other_known = r[6] & 0x01 != 0 && other.iter().any(|b| *b != 0);
    Some(Halves { this: uid_serial(this), other: other_known.then(|| uid_serial(other)), this_left: r[6] & 0x02 != 0 })
}

/// serial -> board id, as boards.json keeps them
type Registry = BTreeMap<String, String>;

fn read_registry(dir: &Path) -> Registry {
    #[derive(serde::Deserialize)]
    struct File {
        #[serde(default)]
        serials: Registry,
    }
    std::fs::read(dir.join(REGISTRY_FILE)).ok().and_then(|d| serde_json::from_slice::<File>(&d).ok()).map(|f| f.serials).unwrap_or_default()
}

/// The board a serial belongs to: the one learned for it, or the serial itself
pub fn board_of(serial: &str) -> String {
    let key = folder_name(serial);
    with(|b| b.registry.get(&key).cloned()).unwrap_or(key)
}

/// Every serial seen for a board, the board's own included
pub fn serials_of(board: &str) -> Vec<String> {
    let board = folder_name(board);
    let mut v: Vec<String> = with(|b| b.registry.iter().filter(|(_, v)| **v == board).map(|(k, _)| k.clone()).collect());
    if !v.contains(&board) {
        v.push(board);
    }
    v
}

/// Whether the board id of this serial is known: it's in boards.json
pub fn known(serial: &str) -> bool {
    with(|b| b.registry.contains_key(&folder_name(serial)))
}

/// What an FW_UID reply says: both halves' serials belong to its board. Only a reply that knows the board id (the
/// left half's) teaches anything; boards.json is rewritten when it changed
pub fn learn(halves: &Halves) {
    let Some(board) = halves.board().map(|b| folder_name(&b)) else {
        return;
    };
    let serials: Vec<String> = std::iter::once(halves.this.clone()).chain(halves.other.clone()).map(|s| folder_name(&s)).collect();
    let changed = with(|b| {
        let mut changed = false;
        for s in &serials {
            if b.registry.get(s) != Some(&board) {
                b.registry.insert(s.clone(), board.clone());
                changed = true;
            }
        }
        changed
    });
    if changed {
        tracing::info!("boards: {} {} board {board}", serials.join(" and "), if serials.len() > 1 { "are" } else { "is" });
        write_registry(&config_dir());
    }
}

fn write_registry(dir: &Path) {
    let serials = with(|b| b.registry.clone());
    let json = serde_json::to_vec_pretty(&serde_json::json!({"serials": serials})).unwrap_or_default();
    if let Err(e) = crate::sync::write_file(&dir.join(REGISTRY_FILE), &json) {
        tracing::warn!("couldn't write {REGISTRY_FILE}: {e}");
    }
}

/// The plugged-in serial that `want` names, as a serial or a board id, if any
pub fn present_for(present: &[String], want: &str) -> Option<String> {
    present_in(present, want, board_of)
}

// `want` is the serial itself, or any half of the same board: a pick made by the right half's serial (before the
// board id was known) still finds the board with the cable in its left half
fn present_in(present: &[String], want: &str, board_of: impl Fn(&str) -> String) -> Option<String> {
    let want = folder_name(want);
    let board = board_of(&want);
    present.iter().find(|p| folder_name(p) == want).or_else(|| present.iter().find(|p| board_of(p) == board)).cloned()
}

/// Build & Flash's pick for an entry, from flash-board.json, if it's fresh
pub fn flash_pick(dir: &Path, entry: &str) -> Option<String> {
    let data = std::fs::read(dir.join(OVERRIDE_FILE)).ok()?;
    let v: serde_json::Value = serde_json::from_slice(&data).ok()?;
    if v.get("entry")?.as_str()? != entry {
        return None;
    }
    let updated = v.get("updated")?.as_u64()?;
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).ok()?.as_millis() as u64;
    if now.saturating_sub(updated) > OVERRIDE_FRESH.as_millis() as u64 {
        return None;
    }
    v.get("board")?.as_str().filter(|b| !b.is_empty()).map(str::to_string)
}

/// The board this Mac synced with last: the sync/boards/ folder whose state.json changed last.
pub fn last_synced(sync_dir: &Path) -> Option<String> {
    std::fs::read_dir(sync_dir.join(BOARDS_DIR))
        .ok()?
        .filter_map(|e| e.ok())
        .filter_map(|e| Some((e.path().join("state.json").metadata().ok()?.modified().ok()?, e.file_name().into_string().ok()?)))
        .max()
        .map(|(_, name)| name)
}

struct Boards {
    /// per entry: the active board's serial, for the connect thread
    active: HashMap<String, String>,
    /// per entry: the serial its connect thread has open
    connected: HashMap<String, String>,
    /// (entry, serial) being told they're inactive: keyed by entry, since each entry's watcher prunes only its own
    /// boards (issue 56: a shared set was emptied every second by the other entries' watchers)
    inactive: HashSet<(String, String)>,
    /// what usb-devices.json says, by entry
    entries: BTreeMap<String, Entry>,
    /// boards.json: serial -> board id
    registry: Registry,
    /// per entry: the board it would use without Build & Flash's pick, so it goes back to it when the pick ends
    defaults: HashMap<String, String>,
}

static BOARDS: Mutex<Option<Boards>> = Mutex::new(None);

fn with<T>(f: impl FnOnce(&mut Boards) -> T) -> T {
    let mut guard = BOARDS.lock().unwrap();
    let boards = guard.get_or_insert_with(|| Boards {
        active: HashMap::new(),
        connected: HashMap::new(),
        inactive: HashSet::new(),
        entries: BTreeMap::new(),
        registry: read_registry(&config_dir()),
        defaults: HashMap::new(),
    });
    f(boards)
}

/// The board the entry's connect thread should open, if one is picked.
pub fn active(name: &str) -> Option<String> {
    with(|b| b.active.get(name).cloned())
}

/// The entry's connect thread opened this board (Some), or lost it (None).
pub fn set_connected(name: &str, serial: Option<&str>) {
    with(|b| match serial {
        Some(s) => {
            b.connected.insert(name.to_string(), s.to_string());
        }
        None => {
            b.connected.remove(name);
        }
    });
}

/// Every board the host uses or was told to use, across the entries: each one's active board, the one its connect
/// thread has open, and the one picked in Settings. The Bootloader tab's requests refuse these without live_board
pub fn in_use() -> Vec<String> {
    with(|b| {
        let mut v: Vec<String> = b.active.values().chain(b.connected.values()).cloned().collect();
        v.extend(b.entries.values().filter_map(|e| e.wanted.clone()));
        // the board it goes back to once Build & Flash's pick ends
        v.extend(b.entries.values().filter_map(|e| e.default_active.clone()));
        // the pick is a board id: both its halves' serials
        let boards: Vec<String> = b.entries.values().filter_map(|e| e.wanted.clone()).map(|w| folder_name(&w)).collect();
        v.extend(b.registry.iter().filter(|(_, board)| boards.contains(board)).map(|(serial, _)| serial.clone()));
        v.retain(|s| !s.is_empty());
        v.sort();
        v.dedup();
        v
    })
}

/// The board with the keyboard's files (the file sync's): a connected entry that may have them (`_IDENT`), its serial,
/// and whether it's the only one of its kind plugged in.
pub fn files_board() -> Option<(String, bool)> {
    let connected: Vec<(String, String)> = with(|b| {
        let mut c: Vec<(String, String)> = b.connected.iter().map(|(n, s)| (n.clone(), s.clone())).collect();
        c.sort();
        c
    });
    let (name, serial) = connected.into_iter().find(|(n, _)| crate::ident::IDENTS.may_have(n, crate::ident::FILES))?;
    let alone = with(|b| b.entries.get(&name).map_or(true, |e| e.devices.len() <= 1));
    Some((serial, alone))
}

/// The board picked in Build & Flash's Board popup, when it isn't the one the host uses: the usb serial of its half
/// plugged in, for picked.rs to open
pub fn picked_serial() -> Option<String> {
    with(|b| {
        b.entries.values().find_map(|e| {
            let pick = folder_name(e.flash_pick.as_deref()?);
            let d = e.devices.iter().find(|d| !d.serial.is_empty() && (folder_name(&d.serial) == pick || folder_name(&d.board) == pick))?;
            (e.active.as_deref() != Some(d.serial.as_str())).then(|| d.serial.clone())
        })
    })
}

/// Every device of this product plugged in that has a serial, and its state ("active" or "inactive"), for pedals.rs
pub fn plugged(product_id: u16) -> Vec<(String, String)> {
    let pid = format!("0x{product_id:04x}");
    with(|b| {
        let entries = b.entries.values().filter(|e| e.product_id == pid);
        entries.flat_map(|e| &e.devices).filter(|d| !d.serial.is_empty()).map(|d| (d.serial.clone(), d.state.clone())).collect()
    })
}

/// The serial of a hidapi device, if it sent one.
pub fn serial_of(info: &hidapi::DeviceInfo) -> Option<String> {
    info.serial_number().map(str::trim).filter(|s| !s.is_empty()).map(str::to_string)
}

/// Starts the entry's watcher: lists its devices every second, picks the active board, tells the others they're
/// inactive, and keeps usb-devices.json up to date.
pub fn watch(device: &Device) {
    let name = device.name.clone().unwrap_or_else(|| "Unknown Device".to_string());
    let pid = device.product_id;
    let usage = device.usage.unwrap_or(0x61);
    let usage_page = device.usage_page.unwrap_or(0xff60);
    let wanted = device.serial.clone();
    std::thread::spawn(move || {
        let mut api = match HidApi::new() {
            Ok(api) => api,
            Err(e) => {
                tracing::error!("{name}: couldn't list usb devices: {e}");
                return;
            }
        };
        let mut logged: Option<Entry> = None;
        loop {
            if let Err(e) = api.refresh_devices() {
                tracing::warn!("{name}: couldn't list usb devices: {e}");
            }
            // sorted by serial: hidapi lists them in no fixed order, and usb-devices.json must only change when they do
            let mut matching: Vec<hidapi::DeviceInfo> = api
                .device_list()
                .filter(|d| d.product_id() == pid && d.usage() == usage && d.usage_page() == usage_page)
                .cloned()
                .collect();
            matching.sort_by_key(|d| serial_of(d).unwrap_or_default());
            let mut present: Vec<String> = matching.iter().filter_map(serial_of).collect();
            present.sort();
            present.dedup();
            let unusable = matching.iter().filter(|d| serial_of(d).is_none()).count();
            let sync_dir = config_dir().join("sync");
            // the config's pick and the last sync are board ids (or serials, from before): each to the serial plugged in
            // for it, so a board picked by its left half is found with the cable in the right
            let wanted_now = wanted.as_deref().filter(|w| !w.is_empty()).map(|w| present_for(&present, w).unwrap_or_else(|| w.to_string()));
            let last = last_synced(&sync_dir).and_then(|l| present_for(&present, &l));
            // the board it would use: "already connected" goes by the last such board, not the one open, so a board
            // opened for Build & Flash's pick doesn't stay once the pick ends
            let previous = with(|b| b.defaults.get(&name).cloned());
            let choice = choose(&present, wanted_now.as_deref().or(wanted.as_deref()), previous.as_deref(), last.as_deref());
            let (default_active, default_reason) = match &choice {
                Choice::Open(s, why) => (Some(s.clone()), *why),
                Choice::None(why) => (None, *why),
            };
            with(|b| match &default_active {
                Some(s) => b.defaults.insert(name.clone(), s.clone()),
                None => b.defaults.remove(&name),
            });
            // Build & Flash's pick doesn't change the board the host uses (2026-12-24: taking it over moved the sync,
            // profiles and the rest to the board being flashed); picked.rs reaches it on a link of its own
            let pick = flash_pick(&config_dir(), &name);
            let (active, reason) = (default_active.clone(), default_reason);
            // a device that sends no serial can only be used while it's the only one: today's behaviour
            let (active, reason) = if present.is_empty() && unusable == 1 && wanted.is_none() {
                (Some(String::new()), "the only one plugged in (it sends no serial)")
            } else {
                (active, reason)
            };
            let entry = Entry {
                name: name.clone(),
                product_id: format!("0x{pid:04x}"),
                wanted: wanted.clone(),
                wanted_board: wanted.as_deref().filter(|w| !w.is_empty()).map(board_of),
                wanted_serials: wanted.as_deref().filter(|w| !w.is_empty()).map(|w| serials_of(&board_of(w))).unwrap_or_default(),
                flash_pick: pick.clone(),
                default_active: default_active.clone(),
                default_board: default_active.as_deref().filter(|s| !s.is_empty()).map(board_of),
                active: active.clone().filter(|s| !s.is_empty()),
                active_board: active.as_deref().filter(|s| !s.is_empty()).map(board_of),
                reason: reason.to_string(),
                devices: matching
                    .iter()
                    .map(|d| {
                        let serial = serial_of(d).unwrap_or_default();
                        let state = if active.as_deref() == Some(serial.as_str()) {
                            "active"
                        } else if serial.is_empty() {
                            "unusable"
                        } else {
                            "inactive"
                        };
                        let board = if serial.is_empty() { String::new() } else { board_of(&serial) };
                        Seen { serial, product: d.product_string().unwrap_or("").to_string(), board, state: state.to_string() }
                    })
                    .collect(),
            };
            if logged.as_ref() != Some(&entry) {
                if entry.devices.len() > 1 || logged.as_ref().is_some_and(|l| l.devices.len() > 1) {
                    tracing::info!("{name}: {} plugged in, active {} ({})", entry.devices.len(), entry.active.as_deref().unwrap_or("none"), entry.reason);
                }
                logged = Some(entry.clone());
            }
            let others: Vec<(String, hidapi::DeviceInfo)> = matching
                .iter()
                .filter_map(|d| Some((serial_of(d)?, d.clone())))
                .filter(|(s, _)| active.as_deref() != Some(s.as_str()))
                .collect();
            let changed = with(|b| {
                match &active {
                    Some(s) => b.active.insert(name.clone(), s.clone()),
                    None => b.active.remove(&name),
                };
                let changed = b.entries.get(&name) != Some(&entry);
                b.entries.insert(name.clone(), entry);
                // a board no longer here, or now active, stops being told it's inactive (its thread sees it's gone)
                b.inactive.retain(|(n, s)| *n != name || others.iter().any(|(o, _)| o == s));
                changed
            });
            for (serial, info) in others {
                tell_inactive(&name, serial, info);
            }
            if changed {
                write_devices(&config_dir());
            }
            std::thread::sleep(EVERY);
        }
    });
}

/// A thread that sends `_INACTIVE` to a board once a second, until it's unplugged or becomes active. Only one per
/// board; it opens the device for itself and reads nothing back.
fn tell_inactive(name: &str, serial: String, info: hidapi::DeviceInfo) {
    let key = (name.to_string(), serial.clone());
    let started = with(|b| b.inactive.insert(key.clone()));
    if !started {
        return;
    }
    let name = name.to_string();
    std::thread::spawn(move || {
        tracing::info!("{name}: {serial} is plugged in but not the active board: telling it it's inactive");
        let mut packet = [0u8; 32];
        packet[0..2].copy_from_slice(&SOURCE_ID);
        packet[2] = INACTIVE_TYPE;
        let device = HidApi::new().ok().and_then(|api| info.open_device(&api).ok());
        let Some(device) = device else {
            tracing::warn!("{name}: couldn't open {serial} to tell it it's inactive");
            // not taken off the list, so it isn't tried every second; the watcher drops it when it's unplugged
            return;
        };
        // and asks for both halves' ids (FW_UID), so the board it belongs to is known before anyone picks it; a
        // firmware before 5.48.0 doesn't answer, and it's asked again every few seconds until a reply names the board
        let mut ask = [0u8; 32];
        ask[0..2].copy_from_slice(&SOURCE_ID);
        ask[2] = FIRMWARE_TYPE;
        ask[3] = UID_SUB;
        let mut asked: u32 = 0;
        let mut buf = [0u8; 32];
        loop {
            let still = with(|b| b.inactive.contains(&key) && b.active.get(&name) != Some(&serial));
            if !still || device.write(&packet).is_err() {
                break;
            }
            if !known(&serial) && asked % UID_ASK_EVERY == 0 {
                let _ = device.write(&ask);
            }
            asked = asked.wrapping_add(1);
            // what it sends (telemetry and the like need the heartbeat, so little) is read and dropped, but an id reply
            while matches!(device.read_timeout(&mut buf, 0), Ok(n) if n > 0) {
                if let Some(halves) = parse_uids(&buf) {
                    learn(&halves);
                }
            }
            std::thread::sleep(EVERY);
        }
        with(|b| b.inactive.remove(&key));
        tracing::info!("{name}: stopped telling {serial} it's inactive");
    });
}

/// usb-devices.json: every entry, the devices it matches and which is active
fn write_devices(dir: &Path) {
    let entries: Vec<Entry> = with(|b| b.entries.values().cloned().collect());
    let json = serde_json::to_vec_pretty(&serde_json::json!({"entries": entries})).unwrap_or_default();
    if let Err(e) = crate::sync::write_file(&dir.join(DEVICES_FILE), &json) {
        tracing::warn!("couldn't write {DEVICES_FILE}: {e}");
    }
}

/// sync/boards/<board id>/ for a board
#[allow(dead_code)]
pub fn board_dir(sync_dir: &Path, board: &str) -> PathBuf {
    sync_dir.join(BOARDS_DIR).join(folder_name(board))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(v: &[&str]) -> Vec<String> {
        v.iter().map(|x| x.to_string()).collect()
    }

    #[test]
    fn one_board_is_used() {
        assert_eq!(choose(&s(&["A"]), None, None, None), Choice::Open("A".into(), "the only one plugged in"));
    }

    #[test]
    fn none_plugged_in() {
        assert_eq!(choose(&[], None, None, Some("A")), Choice::None("none plugged in"));
    }

    #[test]
    fn the_picked_board_and_only_it() {
        assert_eq!(choose(&s(&["A", "B"]), Some("b"), Some("A"), Some("A")), Choice::Open("B".into(), "picked in Settings"));
        assert_eq!(choose(&s(&["A"]), Some("B"), Some("A"), None), Choice::None("the board picked in Settings isn't plugged in"));
    }

    #[test]
    fn a_second_board_doesnt_take_over() {
        assert_eq!(choose(&s(&["A", "B"]), None, Some("B"), Some("A")), Choice::Open("B".into(), "already connected"));
    }

    #[test]
    fn two_boards_go_by_the_last_sync() {
        assert_eq!(choose(&s(&["A", "B"]), None, None, Some("B")), Choice::Open("B".into(), "the one this Mac synced with last"));
    }

    #[test]
    fn two_boards_and_nothing_to_go_by_open_none() {
        assert_eq!(choose(&s(&["A", "B"]), None, None, Some("C")), Choice::None("more than one plugged in: pick one in Settings"));
        assert_eq!(choose(&s(&["A", "B"]), Some(""), None, None), Choice::None("more than one plugged in: pick one in Settings"));
    }

    fn uid_reply(flags: u8, this: &[u8], other: &[u8]) -> Vec<u8> {
        let mut r = vec![0u8; 32];
        r[0] = 0xF0;
        r[1] = 0x22;
        r[2] = FIRMWARE_TYPE;
        r[3] = UID_SUB;
        r[6] = flags;
        r[7..7 + this.len()].copy_from_slice(this);
        r[19..19 + other.len()].copy_from_slice(other);
        r
    }

    const LEFT: [u8; 12] = [0x4C, 0x00, 0x41, 0x00, 0x16, 0x51, 0x35, 0x33, 0x38, 0x37, 0x30, 0x37];
    const RIGHT: [u8; 12] = [0x4C, 0x00, 0x42, 0x00, 0x16, 0x51, 0x35, 0x33, 0x38, 0x37, 0x30, 0x37];

    #[test]
    fn a_uid_is_written_as_qmk_writes_the_serial() {
        assert_eq!(uid_serial(&LEFT), "4C004100165135333837303700000000");
    }

    #[test]
    fn the_board_is_the_left_halfs() {
        let from_left = parse_uids(&uid_reply(0x03, &LEFT, &RIGHT)).unwrap();
        let from_right = parse_uids(&uid_reply(0x01, &RIGHT, &LEFT)).unwrap();
        assert_eq!(from_left.board().as_deref(), Some("4C004100165135333837303700000000"));
        assert_eq!(from_right.board(), from_left.board());
        assert_eq!(from_right.this, "4C004200165135333837303700000000");
    }

    #[test]
    fn the_right_half_alone_doesnt_know_its_board() {
        let h = parse_uids(&uid_reply(0x00, &RIGHT, &[])).unwrap();
        assert_eq!(h.other, None);
        assert_eq!(h.board(), None);
        // the left half alone does: it's the board
        assert!(parse_uids(&uid_reply(0x02, &LEFT, &[])).unwrap().board().is_some());
    }

    #[test]
    fn a_blank_or_other_reply_is_none() {
        assert_eq!(parse_uids(&uid_reply(0x03, &[0; 12], &RIGHT)), None);
        let mut info = uid_reply(0x03, &LEFT, &RIGHT);
        info[3] = 0x01;
        assert_eq!(parse_uids(&info), None);
    }

    #[test]
    fn a_pick_finds_its_board_by_either_half() {
        let reg = |s: &str| if s == "R" || s == "L" { "L".to_string() } else { s.to_string() };
        // picked by the right half's serial, the cable now in the left
        assert_eq!(present_in(&s(&["L", "X"]), "r", reg).as_deref(), Some("L"));
        // picked by the board id, the cable in the right
        assert_eq!(present_in(&s(&["R", "X"]), "L", reg).as_deref(), Some("R"));
        assert_eq!(present_in(&s(&["X"]), "R", reg), None);
    }

    #[test]
    fn a_flash_pick_is_read_while_fresh() {
        let dir = std::env::temp_dir().join(format!("boards-pick-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64;
        let write = |updated: u64| std::fs::write(dir.join(OVERRIDE_FILE), format!(r#"{{"entry": "arcboard_mk22", "board": "4C0042", "updated": {updated}}}"#)).unwrap();
        write(now);
        assert_eq!(flash_pick(&dir, "arcboard_mk22").as_deref(), Some("4C0042"));
        assert_eq!(flash_pick(&dir, "arcpedals_mk2"), None, "another entry's");
        write(now - 60_000);
        assert_eq!(flash_pick(&dir, "arcboard_mk22"), None, "left behind");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn folder_names_stay_in_the_folder() {
        assert_eq!(folder_name("4c00/../x"), "4C00X");
    }
}
