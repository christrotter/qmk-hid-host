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
}
