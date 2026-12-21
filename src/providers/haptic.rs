// The app's haptic preview (the firmware's trackball-and-haptics.md, T2, firmware 5.38.0): picking an effect in the
// key editor or the layer's Haptics popover writes haptic-request.json next to the config, `{"effect": n, "half": h}`
// (the effect's number, the half 0 left, 1 right, 2 both); this provider takes it (reads, then deletes it) and sends
// _HAPTIC [BA CE][17][01][effect][half], which the keyboard plays while its haptics are on. Only to a device whose
// _IDENT has the haptic byte (18), so the pedals never get it. Polled every 100 ms, so the buzz follows the click.
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering::Relaxed};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::broadcast;

use super::_base::Provider;
use crate::haptics::play_packet;

pub const HAPTIC_REQUEST_FILE: &str = "haptic-request.json";
const POLL_MS: u64 = 100;

pub fn haptic_request_path() -> PathBuf {
    crate::config::config_dir().join(HAPTIC_REQUEST_FILE)
}

// the request in the file, which is then gone: the effect and the half, None for no file; one that doesn't say is
// dropped and logged
fn take_request(path: &Path) -> Option<(u8, u8)> {
    let text = std::fs::read_to_string(path).ok()?;
    let _ = std::fs::remove_file(path);
    let v = serde_json::from_str::<serde_json::Value>(&text).ok();
    let number = |key: &str, max: u64| v.as_ref()?.get(key)?.as_u64().filter(|n| *n <= max).map(|n| n as u8);
    match (number("effect", crate::haptic_effects::EFFECTS.len() as u64 - 1), number("half", 2)) {
        (Some(effect), Some(half)) => Some((effect, half)),
        _ => {
            tracing::warn!("haptic: {HAPTIC_REQUEST_FILE} doesn't give an effect and a half (0-2); dropped");
            None
        }
    }
}

pub struct HapticProvider {
    host_to_device_sender: broadcast::Sender<Vec<u8>>,
    // bumped by every start and stop; a thread runs only while it holds the current one (as in demo.rs)
    generation: Arc<AtomicU32>,
}

impl HapticProvider {
    pub fn new(host_to_device_sender: broadcast::Sender<Vec<u8>>) -> Box<dyn Provider> {
        Box::new(HapticProvider { host_to_device_sender, generation: Arc::new(AtomicU32::new(0)) })
    }
}

impl Provider for HapticProvider {
    fn start(&self) {
        let mine = self.generation.fetch_add(1, Relaxed) + 1;
        let (generation, sender) = (self.generation.clone(), self.host_to_device_sender.clone());
        std::thread::spawn(move || {
            while generation.load(Relaxed) == mine {
                if let Some((effect, half)) = take_request(&haptic_request_path()) {
                    tracing::debug!("haptic: preview {} on half {half}", crate::haptic_effects::EFFECTS[effect as usize]);
                    let _ = sender.send(play_packet(effect, half));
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
    fn a_request_is_taken_once() {
        let dir = std::env::temp_dir().join(format!("qmk-hid-host-test-{}-haptic", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(HAPTIC_REQUEST_FILE);
        std::fs::write(&path, r#"{"effect": 4, "half": 1}"#).unwrap();
        assert_eq!(take_request(&path), Some((4, 1)));
        assert!(!path.exists());
        assert_eq!(take_request(&path), None);
        for bad in [r#"{"effect": 124, "half": 0}"#, r#"{"effect": 4, "half": 3}"#, r#"{"effect": 4}"#, "nope"] {
            std::fs::write(&path, bad).unwrap();
            assert_eq!(take_request(&path), None, "{bad}");
            assert!(!path.exists());
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
}
