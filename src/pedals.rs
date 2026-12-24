// The foot pedals' board id and firmware (the firmware's multiple-boards.md, phase 4). firmware.rs looks after the
// keyboard; this does the smaller job the pedals need, for every set plugged in, the one the host uses or not, each on a
// link of its own (direct.rs), so a second set is reached without becoming the active one:
//   - asks each who it is (_IDENT), what both feet run (_FIRMWARE INFO: version, side, image crc) and both feet's chip
//     ids (UID, pedals 1.8.0), which teaches boards.rs the set's board id: its left foot's, as a keyboard's is its left
//     half's, so moving the cable to the other foot keeps the same board
//   - writes pedals-status.json next to the config, for the app's Build & Flash › Pedals
//   - takes the app's pedals-request.json: {"id", "action": bootloader | reboot, "serial", "side"?, "sent"}. "side" makes
//     it refuse when the foot on the cable isn't that one; "sent" (ms since the epoch) is when it was asked, and one older
//     than REQUEST_FRESH is dropped, so a request left behind by a stopped host never resets a foot later
// The app does the copying to the RP2040's bootloader drive.

use std::path::Path;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

use crate::boards::{self, Halves, FIRMWARE_TYPE, UID_FEATURE_VERSION, UID_SUB};
use crate::direct::{Direct, Kind};
use crate::firmware::{parse_info, Identity};
use crate::ident::{self, Ident, IDENT_TYPE};

/// the arcpedals_mk2's usb product id: the pedals with this firmware
pub const PRODUCT_ID: u16 = 0xf001;
pub const STATUS_FILE: &str = "pedals-status.json";
pub const REQUEST_FILE: &str = "pedals-request.json";

const SOURCE_ID: [u8; 2] = [0xBA, 0xCE];
const SUB_INFO: u8 = 0x01;
const SUB_REBOOT: u8 = 0x05;
const SUB_BOOTLOADER: u8 = 0x06;
// the pedals' own keys (their firmware.c), not the keyboard's: a request on the host's channels goes to every device
const KEY_REBOOT: &[u8; 4] = b"PRBT";
const KEY_BOOTLOADER: &[u8; 4] = b"PFLS";

const EVERY: Duration = Duration::from_millis(500);
const REPLY_WAIT: Duration = Duration::from_millis(300);
const ATTEMPTS: usize = 3;
/// how often a set is asked what it runs: often just after it's opened, while its feet checksum themselves and meet
const INFO_SOON: Duration = Duration::from_secs(1);
const INFO_EVERY: Duration = Duration::from_secs(5);
const SETTLING: Duration = Duration::from_secs(30);
const REQUEST_FRESH: Duration = Duration::from_secs(10);

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

fn packet(kind: u8, sub: u8, id: u16, args: &[u8]) -> Vec<u8> {
    let mut p = vec![0u8; 32];
    p[0..2].copy_from_slice(&SOURCE_ID);
    p[2] = kind;
    p[3] = sub;
    p[4..6].copy_from_slice(&id.to_be_bytes());
    p[6..6 + args.len()].copy_from_slice(args);
    p
}

/// One set of pedals: the foot on the cable, and what it says about both.
struct Set {
    link: Direct,
    opened: Instant,
    opened_ms: u64, // when this link was opened: the app tells a foot that came back from one that hasn't gone yet
    id: u16,
    ident: Option<Ident>,
    this: Option<Identity>,
    other: Option<Identity>,
    halves: Option<Halves>,
    asked: Option<Instant>,
}

impl Set {
    fn open(link: Direct) -> Set {
        let ms = now_ms();
        Set { link, opened: Instant::now(), opened_ms: ms, id: ms as u16, ident: None, this: None, other: None, halves: None, asked: None }
    }

    fn feature(&self, f: usize) -> u8 {
        self.ident.as_ref().map_or(0, |i| i.feature(f))
    }

    // Err: the link is dead (unplugged, or the foot reset); Ok(None): it didn't answer
    fn request(&mut self, kind: u8, sub: u8, args: &[u8]) -> Result<Option<Vec<u8>>, String> {
        for _ in 0..ATTEMPTS {
            self.id = self.id.wrapping_add(1);
            let want = self.id;
            let matches = move |r: &[u8]| r.len() >= 32 && r[2] == kind && r[3] == sub && u16::from_be_bytes([r[4], r[5]]) == want;
            if let Some(r) = self.link.exchange(&packet(kind, sub, want, args), &matches, REPLY_WAIT)? {
                return Ok(Some(r));
            }
        }
        Ok(None)
    }

    fn settled(&self) -> bool {
        self.this.as_ref().is_some_and(|t| t.crc_ready) && self.other.as_ref().is_some_and(|o| o.known && o.crc_ready)
    }

