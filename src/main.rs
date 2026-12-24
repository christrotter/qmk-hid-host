#![cfg_attr(
    all(target_os = "windows", feature = "silent", not(debug_assertions)),
    windows_subsystem = "windows"
)]

mod boards;
mod bootloader;
mod config;
mod custom_keycodes;
mod data_type;
mod direct;
mod firmware;
mod ident;
mod keyboard;
mod layer_file;
mod layers;
mod led_anims;
mod pedal_layers;
mod pedals;
mod picked;
mod profiles;
mod providers;
mod sync;
mod telemetry;
mod trackball;
mod haptics;
mod haptic_effects;

use config::load_config;
use keyboard::Keyboard;
use providers::{
    _base::Provider, app_sense::AppSenseProvider, layout::LayoutProvider, relay::RelayProvider, time::TimeProvider, volume::VolumeProvider,
};
use tokio::sync::{broadcast, mpsc};

#[cfg(not(target_os = "macos"))]
use providers::media::MediaProvider;

#[cfg(target_os = "macos")]
use core_foundation_sys::runloop::CFRunLoopRun;

use clap::Parser;

#[derive(Parser, Debug)]
struct Args {
    /// Path to the configuration file
    #[arg(short, long)]
    config: Option<std::path::PathBuf>,
}

// packets each broadcast channel holds for a receiver that hasn't read them yet
const CHANNEL_CAPACITY: usize = 64;

// set by `start` while the providers are running. the heartbeat is sent only while it's set, so the keyboard's APPSENSE
// cell shows the providers are up, not just that the host can write (issue 8)
static PROVIDERS_STARTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

fn main() {
    let env_filter = tracing_subscriber::EnvFilter::builder()
        .with_default_directive(tracing::level_filters::LevelFilter::INFO.into())
        .from_env_lossy();
    let tracing_subscriber = tracing_subscriber::fmt().with_env_filter(env_filter).finish();
    let _ = tracing::subscriber::set_global_default(tracing_subscriber);

    let (is_connected_sender, is_connected_receiver) = mpsc::channel::<bool>(1);
    // room for a burst: an app profile is several packets sent back to back, and with one slot each new packet replaced
    // the one before it (issue 2)
    let (host_to_device_sender, _) = broadcast::channel::<Vec<u8>>(CHANNEL_CAPACITY);
    let (device_to_host_sender, _) = broadcast::channel::<Vec<u8>>(CHANNEL_CAPACITY);

    let heartbeat_sender = host_to_device_sender.clone();
    std::thread::spawn(move || loop {
        std::thread::sleep(std::time::Duration::from_secs(1));
        if !PROVIDERS_STARTED.load(std::sync::atomic::Ordering::Relaxed) {
            continue;
        }
        tracing::debug!("Sending heartbeat [0x06; 32] to device(s)");
        let _ = heartbeat_sender.send(vec![0x06; 32]);
    });

    let args = Args::parse();
    let config_path: std::path::PathBuf = args.config.unwrap_or("./qmk-hid-host.json".into());
    // marks the start of a run in the log, so a log covering several runs can be split (pipeline.sh status)
    tracing::info!("host: started, pid {}, config {}", std::process::id(), config_path.display());
    let config = load_config(config_path);
    let reconnect_delay = config.reconnect_delay.unwrap_or(1000);
    for device in &config.devices {
        // which of the matching boards is the active one, and telling the others (boards.rs)
        boards::watch(device);
        let host_to_device_sender = host_to_device_sender.clone();
        let device_to_host_sender = device_to_host_sender.clone();
        let is_connected_sender = is_connected_sender.clone();
        let keyboard = Keyboard::new(device, reconnect_delay);
        keyboard.connect(host_to_device_sender, device_to_host_sender, is_connected_sender);
    }
    // the Bootloader tab's pull, wipe and push, on a board named by its serial (bootloader.rs)
    bootloader::start(config.devices.iter().map(direct::Kind::of).collect());
    // Build & Flash on a board the host isn't using: its own link (picked.rs)
    picked::start(config.devices.iter().map(direct::Kind::of).collect());
    // every set of foot pedals plugged in: its board id, what both feet run, its bootloader (pedals.rs)
    pedals::start(config.devices.iter().map(direct::Kind::of).collect());
    run(host_to_device_sender, device_to_host_sender, is_connected_receiver);
}

