use objc2::runtime::{self, AnyObject, Sel};
use objc2::{class, msg_send, sel, ClassType};
use objc2_foundation::NSString;
use std::ptr;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;
use tokio::sync::broadcast;

use crate::profiles::pusher::ProfilePusher;
use crate::profiles::Focus;
use crate::providers::_base::Provider;

// ============================================================================
// CHROME TAB DETECTION - Import chrome_tab module
// ============================================================================
use super::chrome_tab::ChromeTabPoller;
// ============================================================================

/*
prompt:
Use the entire project as reference.  We need to create an AppSense provider with a distinct long-running thread that registers with the notification center, to listen for didActivateApplicationNotification events and store the event's NSRunningNotification as a string.
We need to create a long-running thread that registers with the notification center, to listen for didActivateApplicationNotification events and store the event's NSRunningNotification as a string.
tried w. gpt4.1 this time...
*/
pub struct AppSenseProvider {
    active_app: Arc<Mutex<String>>,
    running: Arc<Mutex<bool>>,
    thread_handle: Arc<Mutex<Option<thread::JoinHandle<()>>>>,
    // pushes the focused app's profile to the keyboard (app profiles, replacing the app ID packets)
    pusher: ProfilePusher,
    focus: Arc<Mutex<Focus>>,
    // ========================================================================
    // CHROME TAB DETECTION - Flag to track if Chrome is currently focused
    // ========================================================================
    chrome_focused: Arc<Mutex<bool>>,
    // ========================================================================
}

// Global state for callback
static mut ACTIVE_APP_PTR: Option<*const Arc<Mutex<String>>> = None;
static mut ACTIVE_APP_PROVIDER_PTR: Option<*const AppSenseProvider> = None;

impl AppSenseProvider {
    pub fn new(
        host_to_device_sender: broadcast::Sender<Vec<u8>>,
        _device_to_host_sender: broadcast::Sender<Vec<u8>>, // the pusher's acks come through the request layer
        profiles_path: std::path::PathBuf,
    ) -> Box<dyn Provider> {
        let provider = AppSenseProvider {
            active_app: Arc::new(Mutex::new(String::new())),
            running: Arc::new(Mutex::new(false)),
            thread_handle: Arc::new(Mutex::new(None)),
            pusher: ProfilePusher::new(host_to_device_sender, profiles_path),
            focus: Arc::new(Mutex::new(Focus::default())),
            // ====================================================================
            // CHROME TAB DETECTION - Initialize chrome_focused flag to false
            // ====================================================================
            chrome_focused: Arc::new(Mutex::new(false)),
            // ====================================================================
        };
        return Box::new(provider);
    }
    // The focused app changed: push its profile, and poll Chrome's tabs while Chrome is focused
    fn app_changed(&self, name: Option<String>, bundle_id: Option<String>) {
        let is_chrome = bundle_id.as_deref() == Some(CHROME_BUNDLE_ID);
        let focus = Focus { bundle_id, name, domain: None };
        if let Ok(mut f) = self.focus.lock() {
            *f = focus.clone();
        }
        if let Ok(mut focused) = self.chrome_focused.lock() {
            *focused = is_chrome;
        }
        self.pusher.focus(focus);
    }

    // Chrome's active tab changed: a profile matching its domain beats Chrome's own
    fn tab_changed(&self, domain: String) {
        let focus = match self.focus.lock() {
            Ok(mut f) => {
                f.domain = Some(domain);
                f.clone()
            }
            Err(_) => return,
        };
        self.pusher.focus(focus);
    }

    // the focused app's name and bundle id
    fn frontmost_app() -> Option<(Option<String>, Option<String>)> {
        unsafe {
            let workspace: *mut AnyObject = msg_send![class!(NSWorkspace), sharedWorkspace];
            if workspace.is_null() {
                return None;
            }
            let app: *mut AnyObject = msg_send![workspace, frontmostApplication];
            if app.is_null() {
                return None;
            }
            Some(Self::app_identity(app))
        }
    }

    // an NSRunningApplication's name and bundle id; either can be missing (e.g. a bare executable has no bundle id)
    unsafe fn app_identity(app: *mut AnyObject) -> (Option<String>, Option<String>) {
        let name: *mut AnyObject = msg_send![app, localizedName];
        let bundle_id: *mut AnyObject = msg_send![app, bundleIdentifier];
        let to_string = |s: *mut AnyObject| if s.is_null() { None } else { Some((*(s as *const NSString)).to_string()) };
        (to_string(name), to_string(bundle_id))
    }
}

const CHROME_BUNDLE_ID: &str = "com.google.Chrome";

