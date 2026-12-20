// Pushes the focused app's profile to the keyboard: on every app or tab change, and again when a keyboard connects
// (a keyboard that reset has lost its profile). Each push waits for an ack from every device that reported profiles to
// _IDENT (the keyboard and, from 1.2.0, the pedals; one ack from any device when none answered _IDENT) and is resent,
// with a new generation, up to MAX_ATTEMPTS times, until all of them have it. Runs on its own thread, so AppSense's notification and tab polling never wait
// on the keyboard. profiles.json is reloaded whenever its modification time changes.

use std::path::PathBuf;
use std::sync::mpsc;
use std::time::{Duration, Instant, SystemTime};

use tokio::sync::broadcast;

use crate::keyboard::requests::{self, Matcher, Policy, RequestError, Source, REPLIES};

use crate::ident::{self, Support, IDENTS};

use super::{packets, CustomKeycodes, Focus, Profiles, PROFILE_TYPE, SUBTYPE_ACK, SUBTYPE_KEYCODE};

const ACK_TIMEOUT: Duration = Duration::from_millis(250);
const MAX_ATTEMPTS: u32 = 3;

// ack status bytes (firmware app_profile.c)
const ACK_APPLIED: u8 = 0;
const ACK_STAGED: u8 = 1;
const ACK_INCOMPLETE: u8 = 2;
const ACK_UNSUPPORTED: u8 = 3;

enum Request {
    Focus(Focus),
    Connected,
}

pub struct ProfilePusher {
    requests: mpsc::Sender<Request>,
}

impl ProfilePusher {
    pub fn new(host_to_device: broadcast::Sender<Vec<u8>>, path: PathBuf) -> Self {
        let (requests, rx) = mpsc::channel();
        std::thread::spawn(move || Worker::new(host_to_device, path).run(rx));
        ProfilePusher { requests }
    }

    // the focused app or tab changed
    pub fn focus(&self, focus: Focus) {
        let _ = self.requests.send(Request::Focus(focus));
    }

    // a keyboard (re)connected: push the current profile even if it was delivered before
    pub fn connected(&self) {
        let _ = self.requests.send(Request::Connected);
    }
}

struct Worker {
    host_to_device: broadcast::Sender<Vec<u8>>,
    path: PathBuf,
    profiles: Profiles,
    loaded: Option<SystemTime>, // modification time of the loaded file; None when there's no file
    file_version: u64,          // counts reloads, so an edited profile is pushed again
    focus: Focus,
    delivered: Option<(Option<String>, u64)>, // profile name (None = no profile) and file version last acked
    generation: u16,
    custom: CustomKeycodes, // the keyboard's own keycodes, asked for on every connect
    keycodes_version: u64,  // the layers.json custom keycodes the profiles were loaded with (custom_keycodes::published)
}

impl Worker {
    fn new(host_to_device: broadcast::Sender<Vec<u8>>, path: PathBuf) -> Self {
        // seeded from the clock, so a restarted host doesn't reuse the generations the keyboard just saw
        let seed = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map(|d| d.subsec_nanos()).unwrap_or(0);
        Worker {
            host_to_device,
            path,
            profiles: Profiles::empty(),
            loaded: None,
            file_version: 0,
            focus: Focus::default(),
            delivered: None,
            generation: seed as u16,
            custom: CustomKeycodes::new(),
            keycodes_version: 0,
        }
    }

    fn run(mut self, rx: mpsc::Receiver<Request>) {
        let mut pending: Option<Request> = None;
        loop {
            let first = match pending.take() {
                Some(r) => r,
                None => match rx.recv() {
                    Ok(r) => r,
                    Err(_) => return, // the provider is gone
                },
            };
            // take everything queued: only the latest focus matters
            let mut force = false;
            for request in std::iter::once(first).chain(rx.try_iter()) {
                match request {
                    Request::Focus(f) => self.focus = f,
                    Request::Connected => force = true,
                }
            }
            if force {
                self.fetch_custom_keycodes();
            }
            self.reload_if_changed();
            if let Some(next) = self.push(force, &rx) {
                pending = Some(next);
            }
        }
    }

    fn reload_if_changed(&mut self) {
        // the Keycodes tab's single keycodes, by name, as the keyboard numbers them; the keyboard's own win a clash
        let (version, mut all) = crate::custom_keycodes::published();
        let version = version + crate::led_anims::published().0; // and the board's animation presets
        if version != self.keycodes_version {
            self.keycodes_version = version;
            self.loaded = None;
        }
        let modified = std::fs::metadata(&self.path).and_then(|m| m.modified()).ok();
        if modified == self.loaded {
            return;
        }
        match modified {
            None => {
                tracing::info!("profiles: no {} ; every app gets the empty profile", self.path.display());
                self.profiles = Profiles::empty();
            }
            Some(_) => match Profiles::load(&self.path, &{
                all.extend(self.custom.clone());
                all
            }) {
                Ok(p) => {
                    tracing::info!("profiles: loaded {} profiles from {}", p.profiles.len(), self.path.display());
                    self.profiles = p;
                }
                Err(e) => {
                    tracing::error!("profiles: {e}; keeping the profiles loaded before");
                }
            },
        }
        self.loaded = modified;
        self.file_version += 1;
    }

