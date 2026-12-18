// The keyboard's scan telemetry (_TELEMETRY, 0x15; firmware 5.23.0, the flash reads 5.24.0, the cache 5.25.0; _IDENT byte 16; the
// firmware's telemetry.c): once a second, while the host's heartbeat runs, the keyboard's master half sends its scans for that second and where its
// main loop's time went. The read thread appends each to a csv beside the host's log, so a scan dip can be timed
// against this host's log (`pipeline.sh scans`). Not relayed.

use std::io::{BufRead, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

pub const TELEMETRY_TYPE: u8 = 0x15;
const FORMAT: u8 = 1;
const MAX_BYTES: u64 = 5_000_000; // a file this big is moved to .1, .1 to .2 and so on: a day is ~4 MB
const KEEP: usize = 10; // files in all, this one and .1 to .9; the oldest goes, so at most ~50 MB
pub const HEADER: &str =
    "time,device,second,scans,longest_us,storage_ms,idle_ms,other_ms,pages,erases,host_packets,split_rpcs,copy,reads,read_kb,storage_run_ms,cache_hit_pct\n";
static HEADER_CHECKED: AtomicBool = AtomicBool::new(false); // a file from an older host, with other columns, is moved to .1 first

/// One second of the keyboard's telemetry
#[derive(Debug, PartialEq)]
pub struct Second {
    pub second: u16,
    pub scans: u16,
    pub longest_us: u16,
    pub storage_ms: f32, // the file thread ran
    pub idle_ms: f32,    // the idle thread ran: the main loop was waiting
    pub other_ms: f32,   // any other thread ran
    pub pages: u16,      // flash pages programmed
    pub erases: u16,
    pub host_packets: u16, // _FILES packets from the host
    pub split_rpcs: u16,   // file rpcs to the other half
    pub copy: u8,          // storage_replica_t: 0 unknown, 1 same, 2 copying, 3 failed
    // from firmware 5.24.0 (0 before)
    pub reads: u16,          // flash reads (littlefs's)
    pub read_kb: f32,        // what they read
    pub storage_run_ms: f32, // the file thread's longest run without a switch: how long it kept the main loop out at once
    pub cache_hit_pct: Option<u8>, // 5.25.0: littlefs's reads the line cache answered; None with no reads (255)
}

pub fn parse(d: &[u8]) -> Option<Second> {
    if d.len() < 32 || d[2] != TELEMETRY_TYPE || d[3] != FORMAT {
        return None;
    }
    let u = |i: usize| u16::from_be_bytes([d[i], d[i + 1]]);
    Some(Second {
        second: u(4),
        scans: u(6),
        longest_us: u(8),
        storage_ms: u(10) as f32 / 10.0,
        idle_ms: u(12) as f32 / 10.0,
        other_ms: u(14) as f32 / 10.0,
        pages: u(16),
        erases: u(18),
        host_packets: u(20),
        split_rpcs: u(22),
        copy: d[24],
        reads: u(25),
        read_kb: u(27) as f32 * 16.0 / 1024.0,
        storage_run_ms: u(29) as f32 / 10.0,
        cache_hit_pct: (d[31] != 255).then_some(d[31]),
    })
}

pub fn csv_line(time: &str, device: &str, s: &Second) -> String {
    format!(
        "{time},{device},{},{},{},{:.1},{:.1},{:.1},{},{},{},{},{},{},{:.1},{:.1},{}\n",
        s.second,
        s.scans,
        s.longest_us,
        s.storage_ms,
        s.idle_ms,
        s.other_ms,
        s.pages,
        s.erases,
        s.host_packets,
        s.split_rpcs,
        s.copy,
        s.reads,
        s.read_kb,
        s.storage_run_ms,
        s.cache_hit_pct.map(|p| p.to_string()).unwrap_or_default()
    )
}

pub fn csv_path() -> PathBuf {
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("."));
    home.join("Library/Logs/qmk-hid-host-scans.csv")
}

/// The n-th older file: qmk-hid-host-scans.1.csv for 1
pub fn older(path: &Path, n: usize) -> PathBuf {
    path.with_extension(format!("{n}.csv"))
}

fn other_header(path: &Path) -> bool {
    let Ok(f) = std::fs::File::open(path) else { return false };
    let mut first = String::new();
    std::io::BufReader::new(f).read_line(&mut first).is_ok() && !first.is_empty() && first != HEADER
}

