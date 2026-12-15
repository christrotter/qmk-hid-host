import AppKit

// The keyboard's base layers, read from the firmware repo at home base (step 4b of the firmware's
// menu-bar-app-redesign.md): keymaps/christrotter/layers.json, the source gen-layers.py makes the keymap from, and the
// colour names its leds use, from the firmware's headers. Edited in the app without flashing: a save writes the changes
// to layers-overlay.json, which the host builds into layers.bin and the keyboard reads over its compiled layers (the
// firmware's layers-overlay.md). layers.json stays the factory defaults.

/// The firmware repo (qmk_firmware with the arcboard_mk22 keyboard), set in Settings; ~/git/qmk_firmware until then.
enum FirmwareRepo {
    static let defaultsKey = "firmwareRepo"
    static let keyboardPath = "keyboards/handwired/arcboard_mk22"
    static let keymapPath = keyboardPath + "/keymaps/christrotter"

    static var url: URL? {
        get {
            if let path = UserDefaults.standard.string(forKey: defaultsKey) { return URL(fileURLWithPath: path) }
            let guess = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("git/qmk_firmware")
            return FileManager.default.fileExists(atPath: guess.appendingPathComponent(keymapPath).path) ? guess : nil
        }
        set { UserDefaults.standard.set(newValue?.path, forKey: defaultsKey) }
    }

    static var layersFile: URL? { url?.appendingPathComponent(keymapPath + "/layers.json") }

    /// Why the repo can't be used, or nil.
    static var problem: String? {
        guard let url else { return "No firmware repo: choose your qmk_firmware folder in Settings." }
        guard let layersFile, FileManager.default.fileExists(atPath: layersFile.path) else {
            return "\(url.path) has no \(keymapPath)/layers.json. Choose your qmk_firmware folder in Settings."
        }
        return nil
    }
}

/// One layer of layers.json. A host layer (`_APP`) has no keys of its own: the host fills it from the profiles.
struct BaseLayer: Equatable {
    let name: String // "_QWERTY"
    let host: Bool
    var keys: [String] // LAYOUT's order, 74
    var leds: [String] // LEDMAP's order, 58: the four key rows, then the thumbs
    var dpad: [String] // DPADMAP's order: each half's four, counter-clockwise from 12 o'clock, left then right
    var encoders: [[String]] // [ccw, cw] x 6: left top lower, left top upper, left ring, then the right's
    var encoderLeds: [[String]] // [own, ccw, cw] x 6, in encoders' order; layers.json's optional encoderLeds (firmware 5.17.0)

    var title: String { name.hasPrefix("_") ? String(name.dropFirst()) : name }
}

/// The keyboard's layers as the editor shows them: the factory defaults, layers.json from the firmware repo, with the
/// user's changes over them from layers-overlay.json (next to profiles.json), which the host builds into layers.bin for
/// the keyboard. Both are reread when they change; the colour names come from the repo too.
final class BaseLayers {
    /// layers.json: what the firmware has compiled in, as far as the app can tell (the repo, not what's flashed).
    private(set) var factory: [BaseLayer] = []
    /// The factory layers with the overlay's cells over them: what the keyboard runs with the overlay applied.
    private(set) var layers: [BaseLayer] = []
    private(set) var colours = LedColours(defines: [:])
    private(set) var problem: String?
    /// layers-overlay.json, as read; written back with the cells of each saved layer replaced. Unknown keys are kept.
    private var overlay: [String: Any] = [:]
    /// Where layers-overlay.json is: beside profiles.json. Set by the window.
    var overlayFile: URL?
    private var loaded: (path: String, modified: Date?)?
    private var overlayLoaded: (path: String, modified: Date?)?

    static let keyCount = 74, ledCount = 58, dpadCount = 8, encoderCount = 6, encoderLedCount = 3
    static let overlayName = "layers-overlay.json"

