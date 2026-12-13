// The request/reply layer: one place that sends a request to the keyboard, waits for its reply, resends it, and says
// plainly what failed. A requester registers what its reply looks like (a matcher on type, subtype and id) before it
// sends; each device's read thread hands a packet that matches straight to that waiter (`deliver`), and only packets
// nobody is waiting for go on the device_to_host broadcast. So a reply isn't lost to a lagged broadcast receiver, and
// the waiter blocks on its channel instead of polling.
//
// Requests go on the host_to_device broadcast; each device's write thread drops one for a feature it told _IDENT it
// doesn't have (ident.rs, `Idents::wants`), so it reaches only the devices that may answer. A waiter says whose reply it takes
// (`Source`): any device, one by name (ident.rs's own request), or a device that may have the request's feature, by
// what it reported to _IDENT (ident.rs), so a reply from the pedals is never taken for the keyboard's.
//
// Its users: the layers client (layers.rs), the firmware client (firmware.rs), the custom keycode request and profile
// acks (profiles/pusher.rs) through `request`; the file client (sync/client.rs) through `expect`, keeping its own
// resending (the same id until a deadline, BUSY asked again).

use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::{mpsc, Mutex};
use std::time::{Duration, Instant};

use tokio::sync::broadcast;

pub type Matcher = Box<dyn Fn(&[u8]) -> bool + Send>;

/// Whose reply a waiter takes
#[derive(Clone, Debug)]
pub enum Source {
    /// any device's
    Any,
    /// this device's only
    Device(String),
    /// a device that may have this feature (ident.rs's feature bytes): it reported it, or it didn't answer _IDENT
    Feature(usize),
}

impl Source {
    fn accepts(&self, device: &str) -> bool {
        match self {
            Source::Any => true,
            Source::Device(d) => d == device,
            Source::Feature(f) => crate::ident::IDENTS.may_have(device, *f),
        }
    }
}

/// A reply, and the device it came from.
#[derive(Debug)]
pub struct Reply {
    pub device: String,
    pub data: Vec<u8>,
}

struct Waiter {
    key: u64,
    source: Source,
    matches: Matcher,
    tx: mpsc::Sender<Reply>,
}

pub struct Replies {
    waiters: Mutex<Vec<Waiter>>,
    next: AtomicU64,
}

/// The hub every read thread delivers to (start_read in keyboard.rs).
pub static REPLIES: Replies = Replies::new();

impl Replies {
    pub const fn new() -> Self {
        Replies { waiters: Mutex::new(Vec::new()), next: AtomicU64::new(0) }
    }

    /// Called by a read thread with each packet. True when a waiter took it: then it isn't broadcast. The lock is held
    /// only for the scan, and the send never blocks (an unbounded channel), so the read thread can't stall here.
    pub fn deliver(&self, device: &str, data: &[u8]) -> bool {
        let mut waiters = self.waiters.lock().unwrap();
        let Some(i) = waiters.iter().position(|w| w.source.accepts(device) && (w.matches)(data)) else { return false };
        let w = waiters.swap_remove(i); // one reply per waiter: a repeat of it goes on the broadcast
        let _ = w.tx.send(Reply { device: device.to_string(), data: data.to_vec() });
        true
    }

    /// Registers a waiter for a reply that `matches`. Register before sending, so a fast reply isn't missed. The
    /// waiter is removed when the returned `Expected` is dropped, reply or not.
    pub fn expect(&self, source: Source, matches: Matcher) -> Expected<'_> {
        let key = self.next.fetch_add(1, Relaxed);
        let (tx, rx) = mpsc::channel();
        self.waiters.lock().unwrap().push(Waiter { key, source, matches, tx });
        Expected { replies: self, key, rx }
    }

    #[cfg(test)]
    fn waiting(&self) -> usize {
        self.waiters.lock().unwrap().len()
    }
}

pub struct Expected<'a> {
    replies: &'a Replies,
    key: u64,
    rx: mpsc::Receiver<Reply>,
}

impl Expected<'_> {
    pub fn wait(&self, timeout: Duration) -> Option<Reply> {
        self.rx.recv_timeout(timeout).ok()
    }
}

impl Drop for Expected<'_> {
    fn drop(&mut self) {
        self.replies.waiters.lock().unwrap().retain(|w| w.key != self.key);
    }
}

/// How long to wait for each reply, and how many times to send the request.
#[derive(Clone, Copy, Debug)]
pub struct Policy {
    pub wait: Duration,
    pub attempts: usize,
}

#[derive(Debug, PartialEq)]
pub enum RequestError {
    /// nothing to send it to: no device's write thread is running
    NoDevice,
    /// sent `attempts` times, and no device answered within `wait` of any of them
    NoReply { attempts: usize, wait: Duration },
}

impl std::fmt::Display for RequestError {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        match self {
            RequestError::NoDevice => write!(f, "no device connected"),
            RequestError::NoReply { attempts, wait } => {
                let sent = if *attempts == 1 { "once".to_string() } else { format!("{attempts} times") };
                write!(f, "no reply from the connected devices: sent {sent}, waited {} ms each time", wait.as_millis())
            }
        }
    }
}

