// the wled calls, driven by whole packets as the firmware sends them (hid_functionality.c) through handle_wled_packet,
// the wled thread's entry point, against a fake wled. the fake keeps segment state and merges each post into it by segment
// id, as wled's /json/state does, so a sleep then wake can be checked end to end. it isn't wled: it ignores "tt", and
// replaces a segment's whole "col" where wled replaces only the colours given
use super::*;
use serde_json::Value;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::Mutex;

struct FakeWled {
    state: Arc<Mutex<Value>>,
    posts: Arc<Mutex<Vec<Value>>>,
    // what /json/info reports as wled's uptime, in seconds; lowering it is a reboot
    uptime: Arc<Mutex<u64>>,
    wled: Wled,
}

impl FakeWled {
    // a fake wled on a free local port, with its sleep file in a fresh folder named after the test
    fn start(test: &str, state: Value) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = format!("http://{}/json/state", listener.local_addr().unwrap());
        let state = Arc::new(Mutex::new(state));
        let posts = Arc::new(Mutex::new(Vec::new()));
        let uptime = Arc::new(Mutex::new(1000));
        let (s, p, u) = (state.clone(), posts.clone(), uptime.clone());
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                serve(stream, &s, &p, &u);
            }
        });
        FakeWled { state, posts, uptime, wled: Wled { endpoint, sleep_path: sleep_path(test) } }
    }

    fn send(&self, data: [u8; 32]) {
        handle_wled_packet(&self.wled, &String::from("test"), &data);
    }

    fn posts(&self) -> Vec<Value> {
        self.posts.lock().unwrap().clone()
    }

    fn seg(&self, id: u64) -> Value {
        seg_by_id(&self.state.lock().unwrap(), id).clone()
    }
}

impl Drop for FakeWled {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(self.wled.sleep_path.parent().unwrap());
    }
}

fn sleep_path(test: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("qmk-hid-host-test-{}-{}", std::process::id(), test));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir.join("wled-sleep.json")
}

// one request per connection: GET /json/info returns the uptime, any other GET the state, POST merges its segments into
// the state and returns success
fn serve(mut stream: TcpStream, state: &Mutex<Value>, posts: &Mutex<Vec<Value>>, uptime: &Mutex<u64>) {
    let mut reader = BufReader::new(stream.try_clone().unwrap());
    let mut request = String::new();
    reader.read_line(&mut request).unwrap();
    let mut length = 0;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).unwrap() == 0 || line == "\r\n" {
            break;
        }
        if let Some(v) = line.to_ascii_lowercase().strip_prefix("content-length:") {
            length = v.trim().parse().unwrap();
        }
    }
    let mut body = vec![0; length];
    reader.read_exact(&mut body).unwrap();
    let reply = if request.starts_with("POST") {
        let post: Value = serde_json::from_slice(&body).unwrap();
        let mut state = state.lock().unwrap();
        for update in post["seg"].as_array().unwrap() {
            let id = update["id"].as_u64().unwrap();
            if let Some(seg) = state["seg"].as_array_mut().unwrap().iter_mut().find(|s| s["id"] == id) {
                for (k, v) in update.as_object().unwrap() {
                    seg[k] = v.clone();
                }
            }
        }
        posts.lock().unwrap().push(post);
        json!({ "success": true })
    } else if request.starts_with("GET /json/info ") {
        json!({ "uptime": *uptime.lock().unwrap() })
    } else {
        state.lock().unwrap().clone()
    };
    let body = reply.to_string();
    let _ = write!(
        stream,
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        body.len(),
        body
    );
}

fn seg_by_id(state: &Value, id: u64) -> &Value {
    state["seg"].as_array().unwrap().iter().find(|s| s["id"] == id).unwrap()
}

