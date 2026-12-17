import AppKit

// App profiles as the editor sees them: profiles.json next to the host's config, the keyboard's slots, colours, and
// turning macOS shortcuts into QMK keycode names. The host (src/profiles) is what reads the file; its format is in the
// firmware's app-profiles.md ("Formats (phase 0)").

struct Slot {
    let name: String      // as in profiles.json
    let title: String     // shown in the editor
    let base: String      // what the control does without a profile; "" for a key: the bottom layer's, from layers.json
    let encoder: Bool     // encoders take ccw and cw, a colour for each (ccwLed, cwLed) and their own (led); keys take keycode and led
    var pedal = false     // a foot pedal (arcpedals_mk2): plain QMK keycodes only, since the keyboard's own are its own
    var layoutIndex: Int? = nil // a key's place in the keymap's LAYOUT, for the board and layers.json
    var led = true        // the firmware shows a profile's colour on it (5.10.0 for the keys and thumbs): all but the paddles and dpad presses
}

/// Every control a profile can set (app-profiles.md, "Formats"): every key, by its place in the keymap's LAYOUT, the
/// dpads, the encoders and the pedals. The host's names are the same (`key_slot` and `ENCODERS` in src/profiles/mod.rs).
let editorSlots: [Slot] = {
    var slots: [Slot] = []
    func side(_ left: Bool) -> String { left ? "Left" : "Right" }
    // the keywell: L_R1_C1..R_R4_C6, rows top to bottom, columns left to right across the board
    for row in 1...4 {
        for col in 1...12 {
            let left = col <= 6
            let c = left ? col : col - 6
            slots.append(Slot(name: "\(left ? "L" : "R")_R\(row)_C\(c)", title: "\(side(left)) row \(row), column \(c)", base: "",
                              encoder: false, layoutIndex: (row - 1) * 12 + col - 1))
        }
    }
    for (left, first) in [(true, 48), (false, 53)] {
        for n in 1...5 {
            slots.append(Slot(name: "\(left ? "L" : "R")_THUMB_\(n)", title: "\(side(left)) thumb \(n)", base: "", encoder: false,
                              layoutIndex: first + n - 1))
        }
    }
    for (left, first) in [(true, 58), (false, 61)] {
        for n in 1...3 {
            slots.append(Slot(name: "\(left ? "L" : "R")_PADDLE_\(n)", title: "\(side(left)) paddle \(n)", base: "", encoder: false,
                              layoutIndex: first + n - 1, led: false))
        }
    }
    // the dpads, in LAYOUT's order (up, right, down, left, press); the left's bases as the first editor described them
    let leftBases = ["Superwhisper", "Esc", "oneshot shift", "Spotlight", "nothing"]
    for (left, first) in [(true, 64), (false, 69)] {
        for (i, direction) in ["up", "right", "down", "left", "press"].enumerated() {
            slots.append(Slot(name: "\(left ? "L" : "R")_DPAD_\(direction.uppercased())", title: "\(side(left)) dpad \(direction)",
                              base: left ? leftBases[i] : "", encoder: false, layoutIndex: first + i, led: direction != "press"))
        }
    }
    slots += [
        Slot(name: "L_TOP_LOWER", title: "Left top encoder, lower", base: "app switcher", encoder: true),
        Slot(name: "L_TOP_UPPER", title: "Left top encoder, upper", base: "previous / next track", encoder: true),
        Slot(name: "L_RING", title: "Left ring", base: "volume", encoder: true),
        Slot(name: "R_TOP_LOWER", title: "Right top encoder, lower", base: "Chrome tabs", encoder: true),
        Slot(name: "R_TOP_UPPER", title: "Right top encoder, upper", base: "page down / up", encoder: true),
        Slot(name: "R_RING", title: "Right ring", base: "app switcher", encoder: true),
        // the pedals' base layer (_QWERTY's pedal cells in the mk22's layers.json, arcpedals_mk2 1.3.0); host's PEDAL_SLOTS in src/profiles/mod.rs
        Slot(name: "PEDAL_L_LEFT", title: "Left foot, left", base: "left click", encoder: false, pedal: true),
        Slot(name: "PEDAL_L_TOE", title: "Left foot, toe", base: "scroll down", encoder: false, pedal: true),
        Slot(name: "PEDAL_L_BALL", title: "Left foot, ball", base: "hold MGMT", encoder: false, pedal: true),
        Slot(name: "PEDAL_L_RIGHT", title: "Left foot, right", base: "scroll right", encoder: false, pedal: true),
        Slot(name: "PEDAL_R_LEFT", title: "Right foot, left", base: "scroll left", encoder: false, pedal: true),
        Slot(name: "PEDAL_R_TOE", title: "Right foot, toe", base: "scroll up", encoder: false, pedal: true),
        Slot(name: "PEDAL_R_BALL", title: "Right foot, ball", base: "hold MGMT", encoder: false, pedal: true),
        Slot(name: "PEDAL_R_RIGHT", title: "Right foot, right", base: "middle click", encoder: false, pedal: true),
    ]
    return slots
}()