    fn refresh(&mut self, now: Instant) -> Result<(), String> {
        let every = if !self.settled() && now.duration_since(self.opened) < SETTLING { INFO_SOON } else { INFO_EVERY };
        if self.asked.is_some_and(|t| now.duration_since(t) < every) {
            return Ok(());
        }
        self.asked = Some(now);
        if self.ident.is_none() {
            self.ident = self.request(IDENT_TYPE, SUB_INFO, &[])?.and_then(|r| Ident::parse(&r));
        }
        if self.feature(ident::FW_INFO) == 0 {
            return Ok(()); // pedals before 1.2.0, or no answer yet
        }
        if let Some(r) = self.request(FIRMWARE_TYPE, SUB_INFO, &[0])? {
            self.this = Some(parse_info(&r));
        }
        if self.feature(ident::FW_INFO) < UID_FEATURE_VERSION {
            return Ok(()); // before 1.8.0 the feet don't know each other
        }
        if let Some(r) = self.request(FIRMWARE_TYPE, SUB_INFO, &[1])? {
            self.other = Some(parse_info(&r));
        }
        // until the reply names the board: the right foot learns the left's id once the feet have met
        if self.halves.as_ref().and_then(Halves::board).is_none() {
            self.halves = self.request(FIRMWARE_TYPE, UID_SUB, &[])?.and_then(|r| boards::parse_uids(&r));
            if let Some(h) = &self.halves {
                boards::learn(h);
            }
        }
        Ok(())
    }

    fn keyed(&mut self, sub: u8, key: &[u8; 4]) -> Result<(), String> {
        match self.request(FIRMWARE_TYPE, sub, key)? {
            Some(r) if r[6] == 0 => Ok(()),
            Some(r) => Err(format!("the pedals refused it ({})", r[6])),
            None => Err("the pedals didn't answer".to_string()),
        }
    }

    fn to_json(&self, state: &str) -> Value {
        json!({
            "serial": self.link.serial,
            "board": boards::board_of(&self.link.serial),
            "state": state,
            "opened": self.opened_ms,
            "ident": self.ident.as_ref().map(Ident::to_json),
            "can_boot": self.feature(ident::FW_BOOT) > 0,
            "this": self.this.as_ref().map(Identity::to_json),
            "other": self.other.as_ref().map(Identity::to_json),
        })
    }
}

/// What a request asks for, checked before it reaches a foot.
#[derive(Debug, PartialEq)]
struct Request {
    boot: bool,
    serial: String,
    side: Option<String>,
}

fn parse_request(v: &Value, now_ms: u64) -> Result<Request, String> {
    let sent = v["sent"].as_u64().ok_or("the request needs \"sent\"")?;
    if now_ms.saturating_sub(sent) > REQUEST_FRESH.as_millis() as u64 {
        return Err("the request is an old one: dropped".to_string());
    }
    let boot = match v["action"].as_str() {
        Some("bootloader") => true,
        Some("reboot") => false,
        other => return Err(format!("unknown action {other:?}")),
    };
    let serial = v["serial"].as_str().filter(|s| !s.is_empty()).ok_or("the request needs \"serial\"")?.to_string();
    Ok(Request { boot, serial, side: v["side"].as_str().map(str::to_string) })
}

fn run_request(sets: &mut [Set], v: &Value) -> Result<(), String> {
    let request = parse_request(v, now_ms())?;
    let set = sets.iter_mut().find(|s| s.link.serial.eq_ignore_ascii_case(&request.serial)).ok_or("those pedals aren't plugged in")?;
    if set.feature(ident::FW_BOOT) == 0 {
        return Err("the pedals' firmware is older than 1.8.0, which has no bootloader request".to_string());
    }
    if let Some(side) = &request.side {
        let this = set.this.as_ref().filter(|t| t.known).ok_or("the foot on the cable hasn't said which it is")?;
        if side != this.side() {
            return Err(format!("the foot on the cable is the {}, not the {side}", this.side()));
        }
    }
    if request.boot {
        set.keyed(SUB_BOOTLOADER, KEY_BOOTLOADER)
    } else {
        set.keyed(SUB_REBOOT, KEY_REBOOT)
    }
}

fn take_request(dir: &Path) -> Option<Value> {
    let path = dir.join(REQUEST_FILE);
    let data = std::fs::read(&path).ok()?;
    let _ = std::fs::remove_file(&path);
    match serde_json::from_slice(&data) {
        Ok(v) => Some(v),
        Err(e) => {
            tracing::warn!("pedals: ignoring {REQUEST_FILE}: {e}");
            None
        }
    }
}

