// Meeting mute and camera keys: the keyboard's MTG_MIC / MTG_CAM send _MEETING toggles, which go to the qmk-meeting
// helper (macos/meeting/), and the helper's meeting state goes back to the keyboard for the keys' leds. Design and
// packet format: the firmware's meeting-controls.md.
//
// Packets: keyboard to host [pid][0E][01 = toggle mic | 02 = toggle camera]; host to keyboard
// [C1 0E][0E][00][mic][cam][app], mic and cam 0 unknown, 1 off, 2 live, app 0 none, 1 zoom, 2 teams, 3 slack, 4 meet.
use std::io::{BufRead, BufReader, Write};
use std::path::PathBuf;
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicU32, Ordering::Relaxed};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::broadcast;

use super::_base::Provider;

pub const MEETING_TYPE: u8 = 0x0E;
const SOURCE_ID: [u8; 2] = [0xC1, 0x0E];
const TOGGLE_MIC: u8 = 0x01;
const TOGGLE_CAM: u8 = 0x02;
// the keyboard forgets the state after 5 s (MEETING_STATE_TIMEOUT_MS), so it's resent well within that
const RESEND_MS: u64 = 2000;
const RESTART_MS: u64 = 5000; // wait before starting the helper again after it exits
const HELPER: &str = "qmk-meeting";

fn make_packet(state: [u8; 3]) -> Vec<u8> {
    let mut data = vec![0u8; 32];
    data[0..2].copy_from_slice(&SOURCE_ID);
    data[2] = MEETING_TYPE;
    data[4..7].copy_from_slice(&state);
    return data;
}

// "state <app> <mic> <cam>" from the helper, as the packet's [mic][cam][app]
fn parse_state(line: &str) -> Option<[u8; 3]> {
    let mut parts = line.strip_prefix("state ")?.split(' ').map(|p| p.parse::<u8>().ok());
    let (app, mic, cam) = (parts.next()??, parts.next()??, parts.next()??);
    return Some([mic, cam, app]);
}

// a toggle packet from the keyboard, as the helper's command
fn toggle_command(data: &[u8]) -> Option<&'static str> {
    if data.get(2) != Some(&MEETING_TYPE) {
        return None;
    }
    return match data.get(3) {
        Some(&TOGGLE_MIC) => Some("mic"),
        Some(&TOGGLE_CAM) => Some("cam"),
        _ => None,
    };
}

// $QMK_MEETING_HELPER, which the menu-bar app sets to its bundle's copy, or that copy where install.sh puts the app
// by default (for a host started by hand)
fn helper_path() -> Option<PathBuf> {
    if let Some(path) = std::env::var_os("QMK_MEETING_HELPER") {
        return Some(PathBuf::from(path));
    }
    let home = PathBuf::from(std::env::var_os("HOME")?);
    let path = home.join("Applications/QMK HID Host.app/Contents/MacOS").join(HELPER);
    return path.exists().then_some(path);
}

pub struct MeetingProvider {
    host_to_device_sender: broadcast::Sender<Vec<u8>>,
    device_to_host_sender: broadcast::Sender<Vec<u8>>,
    // bumped by every start and stop; threads run only while they hold the current one (as in time.rs)
    generation: Arc<AtomicU32>,
    child: Arc<Mutex<Option<Child>>>,
    stdin: Arc<Mutex<Option<ChildStdin>>>,
}

impl MeetingProvider {
    pub fn new(host_to_device_sender: broadcast::Sender<Vec<u8>>, device_to_host_sender: broadcast::Sender<Vec<u8>>) -> Box<dyn Provider> {
        return Box::new(MeetingProvider {
            host_to_device_sender,
            device_to_host_sender,
            generation: Arc::new(AtomicU32::new(0)),
            child: Arc::new(Mutex::new(None)),
            stdin: Arc::new(Mutex::new(None)),
        });
    }
}

fn kill(child: &Mutex<Option<Child>>, stdin: &Mutex<Option<ChildStdin>>) {
    stdin.lock().unwrap().take();
    if let Some(mut child) = child.lock().unwrap().take() {
        let _ = child.kill();
        let _ = child.wait();
    }
}

