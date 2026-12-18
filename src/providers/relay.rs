use std::sync::atomic::{AtomicBool, Ordering::Relaxed};
use std::sync::Arc;
use tokio::sync::broadcast;

use super::_base::Provider;

pub struct RelayProvider {
    host_to_device_sender: broadcast::Sender<Vec<u8>>,
    device_to_host_sender: broadcast::Sender<Vec<u8>>,
    is_started: Arc<AtomicBool>,
}

impl RelayProvider {
    pub fn new(host_to_device_sender: broadcast::Sender<Vec<u8>>, device_to_host_sender: broadcast::Sender<Vec<u8>>) -> Box<dyn Provider> {
        let provider = RelayProvider {
            host_to_device_sender,
            device_to_host_sender,
            is_started: Arc::new(AtomicBool::new(false)),
        };
        return Box::new(provider);
    }
}

impl Provider for RelayProvider {
    fn start(&self) {
        tracing::debug!("Relay Provider started");
        self.is_started.store(true, Relaxed);
        let host_to_device_sender = self.host_to_device_sender.clone();
        let is_started = self.is_started.clone();
        let mut relay_subscriber = self.device_to_host_sender.subscribe();
        std::thread::spawn(move || {
            loop {
                if !is_started.load(Relaxed) {
                    break;
                }

                tracing::debug!("Relay Provider: waiting for data...");
                if let Ok(mut data) = relay_subscriber.blocking_recv() {
                    // app profile acks are for the host's profile pusher; the other devices have no use for them
                    if data.get(2) == Some(&crate::profiles::PROFILE_TYPE) {
                        continue;
                    }
                    // nor are file replies, which are for the sync (sync/client.rs)
                    if data.get(2) == Some(&crate::sync::FILES_TYPE) {
                        continue;
                    }
                    // nor are the meeting keys' toggles (providers/meeting.rs)
                    if data.get(2) == Some(&super::meeting::MEETING_TYPE) {
                        continue;
                    }
                    // nor are the layers overlay's replies, which are for the sync (layers.rs)
                    if data.get(2) == Some(&crate::layers::LAYERS_TYPE) {
                        continue;
                    }
                    // nor are Build & Flash's replies, which are for the sync worker (firmware.rs)
                    if data.get(2) == Some(&crate::firmware::FIRMWARE_TYPE) {
                        continue;
                    }
                    // nor are _IDENT replies, which are for the host (ident.rs); a device would ignore one anyway, since it
                    // answers only the host's source id, but it has no use for them
                    if data.get(2) == Some(&crate::ident::IDENT_TYPE) {
                        continue;
                    }
                    // nor is the keyboard's palette, which is for the menu-bar app (keyboard::save_keyboard_palette)
                    if data.get(2) == Some(&crate::keyboard::PALETTE_TYPE) {
                        continue;
                    }
                    // nor is the keyboard's scan telemetry, which the host writes to a csv (telemetry.rs)
                    if data.get(2) == Some(&crate::telemetry::TELEMETRY_TYPE) {
                        continue;
                    }
                    // nor are the pedals' layer block replies, which are for the sync worker (pedal_layers.rs)
                    if data.get(2) == Some(&crate::pedal_layers::PEDAL_LAYERS_TYPE) {
                        continue;
                    }
                    if let Err(e) = host_to_device_sender.send(data) {
                        tracing::error!("Relay Provider failed to send data: {:?}", e);
                    }
                }

                std::thread::sleep(std::time::Duration::from_millis(100));
            }

            tracing::debug!("Relay Provider stopped");
        });
    }

    fn stop(&self) {
        self.is_started.store(false, Relaxed);
    }
}
