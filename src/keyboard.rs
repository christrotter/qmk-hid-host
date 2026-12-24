use std::sync::atomic::{AtomicBool, Ordering::Relaxed};
use std::sync::Arc;

use hidapi::{DeviceInfo, HidApi, HidDevice};
use tokio::sync::{broadcast, mpsc};

use crate::config::{flash_other_status_path, get_config, keyboard_palette_path, wled_sleep_path, Device};
use reqwest::blocking::Client;
use serde_json::json;
use std::path::PathBuf;
use std::time::Duration;

pub struct Keyboard {
    name: String,
    product_id: u16,
    usage: u16,
    usage_page: u16,
    reconnect_delay: u64,
    is_connected: Arc<AtomicBool>,
}

impl Keyboard {
    pub fn new(device: &Device, reconnect_delay: u64) -> Self {
        return Self {
            name: device
                .name
                .as_ref()
                .map(|s| s.to_string())
                .unwrap_or_else(|| String::from("Unknown Device")),
            product_id: device.product_id,
            usage: device.usage.unwrap_or(0x61),
            usage_page: device.usage_page.unwrap_or(0xff60),
            reconnect_delay,
            is_connected: Arc::new(AtomicBool::new(false)),
        };
    }

    // the entry's active board (boards.rs), when it's plugged in: never just the first that matches, since with two
    // boards of a kind that's whichever the usb list has first. "" is a device that sends no serial, used only alone
    fn get_device_info(name: &str, hid_api: &HidApi, product_id: &u16, usage: &u16, usage_page: &u16) -> Option<DeviceInfo> {
        let active = crate::boards::active(name)?;
        tracing::debug!("Searching for product id: {} serial {}", *product_id, active);
        hid_api
            .device_list()
            .find(|d| {
                d.product_id() == *product_id
                    && d.usage() == *usage
                    && d.usage_page() == *usage_page
                    && crate::boards::serial_of(d).unwrap_or_default() == active
            })
            .cloned()
    }

    pub fn connect(
        &self,
        host_to_device_sender: broadcast::Sender<Vec<u8>>,
        device_to_host_sender: broadcast::Sender<Vec<u8>>,
        is_connected_sender: mpsc::Sender<bool>,
    ) -> std::thread::JoinHandle<()> {
        // Clone variables for use in the thread
        let name = self.name.clone();
        let pid = self.product_id;
        let usage = self.usage;
        let usage_page = self.usage_page;
        let reconnect_delay = self.reconnect_delay;
        let is_connected = self.is_connected.clone();

        std::thread::spawn(move || {
            // Thread handles and termination flags
            tracing::debug!("Starting connect thread.");
            let mut write_thread: Option<std::thread::JoinHandle<()>> = None;
            let mut read_thread: Option<std::thread::JoinHandle<()>> = None;
            let terminate_flag = Arc::new(AtomicBool::new(false));

            tracing::debug!("Waiting for {:?}...", name);
            loop {
                tracing::debug!("{:?}: trying to connect...", name);
                /*
                    The whole thread termination, read/write thread join, this is all copilot.
                    I'm uncertain if it's actually working...
                    yeah it's never doing anything with this...
                */
                // Set terminate flag to true to stop any existing threads
                terminate_flag.store(true, Relaxed);

                // Join previous threads if they exist
                if let Some(thread) = write_thread.take() {
                    let _ = thread.join();
                    tracing::debug!("{:?}: previous write thread joined", name);
                }

                if let Some(thread) = read_thread.take() {
                    let _ = thread.join();
                    tracing::debug!("{:?}: previous read thread joined", name);
                }

                // Reset terminate flag for new threads
                terminate_flag.store(false, Relaxed);

                // Continue with device connection logic...
                let hid_api = HidApi::new().unwrap();
                if let Some(device_info) = Self::get_device_info(&name, &hid_api, &pid, &usage, &usage_page) {
                    // from here until it answers _IDENT, the other devices' answers alone decide nothing (ident.rs)
                    crate::ident::IDENTS.asking(&name);
                    let reconnect_timeout = 1000;
                    loop {
                        match device_info.open_device(&hid_api) {
                            Ok(device) => {
                                write_thread = Some(start_write(
                                    &name,
                                    device,
                                    &is_connected,
                                    &host_to_device_sender,
                                    terminate_flag.clone(),
                                ));
                                break;
                            }
                            Err(err) => tracing::error!("{}", err),
                        }
                        std::thread::sleep(std::time::Duration::from_millis(reconnect_timeout));
                    }
                    loop {
                        match device_info.open_device(&hid_api) {
                            Ok(device) => {
                                read_thread = Some(start_read(
                                    &name,
                                    device,
                                    &is_connected,
                                    &device_to_host_sender,
                                    terminate_flag.clone(),
                                ));
                                break;
                            }
                            Err(err) => tracing::error!("{}", err),
                        }

                        std::thread::sleep(std::time::Duration::from_millis(reconnect_timeout));
                    }
                    tracing::info!("{}: connected", name);
                    // a line of its own: pipeline.sh and the app read the one above as it is
                    let serial = crate::boards::serial_of(&device_info).unwrap_or_default();
                    tracing::info!("{}: serial {}", name, if serial.is_empty() { "none" } else { serial.as_str() });
                    crate::boards::set_connected(&name, Some(&serial));
                    // who it is and what it can do (ident.rs), before the providers start, so their first requests know
                    crate::ident::ask(&host_to_device_sender, &name);
                    is_connected.store(true, Relaxed);
                    // a blocking send, so the event waits while main's start is busy instead of being dropped; a dropped
                    // event left connected_count wrong until the host restarted (issue 1)
                    let _ = is_connected_sender.blocking_send(true);

                    // the active board changing (Build & Flash's pick, boards.rs) lets this one go, so the next pass
                    // opens the new one; only once it's held for HANDOVER_TICKS, so a blip in the usb list doesn't
                    let mut not_active_for = 0u32;
                    loop {
                        if !serial.is_empty() && crate::boards::active(&name).as_deref() != Some(serial.as_str()) {
                            not_active_for += 1;
                            if not_active_for == HANDOVER_TICKS {
                                tracing::info!("{}: {} isn't the active board any more: letting it go", name, serial);
                                is_connected.store(false, Relaxed);
                            }
                        } else {
                            not_active_for = 0;
                        }
                        if !is_connected.load(Relaxed) {
                            tracing::warn!("{}: disconnected", name);
                            crate::boards::set_connected(&name, None);
                            crate::ident::IDENTS.forget(&name);
                            if crate::ident::IDENTS.devices_with(crate::ident::DEMO).is_empty() {
                                let _ = std::fs::remove_file(crate::providers::demo::demo_status_path()); // no demo without it
                            }
                            let _ = is_connected_sender.blocking_send(false);
                            terminate_flag.store(true, Relaxed); // Set immediately
                            break;
                        }

                        std::thread::sleep(std::time::Duration::from_millis(100));
                    }
                }
                std::thread::sleep(std::time::Duration::from_millis(reconnect_delay));
                // i think the connect thread is closing ok
            }
        })
    }
}

