import AppKit

// The custom keycodes (the firmware's custom-keycodes.md): layers.json's `keycodes` section, `{"NAME": {"kind": ...}}`,
// made in the Keycodes tab. What a kind means mirrors the host's src/custom_keycodes.rs (`expression`): keep them in
// step. The store reads and writes only that section of this Mac's layers.json, so it never overwrites a layer edit.

/// A modifier as layers.json names it, its key symbol and name, and QMK's wrapper and MOD_ names.
struct KeycodeModifier: Equatable {
    let id: String // cmd, shift, ctrl, option; r... for the right hand
    let symbol: String
    let title: String
    let wrapper: String
    let mask: String

    static let left: [KeycodeModifier] = [
        .init(id: "cmd", symbol: "⌘", title: "Command", wrapper: "LGUI", mask: "MOD_LGUI"),
        .init(id: "shift", symbol: "⇧", title: "Shift", wrapper: "LSFT", mask: "MOD_LSFT"),
        .init(id: "ctrl", symbol: "⌃", title: "Control", wrapper: "LCTL", mask: "MOD_LCTL"),
        .init(id: "option", symbol: "⌥", title: "Option", wrapper: "LALT", mask: "MOD_LALT"),
    ]
    static let right: [KeycodeModifier] = left.map {
        .init(id: "r" + $0.id, symbol: $0.symbol, title: "Right " + $0.title, wrapper: "R" + $0.wrapper.dropFirst(), mask: "MOD_R" + $0.mask.dropFirst(5))
    }
    static func named(_ id: String) -> KeycodeModifier? { (left + right).first { $0.id == id } }
    var shown: String { "\(symbol) \(title)" }
}

enum KeycodeKind: String, CaseIterable {
    case combo, modTap, layerTap, layer, oneShot, alias, text, macro, tapHold, action, qmk

    var title: String {
        switch self {
        case .combo: return "Combination"
        case .modTap: return "Mod-tap"
        case .layerTap: return "Layer-tap"
        case .layer: return "Layer"
        case .oneShot: return "One-shot"
        case .alias: return "Alias"
        case .text: return "Text"
        case .macro: return "Macro"
        case .tapHold: return "Tap / hold"
        case .action: return "Keyboard action"
        case .qmk: return "QMK keycode"
        }
    }

    /// The kinds the create area offers, in its order.
    static let creatable: [KeycodeKind] = [.combo, .modTap, .layerTap, .layer, .oneShot, .alias, .text, .macro, .tapHold]
    /// Behaviours run on the keyboard (firmware 5.27.0), numbered by the host (custom-keycodes.md, phase 3).
    var isBehaviour: Bool { [.text, .macro, .tapHold].contains(self) }
    /// The kinds with a hold mode of their own (`holdMode`, the keyboard's setting when absent).
    var hasHoldMode: Bool { [.modTap, .layerTap, .tapHold].contains(self) }
}

/// A keycode's own hold mode: absent (the keyboard's setting), or one of these (the host's `hold_mode`).
let keycodeHoldModes: [(id: String?, title: String)] = [(nil, "The keyboard's"), ("vial", "Vial"), ("permissive", "QMK permissive")]

/// A macro's steps, as layers.json names them, with the form's words for each.
let macroStepKinds: [(id: String, title: String)] = [("tap", "Tap"), ("down", "Press"), ("up", "Let go"), ("text", "Type"), ("wait", "Wait")]

/// The keyboard's limits (the firmware's config.h, the host's custom_keycodes.rs): behaviours, the texts' and macros'
/// pool in bytes, a wait and a tap / hold's term in ms.
enum BehaviourLimits {
    static let behaviours = 64
    static let pool = 4096
    static let waitMs = 10_000
    static let termMs = 5_000
}

/// The layer keys a `layer` keycode can be, with what each does.
let keycodeLayerOps: [(op: String, does: String)] = [
    ("MO", "while held"), ("TG", "toggled on and off"), ("TO", "switched to"), ("TT", "held, or toggled by tapping"),
    ("DF", "made the default"), ("OSL", "for the next key"),
]

struct CustomKeycode {
    let name: String
    var entry: [String: Any]