// wled-pipeline's segments, the mouse and dragscroll ones off: bezel-right (base), qmk-layer, qmk-mouse, bezel-top,
// bezel-left, qmk-dragscroll. start/stop aren't touched by any call
fn wled_state() -> Value {
    json!({ "on": true, "bri": 128, "seg": [
        { "id": 0, "start": 0, "stop": 40, "on": true, "bri": 255, "col": [[66, 205, 255], [0, 0, 0], [0, 0, 0]],
          "fx": 0, "sx": 128, "ix": 128, "pal": 0, "o1": false },
        { "id": 1, "start": 40, "stop": 50, "on": true, "bri": 255, "col": [[192, 192, 192], [0, 0, 0], [0, 0, 0]],
          "fx": 0, "sx": 128, "ix": 128, "pal": 0, "o1": false },
        { "id": 2, "start": 50, "stop": 60, "on": false, "bri": 255, "col": [[255, 128, 0], [76, 38, 0], [0, 0, 0]],
          "fx": 0, "sx": 128, "ix": 128, "pal": 0, "o1": false },
        { "id": 3, "start": 70, "stop": 110, "on": true, "bri": 255, "col": [[66, 205, 255], [0, 0, 0], [0, 0, 0]],
          "fx": 0, "sx": 128, "ix": 128, "pal": 0, "o1": false },
        { "id": 4, "start": 110, "stop": 150, "on": true, "bri": 255, "col": [[66, 205, 255], [0, 0, 0], [0, 0, 0]],
          "fx": 0, "sx": 128, "ix": 128, "pal": 0, "o1": false },
        { "id": 5, "start": 60, "stop": 70, "on": false, "bri": 255, "col": [[255, 140, 40], [77, 42, 12], [0, 0, 0]],
          "fx": 0, "sx": 128, "ix": 128, "pal": 0, "o1": false },
    ]})
}

// a keyboard packet: [source id][type][type id and data...], zero-padded to 32 bytes
fn packet(kind: u8, rest: &[u8]) -> [u8; 32] {
    let mut data = [0u8; 32];
    data[0..2].copy_from_slice(&[0xA4, 0x22]);
    data[2] = kind;
    data[3..3 + rest.len()].copy_from_slice(rest);
    data
}

const LAYER: u8 = 0x05;
const MOUSE: u8 = 0x07;
const SLEEP: u8 = 0x0B;
const DRAGSCROLL: u8 = 0x0D;

// _WLED_SLEEP, asleep: the keyboard's palette (not rainbow) as three rgb colours
fn sleep_packet(colours: [[u8; 3]; 3]) -> [u8; 32] {
    packet(SLEEP, &[[1, 0].as_slice(), &colours.concat()].concat())
}

#[test]
fn layer_animation_runs_on_the_layer_segment() {
    let fake = FakeWled::start("layer-anim", wled_state());
    // a breathe at 3000 ms, depth 60, no colour2: towards the colour at 40%
    fake.send(packet(LAYER, &[6, 200, 100, 0, 1, 0x0B, 0xB8, 60, 0]));
    let seg = |p: &serde_json::Value| p["seg"][0].clone();
    let posts = fake.posts();
    assert_eq!(seg(&posts[0]), json!({ "id": 1, "col": [[200, 100, 0], [80, 40, 0]], "fx": 2, "sx": 181, "ix": 128, "pal": 0 }));
    // construction (yellow, colour2 set: flags 2 | 4) runs as moving bands
    fake.send(packet(LAYER, &[6, 255, 255, 0, 4, 0x05, 0xDC, 100, 6, 0, 0, 0]));
    assert_eq!(seg(&fake.posts()[1])["fx"], json!(15));
    assert_eq!(seg(&fake.posts()[1])["col"], json!([[255, 255, 0], [0, 0, 0]]));
    // a staggered rainbow across the segment; then none again, solid
    fake.send(packet(LAYER, &[6, 255, 0, 0, 5, 0x0F, 0xA0, 100, 1]));
    assert_eq!(seg(&fake.posts()[2])["fx"], json!(9));
    fake.send(packet(LAYER, &[6, 255, 0, 0]));
    assert_eq!(seg(&fake.posts()[3]), json!({ "id": 1, "col": [[255, 0, 0]], "fx": 0 }));
}

