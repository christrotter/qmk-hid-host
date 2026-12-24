// Build & Flash, the host's part (the firmware's build-and-flash.md, step 2): what each half of the keyboard runs, its
// settings, and the way into the bootloader, over raw hid _FIRMWARE (0x11, firmware 5.12.0 and later). The menu-bar app
// does the building and the copying to the bootloader's drive; this side talks to the keyboard for it.
//
// FirmwareSync runs on the sync worker's thread between its passes, so a request never lands in the middle of a sync.
// On each connect it asks both halves who they are, reads the connected half's settings schema and settings, and keeps
// a backup of the settings when they differ from the last one for that half (settings-backups/, next to the config).
// It writes firmware-status.json for the app whenever what it knows changes, and takes the app's requests from
// firmware-request.json: refresh, write-settings (then read back), reboot, bootloader.

use std::path::PathBuf;
use std::time::{Duration, Instant};

use serde_json::{json, Value};
use tokio::sync::broadcast;

use crate::direct::Link;
use crate::keyboard::requests::{self, Matcher, Policy, RequestError, Source, REPLIES};

pub const FIRMWARE_TYPE: u8 = 0x11;
pub const STATUS_FILE: &str = "firmware-status.json";
pub const REQUEST_FILE: &str = "firmware-request.json";
/// the same for the board picked in Build & Flash's Board popup when it isn't the one the host uses (picked.rs): its own
/// connection, so the board in use carries on as it is (the firmware's multiple-boards.md)
pub const PICKED_STATUS_FILE: &str = "firmware-status-picked.json";
pub const PICKED_REQUEST_FILE: &str = "firmware-request-picked.json";
pub const BACKUP_DIR: &str = "settings-backups";

const SOURCE_ID: [u8; 2] = [0xBA, 0xCE];
const SUB_INFO: u8 = 0x01;
const SUB_SCHEMA: u8 = 0x02;
const SUB_READ: u8 = 0x03;
const SUB_WRITE: u8 = 0x04;
const SUB_REBOOT: u8 = 0x05;
const SUB_BOOTLOADER: u8 = 0x06;
const SUB_FACTORY_WIPE: u8 = 0x0A; // firmware 5.42.0 (this half), 5.43.0 (both halves, [10] 0)
// the firmware's keys (firmware.c), so a stray packet can't do these
const KEY_WRITE: &[u8; 4] = b"SETW";
const KEY_REBOOT: &[u8; 4] = b"RBOT";
const KEY_BOOTLOADER: &[u8; 4] = b"FLSH";
const KEY_WIPE: &[u8; 4] = b"WIPE";
const READ_MAX: usize = 22;
const WRITE_MAX: usize = 16;
const STATUS_OK: u8 = 0;

const REPLY_WAIT: Duration = Duration::from_millis(300);
const ATTEMPTS: usize = 3;
const INFO_EVERY: Duration = Duration::from_secs(5);
const BACKUPS_KEPT: usize = 10; // per half

// one half, as it describes itself (or as the other half last passed on)
#[derive(Clone, Debug, PartialEq)]
pub struct Identity {
    pub known: bool,
    pub crc_ready: bool,
    pub master: bool,
    pub left: bool,
    pub halves_differ: bool, // the keyboard's own verdict, firmware_match()
    pub version: [u8; 3],
    pub length: u32,
    pub crc: u32,
    pub split: u32,
    pub qmk_hash: String,
    pub settings_size: u16, // the connected half only
    pub schema_count: u8,
    pub wiped: bool,       // a factory wipe erased this half's settings and files this boot (firmware 5.42.0)
    pub wipe_failed: bool, // one was asked for and didn't finish
}