    private static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// Rereads layers.json and the overlay if either, or the repo setting, changed. Returns true if anything was reread.
    @discardableResult
    func reloadIfChanged() -> Bool {
        if let problem = FirmwareRepo.problem {
            let changed = self.problem != problem || !layers.isEmpty
            self.problem = problem
            factory = []
            layers = []
            loaded = nil
            return changed
        }
        let file = FirmwareRepo.layersFile!
        let modified = Self.modified(file)
        let overlayNow = overlayFile.map { (path: $0.path, modified: Self.modified($0)) }
        if let loaded, loaded.path == file.path, loaded.modified == modified,
           overlayLoaded?.path == overlayNow?.path, overlayLoaded?.modified == overlayNow?.modified { return false }
        if loaded?.path != file.path || loaded?.modified != modified {
            loaded = (file.path, modified)
            do {
                factory = try Self.parse(Data(contentsOf: file))
                problem = nil
            } catch {
                factory = []
                problem = "Can't read \(file.path): \(error.localizedDescription)"
            }
            colours = LedColours(repo: FirmwareRepo.url!)
        }
        overlayLoaded = overlayNow
        overlay = overlayFile.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        layers = factory.map(applied)
        return true
    }

    struct BadFile: LocalizedError {
        let errorDescription: String?
    }

    static let keyRows = [12, 12, 12, 12, 10, 6, 10], ledRows = [12, 12, 12, 12, 10] // gen-layers.py's KEY_ROWS, LED_ROWS

    // MARK: the overlay's cells

    /// A cell's name in layers-overlay.json: `layer.part.row.column`, in layers.json's rows (the host's layers.rs reads it).
    private static func cell(_ layer: String, _ part: String, _ index: Int, rows: [Int]) -> String {
        var row = 0, at = index
        while row < rows.count, at >= rows[row] { at -= rows[row]; row += 1 }
        return "\(layer).\(part).\(row).\(at)"
    }

    /// Every cell of a layer, with its name and how to read or write it.
    private static func cells(of name: String) -> [(key: String, get: (BaseLayer) -> String, set: (inout BaseLayer, String) -> Void, led: Bool)] {
        var out: [(String, (BaseLayer) -> String, (inout BaseLayer, String) -> Void, Bool)] = []
        for i in 0..<keyCount {
            out.append((cell(name, "keys", i, rows: keyRows), { $0.keys[i] }, { $0.keys[i] = $1 }, false))
        }
        for i in 0..<ledCount {
            out.append((cell(name, "leds", i, rows: ledRows), { $0.leds[i] }, { $0.leds[i] = $1 }, true))
        }
        for i in 0..<dpadCount {
            out.append((cell(name, "dpad", i, rows: [4, 4]), { $0.dpad[i] }, { $0.dpad[i] = $1 }, true))
        }
        for e in 0..<encoderCount {
            for d in 0..<2 {
                out.append(("\(name).encoders.\(e).\(d)", { $0.encoders[e][d] }, { $0.encoders[e][d] = $1 }, false))
            }
            for w in 0..<encoderLedCount {
                out.append(("\(name).encoderLeds.\(e).\(w)", { $0.encoderLeds[e][w] }, { $0.encoderLeds[e][w] = $1 }, true))
            }
        }
        return out
    }

    private var overlayCells: [String: Any] { overlay["cells"] as? [String: Any] ?? [:] }

    /// A factory layer with the overlay's cells over it.
    private func applied(_ layer: BaseLayer) -> BaseLayer {
        guard !layer.host else { return layer }
        let set = overlayCells
        var out = layer
        for c in Self.cells(of: layer.name) {
            guard let value = set[c.key] else { continue }
            if c.led {
                if let text = Self.ledText(value) { c.set(&out, text) }
            } else if let text = value as? String {
                c.set(&out, text)
            }
        }
        return out
    }

    /// An overlay led as the editor names it: its colour name, or `{h, s, 255}` for one without.
    private static func ledText(_ value: Any) -> String? {
        if let s = value as? String { return s }
        guard let a = value as? [Any], a.count >= 2, let h = a[0] as? Int, let s = a[1] as? Int else { return nil }
        if a.count > 2, let name = a[2] as? String { return name }
        return "{\(h), \(s), 255}"
    }

    /// The overlay's value for a led name: the three special ones as they are, any other `[h, s, name]`.
    private func ledValue(_ name: String) -> Any? {
        if ["___t___", "___o___", "___b___"].contains(name) { return name }
        guard let hs = colours.hueSat(name) else { return nil }
        return name.hasPrefix("{") ? hs : (hs as [Any]) + [name]
    }

