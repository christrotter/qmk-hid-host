// Pushes the focused app's profile to the keyboard: on every app or tab change, and again when a keyboard connects
// (a keyboard that reset has lost its profile). Each push waits for the keyboard's ack and is resent, with a new
// generation, up to MAX_ATTEMPTS times. Runs on its own thread, so AppSense's notification and tab polling never wait
// on the keyboard. profiles.json is reloaded whenever its modification time changes.

use std::path::PathBuf;
use std::sync::mpsc;
use std::time::{Duration, Instant, SystemTime};

use tokio::sync::broadcast;

use super::{packets, Focus, Profiles, PROFILE_TYPE, SUBTYPE_ACK};

const ACK_TIMEOUT: Duration = Duration::from_millis(250);
const MAX_ATTEMPTS: u32 = 3;
const ACK_POLL: Duration = Duration::from_millis(5);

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
    pub fn new(host_to_device: broadcast::Sender<Vec<u8>>, device_to_host: broadcast::Sender<Vec<u8>>, path: PathBuf) -> Self {
        let (requests, rx) = mpsc::channel();
        let acks = device_to_host.subscribe();
        std::thread::spawn(move || Worker::new(host_to_device, acks, path).run(rx));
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
    acks: broadcast::Receiver<Vec<u8>>,
    path: PathBuf,
    profiles: Profiles,
    loaded: Option<SystemTime>, // modification time of the loaded file; None when there's no file
    file_version: u64,          // counts reloads, so an edited profile is pushed again
    focus: Focus,
    delivered: Option<(Option<String>, u64)>, // profile name (None = no profile) and file version last acked
    generation: u16,
}

impl Worker {
    fn new(host_to_device: broadcast::Sender<Vec<u8>>, acks: broadcast::Receiver<Vec<u8>>, path: PathBuf) -> Self {
        // seeded from the clock, so a restarted host doesn't reuse the generations the keyboard just saw
        let seed = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map(|d| d.subsec_nanos()).unwrap_or(0);
        Worker {
            host_to_device,
            acks,
            path,
            profiles: Profiles::empty(),
            loaded: None,
            file_version: 0,
            focus: Focus::default(),
            delivered: None,
            generation: seed as u16,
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
            self.reload_if_changed();
            if let Some(next) = self.push(force, &rx) {
                pending = Some(next);
            }
        }
    }

    fn reload_if_changed(&mut self) {
        let modified = std::fs::metadata(&self.path).and_then(|m| m.modified()).ok();
        if modified == self.loaded {
            return;
        }
        match modified {
            None => {
                tracing::info!("profiles: no {} ; every app gets the empty profile", self.path.display());
                self.profiles = Profiles::empty();
            }
            Some(_) => match Profiles::load(&self.path) {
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

        for attempt in 1..=MAX_ATTEMPTS {
            self.generation = self.generation.wrapping_add(1);
            while self.acks.try_recv().map(|_| true).unwrap_or_else(|e| matches!(e, broadcast::error::TryRecvError::Lagged(_))) {}
            for p in packets(profile, self.generation) {
                if self.host_to_device.send(p).is_err() {
                    tracing::debug!("profiles: no keyboard connected; {shown} waits for one");
                    return None;
                }
            }
            match wait_ack(&mut self.acks, self.generation) {
                Some(ACK_APPLIED) | Some(ACK_STAGED) => {
                    tracing::info!("profiles: {:?} -> {shown}", self.focus);
                    self.delivered = Some(key);
                    return None;
                }
                Some(ACK_UNSUPPORTED) => {
                    tracing::error!("profiles: the keyboard doesn't support this profile protocol; is its firmware older than 2.8.0?");
                    return None;
                }
                Some(ACK_INCOMPLETE) => tracing::warn!("profiles: {shown}: keyboard missed a packet (attempt {attempt})"),
                Some(other) => tracing::warn!("profiles: {shown}: unknown ack status {other} (attempt {attempt})"),
                None => tracing::warn!("profiles: {shown}: no ack within {:?} (attempt {attempt})", ACK_TIMEOUT),
            }
            if let Ok(next) = rx.try_recv() {
                return Some(next);
            }
        }
        tracing::error!("profiles: gave up pushing {shown} after {MAX_ATTEMPTS} attempts; trying again on the next switch");
        None
    }

}

// the keyboard's ack for this generation, or None after ACK_TIMEOUT
fn wait_ack(acks: &mut broadcast::Receiver<Vec<u8>>, generation: u16) -> Option<u8> {
    let deadline = Instant::now() + ACK_TIMEOUT;
    while Instant::now() < deadline {
        match acks.try_recv() {
            Ok(d) => {
                if d.len() >= 9 && d[2] == PROFILE_TYPE && d[3] == SUBTYPE_ACK && u16::from_be_bytes([d[4], d[5]]) == generation {
                    return Some(d[6]);
                }
            }
            Err(broadcast::error::TryRecvError::Empty) => std::thread::sleep(ACK_POLL),
            Err(broadcast::error::TryRecvError::Lagged(_)) => {}
            Err(broadcast::error::TryRecvError::Closed) => return None,
        }
    }
    None
}
