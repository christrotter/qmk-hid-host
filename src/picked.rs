// Build & Flash on a board the host isn't using (the firmware's multiple-boards.md): the app's Board popup names it in
// flash-board.json, and this thread talks to it on a link of its own (direct.rs), as the Bootloader tab does. The host's
// own board, its sync, profiles, WLED and the rest, stays exactly as it is. A second FirmwareSync does for the picked
// board what the sync worker's does for the host's: it answers firmware-request-picked.json and writes
// firmware-status-picked.json (the same shapes, so the app's Build & Flash reads either), keeps its settings backups in
// its own settings-backups/<serial>/, and sends it the flash run's stripes while a run on it is on.
//
// The link is opened again whenever it dies (the half reset into tinyuf2 during a flash, or was unplugged): the status
// says offline meanwhile, which the app's run waits through as it does for the host's board.

use std::time::{Duration, Instant};

use crate::direct::{Direct, Kind, Link};
use crate::firmware::{FirmwareSync, PICKED_REQUEST_FILE, PICKED_STATUS_FILE};

const EVERY: Duration = Duration::from_millis(500);

pub fn start(kinds: Vec<Kind>) {
    std::thread::spawn(move || {
        let dir = crate::config::config_dir();
        let mut sync: Option<FirmwareSync> = None;
        let mut cleared = false;
        let mut failed_open: Option<String> = None;
        loop {
            let now = Instant::now();
            let want = crate::boards::picked_serial();
            // another board picked, the pick over, or the link dead: this one's done, and says so
            if let Some(s) = &sync {
                if s.direct_serial() != want.as_deref() || s.lost() {
                    let mut old = sync.take().unwrap();
                    let serial = old.direct_serial().unwrap_or("?").to_string();
                    old.task(false, now); // writes it offline
                    tracing::info!("firmware: {serial} (picked in Build & Flash): {}", if want.as_deref() == Some(serial.as_str()) { "its link went, opening it again" } else { "no longer picked" });
                }
            }
            if sync.is_none() {
                if let Some(serial) = &want {
                    match Direct::open(&kinds, serial) {
                        Ok(d) => {
                            tracing::info!("firmware: {serial} (picked in Build & Flash): talking to it on a link of its own");
                            sync = Some(FirmwareSync::for_picked(Link::direct(d), dir.clone(), serial.clone()));
                            failed_open = None;
                        }
                        Err(e) => {
                            if failed_open.as_deref() != Some(e.as_str()) {
                                tracing::debug!("firmware: picked board: {e}");
                                failed_open = Some(e);
                            }
                        }
                    }
                }
            }
            match &mut sync {
                Some(s) => {
                    cleared = false;
                    s.task(true, now);
                }
                None if want.is_none() && !cleared => {
                    // no pick: nothing of an old one left for the app to read
                    let _ = std::fs::remove_file(dir.join(PICKED_STATUS_FILE));
                    let _ = std::fs::remove_file(dir.join(PICKED_REQUEST_FILE));
                    cleared = true;
                }
                None => {}
            }
            std::thread::sleep(EVERY);
        }
    });
}
