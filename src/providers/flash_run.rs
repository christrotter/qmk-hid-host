// A flash run: while the menu-bar app's Build & Flash walks through a flash (macos/FlashPage.swift, from Flash Keyboard
// until the walkthrough is over: both halves and the checks, a failure waiting on Try Again included), the app keeps
// flash-run.json next to the config, rewriting it every few seconds, and deletes it when the run is over. While it's
// there and fresh:
//
// - the keyboard's middle panel shows construction stripes (firmware 5.16.0): this provider sends _FIRMWARE
//   FW_FLASH_RUN [BA CE][11][09][00 00][1 | 0] on a change and every RESEND_MS while on. It's sent again whenever the
//   providers start, since the usb half's reboot into tinyuf2 clears it. The keyboard drops it 10 s after the last one,
//   so a host that dies with it on doesn't leave the stripes up. Only to a device whose _IDENT has the flash run byte
// - the bezel's left and right sides (the meeting segments) show yellow and black stripes, and fade back to the
//   meeting state when it's over (providers/meeting.rs, which owns those segments)
//
// A file the app stopped rewriting (it crashed or was killed) counts as over after STALE.
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering::Relaxed};
use std::sync::Arc;
use std::time::{Duration, SystemTime};
use tokio::sync::broadcast;

use super::_base::Provider;

pub const FLASH_RUN_FILE: &str = "flash-run.json";
const SOURCE_ID: [u8; 2] = [0xBA, 0xCE];
pub const SUB_FLASH_RUN: u8 = 0x09;
// the app rewrites the file every 5 s; this many seconds without, and the run counts as over
const STALE: Duration = Duration::from_secs(30);
const POLL_MS: u64 = 250;
// well inside the keyboard's FW_FLASH_RUN_TIMEOUT_MS (10 s)
const RESEND_MS: u64 = 2000;

pub fn flash_run_path() -> PathBuf {
    crate::config::config_dir().join(FLASH_RUN_FILE)
}

// whether a flash run is under way: the file is there and was written within STALE of `now`
fn active_at(path: &Path, now: SystemTime) -> bool {
    let Ok(modified) = std::fs::metadata(path).and_then(|m| m.modified()) else { return false };
    // a modification time in the future (a clock change) counts as fresh
    now.duration_since(modified).map_or(true, |age| age < STALE)
}

pub fn flash_run_active() -> bool {
    active_at(&flash_run_path(), SystemTime::now())
}

// the board the run is on: flash-run.json's "board" (the usb serial of its half on the cable, as the app's run started
// with), or None from an app before it said
fn run_board() -> Option<String> {
    let data = std::fs::read(flash_run_path()).ok()?;
    let v: serde_json::Value = serde_json::from_slice(&data).ok()?;
    v.get("board")?.as_str().filter(|b| !b.is_empty()).map(str::to_string)
}

// whether `board` (the run's) is `serial`'s board: the same serial, or another half of the same board (boards.json)
fn same_board(board: &str, serial: &str) -> bool {
    let (b, s) = (crate::boards::folder_name(board), crate::boards::folder_name(serial));
    b == s || crate::boards::board_of(&b) == crate::boards::board_of(&s)
}

/// A run is on, on this board (picked.rs's board, by its serial); a run that names no board is on any
pub fn flash_run_for(serial: &str) -> bool {
    flash_run_active() && run_board().map_or(true, |b| same_board(&b, serial))
}

/// A run is on, on the board the host uses (or one that names no board): its stripes, and its sync held. A run on a board
/// picked in Build & Flash's Board popup leaves the host's board alone
pub fn flash_run_for_host() -> bool {
    match (flash_run_active(), run_board(), crate::boards::files_board()) {
        (false, _, _) => false,
        (true, Some(b), Some((serial, _))) => same_board(&b, &serial),
        (true, _, _) => true,
    }
}

fn make_packet(on: bool) -> Vec<u8> {
    let mut data = vec![0u8; 32];
    data[0..2].copy_from_slice(&SOURCE_ID);
    data[2] = crate::firmware::FIRMWARE_TYPE;
    data[3] = SUB_FLASH_RUN;
    data[6] = on as u8;
    data
}

pub struct FlashRunProvider {
    host_to_device_sender: broadcast::Sender<Vec<u8>>,
    // bumped by every start and stop; a thread runs only while it holds the current one (as in time.rs)
    generation: Arc<AtomicU32>,
}

impl FlashRunProvider {
    pub fn new(host_to_device_sender: broadcast::Sender<Vec<u8>>) -> Box<dyn Provider> {
        Box::new(FlashRunProvider { host_to_device_sender, generation: Arc::new(AtomicU32::new(0)) })
    }
}

impl Provider for FlashRunProvider {
    fn start(&self) {
        let mine = self.generation.fetch_add(1, Relaxed) + 1;
        let (generation, sender) = (self.generation.clone(), self.host_to_device_sender.clone());
        std::thread::spawn(move || {
            let mut sent: Option<bool> = None;
            let mut last = std::time::Instant::now();
            while generation.load(Relaxed) == mine {
                let on = flash_run_for_host();
                // off is sent once per start too, so a keyboard left showing the stripes by a run that ended while it
                // was away drops them at once
                if sent != Some(on) || (on && last.elapsed() >= Duration::from_millis(RESEND_MS)) {
                    if sent != Some(on) {
                        tracing::info!("flash run: {}", if on { "on" } else { "off" });
                    }
                    let _ = sender.send(make_packet(on));
                    sent = Some(on);
                    last = std::time::Instant::now();
                }
                std::thread::sleep(Duration::from_millis(POLL_MS));
            }
        });
    }

    fn stop(&self) {
        self.generation.fetch_add(1, Relaxed);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn packet_matches_the_firmware_layout() {
        let mut expected = vec![0u8; 32];
        expected[..7].copy_from_slice(&[0xBA, 0xCE, 0x11, 0x09, 0, 0, 1]);
        assert_eq!(make_packet(true), expected);
        expected[6] = 0;
        assert_eq!(make_packet(false), expected);
    }

    #[test]
    fn a_file_the_app_stopped_writing_counts_as_over() {
        let dir = std::env::temp_dir().join(format!("qmk-flash-run-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(FLASH_RUN_FILE);
        assert!(!active_at(&path, SystemTime::now()));
        std::fs::write(&path, "{}").unwrap();
        let now = SystemTime::now();
        assert!(active_at(&path, now));
        assert!(!active_at(&path, now + STALE + Duration::from_secs(1)));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