// past `max` bytes, or with another header: the oldest (.9) deleted, each older one moved up one, this one to .1
fn rotate(path: &Path, max: u64, force: bool) -> std::io::Result<()> {
    if !force && !std::fs::metadata(path).is_ok_and(|m| m.len() > max) {
        return Ok(());
    }
    if !path.exists() {
        return Ok(());
    }
    let _ = std::fs::remove_file(older(path, KEEP - 1));
    for n in (1..KEEP - 1).rev() {
        let from = older(path, n);
        if from.exists() {
            std::fs::rename(&from, older(path, n + 1))?;
        }
    }
    std::fs::rename(path, older(path, 1))
}

fn append(path: &Path, line: &str) -> std::io::Result<()> {
    let force = !HEADER_CHECKED.swap(true, Ordering::Relaxed) && other_header(path);
    rotate(path, MAX_BYTES, force)?;
    let new = !path.exists();
    let mut f = std::fs::OpenOptions::new().create(true).append(true).open(path)?;
    if new {
        f.write_all(HEADER.as_bytes())?;
    }
    f.write_all(line.as_bytes())
}

/// The read thread, for each _TELEMETRY packet: one line in the csv (UTC, as the log's times)
pub fn record(name: &str, data: &[u8]) {
    let Some(s) = parse(data) else { return };
    let time = chrono::Utc::now().format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string();
    if let Err(e) = append(&csv_path(), &csv_line(&time, name, &s)) {
        tracing::debug!("{name}: couldn't write the scan telemetry: {e}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_second_from_the_keyboard() {
        let mut d = [0u8; 32];
        d[..6].copy_from_slice(&[0xF0, 0x22, TELEMETRY_TYPE, 1, 0x01, 0x02]);
        d[6..25].copy_from_slice(&[0x0C, 0x1C, 0x03, 0xE8, 0x00, 0x7B, 0x00, 0x05, 0x00, 0x00, 0x00, 0x2A, 0x00, 0x01, 0x00, 0x10, 0x00, 0x64, 2]);
        let old = parse(&d).unwrap();
        assert_eq!((old.reads, old.read_kb, old.storage_run_ms), (0, 0.0, 0.0), "5.23.0 sends 0 in the newer bytes");
        d[25..31].copy_from_slice(&[0x13, 0x88, 0x00, 0x40, 0x0F, 0xA0]);
        let s = parse(&d).unwrap();
        assert_eq!(
            s,
            Second {
                second: 258,
                scans: 3100,
                longest_us: 1000,
                storage_ms: 12.3,
                idle_ms: 0.5,
                other_ms: 0.0,
                pages: 42,
                erases: 1,
                host_packets: 16,
                split_rpcs: 100,
                copy: 2,
                reads: 5000,
                read_kb: 1.0,
                storage_run_ms: 400.0,
                cache_hit_pct: Some(0)
            }
        );
        assert_eq!(csv_line("t", "kb", &s), "t,kb,258,3100,1000,12.3,0.5,0.0,42,1,16,100,2,5000,1.0,400.0,0\n");
        d[31] = 255;
        assert_eq!(parse(&d).unwrap().cache_hit_pct, None, "no reads that second");
        d[31] = 87;
        assert!(csv_line("t", "kb", &parse(&d).unwrap()).ends_with(",400.0,87\n"));
        assert_eq!(HEADER.matches(',').count(), csv_line("t", "kb", &s).matches(',').count());
        d[3] = 2;
        assert!(parse(&d).is_none(), "another format isn't read");
    }

    #[test]
    fn at_most_ten_files() {
        let dir = std::env::temp_dir().join(format!("qmk-scans-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("qmk-hid-host-scans.csv");
        for i in 0..15 {
            std::fs::write(&path, format!("file {i}\n")).unwrap();
            rotate(&path, 0, false).unwrap();
        }
        let mut names: Vec<String> = std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
        names.sort();
        assert_eq!(names.len(), KEEP - 1, "this one rotated away, .1 to .9 kept");
        assert_eq!(std::fs::read_to_string(older(&path, 1)).unwrap(), "file 14\n", ".1 is the newest");
        assert_eq!(std::fs::read_to_string(older(&path, 9)).unwrap(), "file 6\n", ".9 the oldest kept");
        std::fs::write(&path, "time,device\n1,kb\n").unwrap();
        rotate(&path, MAX_BYTES, other_header(&path)).unwrap();
        assert!(!path.exists(), "a file with other columns is moved to .1");
        std::fs::write(&path, HEADER).unwrap();
        assert!(!other_header(&path));
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