/// Starts the thread, if the config has the pedals.
pub fn start(kinds: Vec<Kind>) {
    let kinds: Vec<Kind> = kinds.into_iter().filter(|k| k.product_id == PRODUCT_ID).collect();
    if kinds.is_empty() {
        return;
    }
    std::thread::spawn(move || {
        let dir = crate::config::config_dir();
        let mut sets: Vec<Set> = vec![];
        let mut request = Value::Null; // the last one's result
        let mut written: Option<Value> = None;
        loop {
            let plugged = boards::plugged(PRODUCT_ID); // (serial, state)
            sets.retain(|s| plugged.iter().any(|(p, _)| *p == s.link.serial));
            for (serial, _) in &plugged {
                if !sets.iter().any(|s| s.link.serial == *serial) {
                    match Direct::open(&kinds, serial) {
                        Ok(link) => sets.push(Set::open(link)),
                        Err(e) => tracing::debug!("pedals: {e}"), // just reset or unplugged: the list catches up
                    }
                }
            }
            let now = Instant::now();
            sets.retain_mut(|s| {
                let had = s.this.is_some();
                match s.refresh(now) {
                    Ok(()) => {
                        if let (false, Some(t)) = (had, &s.this) {
                            tracing::info!("pedals: {}: the {} foot is on the cable, running {}", s.link.serial, t.side(), t.version_string());
                        }
                        true
                    }
                    Err(e) => {
                        tracing::info!("pedals: {e}");
                        false
                    }
                }
            });
            if let Some(v) = take_request(&dir) {
                let result = run_request(&mut sets, &v);
                let action = v["action"].as_str().unwrap_or("?");
                match &result {
                    Ok(()) => tracing::info!("pedals: {action} done"),
                    Err(e) => tracing::warn!("pedals: {action} failed: {e}"),
                }
                request = json!({"id": v["id"], "action": action, "ok": result.is_ok(), "error": result.err()});
            }
            let list: Vec<Value> = sets
                .iter()
                .map(|s| s.to_json(plugged.iter().find(|(p, _)| *p == s.link.serial).map_or("", |(_, state)| state.as_str())))
                .collect();
            let status = json!({"sets": list, "request": request});
            if written.as_ref() != Some(&status) {
                match crate::sync::write_file(&dir.join(STATUS_FILE), &serde_json::to_vec_pretty(&status).unwrap_or_default()) {
                    Ok(()) => written = Some(status),
                    Err(e) => tracing::warn!("pedals: couldn't write {STATUS_FILE}: {e}"),
                }
            }
            std::thread::sleep(EVERY);
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    // the pedals' firmware.c, put_info and UID
    fn info(flags: u8) -> Vec<u8> {
        let mut r = packet(FIRMWARE_TYPE, SUB_INFO, 7, &[0, flags, 1, 8, 0]);
        r[11..15].copy_from_slice(&64204u32.to_be_bytes());
        r[15..19].copy_from_slice(&0x7a310b0bu32.to_be_bytes());
        r
    }

    #[test]
    fn a_foots_info_reads_as_the_keyboards_does() {
        let i = parse_info(&info(0x01 | 0x02 | 0x04 | 0x08));
        assert!(i.known && i.crc_ready && i.master && i.left);
        assert_eq!((i.version_string().as_str(), i.length, i.crc, i.side()), ("1.8.0", 64204, 0x7a310b0b, "left"));
        assert!(!parse_info(&info(0)).known);
    }

    #[test]
    fn the_right_foot_names_the_set_by_the_left_foots_id() {
        // an rp2040's id is 8 bytes, padded to the reply's 12, and comes out as the serial qmk sends
        let mut r = packet(FIRMWARE_TYPE, UID_SUB, 7, &[0x01]);
        r[7..15].copy_from_slice(&[0xE4, 0x62, 0x9C, 0x95, 0x93, 0x55, 0x23, 0x27]);
        r[19..27].copy_from_slice(&[0xE4, 0x62, 0x9C, 0x95, 0x93, 0x11, 0x22, 0x33]);
        let h = boards::parse_uids(&r).unwrap();
        assert_eq!(h.this, "E4629C95935523270000000000000000");
        assert_eq!(h.board().as_deref(), Some("E4629C95931122330000000000000000"));
        r[6] = 0; // the feet haven't met: no board yet
        assert_eq!(boards::parse_uids(&r).unwrap().board(), None);
    }

    #[test]
    fn only_a_fresh_request_that_names_its_pedals_is_taken() {
        let ask = |sent: u64| json!({"id": "x", "action": "bootloader", "serial": "E462", "side": "right", "sent": sent});
        assert_eq!(parse_request(&ask(100_000), 101_000), Ok(Request { boot: true, serial: "E462".into(), side: Some("right".into()) }));
        assert!(parse_request(&ask(100_000), 111_000).is_err());
        assert!(parse_request(&json!({"action": "bootloader", "sent": 1}), 1).is_err());
        assert!(parse_request(&json!({"action": "wipe", "serial": "E462", "sent": 1}), 1).is_err());
        assert!(parse_request(&json!({"action": "bootloader", "serial": "E462"}), 1).is_err());
    }

    #[test]
    fn the_pedals_keys_arent_the_keyboards() {
        for key in [KEY_REBOOT, KEY_BOOTLOADER] {
            assert!(![b"RBOT", b"FLSH", b"SETW", b"WIPE"].contains(&key));
        }
    }
}