/// how long (in the connect loop's 100 ms ticks) a connected board must stop being the active one before it's let go
const HANDOVER_TICKS: u32 = 20;

// where the wled calls go: wled's /json/state, and the file that marks it asleep. from the config, or a fake wled in
// the tests
pub(crate) struct Wled {
    endpoint: String,
    sleep_path: PathBuf,
}

impl Wled {
    pub(crate) fn from_config() -> Self {
        Wled { endpoint: get_config().api_endpoint.clone(), sleep_path: wled_sleep_path() }
    }

    pub(crate) fn asleep(&self) -> bool {
        self.sleep_path.exists()
    }
}

// what the host itself does with a packet from the keyboard, by its type (data[2], hid_functionality.h). the relay
// forwards every packet as well. the wled calls go to the device's wled thread (start_wled), so a slow or unreachable
// wled (5s timeout) doesn't stop the read thread reading profile acks and file replies (issue 5)
fn handle_packet(wled: &std::sync::mpsc::Sender<[u8; 32]>, name: &String, data: &[u8; 32]) {
    // todo this will have to change to match the new pid paradigm
    match data[2] {
        5 | 7 | 11 | 13 => {
            let _ = wled.send(*data);
        }
        8 => start_screensaver(name),
        PALETTE_TYPE => save_keyboard_palette(&keyboard_palette_path(), name, data),
        crate::ident::LAYER_STATE_TYPE => {
            if let Some(on) = crate::providers::demo::demo_in_layer_state(data) {
                crate::providers::demo::save_demo_status(&crate::providers::demo::demo_status_path(), name, on);
            }
        }
        crate::telemetry::TELEMETRY_TYPE => crate::telemetry::record(name, data),
        crate::firmware::FIRMWARE_TYPE if data[3] == FLASH_OTHER => flash_other_progress(&flash_other_status_path(), name, data),
        _ => {}
    }
}

// the keyboard flashing its other half over the split link (_FIRMWARE FW_FLASH_OTHER, firmware 5.14.0, rom_link.c),
// asked for by the firmware repo's claude-tools/flash-other.swift. its main loop is blocked for the ~55 s, so a write
// to it times out, and three in a row used to drop and reconnect it, again and again (issue 32). so while its progress
// packets come (data[6] 0xff, at least every few seconds; an erase can take FLASH_HOLD less a bit), this device's write
// thread drops what it would send, and the read thread keeps flash-other-status.json up to date for the app's band
const FLASH_OTHER: u8 = 0x08;
const FLASH_HOLD: Duration = Duration::from_secs(20);
// firmware steps (data[7]), rom_link.c's run_flash
const FLASH_STEPS: [&str; 10] =
    ["", "starting", "checking the image", "reaching the other half", "identifying it", "erasing", "writing", "writing", "restarting it", "done"];
// its failure statuses (data[6]), rom_link.c's
fn flash_failure(status: u8) -> &'static str {
    match status {
        3 => "this half isn't the one with usb",
        5 => "the other half's rom bootloader didn't answer",
        6 | 7 => "the other half's rom bootloader didn't identify itself",
        8 => "a write failed",
        9 => "a read back failed",
        10 => "a chunk read back different",
        11 => "the restart failed",
        12 => "a request was already running",
        13 => "no staged image",
        14 => "the staged image's header is wrong",
        15 => "the staged image doesn't match its checksum",
        16 => "wrong chip, or its bootloader can't erase or write",
        17 => "an erase failed",
        18 => "reading the staged image failed",
        _ => "failed",
    }
}

static FLASH_HOLD_UNTIL: std::sync::Mutex<Option<(String, std::time::Instant)>> = std::sync::Mutex::new(None);

// true while `name` is flashing its other half
fn flash_hold_active(name: &str) -> bool {
    let hold = FLASH_HOLD_UNTIL.lock().unwrap();
    hold.as_ref().is_some_and(|(held, until)| held == name && std::time::Instant::now() < *until)
}

fn be32(d: &[u8], i: usize) -> u32 {
    u32::from_be_bytes([d[i], d[i + 1], d[i + 2], d[i + 3]])
}

fn flash_other_json(data: &[u8; 32]) -> serde_json::Value {
    let running = data[6] == 0xFF;
    let step = data[7];
    let state = if running { "running" } else if data[6] == 0 { "done" } else { "failed" };
    let updated = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0);
    json!({
        "state": state,
        "status": data[6],
        "step": step,
        "step_name": FLASH_STEPS.get(step as usize).copied().unwrap_or("unknown"),
        "error": if running || data[6] == 0 { serde_json::Value::Null } else { json!(flash_failure(data[6])) },
        "done": be32(data, 8),
        "total": be32(data, 12),
        "ms": be32(data, 20),
        "updated": updated,
    })
}

// step 10 (firmware 5.37.0, rom_link.c's flash_report_capture): what the other half sent while the master synced with
// its rom bootloader (the firmware's issue 42), logged; it isn't a step of the flash, so the status file keeps the sync's
const FLASH_SYNC_CAPTURE: u8 = 10;

fn flash_sync_capture(data: &[u8; 32]) -> String {
    let be16 = |i: usize| u16::from_be_bytes([data[i], data[i + 1]]);
    let reply = match data[9] {
        0x79 => "ack",
        0x1F => "nack",
        _ => "none",
    };
    let heard = be16(14);
    let entries: Vec<String> =
        (0..(data[16] as usize).min(5)).map(|i| format!("{:#04x} at {} ms", data[17 + 3 * i], be16(18 + 3 * i))).collect();
    format!(
        "sync capture: rpc {}, first 0x7f {} ms after it, synced {} after {} ms, {} byte(s) heard{}{}",
        if data[8] != 0 { "taken" } else { "not taken" },
        be16(10),
        reply,
        be16(12),
        heard,
        if entries.is_empty() { String::new() } else { format!(": {}", entries.join(", ")) },
        if heard > 5 { " (the first 4 and the last)" } else { "" },
    )
}

