// The keyboard's file protocol (_FILES, 0x0C): one request in flight, each waiting for its reply. The packet layout is
// the firmware's keyboard-files.md ("Raw HID file protocol"); the firmware side is storage_files.c and storage_fs.c, and
// claude-tools/keyboard-files.swift speaks the same protocol from the terminal.
//
// A request that gets no reply is sent again with the same id. The keyboard answers a repeated id with the reply it
// already sent, without running it twice, so resending is always safe, even for a commit.

use std::time::{Duration, Instant};

use tokio::sync::broadcast;

use crate::direct::Link;
use crate::keyboard::requests::{Source, REPLIES};

pub const FILES_TYPE: u8 = 0x0C;
const SOURCE_ID: [u8; 2] = [0xBA, 0xCE];
const NAME_FIELD: usize = 22;
const DATA_MAX: usize = 22;
const WRITER_LEN: usize = 8;
const REPLY_WAIT: Duration = Duration::from_millis(300); // then send the request again
const REQUEST_DEADLINE: Duration = Duration::from_secs(3); // a commit reads the file back, so it can take a while
const BUSY_WAIT: Duration = Duration::from_millis(20);

#[derive(Clone, Copy, Debug)]
#[repr(u8)]
enum Sub {
    Info = 1,
    List = 2,
    Meta = 3,
    Begin = 4,
    Data = 5,
    Commit = 6,
    Abort = 7,
    Read = 8,
    Delete = 9,
    SyncBegin = 0x0B,
    SyncEnd = 0x0C,
}

// reply status (firmware storage_files.h)
const OK: u8 = 0;
const NOT_FOUND: u8 = 1;
const BUSY: u8 = 2;
const OUT_OF_ORDER: u8 = 8;
const STATUS: &[&str] = &["ok", "not found", "busy", "bad request", "io error", "no storage", "checksum mismatch", "size mismatch", "out of order", "no space"];

pub const STATE_READY: u8 = 3;
pub const STATE_STRESSING: u8 = 4;

#[derive(Debug)]
pub enum Error {
    NoReply,            // no keyboard, or one with older firmware
    Status(u8, String), // the keyboard answered with an error
    Checksum,           // a read didn't match the file's checksum
    Superseded,         // this Mac's copy changed mid-sync, so the sync was dropped to start again with the latest
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        match self {
            Error::NoReply => write!(f, "no reply from the keyboard"),
            Error::Status(_, what) => write!(f, "{what}"),
            Error::Checksum => write!(f, "read back with the wrong checksum"),
            Error::Superseded => write!(f, "changed again mid-sync"),
        }
    }
}

pub struct Info {
    pub state: u8,
    pub used_kb: u16,
    pub total_kb: u16,
}

#[derive(Clone, Debug)]
pub struct Meta {
    pub size: u32,
    pub crc: u32,
    pub mtime: u32,
    pub generation: u32,
    pub writer: String,
}

pub struct Client {
    link: Link,
    id: u8,
}

pub fn crc32(data: &[u8]) -> u32 {
    // zlib's crc-32, as the firmware checks it
    let mut c: u32 = 0xFFFF_FFFF;
    for b in data {
        c ^= *b as u32;
        for _ in 0..8 {
            c = if c & 1 != 0 { 0xEDB8_8320 ^ (c >> 1) } else { c >> 1 };
        }
    }
    c ^ 0xFFFF_FFFF
}

fn put32(p: &mut [u8], at: usize, v: u32) {
    p[at..at + 4].copy_from_slice(&v.to_be_bytes());
}
fn put24(p: &mut [u8], at: usize, v: u32) {
    p[at..at + 3].copy_from_slice(&v.to_be_bytes()[1..]);
}
fn get32(p: &[u8], at: usize) -> u32 {
    u32::from_be_bytes([p[at], p[at + 1], p[at + 2], p[at + 3]])
}
fn get24(p: &[u8], at: usize) -> u32 {
    u32::from_be_bytes([0, p[at], p[at + 1], p[at + 2]])
}
fn set_name(p: &mut [u8], name: &str) {
    for (k, b) in name.bytes().take(NAME_FIELD).enumerate() {
        p[10 + k] = b;
    }
}

