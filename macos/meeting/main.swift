// qmk-meeting: finds the live Zoom, Teams, Slack huddle or Google Meet call, reads its mic and camera state, and
// toggles them without focusing the app. The host (src/providers/meeting.rs) runs it and talks over lines:
//   stdin:  "mic" | "cam"                     toggle the live meeting's mic or camera
//   stdout: "state <app> <mic> <cam>"         on a change and after each toggle; app 0 none, 1 zoom, 2 teams, 3 slack,
//                                             4 meet; mic/cam 0 unknown, 1 off (muted), 2 live
//           "log <text>"                      for the host's log
// `qmk-meeting dump zoom|teams|slack|meet` prints every control it can see in that app's call instead, to fix the
// matchers below from a real call. Design and per-app methods: the firmware's meeting-controls.md.
//
// The tray app launches the host, which launches this, so macOS treats the tray app as responsible: this gets its
// Accessibility and Chrome Automation permissions.

import AppKit
import ApplicationServices

let missesAllowed = 1      // polls a meeting may go unseen before it counts as over: Meet redraws its buttons after a toggle
let pollInterval = 1.0     // s between looks at the running meeting apps
let searchInterval = 3.0   // s between full control searches of one app while none is cached
let afterToggle = 0.15     // s after a toggle before reading the state again, so the keyboard's led catches up
let holdPredicted = 2.0    // s a toggle's expected state is shown while the app still reads the old one (Zoom's menu
                           // and Slack's buttons can take over a second to change); then the app's own state wins
let axTimeout: Float = 0.5 // s an unresponsive app may hold up one Accessibility call
let chromeTimeout = 3.0    // s a Meet script may take before its osascript is killed, so a stuck Chrome costs one poll
let searchBudget = 6000    // Accessibility nodes one search may visit, so a huge window can't stall the poll

enum AppID: Int { case none = 0, zoom, teams, slack, meet }
enum Level: Int { case unknown = 0, off, live }

struct Meeting: Equatable {
    var app: AppID
    var mic: Level
    var cam: Level
}

func emit(_ line: String) {
    FileHandle.standardOutput.write((line + "\n").data(using: .utf8)!)
}

func log(_ text: String) { emit("log " + text) }

// MARK: - Accessibility

func axAttr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success ? value : nil
}

func axString(_ el: AXUIElement, _ name: String) -> String {
    return axAttr(el, name) as? String ?? ""
}

func axChildren(_ el: AXUIElement, _ name: String = kAXChildrenAttribute) -> [AXUIElement] {
    return axAttr(el, name) as? [AXUIElement] ?? []
}

/// A control's words: its title, description and help, lowercased. Web content mostly names buttons in the description.
func axLabel(_ el: AXUIElement) -> String {
    return [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute]
        .map { axString(el, $0) }
        .filter { !$0.isEmpty }
        .joined(separator: " | ")
        .lowercased()
}

func appElement(_ pid: pid_t) -> AXUIElement {
    let el = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(el, axTimeout)
    return el
}

/// Depth-first search of an element's subtree for the controls `match` accepts, visiting at most `budget` nodes.
func axSearch(_ root: AXUIElement, budget: inout Int, _ match: (AXUIElement, String) -> Bool) -> [AXUIElement] {
    var found: [AXUIElement] = []
    var stack = [root]
    while let el = stack.popLast(), budget > 0 {
        budget -= 1
        let role = axString(el, kAXRoleAttribute)
        if role == kAXButtonRole || role == kAXCheckBoxRole || role == "AXToggle" || role == kAXMenuItemRole {
            if match(el, axLabel(el)) { found.append(el) }
            continue
        }
        if role == kAXStaticTextRole || role == kAXImageRole { continue }
        stack.append(contentsOf: axChildren(el).reversed())
    }
    return found
}

func matches(_ text: String, _ pattern: String) -> Bool {
    return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
}

// Labels are worded as the control's action, so "mute mic" means the mic is live now. Only whole phrases count, so
// Slack's "Mute channel" or "Start a video huddle" don't look like a call. Unchecked against live calls: phase 3
// of meeting-controls.md fixes these from `qmk-meeting dump`.
let mic = #"(mic|microphone|audio)"#
let cam = #"(camera|video)"#