#[test]
fn layer_packet_sets_only_the_layer_segment() {
    let fake = FakeWled::start("layer", wled_state());
    fake.send(packet(LAYER, &[6, 255, 0, 255]));
    assert_eq!(fake.posts(), vec![json!({ "tt": 0, "seg": [{ "id": 1, "col": [[255, 0, 255]], "fx": 0 }] })]);
    assert_eq!(fake.seg(1)["col"][0], json!([255, 0, 255]));
    let before = wled_state();
    assert_eq!(fake.seg(0), *seg_by_id(&before, 0));
    assert_eq!(fake.seg(2), *seg_by_id(&before, 2));
}

#[test]
fn mouse_packets_set_only_the_mouse_segment() {
    let fake = FakeWled::start("mouse", wled_state());
    fake.send(packet(MOUSE, &[1]));
    fake.send(packet(MOUSE, &[2]));
    fake.send(packet(MOUSE, &[0, 0x05, 0xA9])); // 1449 ms
    fake.send(packet(MOUSE, &[0, 0x05, 0xAA])); // 1450 ms
    fake.send(packet(MOUSE, &[0, 0, 0]));
    assert_eq!(
        fake.posts(),
        vec![
            json!({ "tt": 0, "seg": [{ "id": 2, "on": true, "fx": 0 }] }),
            json!({ "tt": 0, "seg": [{ "id": 2, "on": true, "fx": 12, "sx": 128 }] }),
            json!({ "tt": 14, "seg": [{ "id": 2, "on": false }] }),
            json!({ "tt": 15, "seg": [{ "id": 2, "on": false }] }),
            json!({ "tt": 0, "seg": [{ "id": 2, "on": false }] }),
        ]
    );
    assert_eq!(fake.seg(1), *seg_by_id(&wled_state(), 1));
}

#[test]
fn dragscroll_packets_set_only_the_dragscroll_segment() {
    let fake = FakeWled::start("dragscroll", wled_state());
    fake.send(packet(DRAGSCROLL, &[1]));
    assert_eq!(fake.seg(5)["on"], json!(true));
    fake.send(packet(DRAGSCROLL, &[0]));
    assert_eq!(
        fake.posts(),
        vec![
            json!({ "tt": 0, "seg": [{ "id": 5, "on": true, "fx": 12, "sx": 128 }] }),
            json!({ "tt": 0, "seg": [{ "id": 5, "on": false }] }),
        ]
    );
    let before = wled_state();
    for id in [0, 1, 2] {
        assert_eq!(fake.seg(id), *seg_by_id(&before, id));
    }
}

#[test]
fn other_packets_dont_call_wled() {
    let fake = FakeWled::start("other", wled_state());
    // heartbeat, a profile ack, a keyboard file reply (0x08, the screensaver, isn't sent: it would start it)
    for kind in [0x06, 0x0A, 0x0C] {
        fake.send(packet(kind, &[1, 2, 3, 4]));
    }
    assert_eq!(fake.posts(), Vec::<Value>::new());
}

#[test]
fn sleep_then_wake_puts_wled_back() {
    let fake = FakeWled::start("sleep-wake", wled_state());
    let colours = [[255, 0, 0], [0, 255, 0], [0, 0, 255]];
    fake.send(sleep_packet(colours));
    assert!(fake.wled.sleep_path.exists());
    // the middle colour is black, twinklefox's background
    let col = [[255, 0, 0], [0, 0, 0], [0, 0, 255]];
    let seg = |id| json!({ "id": id, "on": true, "bri": 64, "col": col, "fx": 80, "sx": 76, "ix": 32, "pal": 5, "o1": true });
    // every segment, so the whole bezel sparkles
    assert_eq!(fake.posts(), vec![json!({ "tt": 20, "seg": [seg(0), seg(1), seg(2), seg(3), seg(4), seg(5)] })]);

    // asleep: layer, mouse and dragscroll packets are ignored
    fake.send(packet(LAYER, &[6, 255, 0, 255]));
    fake.send(packet(MOUSE, &[1]));
    fake.send(packet(DRAGSCROLL, &[1]));
    assert_eq!(fake.posts().len(), 1);

    fake.send(packet(SLEEP, &[0]));
    assert!(!fake.wled.sleep_path.exists());
    let posts = fake.posts();
    assert_eq!(posts.len(), 3);
    // the segments that were off (mouse, dragscroll) go off at once, the rest fade back
    assert_eq!(posts[1]["tt"], 0);
    assert_eq!(posts[1]["seg"].as_array().unwrap().iter().map(|s| s["id"].clone()).collect::<Vec<_>>(), [json!(2), json!(5)]);
    assert_eq!(posts[2]["tt"], 20);
    assert_eq!(
        posts[2]["seg"].as_array().unwrap().iter().map(|s| s["id"].clone()).collect::<Vec<_>>(),
        [json!(0), json!(1), json!(3), json!(4)]
    );
    let before = wled_state();
    for id in 0..6 {
        assert_eq!(fake.seg(id), *seg_by_id(&before, id), "segment {}", id);
    }

    // awake again: layer packets go through
    fake.send(packet(LAYER, &[6, 255, 0, 255]));
    assert_eq!(fake.posts().len(), 4);
}