/// The slot a key in the keymap's LAYOUT is, by its index there.
let slotForLayoutIndex: [Int: String] = Dictionary(uniqueKeysWithValues: editorSlots.compactMap { s in s.layoutIndex.map { ($0, s.name) } })

/// What a pedal can do besides a shortcut: mouse keys, and modifiers held while the pedal is down.
let pedalKeycodes: [(String, String)] = [
    ("Left click", "MS_BTN1"), ("Right click", "MS_BTN2"), ("Middle click", "MS_BTN3"),
    ("Scroll up", "MS_WHLU"), ("Scroll down", "MS_WHLD"), ("Scroll left", "MS_WHLL"), ("Scroll right", "MS_WHLR"),
    ("Hold ⌘", "KC_LGUI"), ("Hold ⌥", "KC_LALT"), ("Hold ⌃", "KC_LCTL"), ("Hold ⇧", "KC_LSFT"),
    ("Nothing", "KC_NO"),
]

/// QMK's colour names (quantum/color.h), as the host knows them, alphabetical so the popups are easy to scan.
let colourNames = [
    "AZURE", "BLUE", "CHARTREUSE", "CORAL", "CYAN", "GOLD", "GOLDENROD", "GREEN", "MAGENTA", "ORANGE", "PINK",
    "PURPLE", "RED", "SPRINGGREEN", "TEAL", "TURQUOISE", "WHITE", "YELLOW",
]

/// What was picked to customize: an app, and the active tab's site when it's a browser.
struct Target {
    let name: String
    let bundleId: String?
    let pid: pid_t
    var domain: String?
}

// MARK: - Keycodes

/// A shortcut as a QMK keycode expression, e.g. LGUI(LSFT(KC_P)), plus how macOS would show it.
struct Keystroke: Equatable, Codable {
    let keycode: String
    let display: String
}

struct Modifiers: OptionSet {
    let rawValue: Int
    static let control = Modifiers(rawValue: 1)
    static let option = Modifiers(rawValue: 2)
    static let shift = Modifiers(rawValue: 4)
    static let command = Modifiers(rawValue: 8)

    init(rawValue: Int) { self.rawValue = rawValue }

    init(_ flags: NSEvent.ModifierFlags) {
        var m: Modifiers = []
        if flags.contains(.control) { m.insert(.control) }
        if flags.contains(.option) { m.insert(.option) }
        if flags.contains(.shift) { m.insert(.shift) }
        if flags.contains(.command) { m.insert(.command) }
        self = m
    }

    var symbols: String {
        (contains(.control) ? "⌃" : "") + (contains(.option) ? "⌥" : "") + (contains(.shift) ? "⇧" : "")
            + (contains(.command) ? "⌘" : "")
    }

    /// Wraps a basic keycode in QMK's modifier functions.
    func wrap(_ keycode: String) -> String {
        var expr = keycode
        if contains(.shift) { expr = "LSFT(\(expr))" }
        if contains(.option) { expr = "LALT(\(expr))" }
        if contains(.control) { expr = "LCTL(\(expr))" }
        if contains(.command) { expr = "LGUI(\(expr))" }
        return expr
    }
}