    // asks the keyboard for its custom keycodes, one per request (firmware 3.0.0 and later). A changed list reloads the
    // profiles, since their keycodes were resolved with the old one. A keyboard that doesn't answer keeps the old list
    fn fetch_custom_keycodes(&mut self) {
        let Some(custom) = request_custom_keycodes(&self.host_to_device, &mut self.generation) else {
            return;
        };
        if custom != self.custom {
            tracing::info!("profiles: the keyboard has {} custom keycodes", custom.len());
            // the menu-bar app's editor offers these by name
            let file = self.path.with_file_name("keyboard-keycodes.json");
            if let Err(e) = serde_json::to_string_pretty(&custom).map_err(|e| e.to_string()).and_then(|j| std::fs::write(&file, j).map_err(|e| e.to_string())) {
                tracing::warn!("profiles: couldn't write {}: {e}", file.display());
            }
            self.custom = custom;
            self.loaded = None; // reload with the new list
        }
    }

    // pushes the focused app's profile unless it's already on the keyboard. Returns a request that arrived while
    // waiting for an ack, so a newer focus isn't held up by retries for an old one
    fn push(&mut self, force: bool, rx: &mpsc::Receiver<Request>) -> Option<Request> {
        let profile = self.profiles.resolve(&self.focus);
        let key = (profile.map(|p| p.name.clone()), self.file_version);
        if !force && self.delivered.as_ref() == Some(&key) {
            return None;
        }
        self.delivered = None;
        let shown = profile.map(|p| format!("{} ({})", p.name, p.label)).unwrap_or_else(|| "no profile".to_string());

        // a new generation per attempt, so each device's ack says which push it got; a newer focus is looked for between them
        for attempt in 1..=MAX_ATTEMPTS {
            self.generation = self.generation.wrapping_add(1);
            let acks = match push_once(&self.host_to_device, packets(profile, self.generation), self.generation) {
                Ok(acks) => acks,
                Err(_) => {
                    tracing::debug!("profiles: no keyboard connected; {shown} waits for one");
                    return None;
                }
            };
            if acks.iter().all(|(_, status)| matches!(status, Some(ACK_APPLIED) | Some(ACK_STAGED))) {
                tracing::info!("profiles: {:?} -> {shown}", self.focus);
                if acks.len() > 1 {
                    tracing::debug!("profiles: acked by {}", acks.iter().map(|(d, _)| d.as_str()).collect::<Vec<_>>().join(", "));
                }
                self.delivered = Some(key);
                return None;
            }
            if let Some((device, _)) = acks.iter().find(|(_, status)| *status == Some(ACK_UNSUPPORTED)) {
                tracing::error!("profiles: {device} doesn't support this profile protocol; is its firmware older than 2.8.0?");
                return None;
            }
            for (device, status) in &acks {
                match status {
                    Some(ACK_APPLIED) | Some(ACK_STAGED) => {}
                    Some(ACK_INCOMPLETE) => tracing::warn!("profiles: {shown}: {device} missed a packet (attempt {attempt})"),
                    Some(other) => tracing::warn!("profiles: {shown}: {device}: unknown ack status {other} (attempt {attempt})"),
                    None => tracing::warn!("profiles: {shown}: no ack from {device} within {:?} (attempt {attempt})", ACK_TIMEOUT),
                }
            }
            if let Ok(next) = rx.try_recv() {
                return Some(next);
            }
        }
        tracing::error!("profiles: gave up pushing {shown} after {MAX_ATTEMPTS} attempts; trying again on the next switch");
        None
    }

}

/// The devices a push waits for an ack from: each one that reported profiles to _IDENT. A device that didn't answer
/// _IDENT isn't waited for (the pedals before 1.2.0 never ack); with none that answered, one ack from any device, as
/// before _IDENT (an older keyboard)
fn ack_sources() -> Vec<Source> {
    let devices = IDENTS.devices_with(ident::PROFILES);
    if devices.is_empty() {
        return vec![Source::Any];
    }
    devices.into_iter().map(Source::Device).collect()
}

/// Sends one push and waits up to ACK_TIMEOUT for each device's ack (ack_sources). Each device and its ack's status,
/// None for no ack; Err when no device is connected
fn push_once(host_to_device: &broadcast::Sender<Vec<u8>>, packets: Vec<Vec<u8>>, want: u16) -> Result<Vec<(String, Option<u8>)>, RequestError> {
    let waiters: Vec<(Source, _)> = ack_sources()
        .into_iter()
        .map(|source| {
            let matches: Matcher =
                Box::new(move |d| d.len() >= 32 && d[2] == PROFILE_TYPE && d[3] == SUBTYPE_ACK && u16::from_be_bytes([d[4], d[5]]) == want);
            let expected = REPLIES.expect(source.clone(), matches);
            (source, expected)
        })
        .collect();
    for p in packets {
        if host_to_device.send(p).is_err() {
            return Err(RequestError::NoDevice);
        }
    }
    let deadline = Instant::now() + ACK_TIMEOUT;
    Ok(waiters
        .iter()
        .map(|(source, expected)| {
            let reply = expected.wait(deadline.saturating_duration_since(Instant::now()));
            let device = match (&reply, source) {
                (Some(r), _) => r.device.clone(),
                (None, Source::Device(d)) => d.clone(),
                (None, _) => "the keyboard".to_string(),
            };
            (device, reply.map(|r| r.data[6]))
        })
        .collect())
}