#[test]
fn rainbow_sleep_uses_wleds_rainbow_palette() {
    let fake = FakeWled::start("rainbow", wled_state());
    fake.send(packet(SLEEP, &[1, 1]));
    for seg in fake.posts()[0]["seg"].as_array().unwrap() {
        assert_eq!(seg["pal"], 11);
    }
}

#[test]
fn second_sleep_keeps_the_awake_state() {
    let fake = FakeWled::start("sleep-twice", wled_state());
    fake.send(sleep_packet([[255, 0, 0], [0, 255, 0], [0, 0, 255]]));
    let saved = std::fs::read(&fake.wled.sleep_path).unwrap();
    // a missed wake: the second sleep must not save the sparkle as the state to wake to
    fake.send(sleep_packet([[9, 9, 9], [9, 9, 9], [9, 9, 9]]));
    assert_eq!(std::fs::read(&fake.wled.sleep_path).unwrap(), saved);
    assert_eq!(fake.seg(0)["col"][0], json!([9, 9, 9]));
    fake.send(packet(SLEEP, &[0]));
    let before = wled_state();
    for id in 0..3 {
        assert_eq!(fake.seg(id), *seg_by_id(&before, id), "segment {}", id);
    }
}

#[test]
fn sleep_without_a_mouse_segment_does_nothing() {
    let mut state = wled_state();
    state["seg"].as_array_mut().unwrap().retain(|s| s["id"] != 2);
    let fake = FakeWled::start("no-mouse-seg", state);
    fake.send(sleep_packet([[255, 0, 0], [0, 255, 0], [0, 0, 255]]));
    assert!(!fake.wled.sleep_path.exists());
    assert_eq!(fake.posts(), Vec::<Value>::new());
}

#[test]
fn sleep_with_wled_unreachable_does_nothing() {
    // a port that was free a moment ago, so nothing answers on it
    let port = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let wled = Wled { endpoint: format!("http://127.0.0.1:{}/json/state", port), sleep_path: sleep_path("unreachable") };
    handle_wled_packet(&wled, &String::from("test"), &sleep_packet([[255, 0, 0], [0, 255, 0], [0, 0, 255]]));
    assert!(!wled.sleep_path.exists());
    let _ = std::fs::remove_dir_all(wled.sleep_path.parent().unwrap());
}

#[test]
fn wake_when_awake_does_nothing() {
    let fake = FakeWled::start("wake-awake", wled_state());
    fake.send(packet(SLEEP, &[0]));
    assert_eq!(fake.posts(), Vec::<Value>::new());
}

// issue 5: the read thread hands wled packets to the wled thread and goes on, so a wled that never answers (each call
// waits out its 5s timeout) doesn't hold up the packets behind them
#[test]
fn read_path_doesnt_wait_for_wled() {
    // accepts connections (the os's backlog) but never answers
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let wled = Wled {
        endpoint: format!("http://{}/json/state", listener.local_addr().unwrap()),
        sleep_path: sleep_path("never-answers"),
    };
    let dir = wled.sleep_path.parent().unwrap().to_path_buf();
    let (sender, _) = start_wled(&String::from("test"), wled);
    let started = std::time::Instant::now();
    for _ in 0..3 {
        handle_packet(&sender, &String::from("test"), &packet(LAYER, &[6, 255, 0, 255]));
        handle_packet(&sender, &String::from("test"), &packet(MOUSE, &[1]));
    }
    assert!(started.elapsed() < Duration::from_millis(100), "took {:?}", started.elapsed());
    drop(listener);
    let _ = std::fs::remove_dir_all(dir);
}