/// Sends a request and waits for its reply from `source`, up to `policy.attempts` times. `build` is called once per
/// attempt and gives the packets to send and what their reply looks like, so each attempt can carry a new id.
pub fn request(
    host_to_device: &broadcast::Sender<Vec<u8>>,
    replies: &Replies,
    policy: Policy,
    source: Source,
    mut build: impl FnMut() -> (Vec<Vec<u8>>, Matcher),
) -> Result<Reply, RequestError> {
    for _ in 0..policy.attempts {
        let (packets, matches) = build();
        let expected = replies.expect(source.clone(), matches);
        for p in packets {
            if host_to_device.send(p).is_err() {
                return Err(RequestError::NoDevice);
            }
        }
        let started = Instant::now();
        if let Some(reply) = expected.wait(policy.wait) {
            tracing::debug!("request: reply from {} in {} ms", reply.device, started.elapsed().as_millis());
            return Ok(reply);
        }
    }
    Err(RequestError::NoReply { attempts: policy.attempts, wait: policy.wait })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn packet(kind: u8, id: u8) -> Vec<u8> {
        let mut p = vec![0u8; 32];
        p[2] = kind;
        p[4] = id;
        p
    }

    fn matching(kind: u8, id: u8) -> Matcher {
        Box::new(move |d| d.len() >= 32 && d[2] == kind && d[4] == id)
    }

    #[test]
    fn a_waiter_takes_its_reply_and_only_its_reply() {
        let replies = Replies::new();
        let expected = replies.expect(Source::Any, matching(0x10, 7));
        assert!(!replies.deliver("kb", &packet(0x05, 7)), "a _WLED packet isn't a reply");
        assert!(!replies.deliver("kb", &packet(0x10, 8)), "another id isn't this reply");
        assert!(replies.deliver("kb", &packet(0x10, 7)));
        let reply = expected.wait(Duration::from_millis(10)).unwrap();
        assert_eq!((reply.device.as_str(), reply.data[4]), ("kb", 7));
        assert!(!replies.deliver("kb", &packet(0x10, 7)), "a repeat of it goes on the broadcast");
    }

    #[test]
    fn a_waiter_takes_only_its_devices_reply() {
        let replies = Replies::new();
        let expected = replies.expect(Source::Device("kb".to_string()), matching(0x10, 3));
        assert!(!replies.deliver("pedals", &packet(0x10, 3)), "the pedals' reply isn't the keyboard's");
        assert!(replies.deliver("kb", &packet(0x10, 3)));
        assert_eq!(expected.wait(Duration::from_millis(10)).unwrap().device, "kb");
    }

    #[test]
    fn a_waiter_is_removed_when_dropped() {
        let replies = Replies::new();
        {
            let expected = replies.expect(Source::Any, matching(0x10, 1));
            assert_eq!(replies.waiting(), 1);
            assert!(expected.wait(Duration::from_millis(5)).is_none());
        }
        assert_eq!(replies.waiting(), 0);
        assert!(!replies.deliver("kb", &packet(0x10, 1)), "a late reply goes on the broadcast");
    }

    #[test]
    fn two_requests_in_flight() {
        let replies = Replies::new();
        let a = replies.expect(Source::Any, matching(0x10, 1));
        let b = replies.expect(Source::Any, matching(0x11, 1));
        assert!(replies.deliver("kb", &packet(0x11, 1)));
        assert!(replies.deliver("kb", &packet(0x10, 1)));
        assert_eq!(a.wait(Duration::from_millis(10)).unwrap().data[2], 0x10);
        assert_eq!(b.wait(Duration::from_millis(10)).unwrap().data[2], 0x11);
    }

    #[test]
    fn request_resends_with_a_new_id_and_gets_the_reply() {
        let replies: &'static Replies = Box::leak(Box::new(Replies::new()));
        let (host_to_device, mut device) = broadcast::channel::<Vec<u8>>(8);
        // a fake keyboard that ignores the first request and answers the second
        let keyboard = std::thread::spawn(move || {
            let mut seen = 0;
            while let Ok(p) = device.blocking_recv() {
                seen += 1;
                if seen == 2 {
                    assert!(replies.deliver("kb", &p));
                    return;
                }
            }
        });
        let mut id = 0u8;
        let policy = Policy { wait: Duration::from_millis(50), attempts: 3 };
        let reply = request(&host_to_device, replies, policy, Source::Any, || {
            id += 1;
            (vec![packet(0x10, id)], matching(0x10, id))
        })
        .unwrap();
        assert_eq!(reply.data[4], 2);
        keyboard.join().unwrap();
        assert_eq!(replies.waiting(), 0);
    }

    #[test]
    fn request_says_what_failed() {
        let replies = Replies::new();
        let policy = Policy { wait: Duration::from_millis(5), attempts: 2 };
        let (host_to_device, receiver) = broadcast::channel::<Vec<u8>>(8);
        let none = request(&host_to_device, &replies, policy, Source::Any, || (vec![packet(0x10, 1)], matching(0x10, 1)));
        assert_eq!(none.unwrap_err(), RequestError::NoReply { attempts: 2, wait: Duration::from_millis(5) });
        drop(receiver);
        let gone = request(&host_to_device, &replies, policy, Source::Any, || (vec![packet(0x10, 1)], matching(0x10, 1)));
        assert_eq!(gone.unwrap_err(), RequestError::NoDevice);
        assert_eq!(replies.waiting(), 0);
    }
}
