import AppKit

// The keyboard's base layers, read from the firmware repo at home base (step 4b of the firmware's
// menu-bar-app-redesign.md): keymaps/christrotter/layers.json, the source gen-layers.py makes the keymap from, and the
// colour names its leds use, from the firmware's headers. Edited at home base (step 4c): a save writes layers.json and
// has the firmware's gen-layers.py lay it out and regenerate layers.c; building and flashing are still build.sh's.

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

    var title: String { name.hasPrefix("_") ? String(name.dropFirst()) : name }
}

/// layers.json, with the colour names its leds use; reread when the file changes.
final class BaseLayers {
    private(set) var layers: [BaseLayer] = []
    private(set) var colours = LedColours(defines: [:])
    private(set) var problem: String?
    private var loaded: (path: String, modified: Date?)?

    static let keyCount = 74, ledCount = 58, dpadCount = 8, encoderCount = 6

    /// Rereads the file if it, or the repo setting, changed. Returns true if anything was reread.
    @discardableResult
    func reloadIfChanged() -> Bool {
        if let problem = FirmwareRepo.problem {
            let changed = self.problem != problem || !layers.isEmpty
            self.problem = problem
            layers = []
            loaded = nil
            return changed
        }
        let file = FirmwareRepo.layersFile!
        let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        if let loaded, loaded.path == file.path, loaded.modified == modified { return false }
        loaded = (file.path, modified)
        do {
            layers = try Self.parse(Data(contentsOf: file))
            problem = nil
        } catch {
            layers = []
            problem = "Can't read \(file.path): \(error.localizedDescription)"
        }
        colours = LedColours(repo: FirmwareRepo.url!)
        return true
    }

    struct BadFile: LocalizedError {
        let errorDescription: String?
    }

    static let keyRows = [12, 12, 12, 12, 10, 6, 10], ledRows = [12, 12, 12, 12, 10] // gen-layers.py's KEY_ROWS, LED_ROWS

    /// Whether layers.json changed on disk since it was read, so edits made against the old one shouldn't be saved over it.
    var changedOnDisk: Bool {
        guard let loaded, let file = FirmwareRepo.layersFile else { return false }
        let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        return loaded.path != file.path || loaded.modified != modified
    }

    /// Saves edited layers: the file's layers in its order with these in place of theirs, written to layers.json, then
    /// gen-layers.py --format lays it out one row per line and gen-layers.py regenerates layers.c. If either fails the old
    /// layers.json is put back. Throws a message to show; rereads the file after.
    func save(_ edited: [String: BaseLayer]) throws {
        guard let file = FirmwareRepo.layersFile, let repo = FirmwareRepo.url else { throw BadFile(errorDescription: problem ?? "No firmware repo.") }
        guard !changedOnDisk else {
            throw BadFile(errorDescription: "layers.json changed on disk since it was read. Discard your changes to load it again.")
        }
        func rows(_ cells: [String], _ lengths: [Int]) -> [[String]] {
            var out: [[String]] = [], at = 0
            for n in lengths { out.append(Array(cells[at..<at + n])); at += n }
            return out
        }
        let list: [[String: Any]] = layers.map { original in
            let l = edited[original.name] ?? original
            if l.host { return ["name": l.name, "host": true] }
            return ["name": l.name, "keys": rows(l.keys, Self.keyRows), "leds": rows(l.leds, Self.ledRows),
                    "dpad": rows(l.dpad, [4, 4]), "encoders": l.encoders]
        }
        let old = try Data(contentsOf: file)
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "layers": list])
        try data.write(to: file, options: .atomic)
        let script = repo.appendingPathComponent(FirmwareRepo.keymapPath + "/gen-layers.py")
        for args in [["--format"], []] {
            let (status, output) = Self.run("/usr/bin/python3", [script.path] + args, in: script.deletingLastPathComponent())
            if status != 0 {
                try? old.write(to: file, options: .atomic)
                _ = reloadIfChanged()
                throw BadFile(errorDescription: "gen-layers.py\(args.isEmpty ? "" : " " + args[0]) failed, so layers.json is as it was: "
                              + (output.isEmpty ? "exit \(status)" : output))
            }
        }
        reloadIfChanged()
    }

    private static func run(_ tool: String, _ arguments: [String], in directory: URL) -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // its ERROR lines say what's wrong; anything else is the whole output
        let errors = text.components(separatedBy: "\n").filter { $0.hasPrefix("ERROR") }.joined(separator: " ")
        return (process.terminationStatus, errors.isEmpty ? text : errors)
    }

    /// Whether layers.json has changed since build.sh last built the firmware (its .uf2 in the repo's root), so what's
    /// saved isn't on the keyboard yet. The app can't see what's flashed; a build is the nearest it knows.
    var changedSinceBuild: Bool {
        guard let file = FirmwareRepo.layersFile, let repo = FirmwareRepo.url else { return false }
        func modified(_ url: URL) -> Date? { (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }
        guard let saved = modified(file) else { return false }
        guard let built = modified(repo.appendingPathComponent("handwired_arcboard_mk22_christrotter.uf2")) else { return true }
        return saved > built
    }

    static func parse(_ data: Data) throws -> [BaseLayer] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], root["version"] as? Int == 1,
              let list = root["layers"] as? [[String: Any]] else {
            throw BadFile(errorDescription: "expected {\"version\": 1, \"layers\": [...]}")
        }
        return try list.map { layer in
            guard let name = layer["name"] as? String else { throw BadFile(errorDescription: "a layer has no name") }
            if layer["host"] as? Bool == true { return BaseLayer(name: name, host: true, keys: [], leds: [], dpad: [], encoders: []) }
            func flat(_ field: String, _ count: Int) throws -> [String] {
                let cells = (layer[field] as? [[String]])?.flatMap { $0 } ?? []
                guard cells.count == count else { throw BadFile(errorDescription: "\(name): \(field) should have \(count) cells") }
                return cells
            }
            let encoders = layer["encoders"] as? [[String]] ?? []
            guard encoders.count == encoderCount, encoders.allSatisfy({ $0.count == 2 }) else {
                throw BadFile(errorDescription: "\(name): encoders should be \(encoderCount) [ccw, cw] pairs")
            }
            return BaseLayer(name: name, host: false, keys: try flat("keys", keyCount), leds: try flat("leds", ledCount),
                             dpad: try flat("dpad", dpadCount), encoders: encoders)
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

    init(entries: [(name: String, detail: String)] = []) { self.entries = entries }

    init(repo: URL) {
        var entries: [(String, String)] = []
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
                if looksLikeKeycode, !name.hasPrefix("_") { add(name, value) }
            }
        }
        self.entries = entries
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