impl Identity {
    pub fn side(&self) -> &'static str {
        if self.left {
            "left"
        } else {
            "right"
        }
    }

    pub fn version_string(&self) -> String {
        format!("{}.{}.{}", self.version[0], self.version[1], self.version[2])
    }

    pub(crate) fn to_json(&self) -> Value {
        if !self.known {
            return json!({"known": false});
        }
        json!({
            "known": true,
            "side": self.side(),
            "master": self.master,
            "version": self.version_string(),
            // the image's crc-32 over its length, as build.sh's sidecar has it; null until the half has worked it out
            "image": if self.crc_ready { json!({"length": self.length, "crc": format!("0x{:08x}", self.crc)}) } else { Value::Null },
            "split_fingerprint": format!("0x{:08x}", self.split),
            "qmk_hash": self.qmk_hash,
            "wiped": self.wiped,
            "wipe_failed": self.wipe_failed,
        })
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Field {
    pub name: String,
    pub offset: u16,
    pub size: u8,
    pub block: u8,
    pub format: u32,
}

fn be32(b: &[u8]) -> u32 {
    u32::from_be_bytes([b[0], b[1], b[2], b[3]])
}

pub(crate) fn parse_info(r: &[u8]) -> Identity {
    let flags = r[7];
    Identity {
        known: flags & 0x01 != 0,
        crc_ready: flags & 0x02 != 0,
        master: flags & 0x04 != 0,
        left: flags & 0x08 != 0,
        halves_differ: flags & 0x10 != 0,
        version: [r[8], r[9], r[10]],
        length: be32(&r[11..15]),
        crc: be32(&r[15..19]),
        split: be32(&r[19..23]),
        qmk_hash: r[23..29].iter().take_while(|b| **b != 0).map(|b| *b as char).collect(),
        settings_size: u16::from_be_bytes([r[29], r[30]]),
        schema_count: r[31],
        wiped: flags & 0x20 != 0,
        wipe_failed: flags & 0x40 != 0,
    }
}

pub(crate) fn parse_field(r: &[u8]) -> Field {
    Field {
        name: r[16..32].iter().take_while(|b| **b != 0).map(|b| *b as char).collect(),
        offset: u16::from_be_bytes([r[8], r[9]]),
        size: r[10],
        block: r[11],
        format: be32(&r[12..16]),
    }
}

pub(crate) fn hex(data: &[u8]) -> String {
    data.iter().map(|b| format!("{b:02x}")).collect()
}

pub(crate) fn unhex(text: &str) -> Option<Vec<u8>> {
    if text.len() % 2 != 0 {
        return None;
    }
    (0..text.len()).step_by(2).map(|i| u8::from_str_radix(text.get(i..i + 2)?, 16).ok()).collect()
}

// whether the two halves run the same build: by version first, then by image
pub(crate) fn halves_match(this: &Identity, other: Option<&Identity>) -> &'static str {
    let Some(other) = other.filter(|o| o.known) else {
        return "unknown";
    };
    if this.version != other.version {
        return "different";
    }
    if !this.crc_ready || !other.crc_ready {
        return "unknown";
    }
    if this.crc == other.crc && this.length == other.length {
        "same"
    } else {
        "different"
    }
}

// a settings backup: the raw bytes, and each field's by name, so a restore or a carry-over can go by name
pub(crate) fn backup_json(this: &Identity, schema: &[Field], settings: &[u8], taken: &str) -> Value {
    let fields: Vec<Value> = schema
        .iter()
        .map(|f| {
            let start = f.offset as usize;
            let bytes = settings.get(start..start + f.size as usize).map(hex);
            json!({"name": f.name, "offset": f.offset, "size": f.size, "block": f.block, "format": f.format, "hex": bytes})
        })
        .collect();
    json!({
        "side": this.side(),
        "taken": taken,
        "version": this.version_string(),
        "image_crc": if this.crc_ready { json!(format!("0x{:08x}", this.crc)) } else { Value::Null },
        "size": settings.len(),
        "hex": hex(settings),
        "fields": fields,
    })
}

pub struct FirmwareClient {
    link: Link,
    id: u16,
    /// a direct link's handle failed: the board went away (picked.rs opens it again)
    pub lost: bool,
}

// the factory wipe's refusals (firmware.c's FW_* statuses)
fn wipe_status(status: u8) -> String {
    match status {
        2 => "the keyboard refused the key".to_string(),
        3 => "the firmware has no factory wipe (its settings aren't on the spi flash)".to_string(),
        4 => "the other half didn't answer over the split cable, so nothing was wiped".to_string(),
        5 => "the other half answered but won't wipe (it needs firmware 5.43.0), so nothing was wiped".to_string(),
        s => format!("status {s}"),
    }
}

impl FirmwareClient {
    pub fn new(host_to_device: broadcast::Sender<Vec<u8>>) -> Self {
        Self::with_link(Link::Host(host_to_device))
    }