impl Provider for MeetingProvider {
    fn start(&self) {
        let Some(path) = helper_path() else {
            tracing::info!("meeting: no {} helper found, so the meeting keys do nothing", HELPER);
            return;
        };
        tracing::info!("Meeting Provider started");
        let mine = self.generation.fetch_add(1, Relaxed) + 1;
        let state = Arc::new(Mutex::new([0u8; 3]));

        // the helper, started again whenever it exits, and its output
        let (generation, child, stdin, sender, shared) =
            (self.generation.clone(), self.child.clone(), self.stdin.clone(), self.host_to_device_sender.clone(), state.clone());
        std::thread::spawn(move || {
            while generation.load(Relaxed) == mine {
                let spawned = Command::new(&path).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn();
                let mut process = match spawned {
                    Ok(process) => process,
                    Err(e) => {
                        tracing::error!("meeting: couldn't start {}: {}", path.display(), e);
                        std::thread::sleep(Duration::from_millis(RESTART_MS));
                        continue;
                    }
                };
                let stdout = process.stdout.take().unwrap();
                *stdin.lock().unwrap() = process.stdin.take();
                *child.lock().unwrap() = Some(process);
                for line in BufReader::new(stdout).lines() {
                    let Ok(line) = line else { break };
                    if let Some(text) = line.strip_prefix("log ") {
                        tracing::info!("meeting: {}", text);
                    } else if let Some(new) = parse_state(&line) {
                        let mut current = shared.lock().unwrap();
                        if *current != new {
                            tracing::info!("meeting: state mic {} cam {} app {}", new[0], new[1], new[2]);
                            *current = new;
                            let _ = sender.send(make_packet(new));
                        }
                    }
                }
                if generation.load(Relaxed) != mine {
                    break;
                }
                tracing::error!("meeting: {} exited; starting it again in {} ms", HELPER, RESTART_MS);
                kill(&child, &stdin);
                *shared.lock().unwrap() = [0; 3];
                let _ = sender.send(make_packet([0; 3]));
                std::thread::sleep(Duration::from_millis(RESTART_MS));
            }
        });

        // the keyboard's toggles, to the helper
        let (generation, stdin) = (self.generation.clone(), self.stdin.clone());
        let mut receiver = self.device_to_host_sender.subscribe();
        std::thread::spawn(move || {
            while generation.load(Relaxed) == mine {
                let data = match receiver.blocking_recv() {
                    Ok(data) => data,
                    Err(broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(broadcast::error::RecvError::Closed) => break,
                };
                // checked after the wait too, so a thread left over from before a restart can't toggle twice
                if generation.load(Relaxed) != mine {
                    break;
                }
                if let Some(command) = toggle_command(&data) {
                    tracing::info!("meeting: toggle {}", command);
                    if let Some(stdin) = stdin.lock().unwrap().as_mut() {
                        let _ = writeln!(stdin, "{}", command).and_then(|_| stdin.flush());
                    }
                }
            }
        });

        // the state again every RESEND_MS during a meeting, so the keyboard keeps it
        let (generation, sender) = (self.generation.clone(), self.host_to_device_sender.clone());
        std::thread::spawn(move || {
            let mut last = Instant::now();
            while generation.load(Relaxed) == mine {
                std::thread::sleep(Duration::from_millis(100));
                if last.elapsed() < Duration::from_millis(RESEND_MS) {
                    continue;
                }
                last = Instant::now();
                let current = *state.lock().unwrap();
                if current != [0; 3] {
                    let _ = sender.send(make_packet(current));
                }
            }
        });
    }

    fn stop(&self) {
        self.generation.fetch_add(1, Relaxed);
        kill(&self.child, &self.stdin);
        tracing::info!("Meeting Provider stopped");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn state_packet_matches_the_firmware_layout() {
        let mut expected = vec![0u8; 32];
        expected[..7].copy_from_slice(&[0xC1, 0x0E, 0x0E, 0x00, 1, 2, 3]);
        assert_eq!(make_packet(parse_state("state 3 1 2").unwrap()), expected);
    }

    #[test]
    fn helper_lines_and_toggles_parse() {
        assert_eq!(parse_state("state 0 0 0"), Some([0, 0, 0]));
        assert_eq!(parse_state("state 1 2"), None);
        assert_eq!(parse_state("log hello"), None);
        assert_eq!(toggle_command(&[0x12, 0x34, 0x0E, 0x01]), Some("mic"));
        assert_eq!(toggle_command(&[0x12, 0x34, 0x0E, 0x02]), Some("cam"));
        assert_eq!(toggle_command(&[0x12, 0x34, 0x0E, 0x00]), None);
        assert_eq!(toggle_command(&[0x12, 0x34, 0x05, 0x01]), None);
    }
}