fn flash_other_progress(path: &std::path::Path, name: &String, data: &[u8; 32]) {
    if data[6] == 0xFF && data[7] == FLASH_SYNC_CAPTURE {
        tracing::info!("{}: flashing its other half: {}", name, flash_sync_capture(data));
        let mut hold = FLASH_HOLD_UNTIL.lock().unwrap();
        *hold = Some((name.clone(), std::time::Instant::now() + FLASH_HOLD));
        return;
    }
    let status = flash_other_json(data);
    let running = data[6] == 0xFF;
    {
        let mut hold = FLASH_HOLD_UNTIL.lock().unwrap();
        let was = hold.as_ref().is_some_and(|(held, _)| held == name);
        if running {
            if !was {
                tracing::info!("{}: flashing its other half: holding writes until it's done", name);
            }
            *hold = Some((name.clone(), std::time::Instant::now() + FLASH_HOLD));
        } else {
            *hold = None;
            tracing::info!("{}: flashing its other half: {} ({} of {} bytes, {} ms)", name, status["error"].as_str().unwrap_or("done"), status["done"], status["total"], status["ms"]);
        }
    }
    let text = serde_json::to_string_pretty(&status).unwrap_or_default() + "\n";
    let tmp = path.with_extension("json.tmp");
    if let Err(e) = std::fs::write(&tmp, &text).and_then(|_| std::fs::rename(&tmp, path)) {
        tracing::error!("{}: couldn't save the flash's progress to {}: {}", name, path.display(), e);
    }
}

// the keyboard's sparkle palette (firmware 5.6.0, hid_functionality.c's palette_host_task): data[3] is which one (ui.c's
// UI_SPARKLE_*), data[4] 1 for rainbow, data[5..14] three colours as rgb, the same as a sleep packet's. sent on a change,
// when the host starts, and every 10 s; the relay doesn't forward it
pub const PALETTE_TYPE: u8 = 0x0F;

// ui.c's sparkle_palette_names, in UI_SPARKLE_* order, spelt out
const PALETTE_NAMES: [&str; 8] =
    ["rainbow", "blue/purple/red", "red/green/blue", "red/white/blue", "reds", "blues", "greens", "blue/grey"];

fn palette_json(data: &[u8; 32]) -> serde_json::Value {
    let colours: Vec<String> =
        (0..3).map(|i| format!("#{:02x}{:02x}{:02x}", data[5 + 3 * i], data[6 + 3 * i], data[7 + 3 * i])).collect();
    json!({
        "palette": data[3],
        "name": PALETTE_NAMES.get(data[3] as usize).copied().unwrap_or("unknown"),
        "rainbow": data[4] == 1,
        "colours": colours,
    })
}

// saves the palette for the menu-bar app (macos/Theme.swift reads it), only when it differs from what's there, since the
// keyboard resends it every 10 s. written beside and renamed over, so the app never reads half a file
fn save_keyboard_palette(path: &std::path::Path, name: &String, data: &[u8; 32]) {
    let palette = palette_json(data);
    let text = serde_json::to_string_pretty(&palette).unwrap_or_default() + "\n";
    if std::fs::read_to_string(path).ok().as_deref() == Some(text.as_str()) {
        return;
    }
    let tmp = path.with_extension("json.tmp");
    match std::fs::write(&tmp, &text).and_then(|_| std::fs::rename(&tmp, path)) {
        Ok(()) => tracing::info!("{}: palette {} ({})", name, palette["palette"], palette["name"]),
        Err(e) => tracing::error!("{}: couldn't save the palette to {}: {}", name, path.display(), e),
    }
}

// the wled thread: makes the wled calls one at a time, in the order the packets came, so a sleep, the layer packets it
// ignores and the wake keep their order. between packets it checks whether wled has rebooted, and if so posts the
// keyboard's state again (WledReplay); doing that here keeps it in order with the packets. it ends once the read thread
// has dropped the sender and the queue is empty
fn start_wled(name: &String, wled: Wled) -> (std::sync::mpsc::Sender<[u8; 32]>, std::thread::JoinHandle<()>) {
    let name = name.clone();
    let (sender, receiver) = std::sync::mpsc::channel::<[u8; 32]>();
    let thread = std::thread::spawn(move || {
        let client = Client::new();
        let mut replay = WledReplay::default();
        let check_every = Duration::from_millis(WLED_REBOOT_CHECK_MS);
        let mut last_check = std::time::Instant::now();
        loop {
            match receiver.recv_timeout(check_every) {
                Ok(data) => {
                    replay.remember(&data);
                    handle_wled_packet(&wled, &name, &data);
                }
                Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {}
                Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
            }
            if last_check.elapsed() >= check_every {
                last_check = std::time::Instant::now();
                replay.check(&wled, &client, &name);
            }
        }
        tracing::debug!("{:?}: wled thread terminated", name);
    });
    (sender, thread)
}

// how often the wled thread asks wled for its uptime, to spot a reboot (a power dip resets the board, which comes back on
// its boot preset). a reboot takes seconds, so this adds at most a second to it
const WLED_REBOOT_CHECK_MS: u64 = 1000;
// how long that read waits; short, since the wled thread can't make the keyboard's calls while it waits
const WLED_REBOOT_CHECK_TIMEOUT: Duration = Duration::from_millis(400);
// how far wled's uptime (whole seconds) may fall behind the time passed on this mac before it counts as a reboot
const WLED_REBOOT_SLACK_SECS: u64 = 2;

// the keyboard's last layer, mouse, dragscroll and sleep packets, posted again when wled reboots: its boot preset
// (wled-pipeline's `boot`) has the layer segment on a fixed colour and the mouse and dragscroll segments off, and the
// keyboard only sends a state when it changes, so without this the strip stays wrong until the next change (firmware
// issue 22). the meeting segments recover by their own check (providers/meeting.rs, host #26)
#[derive(Default)]
struct WledReplay {
    layer: Option<[u8; 32]>,
    mouse: Option<[u8; 32]>,
    dragscroll: Option<[u8; 32]>,
    sleep: Option<[u8; 32]>,
    // wled's uptime at the last read, and when that was
    uptime: Option<(u64, std::time::Instant)>,
}