// the wled thread makes the calls in the order the packets came, so a layer packet between a sleep and a wake is
// ignored, and it ends once the sender is dropped
#[test]
fn wled_thread_keeps_packet_order() {
    let fake = FakeWled::start("thread-order", wled_state());
    let wled = Wled { endpoint: fake.wled.endpoint.clone(), sleep_path: fake.wled.sleep_path.clone() };
    let (sender, thread) = start_wled(&String::from("test"), wled);
    let sleep = sleep_packet([[255, 0, 0], [0, 255, 0], [0, 0, 255]]);
    for data in [sleep, packet(LAYER, &[6, 255, 0, 255]), packet(SLEEP, &[0]), packet(LAYER, &[6, 1, 2, 3])] {
        handle_packet(&sender, &String::from("test"), &data);
    }
    drop(sender);
    thread.join().unwrap();
    let posts = fake.posts();
    // sleep, wake (mouse off at once, then the rest), then the last layer colour; the one sent while asleep is ignored
    assert_eq!(posts.len(), 4);
    assert_eq!(posts[3], json!({ "tt": 0, "seg": [{ "id": 1, "col": [[1, 2, 3]], "fx": 0 }] }));
    assert!(!fake.wled.sleep_path.exists());
}

#[test]
fn meeting_state_sets_only_the_meeting_segments() {
    let fake = FakeWled::start("meeting", wled_state());
    let client = Client::new();
    // mic muted, camera on; then no meeting
    assert!(make_wled_meeting_call(&fake.wled, &client, [1, 2], MeetingLook::Solid, 0));
    assert!(make_wled_meeting_call(&fake.wled, &client, [0, 0], MeetingLook::Solid, 0));
    let seg = |id, rgb: [u8; 3], bri| json!({ "id": id, "on": true, "bri": bri, "fx": 0, "col": [rgb] });
    assert_eq!(
        fake.posts(),
        vec![
            json!({ "tt": 0, "seg": [seg(4, [255, 0, 0], 255), seg(0, [0, 255, 0], 255)] }),
            json!({ "tt": 0, "seg": [seg(4, [255, 255, 255], 63), seg(0, [255, 255, 255], 63)] }),
        ]
    );
    let before = wled_state();
    for id in [1, 2, 3, 5] {
        assert_eq!(fake.seg(id), *seg_by_id(&before, id));
    }
}

#[test]
fn meeting_glitter_twinkles_white_over_the_state_colours() {
    let fake = FakeWled::start("meeting-glitter", wled_state());
    assert!(make_wled_meeting_call(&fake.wled, &Client::new(), [2, 0], MeetingLook::Glitter, 8));
    let seg = |id, rgb: [u8; 3], bri| {
        json!({ "id": id, "on": true, "bri": bri, "fx": 103, "ix": 96, "col": [rgb, [0, 0, 0], [255, 255, 255]] })
    };
    assert_eq!(fake.posts(), vec![json!({ "tt": 8, "seg": [seg(4, [0, 255, 0], 255), seg(0, [255, 255, 255], 63)] })]);
}

#[test]
fn meeting_state_waits_while_asleep_and_the_wake_keeps_it() {
    let fake = FakeWled::start("meeting-sleep", wled_state());
    let client = Client::new();
    assert!(make_wled_meeting_call(&fake.wled, &client, [2, 2], MeetingLook::Solid, 0));
    let live = fake.seg(4);
    fake.send(sleep_packet([[255, 0, 0], [0, 255, 0], [0, 0, 255]]));
    let posts = fake.posts().len();
    // asleep: nothing posted, so the sparkle stays, and the caller is told to hold it
    assert!(!make_wled_meeting_call(&fake.wled, &client, [1, 1], MeetingLook::Solid, 0));
    assert_eq!(fake.posts().len(), posts);
    // the wake puts back the meeting segments as they were before the sleep
    fake.send(packet(SLEEP, &[0]));
    assert_eq!(fake.seg(4), live);
}

