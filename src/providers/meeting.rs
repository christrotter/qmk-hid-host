// Meeting mute and camera keys: the keyboard's MTG_MIC / MTG_CAM send _MEETING toggles, which go to the qmk-meeting
// helper (macos/meeting/), and the helper's meeting state goes back to the keyboard for the keys' leds. Design and
// packet format: the firmware's meeting-controls.md.
//
// Packets: keyboard to host [pid][0E][01 = toggle mic | 02 = toggle camera]; host to keyboard
// [C1 0E][0E][00][mic][cam][app], mic and cam 0 unknown, 1 off, 2 live, app 0 none, 1 zoom, 2 teams, 3 slack, 4 meet.
// The same state goes straight to the WLED strip's meeting segments from here, not through the keyboard, so the strip
// changes as soon as the keys' leds do.
use std::io::{BufRead, BufReader, Write};
use std::path::PathBuf;
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicU32, Ordering::Relaxed};
use std::collections::VecDeque;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::broadcast;

use super::_base::Provider;
use super::flash_run::flash_run_active;
use crate::keyboard::{make_wled_flash_call, make_wled_meeting_call, wled_meeting_segments_match, MeetingLook, Wled};

pub const MEETING_TYPE: u8 = 0x0E;
const SOURCE_ID: [u8; 2] = [0xC1, 0x0E];
const TOGGLE_MIC: u8 = 0x01;
const TOGGLE_CAM: u8 = 0x02;
// the keyboard forgets the state after 5 s (MEETING_STATE_TIMEOUT_MS), so it's resent well within that
const RESEND_MS: u64 = 2000;
const RESTART_MS: u64 = 5000; // wait before starting the helper again after it exits
const HELPER: &str = "qmk-meeting";
// while wled is asleep, how often the wled thread looks for the wake to post a held state; also how long an idle stopped
// provider's thread takes to notice and put the segments back to idle
const WLED_RETRY_MS: u64 = 500;
// how often, with no change in progress, the wled thread reads wled's state to check the meeting segments still show the
// current state, and posts it again if not (host #26: a wled reboot mid-call shows its boot preset's idle white). each
// check is one GET of /json/state
const WLED_CHECK_MS: u64 = 500;
// a meeting starting: fade from the idle white into its colours, twinkling, hold the twinkle, then settle to solid
const MEETING_FADE_IN_MS: u64 = 800;
const MEETING_START_TWINKLE_MS: u64 = 1200;
const MEETING_SETTLE_MS: u64 = 800;
// a meeting ending: twinkle in its colours, then fade out to the idle white
const MEETING_END_TWINKLE_IN_MS: u64 = 300;
const MEETING_END_TWINKLE_MS: u64 = 700;
const MEETING_FADE_OUT_MS: u64 = 1500;
// a flash run's stripes (providers/flash_run.rs): a quick fade in, and a slower one back to the meeting state once it's over
const FLASH_STRIPES_IN_MS: u64 = 500;
const FLASH_STRIPES_OUT_MS: u64 = 2000;

// one wled call of a change's steps: when, after the change; the look; its fade (wled's 100 ms steps); the state
type WledStep = (Duration, MeetingLook, u16, [u8; 2]);

// the calls that take the segments from showing one [mic, cam] to the next. a meeting starting or ending (from or to
// both unknown) fades and twinkles; anything else, a toggle above all, is one call at once
fn wled_steps(shown: [u8; 2], new: [u8; 2]) -> Vec<WledStep> {
    let ms = Duration::from_millis;
    let tt = |ms: u64| (ms / 100) as u16;
    let idle = [0, 0];
    if shown == idle && new != idle {
        return vec![
            (ms(0), MeetingLook::Glitter, tt(MEETING_FADE_IN_MS), new),
            (ms(MEETING_FADE_IN_MS + MEETING_START_TWINKLE_MS), MeetingLook::Solid, tt(MEETING_SETTLE_MS), new),
        ];
    }
    if shown != idle && new == idle {
        return vec![
            (ms(0), MeetingLook::Glitter, tt(MEETING_END_TWINKLE_IN_MS), shown),
            (ms(MEETING_END_TWINKLE_IN_MS + MEETING_END_TWINKLE_MS), MeetingLook::Solid, tt(MEETING_FADE_OUT_MS), idle),
        ];
    }
    return vec![(ms(0), MeetingLook::Solid, 0, new)];
}

// the latest [mic, cam] not yet posted to wled, and the wled thread's wakeup. only the latest is kept, so a burst of
// changes costs one call, not a queue
type WledPending = Arc<(Mutex<Option<[u8; 2]>>, Condvar)>;

