// _IDENT (0x12): asked of each device as it connects, before the providers start. The reply says the device's firmware
// version, which half has USB, and one byte per host feature giving that feature's version (0: the device doesn't
// have it). The design, the feature table and its rules are the firmware's ident.md; the table here, the keyboard's
// ident.c and the pedals' ident.c must stay in step with it.
//
// The clients read what each device reported instead of finding out by asking and timing out: a request for a
// feature takes replies only from a device that may have it (requests::Source::Feature), a client whose feature no
// connected device has says so at once (support), and the pusher waits for an ack from each device with profiles.
//
// A packet from the host for a feature goes only to the devices that may have it: each device's write thread drops one
// whose feature it reported as 0 (`Idents::wants`). The broadcast still carries it to every write thread.
//
// A device that doesn't answer (keyboard older than 5.15.0, pedals older than 1.2.0) is treated as before _IDENT: it
// may have anything, gets everything, and each client checks for itself (the fallback, kept until every device answers).

use std::collections::BTreeMap;
use std::sync::Mutex;
use std::time::Duration;

use serde_json::{json, Value};
use tokio::sync::broadcast;

use crate::keyboard::requests::{self, Matcher, Policy, Source, REPLIES};

pub const IDENT_TYPE: u8 = 0x12;
const SUB_REQUEST: u8 = 0x01;
const FORMAT: u8 = 1;
const FEATURES_AT: usize = 12;
const SOURCE_ID: [u8; 2] = [0xBA, 0xCE];
const REPLY_WAIT: Duration = Duration::from_millis(300);
const ATTEMPTS: usize = 3;

// the feature bytes, in ident.md's order: the whole table, though not every byte is read yet
pub const PROFILES: usize = 0;
pub const KEYCODES: usize = 1;
pub const FILES: usize = 2;
pub const LAYERS: usize = 3;
pub const FW_INFO: usize = 4;
pub const FW_SETTINGS: usize = 5;
pub const FW_BOOT: usize = 6;
#[allow(dead_code)]
pub const FLASH_OTHER: usize = 7;
#[allow(dead_code)]
pub const MEETING: usize = 8;
#[allow(dead_code)]
pub const PALETTE: usize = 9;
#[allow(dead_code)]
pub const CLOCK: usize = 10;
#[allow(dead_code)]
pub const WLED: usize = 11;
#[allow(dead_code)]
pub const WLED_SLEEP: usize = 12;
pub const FLASH_RUN: usize = 13;
/// the pedals' layers: 1 follows the keyboard's _LAYER_STATE (pedals 1.4.0); 2 the layer block (1.5.0); 3 its format 2,
/// with animations (1.6.0; pedal_layers.rs, which goes by the block's format in their info); the pedals' layers-on-pedals.md
pub const PEDAL_LAYERS: usize = 14;
/// the keyboard's layer state, _LAYER_STATE, and the pedals' layer keys (keyboard 5.19.0); 2 with its clock and the
/// demo's preset, for the pedals' animations (5.35.0); 3 with sleep and the sparkle palette, so the pedals sleep with it
/// (5.40.0; the host only relays it)
#[allow(dead_code)]
pub const LAYER_STATE: usize = 15;
/// demo mode, _DEMO (keyboard 5.34.0; providers/demo.rs)
pub const DEMO: usize = 17;
/// the app's haptic preview, _HAPTIC (keyboard 5.38.0; providers/haptic.rs)
pub const HAPTIC: usize = 18;
/// the inactive look, _INACTIVE (keyboard 5.41.0; boards.rs sends it to a board it isn't using, which needs no answer)
#[allow(dead_code)]
pub const INACTIVE: usize = 19;

/// _LAYER_STATE (0x14): the keyboard's layer state, which the relay passes to the pedals
pub const LAYER_STATE_TYPE: u8 = 0x14;

// each feature's name in the log and firmware-status.json, and the keyboard firmware it first came in
const FEATURES: [(&str, &str); 20] = [
    ("profiles", "3.0.0"),
    ("keycodes", "3.0.0"),
    ("files", "3.4.0"),
    ("layers", "5.11.0"),
    ("fw-info", "5.12.0"),
    ("fw-settings", "5.12.0"),
    ("fw-boot", "5.12.0"),
    ("flash-other", "5.14.0"),
    ("meeting", "5.4.0"),
    ("palette", "5.6.0"),
    ("clock", "2.4.0"),
    ("wled", "5.1.0"),
    ("wled-sleep", "3.1.0"),
    ("flash-run", "5.16.0"),
    ("pedal-layers", "5.19.0 with the pedals' 1.4.0"),
    ("layer-state", "5.19.0"),
    ("telemetry", "5.23.0"),
    ("demo", "5.34.0"),
    ("haptic", "5.38.0"),
    ("inactive", "5.41.0"),
];