/// Asks the keyboard for its custom keycodes, one per request (firmware 3.0.0 and later), each sent once and waited
/// for ACK_TIMEOUT through the request layer (keyboard/requests.rs). None if it doesn't answer them all. The profile
/// pusher asks on every connect, and so does the sync worker for the layers overlay
pub fn request_custom_keycodes(host_to_device: &broadcast::Sender<Vec<u8>>, generation: &mut u16) -> Option<CustomKeycodes> {
    if let Support::Missing(why) = IDENTS.support(ident::KEYCODES) {
        tracing::info!("profiles: no custom keycodes to ask for: {why}");
        return None;
    }
    let mut custom = CustomKeycodes::new();
    let mut index: u8 = 0;
    let policy = Policy { wait: ACK_TIMEOUT, attempts: 1 };
    loop {
        let result = requests::request(host_to_device, &REPLIES, policy, Source::Feature(ident::KEYCODES), || {
            *generation = generation.wrapping_add(1);
            let mut request = vec![0u8; 32];
            request[0..2].copy_from_slice(&super::SOURCE_ID);
            request[2] = PROFILE_TYPE;
            request[3] = SUBTYPE_KEYCODE;
            request[4..6].copy_from_slice(&generation.to_be_bytes());
            request[6] = index;
            let want = *generation;
            let matches: Matcher =
                Box::new(move |d| d.len() >= 32 && d[2] == PROFILE_TYPE && d[3] == SUBTYPE_KEYCODE && u16::from_be_bytes([d[4], d[5]]) == want);
            (vec![request], matches)
        });
        let reply = match result {
            Ok(reply) => reply.data,
            Err(RequestError::NoDevice) => return None,
            Err(e) if index == 0 => {
                tracing::info!("profiles: asked for the keyboard's custom keycodes: {e} (no keyboard yet, or firmware older than 3.0.0)");
                return None;
            }
            Err(e) => {
                tracing::warn!("profiles: asked for custom keycode {index}: {e}; keeping the list from before");
                return None;
            }
        };
        let count = reply[7];
        if reply[6] != index || index >= count {
            break;
        }
        let name: String = reply[10..].iter().take_while(|b| **b != 0).map(|b| *b as char).collect();
        custom.insert(name, u16::from_be_bytes([reply[8], reply[9]]));
        index += 1;
        if index >= count {
            break;
        }
    }
    Some(custom)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ident::Ident;

    fn ident_reply(profiles: u8) -> Vec<u8> {
        let mut d = vec![0u8; 32];
        d[2] = crate::ident::IDENT_TYPE;
        d[3] = 0x01;
        d[6] = 1;
        d[11] = 1;
        d[12] = profiles;
        d
    }

    fn ack(generation: u16, status: u8) -> Vec<u8> {
        let mut d = vec![0u8; 32];
        d[2] = PROFILE_TYPE;
        d[3] = SUBTYPE_ACK;
        d[4..6].copy_from_slice(&generation.to_be_bytes());
        d[6] = status;
        d
    }

    // the keyboard and the pedals both reported profiles: a push waits for both, and says which didn't ack
    #[test]
    fn a_push_waits_for_every_device_with_profiles() {
        IDENTS.set("pusher-test-kb", Ident::parse(&ident_reply(3)));
        IDENTS.set("pusher-test-pedals", Ident::parse(&ident_reply(3)));
        let (host_to_device, mut device) = broadcast::channel::<Vec<u8>>(8);
        // fake devices: the keyboard acks every commit, the pedals only the second push's
        let devices = std::thread::spawn(move || {
            let mut commits = 0;
            while let Ok(p) = device.blocking_recv() {
                if p[2] != PROFILE_TYPE || p[3] != super::super::SUBTYPE_COMMIT {
                    continue;
                }
                commits += 1;
                let generation = u16::from_be_bytes([p[4], p[5]]);
                REPLIES.deliver("pusher-test-kb", &ack(generation, ACK_APPLIED));
                if commits == 2 {
                    REPLIES.deliver("pusher-test-pedals", &ack(generation, ACK_STAGED));
                    return;
                }
            }
        });
        let first = push_once(&host_to_device, packets(None, 0x100), 0x100).unwrap();
        assert!(first.contains(&("pusher-test-kb".to_string(), Some(ACK_APPLIED))));
        assert!(first.contains(&("pusher-test-pedals".to_string(), None)), "{first:?}");
        let second = push_once(&host_to_device, packets(None, 0x101), 0x101).unwrap();
        assert!(second.contains(&("pusher-test-pedals".to_string(), Some(ACK_STAGED))), "{second:?}");
        devices.join().unwrap();
        IDENTS.forget("pusher-test-kb");
        IDENTS.forget("pusher-test-pedals");
    }
}