/// QMK sends key positions, and this keyboard is used with a US layout, so a character maps to the US key for it.
private let characterKeys: [Character: String] = {
    var map: [Character: String] = [:]
    for c in "abcdefghijklmnopqrstuvwxyz" { map[c] = "KC_\(c.uppercased())" }
    for (i, c) in "1234567890".enumerated() { map[c] = "KC_\(i == 9 ? 0 : i + 1)" }
    let symbols: [(Character, String)] = [
        ("-", "KC_MINUS"), ("=", "KC_EQUAL"), ("[", "KC_LBRC"), ("]", "KC_RBRC"), ("\\", "KC_BSLS"), (";", "KC_SCLN"),
        ("'", "KC_QUOT"), (",", "KC_COMM"), (".", "KC_DOT"), ("/", "KC_SLSH"), ("`", "KC_GRV"), (" ", "KC_SPACE"),
        // shifted symbols: menus show these for shortcuts like ⌘+ or ⌘?
        ("+", "KC_PLUS"), ("_", "KC_UNDS"), ("{", "KC_LCBR"), ("}", "KC_RCBR"), ("|", "KC_PIPE"), (":", "KC_COLN"),
        ("\"", "KC_DQUO"), ("<", "KC_LABK"), (">", "KC_RABK"), ("?", "KC_QUES"), ("~", "KC_TILD"), ("!", "KC_EXLM"),
        ("@", "KC_AT"), ("#", "KC_HASH"), ("$", "KC_DLR"), ("%", "KC_PERC"), ("^", "KC_CIRC"), ("&", "KC_AMPR"),
        ("*", "KC_ASTR"), ("(", "KC_LPRN"), (")", "KC_RPRN"),
    ]
    for (c, k) in symbols { map[c] = k }
    return map
}()

/// macOS virtual key codes (Carbon's kVK_*) for keys that aren't characters, with how menus show them.
private let virtualKeys: [Int: (String, String)] = [
    0x24: ("KC_ENTER", "↩"), 0x30: ("KC_TAB", "⇥"), 0x31: ("KC_SPACE", "Space"), 0x33: ("KC_BSPC", "⌫"),
    0x35: ("KC_ESC", "⎋"), 0x75: ("KC_DEL", "⌦"), 0x73: ("KC_HOME", "↖"), 0x77: ("KC_END", "↘"),
    0x74: ("KC_PGUP", "⇞"), 0x79: ("KC_PGDN", "⇟"), 0x7B: ("KC_LEFT", "←"), 0x7C: ("KC_RIGHT", "→"),
    0x7D: ("KC_DOWN", "↓"), 0x7E: ("KC_UP", "↑"),
    0x7A: ("KC_F1", "F1"), 0x78: ("KC_F2", "F2"), 0x63: ("KC_F3", "F3"), 0x76: ("KC_F4", "F4"), 0x60: ("KC_F5", "F5"),
    0x61: ("KC_F6", "F6"), 0x62: ("KC_F7", "F7"), 0x64: ("KC_F8", "F8"), 0x65: ("KC_F9", "F9"), 0x6D: ("KC_F10", "F10"),
    0x67: ("KC_F11", "F11"), 0x6F: ("KC_F12", "F12"),
    0x69: ("KC_F13", "F13"), 0x6B: ("KC_F14", "F14"), 0x71: ("KC_F15", "F15"), 0x6A: ("KC_F16", "F16"),
    0x40: ("KC_F17", "F17"), 0x4F: ("KC_F18", "F18"), 0x50: ("KC_F19", "F19"), 0x5A: ("KC_F20", "F20"),
    // the keypad, as a full-size keyboard's (recording from another keyboard)
    0x52: ("KC_P0", "keypad 0"), 0x53: ("KC_P1", "keypad 1"), 0x54: ("KC_P2", "keypad 2"), 0x55: ("KC_P3", "keypad 3"),
    0x56: ("KC_P4", "keypad 4"), 0x57: ("KC_P5", "keypad 5"), 0x58: ("KC_P6", "keypad 6"), 0x59: ("KC_P7", "keypad 7"),
    0x5B: ("KC_P8", "keypad 8"), 0x5C: ("KC_P9", "keypad 9"), 0x41: ("KC_PDOT", "keypad ."), 0x43: ("KC_PAST", "keypad *"),
    0x45: ("KC_PPLS", "keypad +"), 0x4B: ("KC_PSLS", "keypad /"), 0x4E: ("KC_PMNS", "keypad −"),
    0x4C: ("KC_PENT", "keypad ↩"), 0x51: ("KC_PEQL", "keypad ="), 0x47: ("KC_NUM", "keypad clear"),
]

/// macOS virtual key codes for the modifier keys, recorded on their own as the modifier held (a pedal's Hold ⌘).
private let modifierVirtualKeys: [Int: (keycode: String, display: String, flag: NSEvent.ModifierFlags)] = [
    0x3B: ("KC_LCTL", "left ⌃", .control), 0x3E: ("KC_RCTL", "right ⌃", .control),
    0x38: ("KC_LSFT", "left ⇧", .shift), 0x3C: ("KC_RSFT", "right ⇧", .shift),
    0x3A: ("KC_LALT", "left ⌥", .option), 0x3D: ("KC_RALT", "right ⌥", .option),
    0x37: ("KC_LGUI", "left ⌘", .command), 0x36: ("KC_RGUI", "right ⌘", .command),
]