    /// A client for one board on a link of its own (direct.rs), or the host's channels.
    pub fn with_link(link: Link) -> Self {
        let seed = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.subsec_nanos()).unwrap_or(0);
        FirmwareClient { link, id: (seed >> 4) as u16, lost: false }
    }

    // one request, through the request layer (keyboard/requests.rs) or straight to a board (direct.rs): resent with a
    // new id until its reply comes or ATTEMPTS run out. every request is safe to resend
    fn request(&mut self, sub: u8, args: &[u8]) -> Result<Vec<u8>, RequestError> {
        let result = self.request_once(sub, args);
        if matches!(result, Err(RequestError::NoDevice)) && matches!(self.link, Link::Direct(_)) {
            self.lost = true; // its handle is dead (unplugged, or the half reset into its bootloader): open it again
        }
        result
    }

    /// A packet with no reply (FW_FLASH_RUN), straight to the board; false if it couldn't be written
    pub fn notify(&mut self, sub: u8, args: &[u8]) -> bool {
        self.id = self.id.wrapping_add(1);
        let p = packet(sub, self.id, args);
        match &self.link {
            Link::Host(tx) => tx.send(p).is_ok(),
            Link::Direct(d) => {
                let ok = d.lock().unwrap().send(&p).is_ok();
                if !ok {
                    self.lost = true;
                }
                ok
            }
        }
    }

    fn request_once(&mut self, sub: u8, args: &[u8]) -> Result<Vec<u8>, RequestError> {
        let policy = Policy { wait: REPLY_WAIT, attempts: ATTEMPTS };
        let host_to_device = match &self.link {
            Link::Host(tx) => tx.clone(),
            Link::Direct(d) => {
                let d = d.clone();
                for _ in 0..ATTEMPTS {
                    self.id = self.id.wrapping_add(1);
                    let (p, want) = (packet(sub, self.id, args), self.id);
                    let matches = move |r: &[u8]| r.len() >= 32 && r[2] == FIRMWARE_TYPE && r[3] == sub && u16::from_be_bytes([r[4], r[5]]) == want;
                    match d.lock().unwrap().exchange(&p, &matches, REPLY_WAIT) {
                        Ok(Some(r)) => return Ok(r),
                        Ok(None) => {}
                        Err(e) => {
                            tracing::debug!("firmware: {e}");
                            return Err(RequestError::NoDevice);
                        }
                    }
                }
                return Err(RequestError::NoReply { attempts: ATTEMPTS, wait: REPLY_WAIT });
            }
        };
        let id = &mut self.id;
        // the device Build & Flash looks after is the one with settings: the keyboard. the pedals report firmware info
        // too, and their info isn't the keyboard's
        requests::request(&host_to_device, &REPLIES, policy, Source::Feature(crate::ident::FW_SETTINGS), || {
            *id = id.wrapping_add(1);
            let p = packet(sub, *id, args);
            let want = *id;
            let matches: Matcher = Box::new(move |d| d.len() >= 32 && d[2] == FIRMWARE_TYPE && d[3] == sub && u16::from_be_bytes([d[4], d[5]]) == want);
            (vec![p], matches)
        })
        .map(|reply| reply.data)
    }

    /// Both halves' chip ids (FW_UID, firmware 5.48.0): None if it didn't answer
    pub fn uids(&mut self) -> Option<crate::boards::Halves> {
        match self.request(crate::boards::UID_SUB, &[]) {
            Ok(r) => crate::boards::parse_uids(&r),
            Err(e) => {
                tracing::debug!("firmware: asked for the halves' ids: {e}");
                None
            }
        }
    }

    // 0: the connected half, 1: the other, as it last told the connected one
    // asked every INFO_EVERY, so a failure is logged at debug: FirmwareSync says what it means (unsupported, offline)
    pub fn info(&mut self, which: u8) -> Option<Identity> {
        match self.request(SUB_INFO, &[which]) {
            Ok(r) => Some(parse_info(&r)),
            Err(e) => {
                tracing::debug!("firmware: asked for {} half's info: {e}", if which == 0 { "the connected" } else { "the other" });
                None
            }
        }
    }

    pub fn schema(&mut self, count: u8) -> Option<Vec<Field>> {
        (0..count)
            .map(|i| match self.request(SUB_SCHEMA, &[i]) {
                Ok(r) => Some(r).filter(|r| r[6] == i && i < r[7]).map(|r| parse_field(&r)),
                Err(e) => {
                    tracing::info!("firmware: asked for settings field {i}: {e}");
                    None
                }
            })
            .collect()
    }

    pub fn read_settings(&mut self, size: u16) -> Result<Vec<u8>, String> {
        let mut out = Vec::with_capacity(size as usize);
        while out.len() < size as usize {
            let offset = out.len() as u16;
            let len = READ_MAX.min(size as usize - out.len()) as u8;
            let r = self.request(SUB_READ, &[(offset >> 8) as u8, offset as u8, len]).map_err(|e| format!("reading the settings: {e}"))?;
            if r[9] != STATUS_OK {
                return Err(format!("the keyboard refused to read {len} bytes at {offset} ({})", r[9]));
            }
            out.extend_from_slice(&r[10..10 + len as usize]);
        }
        Ok(out)
    }

    pub fn write_settings(&mut self, offset: u16, data: &[u8]) -> Result<(), String> {
        for (i, chunk) in data.chunks(WRITE_MAX).enumerate() {
            let at = offset + (i * WRITE_MAX) as u16;
            let mut args = vec![(at >> 8) as u8, at as u8, chunk.len() as u8];
            args.extend_from_slice(KEY_WRITE);
            args.extend_from_slice(chunk);
            let r = self.request(SUB_WRITE, &args).map_err(|e| format!("writing the settings: {e}"))?;
            if r[9] != STATUS_OK {
                return Err(format!("the keyboard refused to write {} bytes at {at} ({})", chunk.len(), r[9]));
            }
        }
        Ok(())
    }

    fn keyed(&mut self, sub: u8, key: &[u8; 4], what: &str) -> Result<(), String> {
        let r = self.request(sub, key).map_err(|e| format!("the {what} request: {e}"))?;
        if r[6] != STATUS_OK {
            return Err(format!("the keyboard refused the {what} request ({})", r[6]));
        }
        Ok(())
    }

    pub fn reboot(&mut self) -> Result<(), String> {
        self.keyed(SUB_REBOOT, KEY_REBOOT, "reboot")
    }

    pub fn bootloader(&mut self) -> Result<(), String> {
        self.keyed(SUB_BOOTLOADER, KEY_BOOTLOADER, "bootloader")
    }

    /// The factory wipe (firmware 5.42.0; both halves 5.43.0): the half resets and erases its settings and files early in
    /// the next boot. `both`: the other half too, over the split cable, or neither if it can't
    pub fn factory_wipe(&mut self, both: bool) -> Result<(), String> {
        let mut args = KEY_WIPE.to_vec();
        args.push(if both { 0 } else { 1 });
        let r = self.request(SUB_FACTORY_WIPE, &args).map_err(|e| format!("the factory wipe request: {e}"))?;
        if r[6] != STATUS_OK {
            return Err(format!("the factory wipe: {}", wipe_status(r[6])));
        }
        Ok(())
    }

    /// Writes settings and reads them back: each write must have landed. Returns the settings as read back
    pub fn write_checked(&mut self, size: u16, writes: &[(u16, Vec<u8>)]) -> Result<Vec<u8>, String> {
        for (offset, data) in writes {
            if data.is_empty() || *offset as usize + data.len() > size as usize {
                return Err(format!("a write of {} bytes at {offset} is outside the {size} bytes of settings", data.len()));
            }
        }
        for (offset, data) in writes {
            self.write_settings(*offset, data)?;
        }
        let back = self.read_settings(size)?;
        for (offset, data) in writes {
            let at = *offset as usize;
            if back.get(at..at + data.len()) != Some(data.as_slice()) {
                return Err(format!("the settings at {offset} read back as {}, not {}", hex(&back[at..(at + data.len()).min(back.len())]), hex(data)));
            }
        }
        Ok(back)
    }
}