    var kind: KeycodeKind? { (entry["kind"] as? String).flatMap(KeycodeKind.init) }
    var led: Any? { entry["led"] }
    var detail: String? { (entry["detail"] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    var mods: [KeycodeModifier] { (entry["mods"] as? [String] ?? []).compactMap(KeycodeModifier.named) }
    func text(_ field: String) -> String { (entry[field] as? String ?? "").trimmingCharacters(in: .whitespaces) }

    /// Its QMK keycode expression, layers by name (`LSFT(LALT(KC_C))`, `MT(MOD_LCTL, KC_E)`); nil for a behaviour, an
    /// action or a qmk entry. Throws what's missing or wrong, as the host's `expression` does.
    func expression() throws -> String? {
        guard let kind else { throw KeycodeError(message: "\(name) has no kind.") }
        func need(_ field: String, _ what: String) throws -> String {
            let v = text(field)
            if v.isEmpty { throw KeycodeError(message: "Choose \(what).") }
            return v
        }
        func mask() throws -> String {
            let m = mods
            if m.isEmpty { throw KeycodeError(message: "Choose a modifier.") }
            if m.contains(where: { $0.id.hasPrefix("r") }) && m.contains(where: { !$0.id.hasPrefix("r") }) {
                throw KeycodeError(message: "QMK can't mix left and right modifiers here.")
            }
            return m.map(\.mask).joined(separator: " | ")
        }
        switch kind {
        case .combo:
            let key = try need("key", "a keycode")
            return mods.reversed().reduce(key) { "\($1.wrapper)(\($0))" }
        case .modTap: return "MT(\(try mask()), \(try need("tap", "the keycode to tap")))"
        case .layerTap: return "LT(\(try need("layer", "a layer")), \(try need("tap", "the keycode to tap")))"
        case .layer:
            let op = try need("op", "a layer key")
            guard keycodeLayerOps.contains(where: { $0.op == op }) else { throw KeycodeError(message: "\(op) isn't a layer key.") }
            return "\(op)(\(try need("layer", "a layer")))"
        case .oneShot: return entry["layer"] != nil ? "OSL(\(try need("layer", "a layer")))" : "OSM(\(try mask()))"
        case .alias: return try need("keycode", "a keycode")
        case .text, .macro, .tapHold, .action, .qmk: return nil
        }
    }

    /// Why a text keycode's text can't be typed by the keyboard, or nil: printable ASCII, tabs and newlines, what QMK's
    /// send_string types (the host's `text_ok` and gen-layers.py check the same).
    static func textProblem(_ text: String) -> String? {
        if text.isEmpty { return "Type the text it types." }
        if let bad = text.unicodeScalars.first(where: { !(0x20..<0x7F).contains($0.value) && $0 != "\n" && $0 != "\t" }) {
            return "The keyboard types only plain ASCII: letters, digits, punctuation and spaces, not \"\(bad)\"."
        }
        return nil
    }

    /// Whether a text looks like a password: 8 or more characters, no spaces, and mixed case or letters with digits or
    /// symbols (custom-keycodes.md: warned about, not refused, since it's stored as plain text).
    static func looksLikePassword(_ text: String) -> Bool {
        guard text.count >= 8, !text.contains(where: \.isWhitespace) else { return false }
        let lower = text.contains(where: \.isLowercase), upper = text.contains(where: \.isUppercase)
        let letters = lower || upper
        let others = text.contains { $0.isNumber || (!$0.isLetter && !$0.isNumber) }
        return (lower && upper) || (letters && others)
    }

    /// The bytes a text or macro takes in the keyboard's pool, as the host counts them (`shape`): a text step its text
    /// and two, a key or a wait three.
    static func poolBytes(_ entry: [String: Any]) -> Int {
        switch entry["kind"] as? String {
        case "text": return ((entry["text"] as? String)?.utf8.count ?? 0) + 2
        case "macro":
            return (entry["steps"] as? [[String: Any]] ?? []).reduce(0) { n, s in n + ((s["text"] as? String).map { $0.utf8.count + 2 } ?? 3) }
        default: return 0
        }
    }

    /// What it does, in words: the Keycodes tab's result and list, `⇧ Shift + ⌥ Option + KC_C`.
    var words: String {
        let mods = self.mods.map(\.shown)
        let or = { (s: String, empty: String) in s.isEmpty ? empty : s }
        switch kind {
        case .combo: return (mods + [or(text("key"), "…")]).joined(separator: " + ")
        case .modTap: return "hold \(or(mods.joined(separator: " + "), "…")), tap \(or(text("tap"), "…"))"
        case .layerTap: return "hold \(or(text("layer"), "…")), tap \(or(text("tap"), "…"))"
        case .layer:
            let does = keycodeLayerOps.first { $0.op == text("op") }?.does ?? "…"
            return "\(or(text("layer"), "…")) \(does)"
        case .oneShot: return entry["layer"] != nil ? "one-shot \(text("layer"))" : "one-shot \(or(mods.joined(separator: " + "), "…"))"
        case .alias: return or(text("keycode"), "…")
        case .text: return "types \(or(text("text"), "…"))"
        case .macro:
            let steps = entry["steps"] as? [[String: Any]] ?? []
            return steps.map { s in
                if let t = s["text"] as? String { return "type \"\(t)\"" }
                if let w = s["wait"] as? Int { return "wait \(w) ms" }
                for (k, word) in [("tap", "tap"), ("down", "press"), ("up", "let go of")] { if let v = s[k] as? String { return "\(word) \(v)" } }
                return "?"
            }.joined(separator: ", ")
        case .tapHold:
            var parts = ["tap \(or(text("tap"), "…"))", "hold \(or(text("hold"), "…"))"]
            if !text("doubleTap").isEmpty { parts.append("double tap \(text("doubleTap"))") }
            if !text("tapThenHold").isEmpty { parts.append("tap then hold \(text("tapThenHold"))") }
            return parts.joined(separator: ", ")
        case .action: return detail ?? "the keyboard's own"
        case .qmk: return detail ?? "a QMK keycode's default led"
        case nil: return "?"
        }
    }

    /// Its default led as the app shows it.
    var ledColour: NSColor? {
        if let name = led as? String { return Theme.qmkColour(name) }
        if let hs = led as? [Int], hs.count == 2 { return NSColor(hue: CGFloat(hs[0]) / 255, saturation: CGFloat(hs[1]) / 255, brightness: 1, alpha: 1) }
        return nil
    }
}

/// layers.json's keycodes, this Mac's copy (HomeBase.layersFile), with the keyboard's factory file's to compare with; or
/// the board template's being edited (BoardTemplates.editing), with the template as last committed.
final class CustomKeycodeStore {
    static let shared = CustomKeycodeStore()
    static let didChange = Notification.Name("CustomKeycodesDidChange")

    private(set) var keycodes: [String: [String: Any]] = [:]
    /// The factory file's (layers-factory.json); nil when it has none (firmware from before the keycodes), so nothing
    /// is marked changed.
    private(set) var factory: [String: [String: Any]]?
    /// The keyboard's own keycodes (keyboard actions), as layer-names.json or the repo's headers list them.
    private(set) var actions: [(name: String, detail: String)] = []
    /// layers.json's layers, in order: a layer name's number.
    private(set) var layerNames: [String] = []
    private(set) var problem: String?
    /// The keyboard's own keycodes' numbers (keyboard-keycodes.json, which the host writes), for checking an expression
    /// that names one; an action the keyboard hasn't listed yet gets a stand-in number.
    private(set) var keyboardNumbers: [String: Int] = [:]
    private var layersDoc: [String: Any] = [:]
    /// Set for the offscreen renders: the store reads this file instead, and never writes.
    var fixedFile: URL?
    private var stamp: [Date?] = []

    private var file: URL? { fixedFile ?? BaseLayers.layersFile }
    /// The template being edited, never for the renders.
    private var editing: BoardTemplate? { fixedFile == nil ? BoardTemplates.editing : nil }
    private var stampFile: URL?
    private var configDir: URL { HomeBase.configDir }

    private static func modified(_ url: URL?) -> Date? {
        url.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
    }

    private static func read(_ url: URL?) -> [String: Any]? {
        url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    /// Reads the files again if any changed. True if it did.
    @discardableResult
    func reloadIfChanged() -> Bool {
        let factoryFile = configDir.appendingPathComponent(BaseLayers.factoryName)
        // the renders' fixtures have their own layer-names.json beside the layers.json
        let namesFile = fixedFile.map { $0.deletingLastPathComponent().appendingPathComponent(BaseLayers.namesName) }
            ?? configDir.appendingPathComponent(BaseLayers.namesName)
        let template = fixedFile == nil ? FirmwareRepo.templateFile : nil
        let editing = editing
        let now = [file, factoryFile, template, namesFile, fixedFile == nil ? BoardTemplates.gitIndex : nil].map(Self.modified)
        guard now != stamp || file != stampFile || keycodes.isEmpty && problem == nil else { return false }
        stamp = now
        stampFile = file
        guard let doc = Self.read(file) else {
            problem = file == nil ? (FirmwareRepo.problem ?? "No layers.json.") : "Can't read \(file!.path)."
            keycodes = [:]
            return true
        }
        problem = nil
        layersDoc = doc
        keycodes = doc["keycodes"] as? [String: [String: Any]] ?? [:]
        layerNames = (doc["layers"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        // the template at the board's version (phase 4), else the keyboard's factory file, else the repo's template
        // (the firmware's board-templates.md)
        let atVersion = fixedFile == nil ? BoardTemplates.boardDefaults(doc).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } : nil
        factory = fixedFile == nil ? (atVersion ?? Self.read(factoryFile) ?? Self.read(template))?["keycodes"] as? [String: [String: Any]] : nil
        if let editing {
            // a template's: against itself as last committed, so its unreleased edits show
            let committed = BoardTemplates.committed(editing).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            factory = committed?["keycodes"] as? [String: [String: Any]] ?? keycodes
        }
        let names: KeymapNames
        if editing != nil, let repo = FirmwareRepo.url {
            names = KeymapNames(repo: repo)
        } else if let n = Self.read(namesFile) {
            names = KeymapNames(names: n)
        } else if let repo = FirmwareRepo.url, FirmwareRepo.problem == nil, fixedFile == nil {
            names = KeymapNames(repo: repo)
        } else {
            names = KeymapNames()
        }
        actions = names.entries.filter { $0.detail == "the keymap's own keycode" || $0.detail == "the keyboard's own keycode" }
        var numbers = Self.read(fixedFile == nil ? configDir.appendingPathComponent("keyboard-keycodes.json") : nil) as? [String: Int] ?? [:]
        for (i, a) in actions.enumerated() where numbers[a.name] == nil { numbers[a.name] = 0x7E00 + i }
        keyboardNumbers = numbers
        return true
    }

    /// Where a keycode is named: the layers whose cells use it, the other keycodes made from it, and the app profiles
    /// (profiles.json next to the config).
    func uses(_ name: String) -> [String] {
        func names(_ v: Any) -> Bool {
            if let s = v as? String { return s.matches(of: #/[A-Za-z_][A-Za-z0-9_]*/#).contains { s[$0.range] == name } }
            if let a = v as? [Any] { return a.contains(where: names) }
            if let d = v as? [String: Any] { return d.values.contains(where: names) }
            return false
        }
        var out: [String] = []
        for layer in layersDoc["layers"] as? [[String: Any]] ?? [] where layer.contains(where: { $0.key != "name" && names($0.value) }) {
            out.append(layer["name"] as? String ?? "?")
        }
        out += keycodes.filter { $0.key != name && names($0.value) }.map(\.key).sorted()
        // a template's keycodes aren't the profiles' business: they name the board's
        if editing == nil, let profiles = Self.read(fixedFile == nil ? configDir.appendingPathComponent("profiles.json") : nil)?["profiles"] as? [String: Any] {
            out += profiles.filter { names($0.value) }.map { "the \($0.key) profile" }.sorted()
        }
        return out
    }

    /// Whether a value (a cell, a slot, an entry) names a keycode, as a whole word.
    static func names(_ v: Any, _ name: String) -> Bool {
        if let s = v as? String { return s.matches(of: #/[A-Za-z_][A-Za-z0-9_]*/#).contains { s[$0.range] == name } }
        if let a = v as? [Any] { return a.contains { names($0, name) } }
        if let d = v as? [String: Any] { return d.values.contains { names($0, name) } }
        return false
    }

    /// The other keycodes made from one: these the tab can't take it off by itself.
    func keycodesUsing(_ name: String) -> [String] {
        keycodes.filter { $0.key != name && Self.names($0.value, name) }.map(\.key).sorted()
    }

    private var profilesFile: ProfilesFile? {
        fixedFile == nil && editing == nil ? ProfilesFile(configPath: configDir.appendingPathComponent("qmk-hid-host.json").path) : nil
    }

    /// What deleting a keycode everywhere took away, for its undo.
    struct Removal {
        let name: String
        let entry: [String: Any]?
        let layers: Any?
        let profiles: [(name: String, profile: [String: Any])]
    }

    /// Deletes a keycode and takes it off every key and profile slot that has it, in one go: a layer's key goes back to
    /// the keyboard's factory key (layers-factory.json), or transparent when that one is this keycode too, and its led
    /// with it if it's still the keycode's default (copied when it was placed); a profile slot loses the keycode, and its
    /// led the same way. Refused while another keycode is made from it.
    func deleteEverywhere(_ name: String) throws -> Removal {
        guard fixedFile == nil, let url = file else { throw KeycodeError(message: FirmwareRepo.problem ?? "No layers.json to save to.") }
        let using = keycodesUsing(name)
        guard using.isEmpty else { throw KeycodeError(message: "\(name) is part of \(using.joined(separator: ", ")): change those first.") }
        guard var root = Self.read(url) else { throw KeycodeError(message: "Can't read \(url.path).") }
        var map = root["keycodes"] as? [String: Any] ?? [:]
        let entry = map[name] as? [String: Any]
        let ownLed = entry?["led"]
        let oldLayers = root["layers"]
        let factoryLayers = (Self.read(configDir.appendingPathComponent(BaseLayers.factoryName))?["layers"] as? [[String: Any]] ?? [])
        func sameLed(_ a: Any?, _ b: Any?) -> Bool {
            guard let a, let b else { return false }
            return NSArray(array: [a]).isEqual(to: [b])
        }
        var layers = root["layers"] as? [[String: Any]] ?? []
        for li in layers.indices {
            let factory = factoryLayers.first { $0["name"] as? String == layers[li]["name"] as? String }
            for (keyPart, ledPart) in [("keys", "leds"), ("encoders", nil), ("pedalKeys", "pedalLeds")] as [(String, String?)] {
                guard var rows = layers[li][keyPart] as? [[Any]] else { continue }
                var leds = ledPart.flatMap { layers[li][$0] as? [[Any]] }
                for r in rows.indices {
                    for c in rows[r].indices where Self.names(rows[r][c], name) {
                        let fKey = (factory?[keyPart] as? [[Any]]).flatMap { r < $0.count && c < $0[r].count ? $0[r][c] : nil }
                        let usable = fKey.map { !Self.names($0, name) } ?? false
                        rows[r][c] = usable ? fKey! : "_______"
                        guard let ledPart, var l = leds, r < l.count, c < l[r].count, sameLed(l[r][c], ownLed) else { continue }
                        let fLed = (factory?[ledPart] as? [[Any]]).flatMap { r < $0.count && c < $0[r].count ? $0[r][c] : nil }
                        l[r][c] = usable ? (fLed ?? "___t___") : "___t___"
                        leds = l
                    }
                }
                layers[li][keyPart] = rows
                if let ledPart, let leds { layers[li][ledPart] = leds }
            }
            if layers[li].contains(where: { $0.key != "name" && Self.names($0.value, name) }) {
                throw KeycodeError(message: "\(name) is somewhere on \(layers[li]["name"] as? String ?? "a layer") this can't take it off: change it there first.")
            }
        }
        // the profiles first: if one can't be written, layers.json hasn't changed
        var changedProfiles: [(name: String, profile: [String: Any])] = []
        if let pf = profilesFile {
            try pf.load()
            for (pname, profile) in pf.profiles where Self.names(profile, name) {
                var p = profile
                var slots = p["slots"] as? [String: [String: Any]] ?? [:]
                for (slot, spec) in slots where Self.names(spec, name) {
                    var s = spec
                    for (field, ledField) in [("keycode", "led"), ("ccw", "ccwLed"), ("cw", "cwLed")] where s[field].map({ Self.names($0, name) }) == true {
                        s[field] = nil
                        if sameLed(s[ledField], ownLed) { s[ledField] = nil }
                    }
                    slots[slot] = s.isEmpty ? nil : s
                }
                p["slots"] = slots
                if Self.names(p, name) { throw KeycodeError(message: "\(name) is somewhere in the \(pname) profile this can't take it off: change it there first.") }
                changedProfiles.append((pname, profile))
                try pf.save(name: pname, replacing: nil, profile: p)
            }
        }
        root["layers"] = layers
        map[name] = nil
        root["keycodes"] = map
        do { try LayerFile.write(root, to: url) } catch {
            throw KeycodeError(message: "Can't write \(url.lastPathComponent): \(error.localizedDescription)")
        }
        stamp = []
        reloadIfChanged()
        NotificationCenter.default.post(name: Self.didChange, object: self)
        return Removal(name: name, entry: entry, layers: oldLayers, profiles: changedProfiles)
    }

    /// Undoes deleteEverywhere: the keycode, the layers and the profiles as they were.
    func restore(_ removal: Removal) throws {
        guard fixedFile == nil, let url = file, var root = Self.read(url) else { throw KeycodeError(message: "Can't read layers.json.") }
        if let pf = profilesFile {
            for (pname, profile) in removal.profiles { try pf.restore(name: pname, profile: profile, popHistory: true) }
        }
        var map = root["keycodes"] as? [String: Any] ?? [:]
        map[removal.name] = removal.entry
        root["keycodes"] = map
        if let layers = removal.layers { root["layers"] = layers }
        do { try LayerFile.write(root, to: url) } catch {
            throw KeycodeError(message: "Can't write \(url.lastPathComponent): \(error.localizedDescription)")
        }
        stamp = []
        reloadIfChanged()
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    func keycode(_ name: String) -> CustomKeycode? { keycodes[name].map { CustomKeycode(name: name, entry: $0) } }

    /// Every keycode for the list: the file's, then the keyboard actions it has no entry for, by name.
    var all: [CustomKeycode] {
        var out = keycodes.map { CustomKeycode(name: $0.key, entry: $0.value) }
        for a in actions where keycodes[a.name] == nil {
            out.append(CustomKeycode(name: a.name, entry: ["kind": "action"]))
        }
        return out.sorted { $0.name < $1.name }
    }

    func isAction(_ name: String) -> Bool { actions.contains { $0.name == name } }

    /// Whether a keycode differs from the factory file's (a new one counts); false with no factory keycodes at all.
    func isChanged(_ name: String) -> Bool {
        guard let factory else { return false }
        guard let mine = keycodes[name] else { return factory[name] != nil }
        guard let theirs = factory[name] else { return true }
        return !NSDictionary(dictionary: mine).isEqual(to: theirs)
    }

    func factoryEntry(_ name: String) -> [String: Any]? { factory?[name] }

    /// A placed keycode's default led, as layers.json writes one (a name or [h, s]), if it has one.
    func led(for keycode: String) -> Any? {
        keycodes[keycode.trimmingCharacters(in: .whitespaces)]?["led"]
    }

    /// The custom keycodes as numbers, for checking a profile slot (the keyboard's own numbers, `custom`, given): the
    /// single ones as they resolve, and the behaviours in name order from one past the keymap's own keycodes, as the host
    /// numbers them (`custom_keycodes.rs`, `behaviour_base`; the host leaves out a bad one, which this doesn't).
    func numbers(custom: [String: Int]) -> [String: Int] {
        var out: [String: Int] = [:]
        for k in all {
            guard let expr = try? k.expression() else { continue }
            if let v = try? value(of: expr, custom: custom) { out[k.name] = v }
        }
        if let top = custom.values.filter({ (0x7E40...0x7FFF).contains($0) }).max() {
            let behaviours = all.filter { $0.kind?.isBehaviour == true }.map(\.name).sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
            for (i, name) in behaviours.enumerated() { out[name] = top + 1 + i }
        }
        return out
    }

    /// An expression as a number: the custom keycodes it names expanded, then layer names as their numbers.
    func value(of expression: String, custom: [String: Int]) throws -> Int {
        var s = expression
        for _ in 0..<8 {
            let next = Self.substitute(s) { word in self.keycode(word).flatMap { try? $0.expression() } }
            if next == s { break }
            s = next
        }
        s = Self.substitute(s) { word in self.layerNames.firstIndex(of: word).map(String.init) }
        return try keycodeValue(s, custom: custom)
    }

    /// Each word (letters, digits and _) that `with` names, replaced, as the host's layers.rs `substitute` does.
    static func substitute(_ text: String, with: (String) -> String?) -> String {
        var out = "", word = ""
        for c in text {
            if c.isLetter || c.isNumber || c == "_" {
                word.append(c)
            } else {
                out += with(word).flatMap { word.isEmpty ? nil : $0 } ?? word
                word = ""
                out.append(c)
            }
        }
        return out + (word.isEmpty ? "" : with(word) ?? word)
    }

    /// The search list's entries for them, with their words; behaviours too, which resolve once the firmware has them.
    func candidates() -> [KeycodeCandidate] {
        all.filter { $0.kind != .qmk && $0.kind != .action }.map {
            KeycodeCandidate(keycode: $0.name, title: $0.name, detail: [$0.words, $0.detail].compactMap { $0 }.joined(separator: "  ·  "),
                             group: "Custom keycodes")
        }
    }

    /// Sets (or, with nil, deletes) one keycode in this Mac's layers.json, read fresh so nothing else in it changes.
    func set(_ name: String, _ entry: [String: Any]?) throws {
        guard fixedFile == nil, let url = file else { throw KeycodeError(message: FirmwareRepo.problem ?? "No layers.json to save to.") }
        guard var root = Self.read(url) else { throw KeycodeError(message: "Can't read \(url.path).") }
        var map = root["keycodes"] as? [String: Any] ?? [:]
        map[name] = entry
        root["keycodes"] = map
        do { try LayerFile.write(root, to: url) } catch {
            throw KeycodeError(message: "Can't write \(url.lastPathComponent): \(error.localizedDescription)")
        }
        stamp = []
        reloadIfChanged()
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    /// Why saving a behaviour would go past what the keyboard holds, or nil: the host would leave it (or one after it)
    /// out of layers.bin.
    func limitProblem(_ name: String, _ entry: [String: Any]) -> String? {
        var all = keycodes
        all[name] = entry
        let behaviours = all.values.filter { ($0["kind"] as? String).flatMap(KeycodeKind.init)?.isBehaviour == true }
        if behaviours.count > BehaviourLimits.behaviours {
            return "The keyboard runs \(BehaviourLimits.behaviours) texts, macros and tap / holds at most: this would make \(behaviours.count)."
        }
        let pool = behaviours.reduce(0) { $0 + CustomKeycode.poolBytes($1) }
        if pool > BehaviourLimits.pool {
            return "The keyboard keeps \(BehaviourLimits.pool) bytes of texts and macros: these would take \(pool)."
        }
        return nil
    }

    /// Why a name can't be a new keycode, or nil.
    func nameProblem(_ name: String, kind: KeycodeKind) -> String? {
        if name.isEmpty { return "Name it." }
        guard name.wholeMatch(of: #/[A-Za-z][A-Za-z0-9_]{0,23}/#) != nil else {
            return "A name is a letter, then letters, digits or _, up to 24."
        }
        if kind == .qmk { return qmkKeycodes[name] == nil ? "\(name) isn't a QMK keycode." : nil }
        if qmkKeycodes[name] != nil || qmkFunctions[name] != nil { return "\(name) is a QMK keycode already." }
        if layerNames.contains(name) { return "\(name) is a layer." }
        if isAction(name) { return "\(name) is one of the keyboard's own." }
        return nil
    }
}