#[test]
fn meeting_check_spots_a_lost_state_and_skips_a_sleep() {
    let fake = FakeWled::start("meeting-check", wled_state());
    let client = Client::new();
    assert!(make_wled_meeting_call(&fake.wled, &client, [1, 2], MeetingLook::Solid, 0));
    assert_eq!(wled_meeting_segments_match(&fake.wled, &client, [1, 2]), Some(true));
    assert_eq!(wled_meeting_segments_match(&fake.wled, &client, [2, 2]), Some(false));
    // an rgbw strip reports a fourth (white) value, which isn't ours
    fake.state.lock().unwrap()["seg"][4]["col"][0] = json!([255, 0, 0, 0]);
    assert_eq!(wled_meeting_segments_match(&fake.wled, &client, [1, 2]), Some(true));
    // wled rebooted mid-call: its boot preset has the segments back on the idle white
    *fake.state.lock().unwrap() = wled_state();
    assert_eq!(wled_meeting_segments_match(&fake.wled, &client, [1, 2]), Some(false));
    // a missing segment can't match
    fake.state.lock().unwrap()["seg"].as_array_mut().unwrap().retain(|s| s["id"] != 4);
    assert_eq!(wled_meeting_segments_match(&fake.wled, &client, [0, 0]), Some(false));
    // asleep, the sparkle owns the segments, so nothing is checked
    *fake.state.lock().unwrap() = wled_state();
    fake.send(sleep_packet([[255, 0, 0], [0, 255, 0], [0, 0, 255]]));
    assert_eq!(wled_meeting_segments_match(&fake.wled, &client, [1, 2]), None);
}

#[test]
fn meeting_check_with_wled_unreachable_is_none() {
    let fake = FakeWled::start("meeting-check-down", wled_state());
    let wled = Wled { endpoint: String::from("http://127.0.0.1:9/json/state"), sleep_path: fake.wled.sleep_path.clone() };
    assert_eq!(wled_meeting_segments_match(&wled, &Client::new(), [0, 0]), None);
}

// a wled reboot (its uptime going back) posts the keyboard's last layer colour and the mouse and dragscroll segments that
// were on, once; a check with wled still up posts nothing
#[test]
fn wled_reboot_posts_the_keyboards_state_again() {
    let fake = FakeWled::start("reboot", wled_state());
    let (client, name) = (Client::new(), String::from("test"));
    let mut replay = WledReplay::default();
    for data in [packet(LAYER, &[6, 255, 0, 255]), packet(MOUSE, &[2]), packet(DRAGSCROLL, &[1])] {
        replay.remember(&data);
        fake.send(data);
    }
    replay.check(&fake.wled, &client, &name);
    replay.check(&fake.wled, &client, &name);
    assert_eq!(fake.posts().len(), 3);
    // the boot preset: layer segment on its fixed colour, mouse and dragscroll off
    *fake.state.lock().unwrap() = wled_state();
    *fake.uptime.lock().unwrap() = 3;
    replay.check(&fake.wled, &client, &name);
    assert_eq!(fake.posts().len(), 6);
    assert_eq!(fake.seg(1)["col"][0], json!([255, 0, 255]));
    assert_eq!((fake.seg(2)["on"].clone(), fake.seg(2)["fx"].clone()), (json!(true), json!(WLED_FX_FADE)));
    assert_eq!((fake.seg(5)["on"].clone(), fake.seg(5)["fx"].clone()), (json!(true), json!(WLED_FX_FADE)));
    replay.check(&fake.wled, &client, &name);
    assert_eq!(fake.posts().len(), 6);
}

// segments the keyboard last turned off aren't posted: the boot preset has them off already
#[test]
fn wled_reboot_leaves_off_segments_alone() {
    let fake = FakeWled::start("reboot-off", wled_state());
    let (client, name) = (Client::new(), String::from("test"));
    let mut replay = WledReplay::default();
    for data in [packet(LAYER, &[6, 1, 2, 3]), packet(MOUSE, &[0, 0, 0]), packet(DRAGSCROLL, &[0])] {
        replay.remember(&data);
    }
    replay.check(&fake.wled, &client, &name);
    *fake.uptime.lock().unwrap() = 3;
    replay.check(&fake.wled, &client, &name);
    assert_eq!(fake.posts(), vec![json!({ "tt": 0, "seg": [{ "id": 1, "col": [[1, 2, 3]], "fx": 0 }] })]);
}