impl WledReplay {
    fn remember(&mut self, data: &[u8; 32]) {
        match data[2] {
            5 => self.layer = Some(*data),
            7 => self.mouse = Some(*data),
            13 => self.dragscroll = Some(*data),
            11 => self.sleep = if data[3] == 1 { Some(*data) } else { None },
            _ => {}
        }
    }

    // reads wled's uptime and, if it went back, posts the state again. nothing to post (no packet yet, e.g. the foot
    // pedals, which have no wled state) means no read either
    fn check(&mut self, wled: &Wled, client: &Client, name: &String) {
        if self.layer.is_none() && self.mouse.is_none() && self.dragscroll.is_none() && self.sleep.is_none() {
            return;
        }
        let Some(uptime) = read_wled_uptime(wled, client) else { return };
        let now = std::time::Instant::now();
        // compared with what the uptime should be by now, so a reboot during an outage longer than the uptime before it
        // still counts
        let rebooted =
            self.uptime.is_some_and(|(before, at)| uptime + WLED_REBOOT_SLACK_SECS < before + now.duration_since(at).as_secs());
        if rebooted {
            let before = self.uptime.map_or(0, |(before, _)| before);
            tracing::info!("{}: wled rebooted (uptime {}s, was {}s); posting the keyboard's state again", name, uptime, before);
            self.replay(wled, name);
        }
        self.uptime = Some((uptime, now));
    }

    // asleep, the sparkle again (it keeps the saved awake state, since wled-sleep.json is still there); awake, the layer
    // colour, and the mouse and dragscroll segments if they were on (the boot preset already has them off)
    fn replay(&self, wled: &Wled, name: &String) {
        if wled.asleep() {
            if let Some(sleep) = &self.sleep {
                handle_wled_packet(wled, name, sleep);
            }
            return;
        }
        if let Some(layer) = &self.layer {
            handle_wled_packet(wled, name, layer);
        }
        if let Some(mouse) = self.mouse.as_ref().filter(|m| m[3] != 0) {
            handle_wled_packet(wled, name, mouse);
        }
        if let Some(dragscroll) = self.dragscroll.as_ref().filter(|d| d[3] == 1) {
            handle_wled_packet(wled, name, dragscroll);
        }
    }
}

// wled's uptime in seconds, from /json/info beside the configured /json/state. None if it can't be read
fn read_wled_uptime(wled: &Wled, client: &Client) -> Option<u64> {
    let info = format!("{}/info", wled.endpoint.trim_end_matches('/').trim_end_matches("/state"));
    let read = client.get(&info).timeout(WLED_REBOOT_CHECK_TIMEOUT).send().and_then(|r| r.error_for_status());
    match read.and_then(|r| r.json::<serde_json::Value>()) {
        Ok(info) => info["uptime"].as_u64(),
        Err(e) => {
            tracing::debug!("wled: couldn't read its uptime: {}", e);
            None
        }
    }
}

fn handle_wled_packet(wled: &Wled, name: &String, data: &[u8; 32]) {
    match data[2] {
        5 => make_wled_api_call(wled, name, data),
        7 => make_wled_mouse_call(wled, name, data),
        11 => make_wled_sleep_call(wled, name, data),
        13 => make_wled_dragscroll_call(wled, name, data),
        _ => {}
    }
}

// wled segment id of the qmk-layer segment (wled-pipeline's create_qmk_segment)
const WLED_LAYER_SEGMENT: u8 = 1;

// the keyboard's layer: data[3] is the highest layer (never the mouse layer), data[4..7] its colour as rgb, and from
// firmware 5.31.0 its animation (wled_layer_payload). the colour is the firmware's (layers.json's), so it's set straight
// on the layer segment, instantly. only that segment is touched, so the mouse segment (make_wled_mouse_call's) keeps
// its state
fn make_wled_api_call(wled: &Wled, name: &String, data: &[u8; 32]) {
    if wled.asleep() {
        tracing::debug!("{}: wled asleep, layer colour ignored", name);
        return;
    }
    let payload = wled_layer_payload(data);
    tracing::debug!("{}: layer {}: {}", name, data[3], payload);
    post_wled_state(wled, name, &payload);
}

// the layer segment's state for a _WLED packet: solid in the layer's colour, or the layer's own animation when it runs on
// WLED (firmware 5.31.0; the firmware's led-animations.md, R2): data[7] its effect (0 none; led_anims.rs's numbers),
// [8..9] its period in ms, [10] its depth, [12..14] its colour2 (when its flags, [11], have 4), its colour in [4..6].
// WLED can't run the keyboard's effects frame for frame, so each is WLED's nearest (open question 1 there), its speed
// guessed from the period, and the colour it goes towards is colour2, or the colour dimmed by the depth
fn wled_layer_payload(data: &[u8; 32]) -> serde_json::Value {
    let rgb = [data[4], data[5], data[6]];
    let (effect, period, depth, flags) = (data[7], u16::from_be_bytes([data[8], data[9]]), data[10].min(100), data[11]);
    let stagger = flags & 1 != 0;
    let fx = match effect {
        1 => WLED_FX_BREATHE,
        2 => WLED_FX_HEARTBEAT,
        3 => WLED_FX_BLINK,
        4 => WLED_FX_RUNNING, // a layer's construction: moving yellow and black bands
        5 if stagger => WLED_FX_RAINBOW,
        5 => WLED_FX_COLORLOOP,
        _ => return json!({ "tt": 0, "seg": [{ "id": WLED_LAYER_SEGMENT, "col": [rgb], "fx": WLED_FX_SOLID }] }),
    };
    let to = if flags & 4 != 0 {
        [data[12], data[13], data[14]]
    } else {
        rgb.map(|c| (c as u16 * (100 - depth as u16) / 100) as u8)
    };
    // WLED's speed is 0-255, faster higher; the keyboard's period 200-20000 ms
    let sx = (256 - (period as i32 / 40).min(250)).clamp(0, 255);
    json!({ "tt": 0, "seg": [{ "id": WLED_LAYER_SEGMENT, "col": [rgb, to], "fx": fx, "sx": sx, "ix": 128, "pal": 0 }] })
}

// WLED's effects nearest the keyboard's animations (wled_layer_payload)
const WLED_FX_BLINK: u8 = 1;
const WLED_FX_BREATHE: u8 = 2;
const WLED_FX_COLORLOOP: u8 = 8;
const WLED_FX_RAINBOW: u8 = 9;
const WLED_FX_RUNNING: u8 = 15;
const WLED_FX_HEARTBEAT: u8 = 100;