    /// Whether a layer's cell is set by the overlay, for the board's marks.
    func isChanged(_ layer: BaseLayer, from factory: BaseLayer?) -> (BoardTarget) -> Bool {
        { target in
            guard let factory else { return false }
            switch target {
            case .key(let index, let led): return layer.keys[index] != factory.keys[index] || led.map { layer.leds[$0] != factory.leds[$0] } == true
            case .dpad(let index, let led): return layer.keys[index] != factory.keys[index] || led.map { layer.dpad[$0] != factory.dpad[$0] } == true
            case .encoder(let e): return layer.encoders[e] != factory.encoders[e] || layer.encoderLeds[e] != factory.encoderLeds[e]
            }
        }
    }

    /// Whether layers-overlay.json changed on disk since it was read, so edits made against the old one shouldn't be saved
    /// over it.
    var changedOnDisk: Bool {
        guard let overlayFile else { return false }
        return overlayLoaded?.path != overlayFile.path || overlayLoaded?.modified != Self.modified(overlayFile)
    }

    /// Saves edited layers to layers-overlay.json: each one's cells that differ from the factory layer, replacing what
    /// the overlay had for it (a cell back to its factory value is dropped). The keymap's own names the cells use go in
    /// `defines`, so the host can build them. Throws a message to show; rereads the file after.
    func save(_ edited: [String: BaseLayer], keymap: KeymapNames) throws {
        guard let overlayFile else { throw BadFile(errorDescription: "No place for \(Self.overlayName).") }
        guard !changedOnDisk else {
            throw BadFile(errorDescription: "\(Self.overlayName) changed on disk since it was read. Discard your changes to load it again.")
        }
        var cells = overlayCells
        for (name, layer) in edited {
            guard let base = factory.first(where: { $0.name == name }), !base.host else { continue }
            for c in Self.cells(of: name) {
                let value = c.get(layer)
                guard value != c.get(base) else {
                    cells[c.key] = nil
                    continue
                }
                if c.led {
                    guard let v = ledValue(value) else { throw BadFile(errorDescription: "\(name): no colour value for \(value)") }
                    cells[c.key] = v
                } else {
                    cells[c.key] = value
                }
            }
        }
        // the keymap's defines the keys use, and those they use in turn
        var defines: [String: String] = [:]
        var todo = cells.values.compactMap { $0 as? String }
        while let text = todo.popLast() {
            for m in text.matches(of: #/[A-Za-z_][A-Za-z0-9_]*/#) {
                let word = String(text[m.range])
                if defines[word] == nil, let value = keymap.defines[word] {
                    defines[word] = value
                    todo.append(value)
                }
            }
        }
        var root = overlay
        root["version"] = 1
        root["cells"] = cells
        root["defines"] = defines
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(at: overlayFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: overlayFile, options: .atomic)
        reloadIfChanged()
    }

    /// How many cells the overlay sets on a layer.
    func changeCount(_ name: String) -> Int {
        overlayCells.keys.filter { $0.hasPrefix(name + ".") }.count
    }

    static func parse(_ data: Data) throws -> [BaseLayer] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], root["version"] as? Int == 1,
              let list = root["layers"] as? [[String: Any]] else {
            throw BadFile(errorDescription: "expected {\"version\": 1, \"layers\": [...]}")
        }
        return try list.map { layer in
            guard let name = layer["name"] as? String else { throw BadFile(errorDescription: "a layer has no name") }
            if layer["host"] as? Bool == true {
                return BaseLayer(name: name, host: true, keys: [], leds: [], dpad: [], encoders: [], encoderLeds: [])
            }
            func flat(_ field: String, _ count: Int) throws -> [String] {
                let cells = (layer[field] as? [[String]])?.flatMap { $0 } ?? []
                guard cells.count == count else { throw BadFile(errorDescription: "\(name): \(field) should have \(count) cells") }
                return cells
            }
            let encoders = layer["encoders"] as? [[String]] ?? []
            guard encoders.count == encoderCount, encoders.allSatisfy({ $0.count == 2 }) else {
                throw BadFile(errorDescription: "\(name): encoders should be \(encoderCount) [ccw, cw] pairs")
            }
            // optional: gen-layers.py takes a layer without it as all transparent
            let encoderLeds = layer["encoderLeds"] as? [[String]]
                ?? Array(repeating: Array(repeating: "___t___", count: encoderLedCount), count: encoderCount)
            guard encoderLeds.count == encoderCount, encoderLeds.allSatisfy({ $0.count == encoderLedCount }) else {
                throw BadFile(errorDescription: "\(name): encoderLeds should be \(encoderCount) [own, ccw, cw] triples")
            }
            return BaseLayer(name: name, host: false, keys: try flat("keys", keyCount), leds: try flat("leds", ledCount),
                             dpad: try flat("dpad", dpadCount), encoders: encoders, encoderLeds: encoderLeds)
        }
    }
}