// a reboot while asleep runs the sparkle again and keeps the awake state saved before it, so the wake still puts it back
#[test]
fn wled_reboot_while_asleep_sparkles_again() {
    let fake = FakeWled::start("reboot-asleep", wled_state());
    let (client, name) = (Client::new(), String::from("test"));
    let mut replay = WledReplay::default();
    for data in [packet(LAYER, &[6, 255, 0, 255]), sleep_packet([[255, 0, 0], [0, 255, 0], [0, 0, 255]])] {
        replay.remember(&data);
        fake.send(data);
    }
    let saved = std::fs::read(&fake.wled.sleep_path).unwrap();
    replay.check(&fake.wled, &client, &name);
    *fake.state.lock().unwrap() = wled_state();
    *fake.uptime.lock().unwrap() = 3;
    replay.check(&fake.wled, &client, &name);
    let posts = fake.posts();
    assert_eq!(posts.len(), 3);
    assert_eq!(posts[2], posts[1]);
    assert_eq!(fake.seg(0)["fx"], json!(WLED_FX_TWINKLEFOX));
    assert_eq!(std::fs::read(&fake.wled.sleep_path).unwrap(), saved);
}

// unreachable wled (rebooting) changes nothing; it coming back with a lower uptime is the reboot. no packet yet (the
// foot pedals) means no read at all
#[test]
fn wled_reboot_check_rides_out_an_outage() {
    let fake = FakeWled::start("reboot-outage", wled_state());
    let (client, name) = (Client::new(), String::from("test"));
    let down = Wled { endpoint: String::from("http://127.0.0.1:9/json/state"), sleep_path: fake.wled.sleep_path.clone() };
    let mut replay = WledReplay::default();
    replay.check(&fake.wled, &client, &name);
    assert!(replay.uptime.is_none());
    replay.remember(&packet(LAYER, &[6, 1, 2, 3]));
    replay.check(&fake.wled, &client, &name);
    replay.check(&down, &client, &name);
    assert_eq!(replay.uptime.map(|(u, _)| u), Some(1000));
    *fake.uptime.lock().unwrap() = 5;
    replay.check(&fake.wled, &client, &name);
    assert_eq!(fake.posts(), vec![json!({ "tt": 0, "seg": [{ "id": 1, "col": [[1, 2, 3]], "fx": 0 }] })]);
}

// _PALETTE: the keyboard's sparkle palette, saved for the menu-bar app; written only when it changes
#[test]
fn palette_packet_saves_the_palette_once() {
    let path = sleep_path("palette").with_file_name("keyboard-palette.json");
    let name = String::from("test");
    let blues = packet(PALETTE_TYPE, &[5, 0, 0, 34, 255, 0, 0, 255, 34, 68, 255]);
    save_keyboard_palette(&path, &name, &blues);
    let saved: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    assert_eq!(saved, json!({ "palette": 5, "name": "blues", "rainbow": false, "colours": ["#0022ff", "#0000ff", "#2244ff"] }));

    // the same palette again leaves the file alone
    let modified = std::fs::metadata(&path).unwrap().modified().unwrap();
    std::thread::sleep(Duration::from_millis(20));
    save_keyboard_palette(&path, &name, &blues);
    assert_eq!(std::fs::metadata(&path).unwrap().modified().unwrap(), modified);

    let rainbow = packet(PALETTE_TYPE, &[0, 1, 255, 0, 0, 0, 255, 0, 0, 0, 255]);
    save_keyboard_palette(&path, &name, &rainbow);
    let saved: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    assert_eq!(saved["name"], "rainbow");
    assert_eq!(saved["rainbow"], true);
    let _ = std::fs::remove_dir_all(path.parent().unwrap());
}