#[cfg(not(target_os = "macos"))]
fn get_providers(
    host_to_device_sender: &broadcast::Sender<Vec<u8>>,
    device_to_host_sender: &broadcast::Sender<Vec<u8>>,
) -> Vec<Box<dyn Provider>> {
    return vec![
        TimeProvider::new(host_to_device_sender.clone()),
        VolumeProvider::new(host_to_device_sender.clone()),
        LayoutProvider::new(host_to_device_sender.clone()),
        MediaProvider::new(host_to_device_sender.clone()),
        RelayProvider::new(host_to_device_sender.clone(), device_to_host_sender.clone()),
        AppSenseProvider::new(host_to_device_sender.clone(), device_to_host_sender.clone(), config::profiles_path()),
        // the host files that travel with the keyboard (profiles, history, config), see sync/mod.rs
        sync::SyncProvider::new(host_to_device_sender.clone(), device_to_host_sender.clone(), config::config_dir()),
    ];
}

#[cfg(target_os = "macos")]
fn get_providers(
    host_to_device_sender: &broadcast::Sender<Vec<u8>>,
    device_to_host_sender: &broadcast::Sender<Vec<u8>>,
) -> Vec<Box<dyn Provider>> {
    return vec![
        TimeProvider::new(host_to_device_sender.clone()), // the keyboard's clock, see providers/time.rs
        // VolumeProvider::new(host_to_device_sender.clone()),
        // LayoutProvider::new(host_to_device_sender.clone()),
        RelayProvider::new(host_to_device_sender.clone(), device_to_host_sender.clone()),
        AppSenseProvider::new(host_to_device_sender.clone(), device_to_host_sender.clone(), config::profiles_path()),
        // the host files that travel with the keyboard (profiles, history, config), see sync/mod.rs
        sync::SyncProvider::new(host_to_device_sender.clone(), device_to_host_sender.clone(), config::config_dir()),
        // the keyboard's meeting mute and camera keys, through the qmk-meeting helper, see providers/meeting.rs
        providers::meeting::MeetingProvider::new(host_to_device_sender.clone(), device_to_host_sender.clone()),
        // a Build & Flash run under way: the keyboard's construction stripes, see providers/flash_run.rs
        providers::flash_run::FlashRunProvider::new(host_to_device_sender.clone()),
        // demo mode from the app's Start Demo, see providers/demo.rs
        providers::demo::DemoProvider::new(host_to_device_sender.clone()),
        // the key editor's haptic preview, see providers/haptic.rs
        providers::haptic::HapticProvider::new(host_to_device_sender.clone()),
    ];
}

#[cfg(not(target_os = "macos"))]
fn run(
    host_to_device_sender: broadcast::Sender<Vec<u8>>,
    device_to_host_sender: broadcast::Sender<Vec<u8>>,
    is_connected_receiver: mpsc::Receiver<bool>,
) {
    start(host_to_device_sender, device_to_host_sender, is_connected_receiver);
}

#[cfg(target_os = "macos")]
fn run(
    host_to_device_sender: broadcast::Sender<Vec<u8>>,
    device_to_host_sender: broadcast::Sender<Vec<u8>>,
    is_connected_receiver: mpsc::Receiver<bool>,
) {
    // this thread never exits, even if devices are disconnected
    std::thread::spawn(move || {
        start(host_to_device_sender, device_to_host_sender, is_connected_receiver);
    });
    // this unsafe loop also never exits, even if devices are disconnected
    unsafe {
        CFRunLoopRun();
    }
}

fn start(
    host_to_device_sender: broadcast::Sender<Vec<u8>>,
    device_to_host_sender: broadcast::Sender<Vec<u8>>,
    mut is_connected_receiver: mpsc::Receiver<bool>,
) {
    let providers = get_providers(&host_to_device_sender, &device_to_host_sender);

    let mut connected_count = 0;
    let mut is_started = false;

    // this loop runs until all devices are connected
    loop {
        if let Some(is_connected) = is_connected_receiver.blocking_recv() {
            // every event arrives: the connect threads use blocking_send (issue 1)
            connected_count += if is_connected { 1 } else { -1 };
            // not ending in ": connected", which pipeline.sh and the menu-bar app read as a keyboard's own line
            tracing::info!("host: keyboards connected: {}", connected_count);

            // if new device is connected - restart providers to send all available data
            if is_started && (connected_count == 0 || is_connected) {
                is_started = false;
                PROVIDERS_STARTED.store(false, std::sync::atomic::Ordering::Relaxed);
                providers.iter().for_each(|p| p.stop());
                std::thread::sleep(std::time::Duration::from_millis(200));
            }

            if !is_started && connected_count > 0 {
                is_started = true;
                providers.iter().for_each(|p| p.start());
                PROVIDERS_STARTED.store(true, std::sync::atomic::Ordering::Relaxed);
            }
        }
    }
}
