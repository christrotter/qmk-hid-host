use chrono::{DateTime, Datelike, Local, Timelike};
use std::sync::atomic::{AtomicU32, Ordering::Relaxed};
use std::sync::Arc;
use tokio::sync::broadcast;

use super::_base::Provider;

// the keyboard's clock (firmware clock.c, _CLOCK in hid_functionality.h): [C1 0C][09][00][year from 2000, month, day,
// weekday (1 = monday), hour, minute, second], local time, zero-padded to 32 bytes. the keyboard keeps it in its rtc,
// so this only has to correct it now and then
const CLOCK_SOURCE_ID: [u8; 2] = [0xC1, 0x0C];
pub const CLOCK_TYPE: u8 = 0x09;
// the outgoing channel holds one packet (issue 2), and app_sense sends as the providers start, so the first time waits
const FIRST_SEND_DELAY_MS: u64 = 1500;
const POLL_MS: u64 = 100;

fn make_packet(now: &DateTime<Local>) -> Vec<u8> {
    let mut data = vec![0u8; 32];
    data[0..2].copy_from_slice(&CLOCK_SOURCE_ID);
    data[2] = CLOCK_TYPE;
    data[4] = (now.year() - 2000).clamp(0, 99) as u8;
    data[5] = now.month() as u8;
    data[6] = now.day() as u8;
    data[7] = now.weekday().number_from_monday() as u8;
    data[8] = now.hour() as u8;
    data[9] = now.minute() as u8;
    data[10] = now.second() as u8;
    return data;
}

pub struct TimeProvider {
    host_to_device_sender: broadcast::Sender<Vec<u8>>,
    // bumped by every start and stop; a thread runs only while it holds the current one, so a stop then start
    // (every reconnect) can't leave the old thread running beside the new one, even mid-sleep
    generation: Arc<AtomicU32>,
}

impl TimeProvider {
    pub fn new(host_to_device_sender: broadcast::Sender<Vec<u8>>) -> Box<dyn Provider> {
        let provider = TimeProvider {
            host_to_device_sender,
            generation: Arc::new(AtomicU32::new(0)),
        };
        return Box::new(provider);
    }
}

impl Provider for TimeProvider {
    // sends the time once the providers have settled, then each time the minute turns over, within POLL_MS of it
    fn start(&self) {
        tracing::info!("Time Provider started");
        let mine = self.generation.fetch_add(1, Relaxed) + 1;
        let host_to_device_sender = self.host_to_device_sender.clone();
        let generation = self.generation.clone();
        std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(FIRST_SEND_DELAY_MS));
            let mut sent_minute: Option<(u32, u32)> = None;
            while generation.load(Relaxed) == mine {
                let now = Local::now();
                let minute = (now.hour(), now.minute());
                if sent_minute != Some(minute) {
                    sent_minute = Some(minute);
                    if let Err(e) = host_to_device_sender.send(make_packet(&now)) {
                        tracing::error!("Time Provider failed to send data: {:?}", e);
                    }
                }
                std::thread::sleep(std::time::Duration::from_millis(POLL_MS));
            }
            tracing::info!("Time Provider stopped");
        });
    }

    fn stop(&self) {
        self.generation.fetch_add(1, Relaxed);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    #[test]
    fn clock_packet_matches_the_firmware_layout() {
        // a wednesday
        let now = Local.with_ymd_and_hms(2026, 12, 9, 19, 4, 5).unwrap();
        let mut expected = vec![0u8; 32];
        expected[..11].copy_from_slice(&[0xC1, 0x0C, 0x09, 0x00, 26, 12, 9, 3, 19, 4, 5]);
        assert_eq!(make_packet(&now), expected);
    }
}