// wled segment id of the qmk-mouse segment (wled-pipeline's create_mouse_segment)
const WLED_MOUSE_SEGMENT: u8 = 2;

// wled effect ids for the mouse segment: solid while active, fade (a pulse) while the automouse is toggled on. fade is a
// triangle wave, so it spends as long near the top as the bottom (breathe lingered at the bottom). it fades to the
// segment's second colour, which wled-pipeline sets to 30% of the mouse colour (MOUSE_PULSE_FLOOR)
const WLED_FX_SOLID: u8 = 0;
const WLED_FX_FADE: u8 = 12;
// fade speed, 0-255; higher pulses faster
const WLED_MOUSE_PULSE_SPEED: u8 = 128;

// the keyboard's mouse fin: data[3] 1 = active, snap the mouse segment on, solid; 2 = toggled on, snap it on, pulsing;
// 0 = turn it off, fading over data[4..6] ms (0 ms when the mouse layer drops early). "tt" is wled's transition for this
// call only, in 100ms steps. the off call leaves the effect alone, so a fade looks like what was showing
fn make_wled_mouse_call(wled: &Wled, name: &String, data: &[u8; 32]) {
    if wled.asleep() {
        tracing::debug!("{}: wled asleep, mouse state ignored", name);
        return;
    }
    let payload = match data[3] {
        1 => json!({ "tt": 0, "seg": [{ "id": WLED_MOUSE_SEGMENT, "on": true, "fx": WLED_FX_SOLID }] }),
        2 => json!({ "tt": 0, "seg": [{ "id": WLED_MOUSE_SEGMENT, "on": true, "fx": WLED_FX_FADE, "sx": WLED_MOUSE_PULSE_SPEED }] }),
        _ => {
            let fade_ms = u16::from_be_bytes([data[4], data[5]]);
            json!({ "tt": (fade_ms + 50) / 100, "seg": [{ "id": WLED_MOUSE_SEGMENT, "on": false }] })
        }
    };
    tracing::debug!("{}: mouse segment state {}: {}", name, data[3], payload);
    post_wled_state(wled, name, &payload);
}

// wled segment id of the qmk-dragscroll segment (wled-pipeline's create_dragscroll_segment)
const WLED_DRAGSCROLL_SEGMENT: u8 = 5;
// the same pulse as a toggled mouse; wled-pipeline sets the segment's second colour to 30% of its orange
const WLED_DRAGSCROLL_PULSE_SPEED: u8 = WLED_MOUSE_PULSE_SPEED;

// the keyboard's drag-scroll (DRG_TOG): data[3] 1 = on, the dragscroll segment pulses; 0 = off, at once
fn make_wled_dragscroll_call(wled: &Wled, name: &String, data: &[u8; 32]) {
    if wled.asleep() {
        tracing::debug!("{}: wled asleep, dragscroll state ignored", name);
        return;
    }
    let payload = if data[3] == 1 {
        json!({ "tt": 0, "seg": [{ "id": WLED_DRAGSCROLL_SEGMENT, "on": true, "fx": WLED_FX_FADE, "sx": WLED_DRAGSCROLL_PULSE_SPEED }] })
    } else {
        json!({ "tt": 0, "seg": [{ "id": WLED_DRAGSCROLL_SEGMENT, "on": false }] })
    };
    tracing::debug!("{}: dragscroll segment state {}: {}", name, data[3], payload);
    post_wled_state(wled, name, &payload);
}

// wled segment id of the base segment, the rest of the strip (wled-pipeline's create_base_segment)
const WLED_BASE_SEGMENT: u8 = 0;
// wled segment ids of the rest of the bezel (wled-pipeline's BEZEL_SEGMENTS), which only the sleep sparkle touches
const WLED_BEZEL_TOP_SEGMENT: u8 = 3;
const WLED_BEZEL_LEFT_SEGMENT: u8 = 4;
// the sleep sparkle covers the whole strip: every segment of wled-pipeline's layout, so a segment added there goes here too
const WLED_SLEEP_SEGMENTS: [u8; 6] = [
    WLED_BASE_SEGMENT,
    WLED_LAYER_SEGMENT,
    WLED_MOUSE_SEGMENT,
    WLED_BEZEL_TOP_SEGMENT,
    WLED_BEZEL_LEFT_SEGMENT,
    WLED_DRAGSCROLL_SEGMENT,
];
// what the sleep sparkle changes on a segment, so what's saved before it and put back on waking
const WLED_SLEEP_KEYS: [&str; 8] = ["on", "bri", "col", "fx", "sx", "ix", "pal", "o1"];
// twinklefox: each led rises from black over a third of its twinkle and fades back out over the rest, the nearest wled
// has to the keyboard's sleep sparkle (5 s, eased up and down). colortwinkles (74) was used until 2026-12-12, but its
// twinkles pop on at 25%, peak in ~0.4 s and die off within ~1.5 s, and it was already at its slowest
const WLED_FX_TWINKLEFOX: u8 = 80;
// wled palettes: "* Colors Only" uses just the segment's three colours (the keyboard's palette); rainbow is wled's own
const WLED_PAL_COLORS_ONLY: u8 = 5;
const WLED_PAL_RAINBOW: u8 = 11;
// twinkle speed, 0-255: a twinkle lasts 256 x (22 + (100 - speed) / 2) ms, divided by a per-led 1-2.9, so 76 gives 3-9 s,
// ~5 s on average like the keyboard's
const WLED_SLEEP_SPEED: u8 = 76;
// twinkle rate, 0-255: each twinkle is lit with a chance of (rate / 32 + 1) in 8, so 32 lights 2 in 8 (a third of those
// black, below). the keyboard's twinkles come slower than colortwinkles' did
const WLED_SLEEP_DENSITY: u8 = 32;
// twinklefox's "Cool" option: on, it keeps a twinkle's colour as it fades instead of drifting it red like a bulb dimming
const WLED_SLEEP_COOL: bool = true;
// segment brightness while asleep, 0-255, on top of wled's master brightness
const WLED_SLEEP_BRI: u8 = 64;
// fade into the sparkle and back out of it, in wled's 100ms steps
const WLED_SLEEP_FADE: u16 = 20;

