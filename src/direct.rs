// One board by its USB serial, on a handle of its own (the firmware's bootloader.md, step 4): the Bootloader tab's
// pull, wipe and push go to the board the run is about, which needn't be the board the host uses (boards.rs's active
// one): a bench board beside the daily one is inactive, and the host's channels never reach it. The crate opens devices
// shared on macOS (Cargo.toml's macos-shared-device), so this works beside the connect thread's or the inactive
// thread's handle on the same board; each handle gets its own copy of what the board sends.
//
// The firmware and file clients take a Link: the host's channels (to the active board, as before) or one of these.

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use hidapi::{HidApi, HidDevice};
use tokio::sync::broadcast;

use crate::config::Device;

/// What a device entry matches on: product id, usage page, usage.
#[derive(Clone, Copy, Debug)]
pub struct Kind {
    pub product_id: u16,
    pub usage_page: u16,
    pub usage: u16,
}

impl Kind {
    pub fn of(d: &Device) -> Kind {
        Kind { product_id: d.product_id, usage_page: d.usage_page.unwrap_or(0xff60), usage: d.usage.unwrap_or(0x61) }
    }

    fn matches(&self, d: &hidapi::DeviceInfo) -> bool {
        d.product_id() == self.product_id && d.usage_page() == self.usage_page && d.usage() == self.usage
    }
}

fn is(kinds: &[Kind], serial: &str, d: &hidapi::DeviceInfo) -> bool {
    kinds.iter().any(|k| k.matches(d)) && crate::boards::serial_of(d).is_some_and(|s| s.eq_ignore_ascii_case(serial))
}

pub struct Direct {
    device: HidDevice,
    pub serial: String,
}

/// How a client reaches its board.
#[derive(Clone)]
pub enum Link {
    /// the host's channels: the active board, through keyboard.rs's write and read threads
    Host(broadcast::Sender<Vec<u8>>),
    /// one board by its serial
    Direct(Arc<Mutex<Direct>>),
}

impl Direct {
    /// Opens the board with this serial (case ignored) among the config's device entries' kinds.
    pub fn open(kinds: &[Kind], serial: &str) -> Result<Direct, String> {
        let api = HidApi::new().map_err(|e| format!("couldn't list usb devices: {e}"))?;
        let info = api
            .device_list()
            .find(|d| is(kinds, serial, d))
            .cloned()
            .ok_or_else(|| format!("{serial} isn't plugged in"))?;
        let device = info.open_device(&api).map_err(|e| format!("couldn't open {serial}: {e}"))?;
        Ok(Direct { device, serial: serial.to_string() })
    }

    /// Sends one packet that has no reply.
    pub fn send(&self, packet: &[u8]) -> Result<(), String> {
        self.device.write(packet).map(|_| ()).map_err(|e| format!("{}: write failed: {e}", self.serial))
    }

    /// Sends one packet and waits up to `wait` for a reply `matches` takes; whatever else the board sends meanwhile is
    /// dropped. Ok(None) when nothing matching came; Err when the device can't be written or read (unplugged, reset).
    pub fn exchange(&self, packet: &[u8], matches: &dyn Fn(&[u8]) -> bool, wait: Duration) -> Result<Option<Vec<u8>>, String> {
        self.device.write(packet).map_err(|e| format!("{}: write failed: {e}", self.serial))?;
        let until = Instant::now() + wait;
        let mut buf = [0u8; 64];
        loop {
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Ok(None);
            }
            match self.device.read_timeout(&mut buf, left.as_millis().max(1) as i32) {
                Ok(n) if n > 0 && matches(&buf[..n]) => return Ok(Some(buf[..n].to_vec())),
                Ok(_) => {}
                Err(e) => return Err(format!("{}: read failed: {e}", self.serial)),
            }
        }
    }
}

impl Link {
    pub fn direct(d: Direct) -> Link {
        Link::Direct(Arc::new(Mutex::new(d)))
    }
}