#[derive(Clone, Debug, PartialEq)]
pub struct Ident {
    pub version: [u8; 3],
    pub master: bool,
    pub left: bool,
    pub features: Vec<u8>,
}

impl Ident {
    /// None for a packet that isn't an _IDENT reply this host can read (another format is taken as no reply)
    pub fn parse(d: &[u8]) -> Option<Ident> {
        if d.len() < 32 || d[2] != IDENT_TYPE || d[3] != SUB_REQUEST || d[6] != FORMAT {
            return None;
        }
        let n = (d[11] as usize).min(32 - FEATURES_AT);
        Some(Ident {
            version: [d[7], d[8], d[9]],
            master: d[10] & 0x01 != 0,
            left: d[10] & 0x02 != 0,
            features: d[FEATURES_AT..FEATURES_AT + n].to_vec(),
        })
    }

    /// a feature's version; 0 when the device doesn't have it, or its reply stops short of it
    pub fn feature(&self, f: usize) -> u8 {
        self.features.get(f).copied().unwrap_or(0)
    }

    pub fn version_string(&self) -> String {
        format!("{}.{}.{}", self.version[0], self.version[1], self.version[2])
    }

    /// for the log: `5.15.0 master right profiles 3 keycodes 1 ...`, the features it has
    pub fn summary(&self) -> String {
        let mut s = format!("{} {} {}", self.version_string(), if self.master { "master" } else { "slave" }, if self.left { "left" } else { "right" });
        for (i, v) in self.features.iter().enumerate() {
            if *v > 0 {
                let name = FEATURES.get(i).map_or_else(|| format!("feature-{i}"), |f| f.0.to_string());
                s.push_str(&format!(" {name} {v}"));
            }
        }
        s
    }

    pub fn to_json(&self) -> Value {
        let features: serde_json::Map<String, Value> = self
            .features
            .iter()
            .enumerate()
            .map(|(i, v)| (FEATURES.get(i).map_or_else(|| format!("feature-{i}"), |f| f.0.to_string()), json!(v)))
            .collect();
        json!({"format": FORMAT, "version": self.version_string(), "master": self.master, "left": self.left, "features": features})
    }
}

/// The feature a packet from the host is for, by its type and subtype; None for anything else (the heartbeat, packets
/// the relay passes from one device to another), which goes to every device. Only types the relay never forwards are
/// mapped, so a device's own packet passed on by the relay is never taken for a request; the one exception is the
/// keyboard's _LAYER_STATE, which the relay passes on and which goes only to a device that follows it (the pedals).
pub fn feature_of(data: &[u8]) -> Option<usize> {
    if data.len() < 4 {
        return None;
    }
    match (data[2], data[3]) {
        (crate::profiles::PROFILE_TYPE, crate::profiles::SUBTYPE_KEYCODE) => Some(KEYCODES),
        (crate::profiles::PROFILE_TYPE, _) => Some(PROFILES),
        (crate::sync::FILES_TYPE, _) => Some(FILES),
        (crate::layers::LAYERS_TYPE, _) => Some(LAYERS),
        (crate::firmware::FIRMWARE_TYPE, 0x01 | crate::boards::UID_SUB) => Some(FW_INFO),
        (crate::firmware::FIRMWARE_TYPE, 0x02..=0x04) => Some(FW_SETTINGS),
        (crate::firmware::FIRMWARE_TYPE, 0x05 | 0x06) => Some(FW_BOOT),
        (crate::firmware::FIRMWARE_TYPE, 0x07 | 0x08) => Some(FLASH_OTHER),
        (crate::firmware::FIRMWARE_TYPE, crate::providers::flash_run::SUB_FLASH_RUN) => Some(FLASH_RUN),
        (crate::providers::meeting::MEETING_TYPE, _) => Some(MEETING),
        (crate::providers::time::CLOCK_TYPE, _) => Some(CLOCK),
        (LAYER_STATE_TYPE, _) => Some(PEDAL_LAYERS),
        (crate::pedal_layers::PEDAL_LAYERS_TYPE, _) => Some(PEDAL_LAYERS),
        (crate::providers::demo::DEMO_TYPE, _) => Some(DEMO),
        (crate::haptics::HAPTIC_TYPE, _) => Some(HAPTIC),
        _ => None,
    }
}