// the segments that mirror the meeting keys' leds (the firmware's meeting.c): the mic on the left of the bezel, the
// camera on its right. wled-pipeline's presets leave their on, bri, col and fx alone (its MEETING_STATE_KEYS)
const WLED_MEETING_MIC_SEGMENT: u8 = WLED_BEZEL_LEFT_SEGMENT;
const WLED_MEETING_CAM_SEGMENT: u8 = WLED_BASE_SEGMENT;
// the firmware's MEETING_OFF_COLOUR, MEETING_LIVE_COLOUR and MEETING_IDLE_COLOUR (keymap config.h), as rgb
const WLED_MEETING_OFF_RGB: [u8; 3] = [255, 0, 0];
const WLED_MEETING_LIVE_RGB: [u8; 3] = [0, 255, 0];
const WLED_MEETING_IDLE_RGB: [u8; 3] = [255, 255, 255];
// segment brightness, 0-255, on top of wled's master brightness. the idle white is a quarter of red and green's, as the
// firmware's MEETING_IDLE_BRIGHTNESS is a quarter of MEETING_BRIGHTNESS
const WLED_MEETING_BRI: u8 = 255;
const WLED_MEETING_IDLE_BRI: u8 = WLED_MEETING_BRI / 4;
// the twinkle on a meeting's start and end: wled's Solid Glitter, the segment's colour with sparkles of its third colour
const WLED_FX_SOLID_GLITTER: u8 = 103;
const WLED_MEETING_GLITTER_RGB: [u8; 3] = [255, 255, 255];
// how many sparkles, 0-255
const WLED_MEETING_GLITTER_DENSITY: u8 = 96;

// how a meeting segment looks: solid, or twinkling as a meeting starts or ends (MEETING_* steps in providers/meeting.rs)
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum MeetingLook {
    Solid,
    Glitter,
}

// one meeting segment for a mic or camera state as on the wire: 1 muted / off red, 2 live / on green, else idle white
fn meeting_segment(id: u8, state: u8, look: MeetingLook) -> serde_json::Value {
    let (rgb, bri) = match state {
        1 => (WLED_MEETING_OFF_RGB, WLED_MEETING_BRI),
        2 => (WLED_MEETING_LIVE_RGB, WLED_MEETING_BRI),
        _ => (WLED_MEETING_IDLE_RGB, WLED_MEETING_IDLE_BRI),
    };
    match look {
        MeetingLook::Solid => json!({ "id": id, "on": true, "bri": bri, "fx": WLED_FX_SOLID, "col": [rgb] }),
        MeetingLook::Glitter => json!({ "id": id, "on": true, "bri": bri, "fx": WLED_FX_SOLID_GLITTER,
            "ix": WLED_MEETING_GLITTER_DENSITY, "col": [rgb, [0, 0, 0], WLED_MEETING_GLITTER_RGB] }),
    }
}

// the meeting's [mic, cam] on their segments in a look, over tt (wled's 100 ms steps; 0 for a toggle). called by the
// meeting provider's own wled thread (providers/meeting.rs), not this file's, so it doesn't queue behind layer and mouse
// calls. returns false, having posted nothing, while wled is asleep: the sleep sparkle owns every segment, so the caller
// posts again after the wake
pub(crate) fn make_wled_meeting_call(wled: &Wled, client: &Client, state: [u8; 2], look: MeetingLook, tt: u16) -> bool {
    let name = String::from("meeting");
    if wled.asleep() {
        tracing::debug!("{}: wled asleep, meeting state held until it wakes", name);
        return false;
    }
    let segs = [meeting_segment(WLED_MEETING_MIC_SEGMENT, state[0], look), meeting_segment(WLED_MEETING_CAM_SEGMENT, state[1], look)];
    post_wled_state_with(client, wled, &name, &json!({ "tt": tt, "seg": segs }));
    true
}

// a flash run (providers/flash_run.rs): the meeting segments, the bezel's sides, in yellow and black stripes of
// WLED_FLASH_STRIPE leds each, moving along the segment. wled's Chase 2 (`running` with two colours) alternates
// 1 + ix / 16 leds of the first colour and of the second and moves them one led every 50 + (255 - sx) ms; palette 0
// keeps it to the segment's own colours
const WLED_FX_CHASE_2: u8 = 37;
const WLED_FLASH_STRIPE: u8 = 4;
const WLED_FLASH_STEP_MS: u8 = 80; // per led moved: a stripe's width every 320 ms
const WLED_FLASH_YELLOW: [u8; 3] = [255, 170, 0];
const WLED_FLASH_BRI: u8 = 255;

// the flash run's stripes on the meeting segments, over tt (wled's 100 ms steps). called by the meeting provider's wled
// thread, which owns those segments. false, having posted nothing, while wled is asleep (the sleep sparkle owns them)
pub(crate) fn make_wled_flash_call(wled: &Wled, client: &Client, tt: u16) -> bool {
    if wled.asleep() {
        return false;
    }
    post_wled_state_with(client, wled, &String::from("flash run"), &wled_flash_payload(tt));
    true
}

fn wled_flash_payload(tt: u16) -> serde_json::Value {
    let seg = |id: u8| {
        json!({ "id": id, "on": true, "bri": WLED_FLASH_BRI, "fx": WLED_FX_CHASE_2, "sx": 255 - (WLED_FLASH_STEP_MS - 50),
                "ix": (WLED_FLASH_STRIPE - 1) << 4, "pal": 0, "col": [WLED_FLASH_YELLOW, [0, 0, 0]] })
    };
    json!({ "tt": tt, "seg": [seg(WLED_MEETING_MIC_SEGMENT), seg(WLED_MEETING_CAM_SEGMENT)] })
}

// how long the meeting check waits for wled's state; short, since the meeting's wled thread can't post a new state while
// it waits, and wled on the lan answers in tens of ms
const WLED_MEETING_CHECK_TIMEOUT: Duration = Duration::from_millis(400);