impl Provider for AppSenseProvider {
    fn start(&self) {
        let active_app = self.active_app.clone();
        let running = self.running.clone();
        // ====================================================================
        // CHROME TAB DETECTION - Clone chrome_focused for thread
        // ====================================================================
        let chrome_focused = self.chrome_focused.clone();
        // ====================================================================

        {
            let mut is_running = running.lock().unwrap();
            *is_running = true;
        }

        // Set global pointer
        unsafe {
            ACTIVE_APP_PTR = Some(&active_app as *const _);
            ACTIVE_APP_PROVIDER_PTR = Some(self as *const _);
        }

        *self.thread_handle.lock().unwrap() = Some(thread::spawn(move || {
            unsafe {
                // Create autorelease pool
                let pool: *mut AnyObject = msg_send![class!(NSAutoreleasePool), new];
                if pool.is_null() {
                    tracing::error!("Failed to create NSAutoreleasePool");
                    return;
                }

                let workspace: *mut AnyObject = msg_send![class!(NSWorkspace), sharedWorkspace];
                if workspace.is_null() {
                    tracing::error!("Failed to get sharedWorkspace");
                    return;
                }

                let nc: *mut AnyObject = msg_send![workspace, notificationCenter];
                if nc.is_null() {
                    tracing::error!("Failed to get notificationCenter");
                    return;
                }

                // Create observer class - use a unique name with timestamp
                let superclass = class!(NSObject);
                let mut attempts = 0;
                let mut class_decl = None;

                while attempts < 5 && class_decl.is_none() {
                    let timestamp = std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .unwrap_or_default()
                        .as_nanos();
                    let class_name = format!("NotificationObserver_{}_{}", timestamp, attempts);

                    if runtime::Class::get(class_name.as_str()).is_none() {
                        class_decl = runtime::ClassBuilder::new(&class_name, superclass);
                    }

                    attempts += 1;
                    if class_decl.is_none() && attempts < 5 {
                        // Small delay before retry
                        thread::sleep(Duration::from_millis(1));
                    }
                }

                if let Some(mut class_decl) = class_decl {
                    extern "C" fn handle_notification(_this: *mut AnyObject, _sel: Sel, notification: *mut AnyObject) {
                        unsafe {
                            let user_info: *mut AnyObject = msg_send![notification, userInfo];
                            let value: *mut AnyObject =
                                msg_send![user_info, objectForKey:&*NSString::from_str("NSWorkspaceApplicationKey")];
                            if value.is_null() {
                                tracing::error!("Method call returned null");
                                return;
                            }

                            let (name, bundle_id) = AppSenseProvider::app_identity(value);
                            tracing::debug!("Application changed to: {:?} ({:?})", name, bundle_id);
                            if let Some(ptr) = ACTIVE_APP_PROVIDER_PTR {
                                (&*ptr).app_changed(name, bundle_id);
                            }
                        }
                    }

                    class_decl.add_method(
                        sel!(handleNotification:),
                        handle_notification as extern "C" fn(*mut AnyObject, Sel, *mut AnyObject),
                    );

                    let observer_class = class_decl.register();

                    let observer: *mut AnyObject = msg_send![observer_class, new];

                    // Define the notification name
                    let notification_name = NSString::from_str("NSWorkspaceDidActivateApplicationNotification");

                    // Register for notifications
                    let _: () = msg_send![nc,
                        addObserver:observer
                        selector:sel!(handleNotification:)
                        name:&*notification_name
                        object:ptr::null_mut::<AnyObject>()
                    ];

                    // ================================================================
                    // CHROME TAB DETECTION - Create Chrome tab poller
                    // Poll every 50ms for tab changes when Chrome is focused (aggressive)
                    // This provides ~75ms total latency (50ms poll + ~25-30ms execution)
                    // CPU usage: ~2-2.5% when Chrome is focused
                    // ================================================================
                    let mut chrome_poller = ChromeTabPoller::new(50);
                    // ================================================================

                    // Keep thread running
                    while *running.lock().unwrap() {
                        // ============================================================
                        // CHROME TAB DETECTION - Poll for Chrome tab changes
                        // ============================================================
                        let is_chrome_focused = *chrome_focused.lock().unwrap();

                        if is_chrome_focused {
                            // Chrome is focused, poll for tab changes
                            if let Some(tab_info) = chrome_poller.poll() {
                                // ====================================================
                                // DOMAIN EXTRACTION - Clean logging with domain
                                // Info level: Just the domain for clean output
                                // Debug level: Full URL for detailed debugging
                                // ====================================================
                                tracing::debug!("Chrome tab changed: {}", tab_info.domain);
                                tracing::debug!("Chrome tab URL: {}", tab_info.url);
                                // ====================================================

                                if let Some(ptr) = ACTIVE_APP_PROVIDER_PTR {
                                    (&*ptr).tab_changed(tab_info.domain.clone());
                                }
                            }
                        } else {
                            // Chrome is not focused, reset the poller
                            chrome_poller.reset();
                        }
                        // ============================================================

                        // Sleep to prevent high CPU usage
                        // Reduced to 50ms for faster Chrome tab detection
                        thread::sleep(Duration::from_millis(50));
                    }

                    // Clean up before thread exits
                    let notification_name = NSString::from_str("NSWorkspaceDidActivateApplicationNotification");
                    let _: () = msg_send![nc,
                        removeObserver:observer
                        name:&*notification_name
                        object:ptr::null_mut::<AnyObject>()
                    ];

                    let _: () = msg_send![observer, release];
                    let _: () = msg_send![pool, drain];
                } else {
                    tracing::error!("Failed to create a unique observer class after {} attempts", attempts);
                    return;
                }
            }
        }));

        // start runs whenever a keyboard connects, and a keyboard that reset has lost its profile, so push again even if
        // nothing changed. The notification only fires on a switch, so push for the app that's already focused (issue 16)
        self.pusher.connected();
        match Self::frontmost_app() {
            Some((name, bundle_id)) => {
                tracing::debug!("Initial focused application: {:?} ({:?})", name, bundle_id);
                self.app_changed(name, bundle_id);
            }
            None => tracing::warn!("Couldn't read the focused application at start"),
        }
    }

    fn stop(&self) {
        if let Some(handle) = self.thread_handle.lock().unwrap().take() {
            {
                let mut is_running = self.running.lock().unwrap();
                *is_running = false;
            }
            let _ = handle.join();

            unsafe {
                ACTIVE_APP_PTR = None;
                ACTIVE_APP_PROVIDER_PTR = None;
            }
        }
    }
}

impl Drop for AppSenseProvider {
    fn drop(&mut self) {
        self.stop();
    }
}