func modifierIsDown(virtualKey: Int, flags: NSEvent.ModifierFlags) -> Bool {
    modifierVirtualKeys[virtualKey].map { flags.contains($0.flag) } ?? false
}

func modifierKeystroke(virtualKey: Int) -> Keystroke? {
    modifierVirtualKeys[virtualKey].map { Keystroke(keycode: $0.keycode, display: "hold \($0.display)") }
}

/// US ANSI virtual key codes for the character keys, for recording a shortcut from the keyboard.
private let characterVirtualKeys: [Int: Character] = [
    0x00: "a", 0x01: "s", 0x02: "d", 0x03: "f", 0x04: "h", 0x05: "g", 0x06: "z", 0x07: "x", 0x08: "c", 0x09: "v",
    0x0B: "b", 0x0C: "q", 0x0D: "w", 0x0E: "e", 0x0F: "r", 0x10: "y", 0x11: "t", 0x12: "1", 0x13: "2", 0x14: "3",
    0x15: "4", 0x16: "6", 0x17: "5", 0x18: "=", 0x19: "9", 0x1A: "7", 0x1B: "-", 0x1C: "8", 0x1D: "0", 0x1E: "]",
    0x1F: "o", 0x20: "u", 0x21: "[", 0x22: "i", 0x23: "p", 0x25: "l", 0x26: "j", 0x27: "'", 0x28: "k", 0x29: ";",
    0x2A: "\\", 0x2B: ",", 0x2C: "/", 0x2D: "n", 0x2E: "m", 0x2F: ".", 0x32: "`",
]

/// Menu glyph codes (Carbon's kMenu*Glyph) that menus use for some shortcuts instead of a character.
private let menuGlyphs: [Int: Int] = [ // glyph -> virtual key
    0x02: 0x30, 0x09: 0x31, 0x0A: 0x75, 0x0B: 0x24, 0x17: 0x33, 0x1B: 0x35, 0x62: 0x74, 0x64: 0x7B, 0x65: 0x7C,
    0x66: 0x73, 0x68: 0x7E, 0x69: 0x77, 0x6A: 0x7D, 0x6B: 0x79,
    0x6F: 0x7A, 0x70: 0x78, 0x71: 0x63, 0x72: 0x76, 0x73: 0x60, 0x74: 0x61, 0x75: 0x62, 0x76: 0x64, 0x77: 0x65,
    0x78: 0x6D, 0x79: 0x67, 0x7A: 0x6F,
]

func keystroke(character: String, modifiers: Modifiers) -> Keystroke? {
    guard let c = character.lowercased().first, character.count == 1, let key = characterKeys[c] else { return nil }
    return Keystroke(keycode: modifiers.wrap(key), display: modifiers.symbols + character.uppercased())
}

func keystroke(virtualKey: Int, modifiers: Modifiers) -> Keystroke? {
    if let (key, symbol) = virtualKeys[virtualKey] {
        return Keystroke(keycode: modifiers.wrap(key), display: modifiers.symbols + symbol)
    }
    if let c = characterVirtualKeys[virtualKey] { return keystroke(character: String(c), modifiers: modifiers) }
    return nil
}

func keystroke(menuGlyph: Int, modifiers: Modifiers) -> Keystroke? {
    menuGlyphs[menuGlyph].flatMap { keystroke(virtualKey: $0, modifiers: modifiers) }
}

/// A keycode as profiles.json holds it, worked out as the host does (keycode() in src/profiles/mod.rs; keep them in
/// step): a QMK keycode name, one of QMK's keycode functions (MO(3), LT(2, KC_SPC), MT(MOD_LCTL, KC_A), ...), one of
/// `custom` (the keyboard's own, none for a pedal), or a number. Throws a message saying what's wrong.
struct KeycodeError: Error { let message: String }