fn wled_pending_set(pending: &WledPending, state: [u8; 3]) {
    *pending.0.lock().unwrap() = Some([state[0], state[1]]);
    pending.1.notify_one();
}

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
        // idle at first, so the segments show no meeting until the helper says otherwise
        let pending: WledPending = Arc::new((Mutex::new(Some([0, 0])), Condvar::new()));

        // the helper, started again whenever it exits, and its output
        let (generation, child, stdin, sender, shared, wled) = (
            self.generation.clone(),
            self.child.clone(),
            self.stdin.clone(),
            self.host_to_device_sender.clone(),
            state.clone(),
            pending.clone(),
        );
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
                            wled_pending_set(&wled, new);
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
                wled_pending_set(&wled, [0; 3]);
                let _ = sender.send(make_packet([0; 3]));
                std::thread::sleep(Duration::from_millis(RESTART_MS));
            }
        });

        // the meeting segments on wled, on their own thread with one client kept for every call, so a slow or unreachable
        // wled (5 s timeout) holds up neither the helper's output nor the keyboard's own wled thread
        let (generation, wled) = (self.generation.clone(), pending.clone());
        // a new state drops whatever steps are left of the last change, so a toggle mid-fade still shows at once
        std::thread::spawn(move || {
            let (target, client) = (Wled::from_config(), reqwest::blocking::Client::new());
            let (slot, ready) = &*wled;
            let mut shown = [0u8; 2]; // what the segments show once the steps are done
            let mut steps: VecDeque<(Instant, MeetingLook, u16, [u8; 2])> = VecDeque::new();
            let check_every = Duration::from_millis(WLED_CHECK_MS);
            let mut next_check = Instant::now() + check_every;
            let mut was_wrong = false; // the last check found the segments wrong, so a run of them logs once
            let mut striped = false; // the flash run's stripes are up
            while generation.load(Relaxed) == mine {
                let wait = steps.front().map_or(next_check, |step| step.0).saturating_duration_since(Instant::now());
                let mut next = slot.lock().unwrap();
                if next.is_none() && !wait.is_zero() {
                    next = ready.wait_timeout(next, wait).unwrap().0;
                }
                if let Some(new) = next.take() {
                    let now = Instant::now();
                    steps = wled_steps(shown, new).into_iter().map(|(after, look, tt, state)| (now + after, look, tt, state)).collect();
                    shown = new;
                }
                drop(next);
                // a flash run takes the segments over: stripes while it lasts, then a fade back to what they should show.
                // a meeting change meanwhile only moves `shown`, so the fade goes to the latest
                let flashing = flash_run_active();
                if flashing && !striped && make_wled_flash_call(&target, &client, (FLASH_STRIPES_IN_MS / 100) as u16) {
                    striped = true;
                }
                if striped {
                    if flashing {
                        steps.clear();
                        next_check = Instant::now() + check_every;
                        continue;
                    }
                    striped = false;
                    steps = VecDeque::from([(Instant::now(), MeetingLook::Solid, (FLASH_STRIPES_OUT_MS / 100) as u16, shown)]);
                }
                while steps.front().is_some_and(|step| step.0 <= Instant::now()) {
                    let (_, look, tt, state) = steps.pop_front().unwrap();
                    if !make_wled_meeting_call(&target, &client, state, look, tt) {
                        // asleep: after the wake, show where the steps were going, at once
                        let retry = Instant::now() + Duration::from_millis(WLED_RETRY_MS);
                        steps = VecDeque::from([(retry, MeetingLook::Solid, 0, shown)]);
                        break;
                    }
                    next_check = Instant::now() + check_every;
                }
                // with no steps left the segments should show `shown`, solid. if wled says otherwise (it rebooted into its
                // boot preset's idle white, or something else set them), post it again (host #26)
                if steps.is_empty() && Instant::now() >= next_check {
                    next_check = Instant::now() + check_every;
                    match wled_meeting_segments_match(&target, &client, shown) {
                        Some(false) => {
                            if !was_wrong {
                                tracing::info!("meeting: wled's meeting segments didn't show mic {} cam {}; posting them again", shown[0], shown[1]);
                            }
                            was_wrong = true;
                            make_wled_meeting_call(&target, &client, shown, MeetingLook::Solid, 0);
                        }
                        Some(true) => was_wrong = false,
                        None => {}
                    }
                }
            }
            // stopped (the keyboard went, or the providers restarted): no state to show, so don't leave a stale colour up.
            // not during a flash run, when the keyboard goes and comes back on purpose: the stripes stay
            if !flash_run_active() {
                make_wled_meeting_call(&target, &client, [0, 0], MeetingLook::Solid, 0);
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
    fn only_a_meeting_starting_or_ending_fades() {
        let start = wled_steps([0, 0], [2, 1]);
        assert_eq!(start.iter().map(|s| (s.1, s.3)).collect::<Vec<_>>(), vec![(MeetingLook::Glitter, [2, 1]), (MeetingLook::Solid, [2, 1])]);
        assert!(start[0].0.is_zero() && start[0].2 > 0 && start[1].0 > Duration::ZERO);
        // the end twinkles in the meeting's colours before fading to idle
        let end = wled_steps([2, 1], [0, 0]);
        assert_eq!(end.iter().map(|s| (s.1, s.3)).collect::<Vec<_>>(), vec![(MeetingLook::Glitter, [2, 1]), (MeetingLook::Solid, [0, 0])]);
        // a toggle, and the first idle post, are one call at once
        assert_eq!(wled_steps([2, 1], [1, 1]), vec![(Duration::ZERO, MeetingLook::Solid, 0, [1, 1])]);
        assert_eq!(wled_steps([0, 0], [0, 0]), vec![(Duration::ZERO, MeetingLook::Solid, 0, [0, 0])]);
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