// _FIRMWARE FW_FLASH_OTHER: the keyboard flashing its other half (issue 32). progress holds this device's writes and is
// saved for the app; the final packet ends the hold
#[test]
fn flash_other_progress_holds_writes_until_the_end() {
    let path = sleep_path("flash-other").with_file_name("flash-other-status.json");
    let name = String::from("flash-test");
    let mut progress = [0u8; 32];
    progress[2] = crate::firmware::FIRMWARE_TYPE;
    progress[3] = FLASH_OTHER;
    progress[6] = 0xFF;
    progress[7] = 6;
    progress[8..12].copy_from_slice(&4096u32.to_be_bytes());
    progress[12..16].copy_from_slice(&185500u32.to_be_bytes());
    progress[20..24].copy_from_slice(&9000u32.to_be_bytes());
    assert!(!flash_hold_active(&name));
    flash_other_progress(&path, &name, &progress);
    assert!(flash_hold_active(&name));
    assert!(!flash_hold_active("another device"));
    let saved: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    assert_eq!(saved["state"], "running");
    assert_eq!(saved["step_name"], "writing");
    assert_eq!(saved["done"], 4096);
    assert_eq!(saved["total"], 185500);
    assert_eq!(saved["error"], Value::Null);

    let mut failed = progress;
    failed[6] = 17;
    failed[7] = 5;
    flash_other_progress(&path, &name, &failed);
    assert!(!flash_hold_active(&name));
    let saved: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    assert_eq!(saved["state"], "failed");
    assert_eq!(saved["error"], "an erase failed");
}

// step 10 (firmware 5.37.0): what the other half sent while the master synced, logged in one line (the firmware's
// issue 42). Only the formatter: the packet also takes the one flash hold, which the test above checks
#[test]
fn flash_sync_capture_reads_the_bytes_heard() {
    let mut c = [0u8; 32];
    c[2] = crate::firmware::FIRMWARE_TYPE;
    c[3] = FLASH_OTHER;
    c[6] = 0xFF;
    c[7] = FLASH_SYNC_CAPTURE;
    c[8] = 1;
    c[10..12].copy_from_slice(&50u16.to_be_bytes());
    c[12..14].copy_from_slice(&3000u16.to_be_bytes());
    c[14..16].copy_from_slice(&240u16.to_be_bytes());
    c[16] = 5;
    for (i, (byte, ms)) in [(0xFEu8, 0u16), (0xFE, 12), (0xF3, 24), (0xFE, 36), (0xF3, 2990)].iter().enumerate() {
        c[17 + 3 * i] = *byte;
        c[18 + 3 * i..20 + 3 * i].copy_from_slice(&ms.to_be_bytes());
    }
    assert_eq!(
        flash_sync_capture(&c),
        "sync capture: rpc taken, first 0x7f 50 ms after it, synced none after 3000 ms, 240 byte(s) heard: \
         0xfe at 0 ms, 0xfe at 12 ms, 0xf3 at 24 ms, 0xfe at 36 ms, 0xf3 at 2990 ms (the first 4 and the last)"
    );

    let mut quiet = [0u8; 32];
    quiet[7] = FLASH_SYNC_CAPTURE;
    quiet[9] = 0x79;
    quiet[12..14].copy_from_slice(&640u16.to_be_bytes());
    quiet[14..16].copy_from_slice(&1u16.to_be_bytes());
    quiet[16] = 1;
    quiet[17] = 0x79;
    quiet[18..20].copy_from_slice(&640u16.to_be_bytes());
    assert_eq!(
        flash_sync_capture(&quiet),
        "sync capture: rpc not taken, first 0x7f 0 ms after it, synced ack after 640 ms, 1 byte(s) heard: 0x79 at 640 ms"
    );
}

#[test]
fn flash_run_stripes_move() {
    // chase 2 (fx 37): 4 leds yellow, 4 black (ix 48: 1 + 48 / 16), one led on every 80 ms (sx 225: 50 + 255 - 225)
    let seg = json!({ "on": true, "bri": 255, "fx": 37, "sx": 225, "ix": 48, "pal": 0, "col": [[255, 170, 0], [0, 0, 0]] });
    let with = |id: u8| {
        let mut s = seg.clone();
        s["id"] = json!(id);
        s
    };
    assert_eq!(wled_flash_payload(5), json!({ "tt": 5, "seg": [with(4), with(0)] }));
}