/// The ledmaps' colour names (`CYAN`, `TOG_NAV`, `___t___`, ...), from the `#define`s in QMK's color.h, the keyboard's
/// header and the keymap's, followed down to an HSV triple.
struct LedColours {
    enum Colour {
        case transparent // ___t___: the layer below's
        case off // ___o___, and black
        case base // ___b___: the keyboard's base effect
        case hsv(NSColor)
    }

    private let defines: [String: String]
    /// The names a led can be set to in the editor, as the ledmaps use them: transparent, off and the base effect, the
    /// keyboard's colours (`RED` ... `BLACK`), then the keymap's (`TOG_NAV`, `SPACE`, ...), each in its file's order.
    let names: [String]

    init(defines: [String: String]) {
        self.defines = defines
        names = []
    }

    init(repo: URL) {
        var defines: [String: String] = [:]
        var names: [String] = []
        for path in ["quantum/color.h", FirmwareRepo.keyboardPath + "/arcboard_mk22.h", FirmwareRepo.keymapPath + "/rgb_ledmaps.h",
                     FirmwareRepo.keymapPath + "/keymap.h"] {
            guard let text = try? String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8) else { continue }
            for (name, value) in cDefines(text) {
                defines[name] = value
                // a led colour is a braced value ({ HSV_RED }, {255, 255}), or another one's name (TOG_NAV CHART)
                if !path.hasPrefix("quantum"), value.hasPrefix("{") || names.contains(value), !names.contains(name) { names.append(name) }
            }
        }
        self.defines = defines
        let special = ["___t___", "___o___", "___b___"]
        self.names = special.filter(names.contains) + names.filter { !special.contains($0) }
    }

    func colour(_ name: String) -> Colour? {
        switch name {
        case "___t___": return .transparent
        case "___o___", "___n___", "BLACK": return .off
        case "___b___": return .base
        default: break
        }
        let values = expand(name, depth: 0)
        guard values.count == 3 else { return Theme.qmkColour(name).map { .hsv($0) } }
        if values[2] == 0 { return .off }
        return .hsv(NSColor(hue: values[0] / 255, saturation: values[1] / 255, brightness: max(values[2], 160) / 255, alpha: 1))
    }

    /// A colour name's hue and saturation, as the ledmaps take it (`{ HSV_CYAN }` gives 128, 255), or nil.
    func hueSat(_ name: String) -> [Int]? {
        let values = expand(name, depth: 0)
        guard values.count >= 2, values[0] >= 0, values[0] <= 255, values[1] >= 0, values[1] <= 255 else { return nil }
        return [Int(values[0]), Int(values[1])]
    }

    /// A name or a list of them, as numbers.
    private func expand(_ text: String, depth: Int) -> [CGFloat] {
        guard depth < 12 else { return [] }
        let tokens = text.replacingOccurrences(of: "{", with: " ").replacingOccurrences(of: "}", with: " ")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return tokens.flatMap { token -> [CGFloat] in
            if let n = Double(token) { return [CGFloat(n)] }
            guard let value = defines[token] else { return [] }
            return expand(value, depth: depth + 1)
        }
    }
}