/// What a found device has said
#[derive(Clone, Debug, PartialEq)]
enum Entry {
    /// found, and being opened and asked
    Asking,
    Answered(Ident),
    NoReply,
}

impl Entry {
    fn ident(&self) -> Option<&Ident> {
        match self {
            Entry::Answered(i) => Some(i),
            _ => None,
        }
    }
}

/// What each found device said. A device not in the map isn't connected.
pub struct Idents {
    devices: Mutex<BTreeMap<String, Entry>>,
}

pub static IDENTS: Idents = Idents::new();

/// Whether any connected device has a feature
#[derive(Debug, PartialEq)]
pub enum Support {
    /// a device reported it, at this version (the highest if several did)
    Has(u8),
    /// every connected device answered _IDENT and none has it: why, for the log and the app
    Missing(String),
    /// a device didn't answer, so it might: check by asking, as before _IDENT
    Unknown,
}

impl Idents {
    pub const fn new() -> Self {
        Idents { devices: Mutex::new(BTreeMap::new()) }
    }

    /// The device was found and is being opened and asked. Until it answers, nothing is concluded from the other
    /// devices alone: with the keyboard and the pedals found together, the one that answers first mustn't have the
    /// clients decide that the other's features are missing
    pub fn asking(&self, device: &str) {
        self.devices.lock().unwrap().insert(device.to_string(), Entry::Asking);
    }

    pub fn set(&self, device: &str, ident: Option<Ident>) {
        self.devices.lock().unwrap().insert(device.to_string(), ident.map_or(Entry::NoReply, Entry::Answered));
    }

    /// the device disconnected
    pub fn forget(&self, device: &str) {
        self.devices.lock().unwrap().remove(device);
    }

    /// Whether a reply to a request for this feature may come from this device: it reported the feature, or it hasn't
    /// said (no reply, or not asked yet)
    pub fn may_have(&self, device: &str, f: usize) -> bool {
        match self.devices.lock().unwrap().get(device) {
            Some(Entry::Answered(ident)) => ident.feature(f) > 0,
            _ => true,
        }
    }

    /// Whether this device's write thread sends this packet: anything that isn't for a feature, and a feature's
    /// packet to a device that may have it (it reported it, or didn't answer _IDENT)
    pub fn wants(&self, device: &str, data: &[u8]) -> bool {
        feature_of(data).map_or(true, |f| self.may_have(device, f))
    }

    /// The device answered _IDENT
    #[allow(dead_code)]
    pub fn answered(&self, device: &str) -> bool {
        matches!(self.devices.lock().unwrap().get(device), Some(Entry::Answered(_)))
    }

    /// The connected devices that reported this feature
    pub fn devices_with(&self, f: usize) -> Vec<String> {
        self.devices.lock().unwrap().iter().filter(|(_, e)| e.ident().is_some_and(|i| i.feature(f) > 0)).map(|(d, _)| d.clone()).collect()
    }

    /// A feature's highest version among the connected devices that also have `with`; 0 if none does
    pub fn version_with(&self, f: usize, with: usize) -> u8 {
        let devices = self.devices.lock().unwrap();
        devices.values().filter_map(Entry::ident).filter(|i| i.feature(with) > 0).map(|i| i.feature(f)).max().unwrap_or(0)
    }

    pub fn support(&self, f: usize) -> Support {
        let devices = self.devices.lock().unwrap();
        if let Some(v) = devices.values().filter_map(Entry::ident).map(|i| i.feature(f)).filter(|v| *v > 0).max() {
            return Support::Has(v);
        }
        if devices.is_empty() || devices.values().any(|e| e.ident().is_none()) {
            return Support::Unknown;
        }
        let (name, first_in) = FEATURES.get(f).copied().unwrap_or(("this feature", "a newer version"));
        let have: Vec<String> = devices.iter().map(|(d, e)| format!("{d} {}", e.ident().map_or("?".to_string(), Ident::version_string))).collect();
        Support::Missing(format!("{name} needs keyboard firmware {first_in} or later; connected: {}", have.join(", ")))
    }

    /// every connected device and what it said, for firmware-status.json
    pub fn to_json(&self) -> Value {
        let devices = self.devices.lock().unwrap();
        Value::Array(devices.iter().map(|(d, e)| json!({"name": d, "asking": *e == Entry::Asking, "ident": e.ident().map(Ident::to_json)})).collect())
    }
}