// whether wled's meeting segments show [mic, cam] solid, as make_wled_meeting_call leaves them (on, bri, fx and the first
// colour; the rest isn't ours to check). None while wled is asleep (the sparkle owns them) or can't be read. a missing
// segment counts as a mismatch, which posting won't fix, so the caller logs only the first of a run (host #26)
pub(crate) fn wled_meeting_segments_match(wled: &Wled, client: &Client, state: [u8; 2]) -> Option<bool> {
    if wled.asleep() {
        return None;
    }
    let read = client.get(&wled.endpoint).timeout(WLED_MEETING_CHECK_TIMEOUT).send().and_then(|r| r.error_for_status());
    let now: serde_json::Value = match read.and_then(|r| r.json()) {
        Ok(now) => now,
        Err(e) => {
            tracing::debug!("meeting: couldn't read wled's state to check it: {}", e);
            return None;
        }
    };
    // a sleep that started during the read: what was read may be the sparkle, not a lost state
    if wled.asleep() {
        return None;
    }
    let segs = now["seg"].as_array()?;
    // wled reports a colour as [r, g, b] or, on an rgbw strip, [r, g, b, w]
    let rgb = |v: &serde_json::Value| v.as_array().map(|c| c.iter().take(3).cloned().collect::<Vec<_>>());
    let shows = |id: u8, state: u8| {
        let want = meeting_segment(id, state, MeetingLook::Solid);
        let Some(seg) = segs.iter().find(|seg| seg["id"] == json!(id)) else { return false };
        ["on", "bri", "fx"].iter().all(|key| seg[*key] == want[*key]) && rgb(&seg["col"][0]).is_some() && rgb(&seg["col"][0]) == rgb(&want["col"][0])
    };
    Some(shows(WLED_MEETING_MIC_SEGMENT, state[0]) && shows(WLED_MEETING_CAM_SEGMENT, state[1]))
}

// the keyboard's sleep (any: screen timeout, UI_SLEEP or KC_MACLOCK): data[3] 1 = asleep, data[4] 1 = its rainbow palette, data[5..14] its palette as three
// rgb colours; 0 = awake. the keyboard resends its layer and mouse state after waking, since they're ignored meanwhile
fn make_wled_sleep_call(wled: &Wled, name: &String, data: &[u8; 32]) {
    if data[3] == 0 {
        wled_wake(wled, name);
        return;
    }
    let path = &wled.sleep_path;
    // already asleep (e.g. the wake was missed): the saved state is still the awake one, so keep it
    if !path.exists() {
        // without a saved state waking couldn't put wled back, so don't sleep
        let Some(saved) = get_wled_segments(wled, name) else { return };
        if let Err(e) = std::fs::write(path, saved.to_string()) {
            tracing::error!("{}: couldn't save wled's state to {:?}, not sleeping it: {}", name, path, e);
            return;
        }
    }
    let rgb = |i: usize| [data[5 + 3 * i], data[6 + 3 * i], data[7 + 3 * i]];
    // twinklefox lights the gaps between twinkles in the second colour, dimmed, so that one is black to keep them off.
    // it's in the palette too, so the keyboard's middle colour is left out and a third of the twinkles stay dark
    let colours = [rgb(0), [0, 0, 0], rgb(2)];
    let pal = if data[4] == 1 { WLED_PAL_RAINBOW } else { WLED_PAL_COLORS_ONLY };
    let segs: Vec<serde_json::Value> = WLED_SLEEP_SEGMENTS
        .iter()
        .map(|id| {
            json!({ "id": id, "on": true, "bri": WLED_SLEEP_BRI, "col": colours, "fx": WLED_FX_TWINKLEFOX,
                    "sx": WLED_SLEEP_SPEED, "ix": WLED_SLEEP_DENSITY, "pal": pal, "o1": WLED_SLEEP_COOL })
        })
        .collect();
    tracing::debug!("{}: wled asleep, colours {:?} pal {}", name, colours, pal);
    post_wled_state(wled, name, &json!({ "tt": WLED_SLEEP_FADE, "seg": segs }));
}

// the sleep segments as they are now, with only the keys the sleep sparkle changes
fn get_wled_segments(wled: &Wled, name: &String) -> Option<serde_json::Value> {
    let state: serde_json::Value = match Client::new()
        .get(&wled.endpoint)
        .timeout(Duration::from_secs(5))
        .send()
        .and_then(|r| r.error_for_status())
        .and_then(|r| r.json())
    {
        Ok(state) => state,
        Err(e) => {
            tracing::error!("{}: couldn't read wled's state, not sleeping it: {}", name, e);
            return None;
        }
    };
    let segs: Vec<serde_json::Value> = state["seg"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|seg| seg["id"].as_u64().is_some_and(|id| WLED_SLEEP_SEGMENTS.contains(&(id as u8))))
        .map(|seg| {
            let mut kept = serde_json::Map::new();
            kept.insert("id".into(), seg["id"].clone());
            for key in WLED_SLEEP_KEYS {
                if let Some(v) = seg.get(key) {
                    kept.insert(key.into(), v.clone());
                }
            }
            serde_json::Value::Object(kept)
        })
        .collect();
    if segs.len() != WLED_SLEEP_SEGMENTS.len() {
        tracing::error!("{}: wled has {} of segments {:?}, not sleeping it", name, segs.len(), WLED_SLEEP_SEGMENTS);
        return None;
    }
    Some(serde_json::Value::Array(segs))
}

// puts back what the sleep sparkle replaced. the saved state is dropped even if wled can't be reached, since keeping it
// would keep ignoring the keyboard's layer and mouse packets
fn wled_wake(wled: &Wled, name: &String) {
    let path = &wled.sleep_path;
    let saved = match std::fs::read(path) {
        Ok(saved) => saved,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            tracing::debug!("{}: wled wasn't asleep", name);
            return;
        }
        Err(e) => {
            tracing::error!("{}: couldn't read wled's saved state from {:?}: {}", name, path, e);
            return;
        }
    };
    match serde_json::from_slice::<Vec<serde_json::Value>>(&saved) {
        Ok(segs) => {
            tracing::debug!("{}: wled awake", name);
            // a segment that was off (usually the mouse) goes off at once: wled fades a segment out by dimming what it
            // shows, so with the fade it would keep sparkling until the fade ended
            let (off, on): (Vec<_>, Vec<_>) = segs.into_iter().partition(|seg| seg["on"] == json!(false));
            if !off.is_empty() {
                post_wled_state(wled, name, &json!({ "tt": 0, "seg": off }));
            }
            post_wled_state(wled, name, &json!({ "tt": WLED_SLEEP_FADE, "seg": on }));
        }
        Err(e) => tracing::error!("{}: wled's saved state in {:?} isn't json: {}", name, path, e),
    }
    if let Err(e) = std::fs::remove_file(path) {
        tracing::error!("{}: couldn't remove {:?}: {}", name, path, e);
    }
}

// the keyboard's manual sleep key (UI_SLEEP): start the screensaver, not display sleep. waited on in its own thread so
// the read thread doesn't block and the child doesn't linger as a zombie
fn start_screensaver(name: &String) {
    let name = name.clone();
    std::thread::spawn(move || {
        tracing::debug!("{}: starting the screensaver", name);
        match std::process::Command::new("open").args(["-a", "ScreenSaverEngine"]).status() {
            Ok(status) if status.success() => {}
            Ok(status) => tracing::error!("{}: screensaver failed to start: {}", name, status),
            Err(e) => tracing::error!("{}: screensaver failed to start: {}", name, e),
        }
    });
}

