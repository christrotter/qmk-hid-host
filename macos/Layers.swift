import AppKit

// The keyboard's base layers, read from the firmware repo at home base (step 4b of the firmware's
// menu-bar-app-redesign.md): keymaps/christrotter/layers.json, the source gen-layers.py makes the keymap from, and the
// colour names its leds use, from the firmware's headers. Read-only for now.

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
struct BaseLayer {
    let name: String // "_QWERTY"
    let host: Bool
    let keys: [String] // LAYOUT's order, 74
    let leds: [String] // LEDMAP's order, 58: the four key rows, then the thumbs
    let dpad: [String] // DPADMAP's order: each half's four, counter-clockwise from 12 o'clock, left then right
    let encoders: [[String]] // [ccw, cw] x 6: left top lower, left top upper, left ring, then the right's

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

    init(defines: [String: String]) { self.defines = defines }

    init(repo: URL) {
        var defines: [String: String] = [:]
        for path in ["quantum/color.h", FirmwareRepo.keyboardPath + "/arcboard_mk22.h", FirmwareRepo.keymapPath + "/rgb_ledmaps.h",
                     FirmwareRepo.keymapPath + "/keymap.h"] {
            guard let text = try? String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8) else { continue }
            var line = ""
            for raw in text.components(separatedBy: "\n") {
                // a define may continue over lines ending in a backslash
                let part = raw.components(separatedBy: "//")[0]
                if part.hasSuffix("\\") {
                    line += part.dropLast() + " "
                    continue
                }
                line += part
                let words = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                if words.count == 3, words[0] == "#define", !words[1].contains("(") {
                    defines[String(words[1])] = String(words[2]).trimmingCharacters(in: .whitespaces)
                }
                line = ""
            }
        }
        self.defines = defines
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