fn packet(sub: u8, id: u16, args: &[u8]) -> Vec<u8> {
    let mut p = vec![0u8; 32];
    p[0..2].copy_from_slice(&SOURCE_ID);
    p[2] = FIRMWARE_TYPE;
    p[3] = sub;
    p[4..6].copy_from_slice(&id.to_be_bytes());
    p[6..6 + args.len()].copy_from_slice(args);
    p
}

/// A firmware-request.json / bootloader-request.json "writes" list: [{"offset", "hex"}]
pub(crate) fn parse_writes(writes: &Value) -> Result<Vec<(u16, Vec<u8>)>, String> {
    let writes = writes.as_array().ok_or("the request needs \"writes\"")?;
    let mut planned = vec![];
    for w in writes {
        let offset = w["offset"].as_u64().ok_or("a write needs an \"offset\"")?;
        let data = w["hex"].as_str().and_then(unhex).ok_or("a write needs \"hex\" bytes")?;
        if offset > u16::MAX as u64 {
            return Err(format!("a write at {offset} is outside the settings"));
        }
        planned.push((offset as u16, data));
    }
    Ok(planned)
}

pub struct FirmwareSync {
    client: FirmwareClient,
    dir: PathBuf,
    asked: bool,       // asked since the keyboard connected
    unsupported: bool, // it didn't answer (firmware older than 5.12.0), or no connected device has settings (ident.rs)
    unsupported_why: Option<String>,
    this: Option<Identity>,
    other: Option<Identity>,
    schema: Vec<Field>,
    settings: Option<Vec<u8>>,
    settings_error: Option<String>,
    backup: Option<String>, // the newest backup of the connected half's settings
    info_at: Option<Instant>,
    request: Option<Value>, // the last request's result
    status: Option<Value>,  // what firmware-status.json says, without its time
    board: Option<String>,  // the connected board's usb serial (boards.rs): its backups go in settings-backups/<serial>/
    halves: Option<crate::boards::Halves>, // the last FW_UID reply, or None before one
    uids_asked: bool,       // FW_UID was asked (or isn't there to ask) since it connected
    /// the board picked in Build & Flash, on a link of its own (picked.rs): its usb serial. It answers
    /// firmware-request-picked.json and writes firmware-status-picked.json, and goes by nothing of the host's own
    /// connection (_IDENT, the connected board)
    direct: Option<String>,
    flash_run_sent: Option<(bool, Instant)>, // direct only: the stripes, as last sent
}