func micLevel(_ label: String) -> Level? {
    if matches(label, #"\bunmute (my |your )?"# + mic) || matches(label, #"\bturn on (my |your )?"# + mic)
        || matches(label, #"\bturn "# + mic + #" on\b"#) { return .off }
    if matches(label, #"\bmute (my |your )?"# + mic) || matches(label, #"\bturn off (my |your )?"# + mic)
        || matches(label, #"\bturn "# + mic + #" off\b"#) { return .live }
    return nil
}

func camLevel(_ label: String) -> Level? {
    if matches(label, #"\bstart (my |your )?video\b"#) || matches(label, #"\bturn on (my |your )?"# + cam)
        || matches(label, #"\bturn "# + cam + #" on\b"#) { return .off }
    if matches(label, #"\bstop (my |your )?video\b"#) || matches(label, #"\bturn off (my |your )?"# + cam)
        || matches(label, #"\bturn "# + cam + #" off\b"#) { return .live }
    return nil
}

/// Sends a keyboard shortcut to an app by focusing it, then gives focus back. For when pressing the control failed.
func shortcut(_ app: NSRunningApplication, key: CGKeyCode, flags: CGEventFlags) {
    let previous = NSWorkspace.shared.frontmostApplication
    app.activate()
    for _ in 0..<30 where NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
        usleep(10_000)
    }
    let source = CGEventSource(stateID: .hidSystemState)
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
        event?.flags = flags
        event?.post(tap: .cghidEventTap)
    }
    usleep(50_000)
    if let previous, previous.processIdentifier != app.processIdentifier { previous.activate() }
}

// MARK: - Platforms

protocol Platform: AnyObject {
    var id: AppID { get }
    func read() -> Meeting?          // nil: no meeting in this app
    func toggle(camera: Bool) -> Bool // false: nothing was pressed or sent
    func dump()
}

func running(_ bundleID: String) -> NSRunningApplication? {
    return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
}

/// Zoom: its menu bar carries "Mute Audio" / "Unmute Audio" and "Start Video" / "Stop Video" during a meeting.
final class Zoom: Platform {
    let id = AppID.zoom
    let bundleID = "us.zoom.xos"

    private func items() -> [AXUIElement] {
        guard let app = running(bundleID), let bar = axAttr(appElement(app.processIdentifier), kAXMenuBarAttribute) else { return [] }
        var budget = searchBudget
        return axSearch(bar as! AXUIElement, budget: &budget) { _, label in
            matches(label, #"^(un)?mute audio"#) || matches(label, #"^(start|stop) video"#)
        }
    }

    func read() -> Meeting? {
        var meeting = Meeting(app: id, mic: .unknown, cam: .unknown)
        for item in items() {
            let label = axLabel(item)
            if matches(label, #"audio"#) { meeting.mic = micLevel(label) ?? .unknown } else { meeting.cam = camLevel(label) ?? .unknown }
        }
        return meeting.mic == .unknown && meeting.cam == .unknown ? nil : meeting
    }

    func toggle(camera: Bool) -> Bool {
        let item = items().first { matches(axLabel($0), camera ? "video" : "audio") }
        if let item, AXUIElementPerformAction(item, kAXPressAction as CFString) == .success { return true }
        log("zoom: menu press failed, using the shortcut")
        guard let app = running(bundleID) else { return false }
        shortcut(app, key: camera ? 0x09 : 0x00, flags: [.maskCommand, .maskShift]) // ⌘⇧V / ⌘⇧A
        return true
    }

    func dump() {
        guard let app = running(bundleID), let bar = axAttr(appElement(app.processIdentifier), kAXMenuBarAttribute) else {
            print("zoom isn't running"); return
        }
        var budget = searchBudget
        for item in axSearch(bar as! AXUIElement, budget: &budget, { _, _ in true }) { print("menu item: \(axLabel(item))") }
    }
}

/// Teams and Slack: web content in the app's windows, with mic and camera buttons named for their action. A found
/// button is kept until it goes away, so steady state is one read per button.
final class WebApp: Platform {
    let id: AppID
    let bundleID: String
    let manualAccessibility: Bool // Electron (Slack) hides its web content from Accessibility unless asked
    let micKey: (CGKeyCode, CGEventFlags)?
    let camKey: (CGKeyCode, CGEventFlags)?
    private var micEl: AXUIElement?
    private var camEl: AXUIElement?
    private var lastSearch = Date.distantPast
    private var enabledPid: pid_t = 0

    init(_ id: AppID, _ bundleID: String, manualAccessibility: Bool, micKey: (CGKeyCode, CGEventFlags)?, camKey: (CGKeyCode, CGEventFlags)?) {
        self.id = id
        self.bundleID = bundleID
        self.manualAccessibility = manualAccessibility
        self.micKey = micKey
        self.camKey = camKey
    }

    private func level(_ el: AXUIElement?, _ parse: (String) -> Level?) -> Level? {
        guard let el else { return nil }
        let label = axLabel(el)
        return label.isEmpty ? nil : parse(label) // empty: the button is gone (call ended, window closed)
    }

    // the app's windows, likeliest call window first
    private func windows(_ app: NSRunningApplication) -> [AXUIElement] {
        let el = appElement(app.processIdentifier)
        if manualAccessibility && enabledPid != app.processIdentifier {
            AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            enabledPid = app.processIdentifier
        }
        return axChildren(el, kAXWindowsAttribute).sorted { a, _ in
            matches(axString(a, kAXTitleAttribute), #"huddle|meeting|call"#)
        }
    }

    private func search(_ app: NSRunningApplication) {
        lastSearch = Date()
        let started = Date()
        var budget = searchBudget
        micEl = nil
        camEl = nil
        for window in windows(app) where micEl == nil || camEl == nil {
            for el in axSearch(window, budget: &budget, { _, label in micLevel(label) != nil || camLevel(label) != nil }) {
                let label = axLabel(el)
                if micEl == nil, micLevel(label) != nil { micEl = el } else if camEl == nil, camLevel(label) != nil { camEl = el }
            }
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        if micEl != nil || camEl != nil || ms > 500 {
            log("\(id): search found mic \(micEl != nil) cam \(camEl != nil), \(searchBudget - budget) nodes, \(ms) ms")
        }
    }

    func read() -> Meeting? {
        guard let app = running(bundleID) else { micEl = nil; camEl = nil; return nil }
        var micNow = level(micEl, micLevel)
        var camNow = level(camEl, camLevel)
        if micNow == nil && camNow == nil && Date().timeIntervalSince(lastSearch) >= searchInterval {
            search(app)
            micNow = level(micEl, micLevel)
            camNow = level(camEl, camLevel)
        }
        if micNow == nil { micEl = nil }
        if camNow == nil { camEl = nil }
        if micNow == nil && camNow == nil { return nil }
        return Meeting(app: id, mic: micNow ?? .unknown, cam: camNow ?? .unknown)
    }

    func toggle(camera: Bool) -> Bool {
        if let el = camera ? camEl : micEl, AXUIElementPerformAction(el, kAXPressAction as CFString) == .success { return true }
        guard let app = running(bundleID), let (key, flags) = camera ? camKey : micKey else {
            log("\(id): no \(camera ? "camera" : "mic") control found, and no shortcut to fall back on")
            return false
        }
        log("\(id): button press failed, using the shortcut")
        shortcut(app, key: key, flags: flags)
        return true
    }

    func dump() {
        guard let app = running(bundleID) else { print("\(id) isn't running"); return }
        var budget = searchBudget * 5
        for window in windows(app) {
            print("window: \(axString(window, kAXTitleAttribute))")
            for el in axSearch(window, budget: &budget, { _, _ in true }) {
                let value = axAttr(el, kAXValueAttribute).map { " value=\($0)" } ?? ""
                print("  \(axString(el, kAXRoleAttribute)): \(axLabel(el))\(value)")
            }
        }
        if budget <= 0 { print("(stopped after \(searchBudget * 5) nodes)") }
    }
}

/// Google Meet in Chrome: JavaScript in the call's tab through Chrome's Apple Events, which needs Chrome's View >
/// Developer > Allow JavaScript from Apple Events. The mic and camera buttons carry data-is-muted.
final class Meet: Platform {
    let id = AppID.meet
    private var warned = false

    private static let readJS = """
        (() => { if (!document.querySelector('[aria-label*="leave call" i]')) return '';
          let mic = 0, cam = 0;
          for (const b of document.querySelectorAll('[data-is-muted]')) {
            const l = (b.getAttribute('aria-label') || '').toLowerCase(), muted = b.getAttribute('data-is-muted') === 'true';
            if (l.includes('microphone')) mic = muted ? 1 : 2; else if (l.includes('camera')) cam = muted ? 1 : 2;
          }
          return mic + ',' + cam; })()
        """
    private static func toggleJS(_ word: String) -> String {
        return """
            (() => { for (const b of document.querySelectorAll('[data-is-muted]'))
              if ((b.getAttribute('aria-label') || '').toLowerCase().includes('\(word)')) { b.click(); return 'ok'; }
              return 'none'; })()
            """
    }
    private static let dumpJS = """
        [...document.querySelectorAll('button, [role=button]')].map(b =>
          (b.getAttribute('aria-label') || b.innerText || '').trim() + (b.hasAttribute('data-is-muted') ? ' data-is-muted=' + b.getAttribute('data-is-muted') : '')
        ).filter(s => s).join('\\n')
        """

    // through osascript, not NSAppleScript: a long-running NSAppleScript here took a minute or two (the Apple Event
    // timeout) to answer most requests while osascript, a fresh process each time, answered in under half a second.
    // a request that hangs anyway is killed after chromeTimeout. osascript's Chrome permission is the menu-bar app's,
    // as for the host's tab sensing (src/providers/app_sense/chrome_tab.rs)
    private func run(_ source: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        let out = Pipe(), err = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { warn("couldn't start osascript: \(error)"); return nil }
        // read while it runs, so a big result (dump) can't fill the pipe and stall it
        var output = Data()
        let reading = DispatchGroup()
        reading.enter()
        DispatchQueue.global().async { output = out.fileHandleForReading.readDataToEndOfFile(); reading.leave() }
        if exited.wait(timeout: .now() + chromeTimeout) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            exited.wait()
            reading.wait()
            warn("Chrome didn't answer within \(chromeTimeout) s")
            return nil
        }
        reading.wait()
        if process.terminationStatus != 0 {
            warn(String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            return nil
        }
        var text = String(decoding: output, as: UTF8.self)
        if text.hasSuffix("\n") { text.removeLast() }
        return text
    }

    // once until the next good read, so a Chrome that keeps failing doesn't fill the log
    private func warn(_ text: String) {
        if !warned {
            warned = true
            log("meet: \(text)")
        }
    }

    private func js(_ code: String) -> String? {
        guard running("com.google.Chrome") != nil else { return nil }
        let escaped = code.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        // the first tab on a meeting code (xxx-xxxx-xxx), in any window. every tab's url comes in one Apple Event: asking
        // each tab for its own took ~0.3 s with 17 tabs, most of each read
        return run("""
            tell application "Google Chrome"
              set urls to URL of every tab of every window
              repeat with w from 1 to count urls
                set tabURLs to item w of urls
                repeat with t from 1 to count tabURLs
                  set u to item t of tabURLs
                  if u starts with "https://meet.google.com/" and length of u ≥ 36 then return execute tab t of window w javascript "\(escaped)"
                end repeat
              end repeat
              return ""
            end tell
            """)
    }

    func read() -> Meeting? {
        guard let out = js(Meet.readJS), !out.isEmpty else { return nil }
        let parts = out.split(separator: ",").compactMap { Int($0) }
        guard parts.count == 2 else { return nil }
        warned = false
        return Meeting(app: id, mic: Level(rawValue: parts[0]) ?? .unknown, cam: Level(rawValue: parts[1]) ?? .unknown)
    }

    func toggle(camera: Bool) -> Bool {
        if js(Meet.toggleJS(camera ? "camera" : "microphone")) == "ok" { return true }
        log("meet: no \(camera ? "camera" : "mic") button found")
        return false
    }

    func dump() { print(js(Meet.dumpJS) ?? "no meet tab, or Chrome refused the script") }
}

// MARK: - Main

let platforms: [Platform] = [
    Zoom(),
    WebApp(.teams, "com.microsoft.teams2", manualAccessibility: false,
           micKey: (0x2E, [.maskCommand, .maskShift]), camKey: (0x1F, [.maskCommand, .maskShift])), // ⌘⇧M, ⌘⇧O
    WebApp(.slack, "com.tinyspeck.slackmacgap", manualAccessibility: true,
           micKey: (0x31, [.maskCommand, .maskShift]), camKey: nil), // ⌘⇧Space
    Meet(),
]

let args = CommandLine.arguments
if args.count == 3, args[1] == "dump" {
    let names: [String: AppID] = ["zoom": .zoom, "teams": .teams, "slack": .slack, "meet": .meet]
    guard let id = names[args[2]], let platform = platforms.first(where: { $0.id == id }) else {
        print("usage: qmk-meeting dump zoom|teams|slack|meet"); exit(2)
    }
    if !AXIsProcessTrusted() { print("note: Accessibility isn't granted to this process, so apps show nothing") }
    DispatchQueue.global().async { platform.dump(); exit(0) }
    dispatchMain()
}

let work = DispatchQueue(label: "meeting")
var current = Meeting(app: .none, mic: .unknown, cam: .unknown)
var firstSeen: [AppID: Date] = [:] // when each app's meeting was first found, so the newest wins
var lastSeen: [AppID: Meeting] = [:] // each app's meeting at its last good read, and the polls it's been missing since
var misses: [AppID: Int] = [:]
// the state a key's toggles should lead to, shown on its led from the press until the app shows it too; one per key
// (keyed by camera), so pressing the other key doesn't drop this one's
struct Hold {
    let app: AppID
    let level: Level
    let until: Date
    let presses: Int // presses since the hold began: with more than one in flight, the app's stale reading can equal the
                     // latest prediction (two presses return to the start), so only `until` ends the hold
}
var predicted: [Bool: Hold] = [:]

// on `work`: looks at every platform and reports the meeting the keys act on
func poll() {
    let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
    var meetings: [Meeting] = []
    for platform in platforms {
        if let meeting = platform.read() {
            meetings.append(meeting)
            if firstSeen[meeting.app] == nil { firstSeen[meeting.app] = Date() }
            lastSeen[meeting.app] = meeting
            misses[meeting.app] = 0
        } else if let last = lastSeen[platform.id], misses[platform.id, default: 0] < missesAllowed {
            meetings.append(last) // missing for a moment, as while Meet redraws after a toggle: keep it up
            misses[platform.id, default: 0] += 1
        } else {
            firstSeen[platform.id] = nil
            lastSeen[platform.id] = nil
        }
    }
    let focused: [AppID: Bool] = [.zoom: front == "us.zoom.xos", .teams: front == "com.microsoft.teams2",
                                  .slack: front == "com.tinyspeck.slackmacgap", .meet: front == "com.google.Chrome"]
    let chosen = meetings.first { focused[$0.app] == true }
        ?? meetings.max { (firstSeen[$0.app] ?? .distantPast) < (firstSeen[$1.app] ?? .distantPast) }
        ?? Meeting(app: .none, mic: .unknown, cam: .unknown)
    var shown = chosen
    for (camera, p) in predicted {
        let read = camera ? chosen.cam : chosen.mic
        if p.app != chosen.app || (read == p.level && p.presses == 1) || Date() >= p.until {
            predicted[camera] = nil // the app caught up, or never did (the press didn't take): show what it says
        } else if camera {
            shown.cam = p.level
        } else {
            shown.mic = p.level
        }
    }
    show(shown)
}

func show(_ meeting: Meeting) {
    guard meeting != current else { return }
    current = meeting
    emit("state \(meeting.app.rawValue) \(meeting.mic.rawValue) \(meeting.cam.rawValue)")
}

let trustedAtStart = AXIsProcessTrusted()
if !trustedAtStart {
    log("Accessibility isn't granted to QMK HID Host, so only Meet can be found")
}
emit("state 0 0 0")

// the host's toggles; stdin closing means the host has gone
Thread {
    while let line = readLine() {
        let camera = line == "cam"
        guard camera || line == "mic" else { continue }
        work.async {
            guard let platform = platforms.first(where: { $0.id == current.app }) else {
                log("toggle \(line): no meeting")
                return
            }
            // the led changes on the press, not when the app gets round to showing it
            let before = current
            let level = camera ? before.cam : before.mic
            if level != .unknown {
                let next: Level = level == .live ? .off : .live
                let held = predicted[camera].map { $0.app == before.app && Date() < $0.until } ?? false
                let presses = held ? predicted[camera]!.presses + 1 : 1
                predicted[camera] = Hold(app: before.app, level: next, until: Date() + holdPredicted, presses: presses)
                var expected = before
                if camera { expected.cam = next } else { expected.mic = next }
                show(expected)
            }
            if !platform.toggle(camera: camera) {
                predicted[camera] = nil
                show(before)
            }
            work.asyncAfter(deadline: .now() + afterToggle) { poll() }
        }
    }
    exit(0)
}.start()

let timer = DispatchSource.makeTimerSource(queue: work)
timer.schedule(deadline: .now(), repeating: pollInterval)
timer.setEventHandler {
    // granted while running (install.sh asks after each install): start again to use it, as Accessibility calls can
    // still fail for a while in a process that started without it; the host restarts this
    if !trustedAtStart, AXIsProcessTrusted() {
        log("Accessibility granted, restarting to use it")
        exit(0)
    }
    poll()
}
timer.resume()
dispatchMain()