/// Asks a device that just connected who it is, and records the answer (or that there wasn't one) for the clients.
/// Called on its connect thread before the providers start, so every client's first request already knows.
pub fn ask(host_to_device: &broadcast::Sender<Vec<u8>>, device: &str) {
    let seed = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.subsec_nanos()).unwrap_or(0);
    let mut id = seed as u16;
    let policy = Policy { wait: REPLY_WAIT, attempts: ATTEMPTS };
    let result = requests::request(host_to_device, &REPLIES, policy, Source::Device(device.to_string()), || {
        id = id.wrapping_add(1);
        let mut p = vec![0u8; 32];
        p[0..2].copy_from_slice(&SOURCE_ID);
        p[2] = IDENT_TYPE;
        p[3] = SUB_REQUEST;
        p[4..6].copy_from_slice(&id.to_be_bytes());
        let want = id;
        let matches: Matcher = Box::new(move |d| d.len() >= 32 && d[2] == IDENT_TYPE && d[3] == SUB_REQUEST && u16::from_be_bytes([d[4], d[5]]) == want);
        (vec![p], matches)
    });
    let ident = match result {
        Ok(reply) => match Ident::parse(&reply.data) {
            Some(ident) => {
                tracing::info!("{device}: ident {}", ident.summary());
                Some(ident)
            }
            None => {
                tracing::warn!("{device}: ident reply in format {}, this host reads {FORMAT}; treated as no reply", reply.data[6]);
                None
            }
        },
        Err(e) => {
            tracing::info!("{device}: no ident reply (older firmware): {e}");
            None
        }
    };
    IDENTS.set(device, ident);
}

#[cfg(test)]
mod tests {
    use super::*;

    pub fn reply(version: [u8; 3], flags: u8, features: &[u8]) -> Vec<u8> {
        let mut d = vec![0u8; 32];
        d[0..2].copy_from_slice(&[0xF0, 0x22]);
        d[2] = IDENT_TYPE;
        d[3] = SUB_REQUEST;
        d[6] = FORMAT;
        d[7..10].copy_from_slice(&version);
        d[10] = flags;
        d[11] = features.len() as u8;
        d[12..12 + features.len()].copy_from_slice(features);
        d
    }

    const KEYBOARD: [u8; 13] = [3, 1, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1];
    const PEDALS: [u8; 13] = [3, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0];

    #[test]
    fn parses_a_reply() {
        let ident = Ident::parse(&reply([5, 15, 0], 0x01, &KEYBOARD)).unwrap();
        assert_eq!(ident.version_string(), "5.15.0");
        assert!(ident.master && !ident.left);
        assert_eq!((ident.feature(PROFILES), ident.feature(FILES), ident.feature(WLED_SLEEP)), (3, 2, 1));
        assert_eq!(
            ident.summary(),
            "5.15.0 master right profiles 3 keycodes 1 files 2 layers 1 fw-info 1 fw-settings 1 fw-boot 1 flash-other 1 meeting 1 palette 1 clock 1 wled 1 wled-sleep 1"
        );
    }

    #[test]
    fn a_feature_past_the_reply_is_absent() {
        let ident = Ident::parse(&reply([5, 15, 0], 0x03, &KEYBOARD[..4])).unwrap();
        assert!(ident.left);
        assert_eq!((ident.feature(LAYERS), ident.feature(FW_INFO), ident.feature(40)), (1, 0, 0));
    }

    #[test]
    fn another_format_is_no_reply() {
        let mut d = reply([5, 15, 0], 0, &KEYBOARD);
        d[6] = 2;
        assert_eq!(Ident::parse(&d), None);
        assert_eq!(Ident::parse(&d[..20]), None);
    }