impl Client {
    pub fn new(host_to_device: broadcast::Sender<Vec<u8>>) -> Self {
        Self::with_link(Link::Host(host_to_device))
    }

    /// A client for one board on a link of its own (direct.rs), or the host's channels.
    pub fn with_link(link: Link) -> Self {
        // random start, so a restarted host doesn't repeat the id the keyboard last answered
        let seed = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.subsec_nanos()).unwrap_or(0);
        Client { link, id: seed as u8 }
    }

    fn request(&mut self, sub: Sub, fill: impl Fn(&mut [u8])) -> Result<Vec<u8>, Error> {
        self.id = self.id.wrapping_add(1);
        let mut p = vec![0u8; 32];
        p[0..2].copy_from_slice(&SOURCE_ID);
        p[2] = FILES_TYPE;
        p[3] = sub as u8;
        p[4] = self.id;
        fill(&mut p);

        // through the request layer's hub (keyboard/requests.rs), but with this protocol's own resending: the same id
        // until REQUEST_DEADLINE, and a BUSY reply asked again, which requests::request's Policy doesn't cover
        let (kind, id) = (sub as u8, self.id);
        let give_up = Instant::now() + REQUEST_DEADLINE;
        while Instant::now() < give_up {
            let reply = match &self.link {
                Link::Host(tx) => {
                    let expected = REPLIES.expect(Source::Feature(crate::ident::FILES), Box::new(move |d| d.len() >= 32 && d[2] == FILES_TYPE && d[3] == kind && d[4] == id));
                    if tx.send(p.clone()).is_err() {
                        return Err(Error::NoReply); // no device connected
                    }
                    expected.wait(REPLY_WAIT).map(|r| r.data)
                }
                Link::Direct(d) => {
                    let matches = move |d: &[u8]| d.len() >= 32 && d[2] == FILES_TYPE && d[3] == kind && d[4] == id;
                    match d.lock().unwrap().exchange(&p, &matches, REPLY_WAIT) {
                        Ok(r) => r,
                        Err(e) => {
                            tracing::debug!("files: {e}");
                            return Err(Error::NoReply); // unplugged or reset
                        }
                    }
                }
            };
            match reply {
                Some(reply) if reply[5] == BUSY => std::thread::sleep(BUSY_WAIT), // still working on it: ask again
                Some(reply) => return Ok(reply),
                None => {}
            }
        }
        tracing::warn!("sync: no reply to {sub:?} within {}s", REQUEST_DEADLINE.as_secs());
        Err(Error::NoReply)
    }

    fn check(reply: Vec<u8>, what: &str) -> Result<Vec<u8>, Error> {
        if reply[5] == OK {
            return Ok(reply);
        }
        let status = STATUS.get(reply[5] as usize).copied().unwrap_or("unknown status");
        Err(Error::Status(reply[5], format!("{what}: {status}")))
    }

    pub fn info(&mut self) -> Result<Info, Error> {
        let r = Self::check(self.request(Sub::Info, |_| {})?, "info")?;
        Ok(Info { state: r[7], used_kb: u16::from_be_bytes([r[12], r[13]]), total_kb: u16::from_be_bytes([r[14], r[15]]) })
    }

    // tells the keyboard a sync is starting and how much it will move, for its progress bar (firmware 3.6.0 and later;
    // older firmware answers "bad request", which is fine: it just shows nothing)
    pub fn sync_begin(&mut self, push: u32, pull: u32) {
        let _ = self.request(Sub::SyncBegin, |p| {
            put32(p, 6, push);
            put32(p, 10, pull);
        });
    }

    pub fn sync_end(&mut self, ok: bool) {
        let _ = self.request(Sub::SyncEnd, |p| p[6] = if ok { 0 } else { 1 });
    }

    // every file's name, in the keyboard's order
    pub fn list(&mut self) -> Result<Vec<String>, Error> {
        let mut names = vec![];
        for index in 0..=u8::MAX {
            let r = Self::check(self.request(Sub::List, |p| p[6] = index)?, "list")?;
            if index >= r[7] {
                break;
            }
            names.push(r[10..32].iter().take_while(|b| **b != 0).map(|b| *b as char).collect());
        }
        Ok(names)
    }

    // None if the keyboard doesn't have the file
    pub fn meta(&mut self, name: &str) -> Result<Option<Meta>, Error> {
        self.meta_version(name, 0)
    }

    // an older version's: 1 is the one before the current, up to the 5 the keyboard keeps
    pub fn meta_version(&mut self, name: &str, version: u8) -> Result<Option<Meta>, Error> {
        let r = self.request(Sub::Meta, |p| {
            p[9] = version;
            set_name(p, name)
        })?;
        if r[5] == NOT_FOUND {
            return Ok(None);
        }
        let r = Self::check(r, &format!("meta {name}"))?;
        let writer = r[22..30].iter().take_while(|b| **b != 0).map(|b| *b as char).collect();
        Ok(Some(Meta { size: get32(&r, 6), crc: get32(&r, 10), mtime: get32(&r, 14), generation: get32(&r, 18), writer }))
    }

    // writes the whole file; the keyboard keeps the previous one as name~1. Returns the new generation. keep_going is
    // asked after each packet; false drops the unfinished write (ABORT), and the keyboard keeps the file it had
    pub fn put(&mut self, name: &str, data: &[u8], mtime: u32, writer: &str, keep_going: &mut dyn FnMut(usize) -> bool) -> Result<u32, Error> {
        let size = data.len() as u32;
        Self::check(self.request(Sub::Begin, |p| {
            put32(p, 6, size);
            set_name(p, name);
        })?, &format!("begin {name}"))?;
        let mut offset = 0usize;
        while offset < data.len() {
            let chunk = &data[offset..(offset + DATA_MAX).min(data.len())];
            let r = self.request(Sub::Data, |p| {
                put24(p, 6, offset as u32);
                p[9] = chunk.len() as u8;
                p[10..10 + chunk.len()].copy_from_slice(chunk);
            })?;
            if r[5] != OUT_OF_ORDER {
                Self::check(r.clone(), &format!("write {name} at {offset}"))?;
            }
            offset = get24(&r, 6) as usize; // where the keyboard wants the next packet
            if !keep_going(offset) {
                let _ = self.request(Sub::Abort, |_| {}); // a write left unfinished is dropped after 10 s anyway
                return Err(Error::Superseded);
            }
        }
        let crc = crc32(data);
        let r = Self::check(self.request(Sub::Commit, |p| {
            put32(p, 6, size);
            put32(p, 10, crc);
            put32(p, 14, mtime);
            for (k, b) in writer.bytes().take(WRITER_LEN).enumerate() {
                p[18 + k] = b;
            }
        })?, &format!("commit {name}"))?;
        Ok(get32(&r, 6))
    }

    // deletes the file and its older versions; fine if it isn't there
    pub fn delete(&mut self, name: &str) -> Result<(), Error> {
        let r = self.request(Sub::Delete, |p| set_name(p, name))?;
        if r[5] == NOT_FOUND {
            return Ok(());
        }
        Self::check(r, &format!("delete {name}")).map(|_| ())
    }

    // reads the whole current file and checks it against its checksum
    pub fn get(&mut self, name: &str, meta: &Meta, progress: &mut dyn FnMut(usize)) -> Result<Vec<u8>, Error> {
        self.get_version(name, 0, meta, progress)
    }

    // the same for an older version (meta from meta_version)
    pub fn get_version(&mut self, name: &str, version: u8, meta: &Meta, progress: &mut dyn FnMut(usize)) -> Result<Vec<u8>, Error> {
        let mut data: Vec<u8> = Vec::with_capacity(meta.size as usize);
        loop {
            let offset = data.len() as u32;
            let r = Self::check(self.request(Sub::Read, |p| {
                put24(p, 6, offset);
                p[9] = version;
                set_name(p, name);
            })?, &format!("read {name} at {offset}"))?;
            let len = r[9] as usize;
            if len == 0 {
                break;
            }
            data.extend_from_slice(&r[10..10 + len]);
            progress(data.len());
        }
        if data.len() as u32 != meta.size || crc32(&data) != meta.crc {
            return Err(Error::Checksum);
        }
        Ok(data)
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn crc_matches_zlib() {
        assert_eq!(super::crc32(b"123456789"), 0xCBF4_3926);
    }
}