func keycodeValue(_ text: String, custom: [String: Int]) throws -> Int {
    let s = text.trimmingCharacters(in: .whitespaces)
    if let n = keycodeNumber(s) { return n }
    if s.hasSuffix(")"), let open = s.firstIndex(of: "(") {
        let name = s[..<open].trimmingCharacters(in: .whitespaces)
        guard let f = qmkFunctions[name] else { throw KeycodeError(message: "\(name)() isn't a QMK keycode function.") }
        let args = splitKeycodeArgs(String(s[s.index(after: open)..<s.index(before: s.endIndex)]))
        guard args.count == f.args.count else {
            throw KeycodeError(message: "\(name)() takes \(f.args.count) argument\(f.args.count == 1 ? "" : "s").")
        }
        var value = f.base
        for (arg, spec) in zip(args, f.args) {
            let v: Int
            switch spec.kind {
            case "keycode": v = try keycodeValue(arg, custom: custom)
            case "mods": v = try modsValue(arg)
            default:
                guard let n = keycodeNumber(arg) else { throw KeycodeError(message: "\(arg) in \(name)() should be a number.") }
                v = n
            }
            // bits the function drops are a mistake (LT(1, KC_TILD) can't shift), unless they're its own already
            if v & ~spec.mask & (spec.shift == 0 ? ~f.base : 0xFFFF) != 0 {
                throw KeycodeError(message: "\(arg) doesn't fit in \(name)().")
            }
            value |= (v & spec.mask) << spec.shift
        }
        return value
    }
    if let v = qmkKeycodes[s] ?? custom[s] { return v }
    throw KeycodeError(message: "\(s) isn't a QMK keycode" + (custom.isEmpty ? "." : " or one of the keyboard's own."))
}

private func keycodeNumber(_ s: String) -> Int? {
    let t = s.trimmingCharacters(in: .whitespaces)
    let n = t.lowercased().hasPrefix("0x") ? Int(t.dropFirst(2), radix: 16) : Int(t)
    return n.flatMap { (0...0xFFFF).contains($0) ? $0 : nil }
}

private func modsValue(_ s: String) throws -> Int {
    try s.split(separator: "|").reduce(0) { acc, part in
        let p = part.trimmingCharacters(in: .whitespaces)
        guard let m = qmkMods[p] ?? keycodeNumber(p) else { throw KeycodeError(message: "\(p) isn't a mod (MOD_LCTL, ...).") }
        return acc | m
    }
}

private func splitKeycodeArgs(_ s: String) -> [String] {
    var args: [String] = [], depth = 0, current = ""
    for c in s {
        if c == "(" { depth += 1 } else if c == ")" { depth -= 1 }
        if c == ",", depth == 0 {
            args.append(current.trimmingCharacters(in: .whitespaces))
            current = ""
        } else {
            current.append(c)
        }
    }
    args.append(current.trimmingCharacters(in: .whitespaces))
    return args
}

// MARK: - The file

/// profiles.json as JSON objects, so the editor only changes the profile it's editing and keeps everything else,
/// including fields it doesn't know about.
final class ProfilesFile {
    let url: URL
    private(set) var root: [String: Any] = ["version": 1, "profiles": [String: Any]()]

    init(configPath: String) {
        url = URL(fileURLWithPath: configPath).deletingLastPathComponent().appendingPathComponent("profiles.json")
    }

    var profiles: [String: [String: Any]] { root["profiles"] as? [String: [String: Any]] ?? [:] }

    func load() throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let data = try Data(contentsOf: url)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "profiles", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(url.lastPathComponent) isn't a JSON object"])
        }
        root = object
    }

    /// The profile that matches the target exactly (same domain, or same app with no domain), and its name.
    func existing(for target: Target) -> (String, [String: Any])? {
        for (name, profile) in profiles.sorted(by: { $0.key < $1.key }) {
            let matches = profile["match"] as? [[String: String]] ?? []
            if let domain = target.domain {
                if matches.contains(where: { $0["domain"] == domain }) { return (name, profile) }
            } else if matches.contains(where: { ($0["bundleId"] != nil && $0["bundleId"] == target.bundleId) || $0["name"] == target.name }) {
                return (name, profile)
            }
        }
        return nil
    }

    var modified: Date? { (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }

    /// Saves one profile under its name (replacing oldName if it was renamed), or deletes it when profile is nil.
    /// The version it replaces goes into the history, for Revert to Previous.
    func save(name: String, replacing oldName: String?, profile: [String: Any]?) throws {
        try load() // pick up edits made elsewhere since the window last read the file
        var all = profiles
        let previousName = oldName ?? name
        let previous = all[previousName]
        if let oldName, oldName != name { all.removeValue(forKey: oldName) }
        all[name] = profile
        root["profiles"] = all
        if root["version"] == nil { root["version"] = 1 }
        try write()
        if let previous {
            history.renameIfNeeded(from: previousName, to: name)
            history.push(previous, for: profile == nil ? previousName : name)
        }
    }

    /// Puts back the version saved before the current one; returns false when there's none.
    func revert(name: String) throws -> Bool {
        guard let previous = history.pop(for: name) else { return false }
        try load()
        var all = profiles
        all[name] = previous
        root["profiles"] = all
        try write()
        return true
    }

    /// For Undo: puts one profile back as it was (nil removes it) without recording it in the history. popHistory
    /// drops the version the undone action recorded; pushHistory records one the undone action took away.
    func restore(name: String, profile: [String: Any]?, popHistory: Bool, pushHistory: [String: Any]? = nil) throws {
        try load()
        var all = profiles
        all[name] = profile
        root["profiles"] = all
        try write()
        if popHistory { _ = history.pop(for: name) }
        if let pushHistory { history.push(pushHistory, for: name) }
    }

    private func write() throws {
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url.appendingPathExtension("bak"))
            try FileManager.default.copyItem(at: url, to: url.appendingPathExtension("bak"))
        }
        try data.write(to: url)
    }

    lazy var history = ProfileHistory(url: url.deletingLastPathComponent().appendingPathComponent("profiles-history.json"))
    lazy var shortcutCache = ShortcutCache(url: url.deletingLastPathComponent().appendingPathComponent("shortcuts-cache.json"))

    /// The keyboard's own keycodes (ALT_TAB, ...), which the host writes next to the profiles when a keyboard connects.
    func customKeycodes() -> [String: Int] {
        let file = url.deletingLastPathComponent().appendingPathComponent("keyboard-keycodes.json")
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Int] else { return [:] }
        return object
    }
}