    #[test]
    fn support_and_may_have() {
        let idents = Idents::new();
        assert_eq!(idents.support(LAYERS), Support::Unknown, "nothing connected: unknown");
        idents.set("pedals", Ident::parse(&reply([1, 2, 0], 0x01, &PEDALS)));
        idents.asking("keyboard");
        assert_eq!(idents.support(LAYERS), Support::Unknown, "the keyboard is still being asked");
        idents.forget("keyboard");
        assert!(matches!(idents.support(LAYERS), Support::Missing(ref why) if why.contains("5.11.0") && why.contains("pedals 1.2.0")));
        assert_eq!(idents.support(PROFILES), Support::Has(3));
        assert!(!idents.may_have("pedals", LAYERS));
        assert!(idents.may_have("pedals", FW_INFO));
        assert!(idents.may_have("keyboard", LAYERS), "not asked yet: may have it");

        idents.set("keyboard", None); // an older keyboard: the fallback
        assert_eq!(idents.support(LAYERS), Support::Unknown);
        assert!(idents.may_have("keyboard", LAYERS));
        assert!(!idents.answered("keyboard"));

        idents.set("keyboard", Ident::parse(&reply([5, 15, 0], 0x01, &KEYBOARD)));
        assert_eq!(idents.support(LAYERS), Support::Has(1));
        assert_eq!(idents.devices_with(PROFILES), vec!["keyboard".to_string(), "pedals".to_string()]);
        assert_eq!(idents.devices_with(FW_SETTINGS), vec!["keyboard".to_string()]);

        let mut meeting = vec![0u8; 32];
        meeting[2] = crate::providers::meeting::MEETING_TYPE;
        assert!(idents.wants("keyboard", &meeting));
        assert!(!idents.wants("pedals", &meeting), "the pedals don't have the meeting keys");
        let mut commit = vec![0u8; 32];
        commit[2] = crate::profiles::PROFILE_TYPE;
        commit[3] = crate::profiles::SUBTYPE_COMMIT;
        assert!(idents.wants("pedals", &commit));
        commit[3] = crate::profiles::SUBTYPE_KEYCODE;
        assert!(!idents.wants("pedals", &commit), "the keycode request is the keyboard's");
        assert!(idents.wants("pedals", &[0x06; 32]), "the heartbeat goes to everyone");
        assert!(idents.wants("an-old-device", &meeting), "a device that didn't answer gets everything");

        // the keyboard's layer state, relayed: only to pedals that follow it
        let mut state = vec![0u8; 32];
        state[0..3].copy_from_slice(&[0xF0, 0x22, LAYER_STATE_TYPE]);
        assert!(!idents.wants("keyboard", &state), "not back to the keyboard");
        assert!(!idents.wants("pedals", &state), "pedals 1.2.0 don't follow it");
        let mut following = PEDALS.to_vec();
        following.extend([0, 1, 0]);
        idents.set("pedals", Ident::parse(&reply([1, 4, 0], 0x01, &following)));
        assert!(idents.wants("pedals", &state));
        assert!(Ident::parse(&reply([1, 4, 0], 0x01, &following)).unwrap().summary().ends_with("fw-info 1 pedal-layers 1"));
        // the layer block's requests go to the pedals, never the keyboard
        let mut block = state.clone();
        block[0..4].copy_from_slice(&[0xBA, 0xCE, crate::pedal_layers::PEDAL_LAYERS_TYPE, 0x01]);
        assert!(!idents.wants("keyboard", &block));
        assert!(idents.wants("pedals", &block));

        idents.forget("keyboard");
        assert!(matches!(idents.support(LAYERS), Support::Missing(_)));
    }

    // issue 34: firmware-status.json says offline once the keyboard is gone, though the pedals answer INFO too
    #[test]
    fn keyboard_gone_with_the_pedals_in() {
        use crate::firmware::keyboard_gone;
        let idents = Idents::new();
        idents.set("pedals", Ident::parse(&reply([1, 2, 0], 0x01, &PEDALS)));
        assert!(keyboard_gone(&idents), "the pedals alone");
        idents.asking("keyboard");
        assert!(!keyboard_gone(&idents), "the keyboard being asked");
        idents.set("keyboard", Ident::parse(&reply([5, 15, 0], 0x01, &KEYBOARD)));
        assert!(!keyboard_gone(&idents), "both");
        idents.forget("pedals");
        assert!(!keyboard_gone(&idents), "the keyboard alone");
        idents.set("pedals", Ident::parse(&reply([1, 2, 0], 0x01, &PEDALS)));
        idents.forget("keyboard");
        assert!(keyboard_gone(&idents), "the keyboard unplugged, the pedals still in");
        idents.set("keyboard", None);
        assert!(!keyboard_gone(&idents), "a keyboard that didn't answer _IDENT");
    }

    // pedals 1.8.0 have FW_INFO 2; an older keyboard beside them mustn't be asked what only 2 answers
    #[test]
    fn the_keyboards_version_isnt_the_pedals() {
        let idents = Idents::new();
        idents.set("pedals", Ident::parse(&reply([1, 8, 0], 1, &[5, 0, 0, 0, 2, 0, 1])));
        assert_eq!(idents.version_with(FW_INFO, FW_SETTINGS), 0);
        idents.set("keyboard", Ident::parse(&reply([5, 47, 0], 1, &[8, 1, 2, 13, 1, 1, 2])));
        assert_eq!(idents.version_with(FW_INFO, FW_SETTINGS), 1);
    }
}
