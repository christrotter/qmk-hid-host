// Demo mode (the firmware's led-animations.md, R5, firmware 5.34.0): the menu-bar app's Start Demo (Settings) writes
// demo-request.json next to the config, `{"action": "start" | "stop"}`; this provider takes it (reads, then deletes it)
// and sends _DEMO [BA CE][16][1 | 0]. The keyboard then runs each of the board's presets on its leds, its fin and WLED's
// layer segment until a key is pressed or it sleeps; the host doesn't follow it. Only to a device whose _IDENT has the
// demo byte (17), so the pedals never get it.
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering::Relaxed};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::broadcast;

use super::_base::Provider;

pub const DEMO_TYPE: u8 = 0x16;
pub const DEMO_REQUEST_FILE: &str = "demo-request.json";
const SOURCE_ID: [u8; 2] = [0xBA, 0xCE];
const POLL_MS: u64 = 250;

pub fn demo_request_path() -> PathBuf {
    crate::config::config_dir().join(DEMO_REQUEST_FILE)
}

/// demo-status.json next to the config, `{"on": true | false}`: whether the keyboard's demo is running, from its
/// _LAYER_STATE (byte 9's 2, keyboard 5.35.0), written when that changes and removed when the keyboard goes, so the
/// app's Demo button says Start Demo or Stop Demo (R6).
pub const DEMO_STATUS_FILE: &str = "demo-status.json";

pub fn demo_status_path() -> PathBuf {
    crate::config::config_dir().join(DEMO_STATUS_FILE)
}

/// The keyboard's demo state from a _LAYER_STATE packet: None from a keyboard older than 5.35.0 (no clock flag).
pub fn demo_in_layer_state(data: &[u8]) -> Option<bool> {
    let flags = *data.get(9)?;
    (flags & 1 != 0).then_some(flags & 2 != 0)
}

/// Writes the demo state when it differs from the file's (written beside, renamed over).
pub fn save_demo_status(path: &Path, name: &str, on: bool) {
    let text = format!("{{\"on\": {on}}}\n");
    if std::fs::read_to_string(path).ok().as_deref() == Some(text.as_str()) {
        return;
    }
    let tmp = path.with_extension("json.tmp");
    match std::fs::write(&tmp, &text).and_then(|_| std::fs::rename(&tmp, path)) {
        Ok(()) => tracing::info!("{name}: demo {}", if on { "on" } else { "off" }),
        Err(e) => tracing::warn!("{name}: couldn't write {}: {e}", path.display()),
    }
}

fn make_packet(on: bool) -> Vec<u8> {
    let mut data = vec![0u8; 32];
    data[0..2].copy_from_slice(&SOURCE_ID);
    data[2] = DEMO_TYPE;
    data[3] = on as u8;
    data
}

// the request in the file, which is then gone: Some(true) start, Some(false) stop, None for no file; a file that
// doesn't say is dropped and logged
fn take_request(path: &Path) -> Option<bool> {
    let text = std::fs::read_to_string(path).ok()?;
    let _ = std::fs::remove_file(path);
    let action = serde_json::from_str::<serde_json::Value>(&text).ok().and_then(|v| v.get("action")?.as_str().map(str::to_string));
    match action.as_deref() {
        Some("start") => Some(true),
        Some("stop") => Some(false),
        _ => {
            tracing::warn!("demo: {DEMO_REQUEST_FILE} says neither start nor stop; dropped");
            None
        }
    }
}

pub struct DemoProvider {
    host_to_device_sender: broadcast::Sender<Vec<u8>>,
    // bumped by every start and stop; a thread runs only while it holds the current one (as in flash_run.rs)
    generation: Arc<AtomicU32>,
}

impl DemoProvider {
    pub fn new(host_to_device_sender: broadcast::Sender<Vec<u8>>) -> Box<dyn Provider> {
        Box::new(DemoProvider { host_to_device_sender, generation: Arc::new(AtomicU32::new(0)) })
    }
}

impl Provider for DemoProvider {
    fn start(&self) {
        let mine = self.generation.fetch_add(1, Relaxed) + 1;
        let (generation, sender) = (self.generation.clone(), self.host_to_device_sender.clone());
        std::thread::spawn(move || {
            while generation.load(Relaxed) == mine {
                if let Some(on) = take_request(&demo_request_path()) {
                    tracing::info!("demo: {}", if on { "start" } else { "stop" });
                    let _ = sender.send(make_packet(on));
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
        expected[..4].copy_from_slice(&[0xBA, 0xCE, 0x16, 1]);
        assert_eq!(make_packet(true), expected);
        expected[3] = 0;
        assert_eq!(make_packet(false), expected);
    }

    #[test]
    fn a_request_is_taken_once() {
        let dir = std::env::temp_dir().join(format!("qmk-demo-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(DEMO_REQUEST_FILE);
        assert_eq!(take_request(&path), None);
        std::fs::write(&path, r#"{"action": "start"}"#).unwrap();
        assert_eq!(take_request(&path), Some(true));
        assert!(!path.exists());
        std::fs::write(&path, r#"{"action": "stop"}"#).unwrap();
        assert_eq!(take_request(&path), Some(false));
        std::fs::write(&path, "{}").unwrap();
        assert_eq!(take_request(&path), None);
        assert!(!path.exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    // the keyboard's _LAYER_STATE (5.35.0): byte 9's 1 says it has the clock, its 2 a demo
    #[test]
    fn the_demo_state_comes_from_the_layer_state() {
        let mut d = [0u8; 32];
        d[..3].copy_from_slice(&[0xF0, 0x22, 0x14]);
        assert_eq!(demo_in_layer_state(&d), None, "an older keyboard says nothing");
        d[9] = 1;
        assert_eq!(demo_in_layer_state(&d), Some(false));
        d[9] = 3;
        assert_eq!(demo_in_layer_state(&d), Some(true));
        let dir = std::env::temp_dir().join(format!("qmk-demo-status-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(DEMO_STATUS_FILE);
        save_demo_status(&path, "test", true);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "{\"on\": true}\n");
        save_demo_status(&path, "test", false);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "{\"on\": false}\n");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