// MARK: - History

/// Earlier saved versions of each profile, newest last, so Revert to Previous can step back through them.
/// The file travels with the keyboard (the host's sync), so it's read again before each change: the host may have
/// pulled or merged it since, and writing the copy in memory would undo that.
final class ProfileHistory {
    static let limit = 5 // matches the host's HISTORY_LIMIT (src/sync/mod.rs); every version makes each sync slower
    private let url: URL
    private var entries: [String: [[String: Any]]] = [:]

    init(url: URL) {
        self.url = url
        reload()
    }

    private func reload() {
        if let data = try? Data(contentsOf: url),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: [[String: Any]]] {
            entries = object
        }
    }

    func count(for name: String) -> Int {
        reload()
        return entries[name]?.count ?? 0
    }

    /// When the previous version was saved, for the Revert button's tooltip.
    func lastSaved(for name: String) -> String? {
        reload()
        return entries[name]?.last?["savedAt"] as? String
    }

    func push(_ profile: [String: Any], for name: String) {
        reload()
        var list = entries[name] ?? []
        if let last = list.last?["profile"] as? NSDictionary, last.isEqual(to: profile) { return }
        list.append(["savedAt": ISO8601DateFormatter().string(from: Date()), "profile": profile])
        entries[name] = Array(list.suffix(Self.limit))
        write()
    }

    func pop(for name: String) -> [String: Any]? {
        reload()
        guard var list = entries[name], let last = list.popLast() else { return nil }
        entries[name] = list.isEmpty ? nil : list
        write()
        return last["profile"] as? [String: Any]
    }

    func renameIfNeeded(from old: String, to new: String) {
        reload()
        guard old != new, let list = entries.removeValue(forKey: old) else { return }
        entries[new] = (entries[new] ?? []) + list
        write()
    }

    private func write() {
        if let data = try? JSONSerialization.data(withJSONObject: entries, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url)
        }
    }
}

// MARK: - Shortcut cache

struct MenuShortcut: Codable {
    let menu: String     // the top-level menu it's in, e.g. "Edit"
    let title: String    // the item, with any submenus between, e.g. "Find > Find Next"
    let keystroke: Keystroke
}

/// Each app's menu shortcuts from the last time they were looked up, so an app that isn't running can still be edited.
final class ShortcutCache {
    private struct Entry: Codable {
        let date: Date
        let shortcuts: [MenuShortcut]
    }
    private let url: URL
    private var entries: [String: Entry] = [:]

    init(url: URL) {
        self.url = url
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: url), let object = try? decoder.decode([String: Entry].self, from: data) {
            entries = object
        }
    }

    func get(_ app: String) -> (Date, [MenuShortcut])? { entries[app].map { ($0.date, $0.shortcuts) } }

    func set(_ app: String, _ shortcuts: [MenuShortcut]) {
        entries[app] = Entry(date: Date(), shortcuts: shortcuts)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(entries) { try? data.write(to: url) }
    }
}