/// A C header's object-like #defines (`#define NAME value`, not `NAME(...)`), in order, comments dropped and a define
/// continued over lines ending in a backslash joined.
func cDefines(_ text: String) -> [(String, String)] {
    var out: [(String, String)] = []
    var line = ""
    for raw in text.components(separatedBy: "\n") {
        let part = raw.components(separatedBy: "//")[0]
        if part.hasSuffix("\\") {
            line += part.dropLast() + " "
            continue
        }
        line += part
        // a tab after the name is as good as a space (#define KC_MACLOCK\tLGUI(...))
        let words = line.replacingOccurrences(of: "\t", with: " ").trimmingCharacters(in: .whitespaces)
            .split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        if words.count == 3, words[0] == "#define", !words[1].contains("(") {
            out.append((String(words[1]), String(words[2]).trimmingCharacters(in: .whitespaces)))
        }
        line = ""
    }
    return out
}

/// The keymap's own names a layers.json cell can use besides QMK's: its custom keycodes (`CUSTOM_KEYCODE_LIST` in
/// keymap.h), the keyboard's (`board_keycodes` in arcboard_mk22.h, `DRG_TOG`), and its keycode #defines (`HOME_L`,
/// `REC_33_LEFT`), with what each is, for the keycode search.
struct KeymapNames {
    let entries: [(name: String, detail: String)]
    /// The keycode #defines among them, with their values, for layers-overlay.json's `defines`.
    let defines: [String: String]

    init(entries: [(name: String, detail: String)] = []) {
        self.entries = entries
        defines = [:]
    }

    init(repo: URL) {
        var entries: [(String, String)] = []
        var defines: [String: String] = [:]
        func add(_ name: String, _ detail: String) {
            if !entries.contains(where: { $0.0 == name }) { entries.append((name, detail)) }
        }
        for path in [FirmwareRepo.keymapPath + "/keymap.h", FirmwareRepo.keyboardPath + "/arcboard_mk22.h"] {
            guard let text = try? String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8) else { continue }
            // X(NAME) in an X-macro list: the keymap's custom keycodes
            for match in text.matches(of: #/X\(([A-Za-z][A-Za-z0-9_]*)\)/#) { add(String(match.1), "the keymap's own keycode") }
            // NAME = 0x..., in an enum: the keyboard's
            for match in text.matches(of: #/^\s+([A-Z][A-Z0-9_]+)\s*=\s*0x[0-9A-Fa-f]+,/#.anchorsMatchLineEndings()) {
                add(String(match.1), "the keyboard's own keycode")
            }
            // a define whose value is a keycode: a QMK name, a function of one, or another of these
            for (name, value) in cDefines(text) where name.first?.isUppercase == true || name.hasPrefix("_") == false {
                let looksLikeKeycode = qmkKeycodes[value] != nil || value.hasSuffix(")") && qmkFunctions[String(value.prefix { $0 != "(" })] != nil
                    || entries.contains { $0.0 == value }
                if looksLikeKeycode, !name.hasPrefix("_") {
                    add(name, value)
                    defines[name] = value
                }
            }
        }
        self.entries = entries
        self.defines = defines
    }

    func contains(_ name: String) -> Bool { entries.contains { $0.name == name } }
}

/// What's wrong with a layers.json cell as a keycode, or nil: each name in it has to be one QMK, the keymap or a layer
/// knows, and its brackets balanced. Whether it compiles is gen-layers.py's and the compiler's to say; this catches typos.
func layerCellProblem(_ text: String, layers: [String], keymap: KeymapNames) -> String? {
    let s = text.trimmingCharacters(in: .whitespaces)
    if s.isEmpty { return "Type a keycode." }
    var depth = 0
    for c in s {
        if c == "(" { depth += 1 }
        if c == ")" { depth -= 1; if depth < 0 { break } }
    }
    if depth != 0 { return "The brackets in \(s) don't match." }
    let names = s.matches(of: try! Regex("[A-Za-z_][A-Za-z0-9_]*")).map { String(s[$0.range]) }
    for name in names where !(qmkKeycodes[name] != nil || qmkFunctions[name] != nil || layers.contains(name) || keymap.contains(name)
                              || name.hasPrefix("MOD_") || ["_______", "XXXXXXX"].contains(name)) {
        return "\(name) isn't a QMK keycode, a layer or one of the keymap's names."
    }
    return nil
}