impl FirmwareSync {
    pub fn new(host_to_device: broadcast::Sender<Vec<u8>>, dir: PathBuf) -> Self {
        FirmwareSync {
            client: FirmwareClient::new(host_to_device),
            dir,
            asked: false,
            unsupported: false,
            unsupported_why: None,
            this: None,
            other: None,
            schema: vec![],
            settings: None,
            settings_error: None,
            backup: None,
            info_at: None,
            request: None,
            status: None,
            board: None,
            halves: None,
            uids_asked: false,
            direct: None,
            flash_run_sent: None,
        }
    }

    /// For the board picked in Build & Flash (picked.rs): its own link, its own status and request files
    pub fn for_picked(link: Link, dir: PathBuf, serial: String) -> Self {
        let mut sync = FirmwareSync::new(broadcast::channel(1).0, dir);
        sync.client = FirmwareClient::with_link(link);
        sync.board = Some(serial.clone());
        sync.direct = Some(serial);
        sync
    }

    /// The picked board's serial, for picked.rs
    pub fn direct_serial(&self) -> Option<&str> {
        self.direct.as_deref()
    }

    /// Its link died (picked.rs drops it and opens the board again)
    pub fn lost(&self) -> bool {
        self.client.lost
    }

    fn status_file(&self) -> &'static str {
        if self.direct.is_some() {
            PICKED_STATUS_FILE
        } else {
            STATUS_FILE
        }
    }

    fn request_file(&self) -> &'static str {
        if self.direct.is_some() {
            PICKED_REQUEST_FILE
        } else {
            REQUEST_FILE
        }
    }

    /// The board connected (its usb serial), for its own settings backups. A serial is one half's chip, so each
    /// half's backups are in that half's folder, whichever board it's in
    pub fn set_board(&mut self, serial: &str) {
        self.board = Some(serial.to_string());
    }

    // settings-backups/<serial>, relative to the config folder; settings-backups/ itself for a board without a serial
    fn backup_dir(&self) -> String {
        match self.board.as_deref().map(crate::boards::folder_name).filter(|f| !f.is_empty()) {
            Some(folder) => format!("{BACKUP_DIR}/{folder}"),
            None => BACKUP_DIR.to_string(),
        }
    }

    // the keyboard disconnected (a flash, a reboot, the cable moved to the other half): the next one is asked again
    pub fn reset(&mut self) {
        self.asked = false;
        self.unsupported = false;
        self.unsupported_why = None;
        self.this = None;
        self.other = None;
        self.schema.clear();
        self.settings = None;
        self.settings_error = None;
        self.backup = None;
        self.info_at = None;
        self.halves = None;
        self.uids_asked = false;
    }

    /// Whether it's been asked which board this is (FW_UID), so the sync can go by the answer: asked and answered or
    /// not, or not a firmware that knows the request. False only in the moments after a connect
    pub fn board_asked(&self) -> bool {
        self.uids_asked
    }

    // asks FW_UID of a firmware that has it, and learns the board from the reply (boards.rs). Asked on connect, then
    // with each INFO refresh until the reply names the board (the right half alone doesn't know it until the halves
    // have swapped ids)
    fn ask_uids(&mut self) {
        // the picked board answered no _IDENT of the host's: just asked (a firmware before 5.48.0 doesn't answer)
        let has = self.direct.is_some()
            // the keyboard's version, not the pedals', which have this feature too (1.8.0)
            || crate::ident::IDENTS.version_with(crate::ident::FW_INFO, crate::ident::FW_SETTINGS) >= crate::boards::UID_FEATURE_VERSION;
        if has && self.halves.as_ref().and_then(|h| h.board()).is_none() {
            self.halves = self.client.uids();
            match &self.halves {
                Some(h) => crate::boards::learn(h),
                None => tracing::info!("firmware: the keyboard didn't say which halves it has"),
            }
        }
        self.uids_asked = true;
    }

    pub fn task(&mut self, connected: bool, now: Instant) {
        if self.direct.is_some() {
            // picked.rs knows whether it's there; the host's connection says nothing about it
            self.task_present(connected, now);
            self.flash_run_task(connected, now);
            return;
        }
        // with the pedals plugged in, the keyboard going away (its bootloader, a reboot, the cable moved) doesn't restart
        // the providers, so `connected` stays true (issue 34)
        self.task_present(connected && !keyboard_gone(&crate::ident::IDENTS), now);
    }

    // the picked board's stripes (FW_FLASH_RUN) while a run on it is on, as the host's FlashRunProvider does for its own
    // board: on a change, and every 2 s while on
    fn flash_run_task(&mut self, connected: bool, now: Instant) {
        let Some(serial) = self.direct.clone() else { return };
        if !connected {
            self.flash_run_sent = None; // it reboots without them; sent again when it's back
            return;
        }
        let on = crate::providers::flash_run::flash_run_for(&serial);
        let due = match self.flash_run_sent {
            None => true,
            Some((was, at)) => was != on || (on && now.duration_since(at) >= Duration::from_secs(2)),
        };
        if due && self.client.notify(crate::providers::flash_run::SUB_FLASH_RUN, &[on as u8]) {
            if self.flash_run_sent.map(|(w, _)| w) != Some(on) {
                tracing::info!("firmware: {serial} (picked in Build & Flash): flash run {}", if on { "on" } else { "off" });
            }
            self.flash_run_sent = Some((on, now));
        }
    }

    fn task_present(&mut self, connected: bool, now: Instant) {
        if !connected && self.asked {
            tracing::info!("firmware: the keyboard is gone");
            self.reset();
        }
        if connected && !self.asked {
            self.asked = true;
            self.read_all(now);
        }
        if connected && !self.unsupported && self.info_at.is_some_and(|t| now.duration_since(t) >= INFO_EVERY) {
            self.info_at = Some(now);
            if let Some(this) = self.client.info(0) {
                self.this = Some(this);
                self.other = self.client.info(1);
            }
            self.ask_uids();
        }
        if let Some(request) = self.take_request() {
            let result = self.handle(&request, connected, now);
            self.request = Some(result);
        }
        self.write_status(connected);
    }

    fn read_all(&mut self, now: Instant) {
        self.info_at = Some(now);
        // the board just connected, before its backup: the sync's pick_board can come later (it waits for the board id),
        // and a stale one put another board's settings in this board's folder (2026-12-24)
        if self.direct.is_none() {
            if let Some((serial, _)) = crate::boards::files_board() {
                self.set_board(&serial);
            }
        }
        // every connected device answered _IDENT and none has settings (the pedals alone): nothing to ask
        if let (None, crate::ident::Support::Missing(why)) = (&self.direct, crate::ident::IDENTS.support(crate::ident::FW_SETTINGS)) {
            tracing::info!("firmware: {why}");
            self.unsupported = true;
            self.unsupported_why = Some(why);
            self.uids_asked = true;
            return;
        }
        self.ask_uids();
        let Some(this) = self.client.info(0) else {
            self.unsupported = true;
            tracing::info!("firmware: the keyboard didn't describe its firmware (older than 5.12.0?)");
            return;
        };
        self.other = self.client.info(1);
        tracing::info!(
            "firmware: connected half {} {} image {}, other half {}",
            this.side(),
            this.version_string(),
            if this.crc_ready { format!("{:08x}", this.crc) } else { "not yet checked".to_string() },
            self.other.as_ref().filter(|o| o.known).map_or("not answering".to_string(), |o| o.version_string())
        );
        match self.client.schema(this.schema_count) {
            Some(schema) => self.schema = schema,
            None => tracing::warn!("firmware: couldn't read the settings schema"),
        }
        match self.client.read_settings(this.settings_size) {
            Ok(settings) => {
                self.settings_error = None;
                self.backup = self.keep_backup(&this, &settings);
                self.settings = Some(settings);
            }
            Err(e) => {
                tracing::warn!("firmware: {e}");
                self.settings_error = Some(e);
                self.settings = None;
            }
        }
        self.this = Some(this);
    }

    // keeps a backup of this half's settings unless the newest one for it already has them; returns the newest's name
    fn keep_backup(&self, this: &Identity, settings: &[u8]) -> Option<String> {
        let rel = self.backup_dir();
        let dir = self.dir.join(&rel);
        let prefix = format!("{}-", this.side());
        let mut names: Vec<String> = std::fs::read_dir(&dir)
            .map(|rd| rd.filter_map(|e| e.ok()?.file_name().into_string().ok()).filter(|n| n.starts_with(&prefix) && n.ends_with(".json")).collect())
            .unwrap_or_default();
        names.sort();
        if let Some(newest) = names.last() {
            let same = std::fs::read(dir.join(newest))
                .ok()
                .and_then(|d| serde_json::from_slice::<Value>(&d).ok())
                .is_some_and(|v| v["hex"].as_str() == Some(hex(settings).as_str()));
            if same {
                return Some(format!("{rel}/{newest}"));
            }
        }
        let name = format!("{prefix}{}.json", chrono::Local::now().format("%Y%m%d-%H%M%S"));
        let backup = backup_json(this, &self.schema, settings, &crate::sync::now());
        if let Err(e) = std::fs::create_dir_all(&dir).and_then(|_| crate::sync::write_file(&dir.join(&name), &serde_json::to_vec_pretty(&backup).unwrap_or_default())) {
            tracing::warn!("firmware: couldn't back up the {} half's settings: {e}", this.side());
            return names.last().map(|n| format!("{rel}/{n}"));
        }
        tracing::info!("firmware: backed up the {} half's settings as {rel}/{name}", this.side());
        names.push(name.clone());
        for old in names.iter().take(names.len().saturating_sub(BACKUPS_KEPT)) {
            let _ = std::fs::remove_file(dir.join(old));
        }
        Some(format!("{rel}/{name}"))
    }

    fn take_request(&self) -> Option<Value> {
        let file = self.request_file();
        let path = self.dir.join(file);
        let data = std::fs::read(&path).ok()?;
        let _ = std::fs::remove_file(&path);
        match serde_json::from_slice(&data) {
            Ok(v) => Some(v),
            Err(e) => {
                tracing::warn!("firmware: ignoring {file}: {e}");
                Some(json!({"action": "unreadable", "error": e.to_string()}))
            }
        }
    }

    // a request from the menu-bar app: {"id", "action": refresh | write-settings | reboot | bootloader, "side"?, "writes"?: [{"offset", "hex"}],
    // "then_reboot"?}. "side" makes it refuse when the connected half isn't that one
    fn handle(&mut self, request: &Value, connected: bool, now: Instant) -> Value {
        let id = request.get("id").cloned().unwrap_or(Value::Null);
        let action = request["action"].as_str().unwrap_or("").to_string();
        let result = self.run(request, &action, connected, now);
        match &result {
            Ok(()) => tracing::info!("firmware: {action} done"),
            Err(e) => tracing::warn!("firmware: {action} failed: {e}"),
        }
        json!({"id": id, "action": action, "ok": result.is_ok(), "error": result.err(), "at": crate::sync::now()})
    }

    fn run(&mut self, request: &Value, action: &str, connected: bool, now: Instant) -> Result<(), String> {
        if let Some(e) = request["error"].as_str() {
            return Err(format!("{}: {e}", self.request_file()));
        }
        if !connected {
            return Err("no keyboard connected".to_string());
        }
        if self.unsupported {
            return Err("the keyboard's firmware is older than 5.12.0, which has no _FIRMWARE requests".to_string());
        }
        let Some(this) = self.this.clone() else {
            return Err("the keyboard hasn't described itself yet".to_string());
        };
        if let Some(side) = request["side"].as_str() {
            if side != this.side() {
                return Err(format!("the connected half is the {}, not the {side}", this.side()));
            }
        }
        match action {
            "refresh" => {
                self.read_all(now);
                Ok(())
            }
            "reboot" => self.client.reboot(),
            "bootloader" => self.client.bootloader(),
            "write-settings" => {
                let planned = parse_writes(&request["writes"])?;
                // read back what was written: the half keeps it, or says why not
                let back = self.client.write_checked(this.settings_size, &planned)?;
                self.settings = Some(back);
                if request["then_reboot"].as_bool() == Some(true) {
                    self.client.reboot()?;
                }
                Ok(())
            }
            other => Err(format!("unknown action {other:?}")),
        }
    }

    // firmware-status.json, for the menu-bar app; written only when it changes
    fn write_status(&mut self, connected: bool) {
        let keyboard = match (&self.this, connected) {
            (_, false) => "offline",
            (None, true) if self.unsupported => "unsupported",
            (None, true) => "asking",
            (Some(_), true) => "ok",
        };
        let status = json!({
            "keyboard": keyboard,
            "board": self.board,
            "this": self.this.as_ref().map(Identity::to_json),
            "other": self.other.as_ref().map(Identity::to_json),
            "match": self.this.as_ref().map_or("unknown", |t| halves_match(t, self.other.as_ref())),
            "settings": self.settings.as_ref().map(|s| json!({
                "size": s.len(),
                "hex": hex(s),
                "fields": self.schema.iter().map(|f| json!({"name": f.name, "offset": f.offset, "size": f.size, "block": f.block, "format": f.format})).collect::<Vec<_>>(),
                "backup": self.backup,
            })),
            "settings_error": self.settings_error,
            "request": self.request,
            "unsupported_why": self.unsupported_why,
            // what each connected device said to _IDENT (ident.rs), null for one that didn't answer; the picked board's
            // status is about that board alone
            "devices": if self.direct.is_some() { Value::Null } else { crate::ident::IDENTS.to_json() },
            "picked": self.direct.is_some(),
        });
        if self.status.as_ref() == Some(&status) {
            return;
        }
        self.status = Some(status.clone());
        let mut out = status;
        out["at"] = Value::String(crate::sync::now());
        if let Ok(data) = serde_json::to_vec_pretty(&out) {
            if let Err(e) = crate::sync::write_file(&self.dir.join(self.status_file()), &data) {
                tracing::warn!("firmware: couldn't write {}: {e}", self.status_file());
            }
        }
    }
}