fn post_wled_state(wled: &Wled, name: &String, payload: &serde_json::Value) {
    post_wled_state_with(&Client::new(), wled, name, payload);
}

// the same with a client the caller keeps, which skips building one per call (the meeting segments, where lag shows)
fn post_wled_state_with(client: &Client, wled: &Wled, name: &String, payload: &serde_json::Value) {
    let api_endpoint = &wled.endpoint;
    match client.post(api_endpoint).timeout(Duration::from_secs(5)).json(payload).send() {
        Ok(response) => {
            // "wled: call ..." is fixed wording, for grep and pipeline.sh status
            if response.status().is_success() {
                tracing::debug!("{}: wled: call ok: {} -> {:?}", name, payload, response.text().unwrap_or_default());
            } else {
                tracing::error!("{}: wled: call failed with status {}: {}", name, response.status(), payload);
            }
        }
        Err(e) => {
            tracing::error!("{}: wled: call failed: {}: {}", name, e, payload);
        }
    }
}

// a write is tried this many times, WRITE_RETRY_DELAY apart, before the device counts as gone (issue 33)
const WRITE_TRIES: u32 = 3;
const WRITE_RETRY_DELAY: std::time::Duration = std::time::Duration::from_millis(20);
// how often the write thread looks for a packet: often while packets are flowing, so a file sync (one request in flight,
// each waiting for its reply) isn't paced by this sleep, and slowly when idle, to keep wakeups down
const WRITE_POLL_BUSY: Duration = Duration::from_millis(1);
const WRITE_POLL_IDLE: Duration = Duration::from_millis(10);
const WRITE_BUSY_FOR: Duration = Duration::from_millis(100); // busy polling lasts this long after the last packet

fn start_write(
    name: &String,
    device: HidDevice,
    is_connected: &Arc<AtomicBool>,
    host_to_device_sender: &broadcast::Sender<Vec<u8>>,
    terminate_flag: Arc<AtomicBool>,
) -> std::thread::JoinHandle<()> {
    let name = name.clone();
    let is_connected = is_connected.clone();
    let mut host_to_device_receiver = host_to_device_sender.subscribe();

    std::thread::spawn(move || {
        let mut last_packet: Option<std::time::Instant> = None;
        // if the terminate_flag is true, thread exits
        while !terminate_flag.load(Relaxed) {
            let busy = last_packet.is_some_and(|t| t.elapsed() < WRITE_BUSY_FOR);
            if !busy {
                tracing::debug!("{:?}: waiting for data to send...", name);
            }
            std::thread::sleep(if busy { WRITE_POLL_BUSY } else { WRITE_POLL_IDLE });

            // Use try_recv() to prevent blocking indefinitely
            if let Ok(mut received) = host_to_device_receiver.try_recv() {
                last_packet = Some(std::time::Instant::now());
                // the keyboard is flashing its other half and can't take it (issue 32): dropped, not sent
                if flash_hold_active(&name) {
                    continue;
                }
                // a request or push for a feature this device told _IDENT it doesn't have (ident.rs): not sent
                if !crate::ident::IDENTS.wants(&name, &received) {
                    continue;
                }
                // one failed write isn't taken for a disconnect (issue 33): reconnecting takes ~6s, long enough for the
                // keyboard to miss its heartbeat. the packet is sent again, and only WRITE_TRIES failures in a row drop
                // the device; a real unplug fails every try (and the read thread notices too)
                let mut result = device.write(received.as_mut());
                let mut tries = 1;
                while let Err(err) = &result {
                    if tries >= WRITE_TRIES || terminate_flag.load(Relaxed) {
                        break;
                    }
                    tracing::warn!("{:?}: write failed ({}), trying again ({}/{})", name, err, tries + 1, WRITE_TRIES);
                    std::thread::sleep(WRITE_RETRY_DELAY);
                    tries += 1;
                    result = device.write(received.as_mut());
                }
                if tries > 1 && result.is_ok() {
                    tracing::warn!("{:?}: write went through on try {}", name, tries);
                }
                match result {
                    Ok(bytes_written) => {
                        // tracing::info!("{:?}: successfully wrote {} bytes", name, bytes_written);
                        // tracing::info!("{:?}: successfully wrote :{:?}", name, received);
                    }
                    Err(err) => {
                        tracing::error!("{:?}: failed to write to device: {}", name, err);
                        is_connected.store(false, Relaxed);
                        terminate_flag.store(true, Relaxed); // Set immediately
                        break;
                    }
                }
            }
        }
        tracing::debug!("{:?}: write thread terminated", name);
    })
}

fn start_read(
    name: &String,
    device: HidDevice,
    is_connected: &Arc<AtomicBool>,
    device_to_host_sender: &broadcast::Sender<Vec<u8>>,
    terminate_flag: Arc<AtomicBool>,
) -> std::thread::JoinHandle<()> {
    let name = name.clone();
    let is_connected = is_connected.clone();
    let device_to_host_sender = device_to_host_sender.clone();
    let mut data = [0u8; 32];

    std::thread::spawn(move || {
        let (wled, _) = start_wled(&name, Wled::from_config());
        while !terminate_flag.load(Relaxed) {
            tracing::debug!("{:?}: waiting for data from keyboard...", name);
            // no sleep: read_timeout waits for the next packet, and a sleep here would delay every reply (file sync)

            // Set a timeout for device.read or use a non-blocking approach if available
            match device.read_timeout(data.as_mut(), 100) {
                Ok(result) if result > 0 => {
                    handle_packet(&wled, &name, &data);
                    // a reply to a request goes to the request's waiter (requests.rs), everything else on the broadcast
                    if !requests::REPLIES.deliver(&name, &data) {
                        let _ = device_to_host_sender.send(data.to_vec());
                    }
                }
                Err(err) => {
                    tracing::error!("{:?}: failed to read from device: {}", name, err);
                    is_connected.store(false, Relaxed);
                    terminate_flag.store(true, Relaxed); // Set immediately
                    break;
                }
                _ => {} // No data available
            }
        }
        tracing::debug!("{:?}: read thread terminated", name);
    })
}

pub mod requests;

#[cfg(test)]
mod tests;