/// A keycode expression from layers.json (`KC_SPACE`, `MO(_NAV)`, `LGUI(KC_1)`, `LT(0,KC_N)`) as a key's short label.
/// "" for a transparent key.
func keyLabel(_ expr: String) -> String {
    let e = expr.trimmingCharacters(in: .whitespaces)
    if e == "_______" || e == "KC_TRNS" || e == "KC_TRANSPARENT" { return "" }
    if e == "XXXXXXX" || e == "KC_NO" { return "·" }
    if let open = e.firstIndex(of: "("), e.hasSuffix(")") {
        let fn = String(e[..<open])
        let args = e[e.index(after: open)..<e.index(before: e.endIndex)].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let layer = { (s: String) in s.hasPrefix("_") ? String(s.dropFirst()) : s }
        let mods: [String: String] = ["LGUI": "⌘", "RGUI": "⌘", "G": "⌘", "LCTL": "⌃", "RCTL": "⌃", "C": "⌃", "LALT": "⌥", "RALT": "⌥",
                                      "A": "⌥", "LOPT": "⌥", "LSFT": "⇧", "RSFT": "⇧", "S": "⇧", "LCMD": "⌘", "LSG": "⇧⌘", "LCAG": "⌃⌥⌘",
                                      "HYPR": "✦", "MEH": "◆", "LCA": "⌃⌥", "LAG": "⌥⌘", "LSA": "⇧⌥", "RCS": "⌃⇧"]
        if let mod = mods[fn], args.count == 1 { return mod + keyLabel(args[0]) }
        switch fn {
        case "MO", "TG", "TO", "TT", "DF", "OSL": return "\(fn) \(layer(args.first ?? ""))"
        case "LT" where args.count == 2: return keyLabel(args[1])
        case "MT" where args.count == 2: return keyLabel(args[1])
        case "OSM": return "OSM " + (args.first ?? "").replacingOccurrences(of: "MOD_", with: "")
            .split(separator: "|").map { mods[String($0.trimmingCharacters(in: .whitespaces))] ?? String($0) }.joined()
        default:
            if fn.hasSuffix("_T"), let arg = args.last { return keyLabel(arg) } // LCTL_T(KC_A) and friends: the tap
            return e
        }
    }
    let name = e.hasPrefix("KC_") ? String(e.dropFirst(3)) : e
    let glyphs: [String: String] = [
        "SPACE": "␣", "SPC": "␣", "ENTER": "⏎", "ENT": "⏎", "BSPC": "⌫", "BACKSPACE": "⌫", "DEL": "⌦", "DELETE": "⌦", "ESC": "esc",
        "ESCAPE": "esc", "TAB": "⇥", "UP": "↑", "DOWN": "↓", "LEFT": "←", "RIGHT": "→", "MINUS": "-", "MINS": "-", "EQUAL": "=",
        "EQL": "=", "QUOT": "'", "QUOTE": "'", "SCLN": ";", "COMM": ",", "COMMA": ",", "DOT": ".", "SLASH": "/", "SLSH": "/",
        "TILD": "~", "GRV": "`", "GRAVE": "`", "LBRC": "[", "RBRC": "]", "BSLS": "\\", "LCBR": "{", "RCBR": "}", "LPRN": "(",
        "RPRN": ")", "LABK": "<", "RABK": ">", "PIPE": "|", "EXLM": "!", "AT": "@", "HASH": "#", "DLR": "$", "PERC": "%", "CIRC": "^",
        "AMPR": "&", "ASTR": "*", "UNDS": "_", "PLUS": "+", "COLN": ":", "DQUO": "\"", "QUES": "?", "PGUP": "PgUp", "PGDN": "PgDn",
        "VOLU": "vol+", "VOLD": "vol−", "MUTE": "mute", "MPRV": "⏮", "MNXT": "⏭", "MPLY": "⏯", "LGUI": "⌘", "RGUI": "⌘", "LCTL": "⌃",
        "RCTL": "⌃", "LALT": "⌥", "RALT": "⌥", "LSFT": "⇧", "RSFT": "⇧", "CAPS": "caps", "PPLS": "+", "PMNS": "-", "PAST": "*",
        "PSLS": "/", "PDOT": ".", "PEQL": "=", "PENT": "⏎", "PCMM": ",",
    ]
    if let glyph = glyphs[name] { return glyph }
    if name.count == 2, name.hasPrefix("P"), name.last!.isNumber { return String(name.last!) } // the keypad's digits
    return name.replacingOccurrences(of: "_", with: " ")
}