/// Every device left answered _IDENT and none has the settings, which only the keyboard has: the pedals report INFO too,
/// so it can't be that (issue 34)
pub(crate) fn keyboard_gone(idents: &crate::ident::Idents) -> bool {
    matches!(idents.support(crate::ident::FW_SETTINGS), crate::ident::Support::Missing(_))
}

#[cfg(test)]
fn status_path(dir: &std::path::Path) -> PathBuf {
    dir.join(STATUS_FILE)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn info_packet(flags: u8, version: [u8; 3], crc: u32) -> Vec<u8> {
        let mut r = vec![0u8; 32];
        r[2] = FIRMWARE_TYPE;
        r[3] = SUB_INFO;
        r[7] = flags;
        r[8..11].copy_from_slice(&version);
        r[11..15].copy_from_slice(&183044u32.to_be_bytes());
        r[15..19].copy_from_slice(&crc.to_be_bytes());
        r[19..23].copy_from_slice(&0x2bfc35b5u32.to_be_bytes());
        r[23..29].copy_from_slice(b"67ad8b");
        r[29..31].copy_from_slice(&53u16.to_be_bytes());
        r[31] = 21;
        r
    }

    #[test]
    fn info_parses() {
        let i = parse_info(&info_packet(0x0f, [5, 12, 0], 0xdeadbeef));
        assert!(i.known && i.crc_ready && i.master && i.left && !i.halves_differ);
        assert_eq!(i.version_string(), "5.12.0");
        assert_eq!((i.length, i.crc, i.split), (183044, 0xdeadbeef, 0x2bfc35b5));
        assert_eq!(i.qmk_hash, "67ad8b");
        assert_eq!((i.settings_size, i.schema_count), (53, 21));
        assert_eq!(i.side(), "left");
        assert_eq!(i.to_json()["image"]["crc"], "0xdeadbeef");
    }

    #[test]
    fn field_parses() {
        let mut r = vec![0u8; 32];
        r[6] = 3;
        r[7] = 21;
        r[8..10].copy_from_slice(&38u16.to_be_bytes());
        r[10] = 4;
        r[11] = 2;
        r[12..16].copy_from_slice(&1u32.to_be_bytes());
        r[16..29].copy_from_slice(b"haptic_effect");
        assert_eq!(parse_field(&r), Field { name: "haptic_effect".into(), offset: 38, size: 4, block: 2, format: 1 });
    }

    #[test]
    fn halves() {
        let a = parse_info(&info_packet(0x03, [5, 12, 0], 1));
        let same = parse_info(&info_packet(0x03, [5, 12, 0], 1));
        let other_image = parse_info(&info_packet(0x03, [5, 12, 0], 2));
        let older = parse_info(&info_packet(0x01, [5, 11, 0], 0));
        let unchecked = parse_info(&info_packet(0x01, [5, 12, 0], 0));
        assert_eq!(halves_match(&a, Some(&same)), "same");
        assert_eq!(halves_match(&a, Some(&other_image)), "different");
        assert_eq!(halves_match(&a, Some(&older)), "different"); // the version says so before the crc is done
        assert_eq!(halves_match(&a, Some(&unchecked)), "unknown");
        assert_eq!(halves_match(&a, None), "unknown");
        assert_eq!(halves_match(&a, Some(&parse_info(&info_packet(0, [0, 0, 0], 0)))), "unknown");
    }

    #[test]
    fn backup_names_each_field() {
        let this = parse_info(&info_packet(0x0b, [5, 12, 0], 7));
        let schema = vec![
            Field { name: "magic".into(), offset: 0, size: 2, block: 0, format: 0xfee3 },
            Field { name: "haptic_effect".into(), offset: 3, size: 2, block: 2, format: 1 },
        ];
        let b = backup_json(&this, &schema, &[0xe3, 0xfe, 0x00, 0x05, 0x06], "2026-12-12T00:00:00");
        assert_eq!(b["hex"], "e3fe000506");
        assert_eq!(b["fields"][0]["hex"], "e3fe");
        assert_eq!(b["fields"][1]["hex"], "0506");
        assert_eq!(b["side"], "left");
    }

    // issue 34: the keyboard gone while the providers run on (the pedals still in) says offline, not its last identity
    #[test]
    fn gone_keyboard_is_offline() {
        let dir = std::env::temp_dir().join(format!("qmk-firmware-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let (tx, _rx) = broadcast::channel(4);
        let mut sync = FirmwareSync::new(tx, dir.clone());
        let now = Instant::now();
        sync.asked = true;
        sync.info_at = Some(now);
        sync.this = Some(parse_info(&info_packet(0x03, [5, 15, 0], 1)));
        sync.task_present(false, now);
        let status: Value = serde_json::from_slice(&std::fs::read(status_path(&dir)).unwrap()).unwrap();
        assert_eq!(status["keyboard"], "offline");
        assert!(status["this"].is_null());
        assert!(!sync.asked); // asked again when it's back
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn hex_round_trip() {
        assert_eq!(unhex(&hex(&[0, 1, 0xab, 0xff])), Some(vec![0, 1, 0xab, 0xff]));
        assert_eq!(unhex("abc"), None);
        assert_eq!(unhex("zz"), None);
    }
}
