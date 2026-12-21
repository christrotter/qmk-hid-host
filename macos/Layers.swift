import AppKit

// The keyboard's base layers (the firmware's layers-on-keyboard.md, phase 4). With a keyboard on firmware 5.18.0 or
// later the layers are layers.json, the one source of truth: this Mac's copy is the firmware repo's file at home base,
// a cache next to the config away, and the host syncs it with the keyboard's and builds layers.bin from it. The factory
// layers (layers-factory.json, for the dots and Use Factory) and the names the cells use (layer-names.json: colours,
// the keymap's keycodes and defines) are the keyboard's own, pulled by the host next to the config; at home base the
// repo stands in until a keyboard has been seen. With older firmware the host keeps the old overlay
// (layers-overlay.json over the repo's layers.json, the firmware's layers-overlay.md), and so does this.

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
    /// The board template the firmware is built from (the firmware's board-templates.md): the defaults, until a
    /// keyboard has given its own layers-factory.json.
    static var templateFile: URL? { url?.appendingPathComponent(keyboardPath + "/board-templates/arcboard-mk22/template.json") }

    /// Why the repo can't be used, or nil.
    static var problem: String? {
        guard let url else { return "No firmware repo: choose your qmk_firmware folder in Settings." }
        guard let layersFile, FileManager.default.fileExists(atPath: layersFile.path) else {
            return "\(url.path) has no \(keymapPath)/layers.json. Choose your qmk_firmware folder in Settings."
        }
        return nil
    }
}

/// The home base switch: whether this Mac makes firmware changes, so its layers.json is the repo's. home-base.json next
/// to the config, `{"homeBase": true, "repo": "<qmk_firmware>"}`, which the host reads too (its layer_file.rs
/// HomeBase); without one, this Mac is the home base if the repo is found. The host writes `handedOverTo` and
/// `handedOverAt` into it when another Mac took over.
enum HomeBase {
    /// The config folder, set at launch.
    static var configDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/qmk-hid-host")
    static var file: URL { configDir.appendingPathComponent("home-base.json") }

    static var saved: [String: Any]? {
        (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    /// Whether the question was answered (or the switch set) on this Mac.
    static var decided: Bool { saved?["homeBase"] is Bool }

    static var isOn: Bool { saved?["homeBase"] as? Bool ?? (FirmwareRepo.problem == nil) }

    /// Sets the switch (and the repo the host should use), dropping any hand-over note.
    static func set(_ on: Bool) {
        var out: [String: Any] = ["homeBase": on]
        if let repo = FirmwareRepo.url { out["repo"] = repo.path }
        if !on, let saved, saved["homeBase"] as? Bool == false {
            for key in ["handedOverTo", "handedOverAt"] { out[key] = saved[key] }
        }
        if let data = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]) {
            try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }

    /// Another Mac became the home base: its name and when the host saw it.
    static var handedOver: (name: String, at: String)? {
        guard let saved, saved["homeBase"] as? Bool == false, let to = saved["handedOverTo"] as? [String: Any] else { return nil }
        return (to["name"] as? String ?? "Another Mac", saved["handedOverAt"] as? String ?? "")
    }

    /// This Mac's name and id, as the host keeps them in sync/state.json, for layers.json's homeBase.
    static var me: (name: String, id: String)? {
        guard let data = try? Data(contentsOf: configDir.appendingPathComponent("sync/state.json")),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = state["machine"] as? String, let id = state["id"] as? String, !id.isEmpty else { return nil }
        return (name, id)
    }

    /// This Mac's layers.json: the repo's at home base, the cache next to the config away.
    static var layersFile: URL? { isOn ? FirmwareRepo.layersFile : configDir.appendingPathComponent("layers.json") }
}

/// A layer's colour as layers.json writes it, the same values as an app profile's: a QMK colour name, or [hue, sat].
enum LayerColour: Equatable {
    case name(String)
    case hueSat(Int, Int)

    init?(json: Any?) {
        if let name = json as? String, !name.isEmpty {
            self = .name(name)
        } else if let hs = json as? [Int], hs.count == 2 {
            self = .hueSat(hs[0], hs[1])
        } else {
            return nil
        }
    }

    /// As layers.json and a colour popup (`ColourPopup.value`) have it.
    var json: Any {
        switch self {
        case .name(let name): return name
        case .hueSat(let h, let s): return [h, s]
        }
    }
}

/// One layer of layers.json. A host layer (`_APP`) has no keys of its own: the host fills it from the profiles.
struct BaseLayer: Equatable {
    let name: String // "_QWERTY"
    let host: Bool
    /// The layer's own fields, as an app profile has them (firmware 5.20.0): its name on the keyboard's screens (up to
    /// 8 characters; without one `title`) and its colour (the layer fin, WLED's layer segment; without one white).
    var label: String? = nil
    var colour: LayerColour? = nil
    var keys: [String] // LAYOUT's order, 74
    var leds: [String] // LEDMAP's order, 58: the four key rows, then the thumbs
    var dpad: [String] // DPADMAP's order: each half's four, counter-clockwise from 12 o'clock, left then right
    var encoders: [[String]] // [ccw, cw] x 6: left top lower, left top upper, left ring, then the right's
    var encoderLeds: [[String]] // [own, ccw, cw] x 6, in encoders' order; layers.json's optional encoderLeds (firmware 5.17.0)
    /// The foot pedals' cells (the pedals' layers-on-pedals.md: their layers are the keyboard's): each foot's left, toe,
    /// ball, right, left foot first. layers.json's optional pedalKeys and pedalLeds; without them transparent.
    var pedalKeys: [String] = Array(repeating: "_______", count: BaseLayers.pedalCount)
    var pedalLeds: [String] = Array(repeating: "___t___", count: BaseLayers.pedalCount)
    /// The wing's led panel: each half's logo, then its surround, the left half first. layers.json's optional
    /// panelLeds; without them transparent. The keyboard reads them from firmware 5.28.0.
    var panelLeds: [String] = Array(repeating: "___t___", count: BaseLayers.panelCount)
    /// Each key led's and dpad led's animation (the firmware's led-animations.md, R1; firmware 5.30.0), in leds' and
    /// dpad's order: `___t___` (none), a preset's name, or a tuned cell as its JSON text (`{"period": 4000, "preset":
    /// "breathe"}`, BaseLayers.animCell). layers.json's optional ledAnims and dpadAnims; without them none.
    var ledAnims: [String] = Array(repeating: "___t___", count: BaseLayers.ledCount)
    var dpadAnims: [String] = Array(repeating: "___t___", count: BaseLayers.dpadCount)
    /// Each encoder's still colour's animation and its turn style (R4, firmware 5.33.0), in encoders' order: the first
    /// a cell as ledAnims', the second `___t___`, `sides` or `meter`. layers.json's optional encoderAnims and
    /// encoderTurns, one row of six each.
    var encoderAnims: [String] = Array(repeating: "___t___", count: BaseLayers.encoderCount)
    var encoderTurns: [String] = Array(repeating: "___t___", count: BaseLayers.encoderCount)
    /// Each pedal led's animation (R6, the pedals 1.6.0), in pedalLeds' order, a cell as ledAnims'. layers.json's
    /// optional pedalAnims, the last of a layer's parts; the pedals take them from the host's layer block.
    var pedalAnims: [String] = Array(repeating: "___t___", count: BaseLayers.pedalCount)
    /// The layer's own animation (R2, firmware 5.31.0): `___t___` (none), a preset's name, or a cell's JSON text with its
    /// tuning and `targets` (`leds`, `fin`, `wled`; leds and fin without). layers.json's optional `animation`.
    var animation = "___t___"
    /// The layer's trackball settings (the firmware's trackball-and-haptics.md, T1; firmware 5.36.0): layers.json's
    /// optional `trackball`, each field left out falling through (Trackball.swift).
    var trackball = LayerTrackball()
    /// Haptics (the firmware's trackball-and-haptics.md, T2; firmware 5.38.0): the layer's own `haptic` (each device's
    /// effect and when keys buzz), each key's (`haptics`, keys' order) and each encoder turn's (`encoderHaptics`,
    /// [ccw, cw] in encoders' order); all optional in layers.json, each left out falling through (Haptics.swift).
    var haptic = LayerHaptic()
    var haptics: [HapticCell] = Array(repeating: HapticCell(), count: BaseLayers.keyCount)
    var encoderHaptics: [[HapticCell]] = Array(repeating: [HapticCell(), HapticCell()], count: BaseLayers.encoderCount)

    var title: String { name.hasPrefix("_") ? String(name.dropFirst()) : name }
    /// What the keyboard's screens show for it.
    var shownLabel: String { label ?? title }
    /// Its colour as a swatch, or nil without one.
    var nsColour: NSColor? { colour.flatMap { profileColour($0.json) } }
}

/// The keyboard's layers as the editor shows them, the factory layers they're compared with, and the names the cells
/// use. Reread when any of their files, the switch or the repo setting changes.
final class BaseLayers {
    enum Source {
        case layerFile // layers.json, saved whole (firmware 5.18.0)
        case overlay // layers-overlay.json over the repo's layers.json (older firmware)
    }

    private(set) var source = Source.layerFile
    /// What the dots and Use Default compare with: the keyboard's layers-factory.json, the template its firmware was
    /// built from (the repo's layers.json with the overlay; the repo's template when no keyboard has been seen).
    private(set) var factory: [BaseLayer] = []
    /// The layers as the keyboard should run them: layers.json (or the factory layers with the overlay over them).
    private(set) var layers: [BaseLayer] = []
    private(set) var colours = LedColours(defines: [:])
    private(set) var keymap = KeymapNames()
    private(set) var problem: String?
    /// The layer file's own homeBase, if it names one: the Mac that keeps the repo's copy.
    private(set) var homeBase: (name: String, id: String)?
    /// layers.json as read, written back with the edited layers replaced; or layers-overlay.json, the same way.
    private var doc: [String: Any] = [:]
    private var overlay: [String: Any] = [:]
    /// The config folder, next to profiles.json. Set by the window.
    var configDir: URL?
    var overlayFile: URL? { configDir?.appendingPathComponent(Self.overlayName) }
    /// The files read, by path and modification time, to tell when to read them again.
    private var loaded: [String] = []
    private var savedFile: (path: String, modified: Date?)?

    static let keyCount = 74, ledCount = 58, dpadCount = 8, encoderCount = 6, encoderLedCount = 3, pedalCount = 8, panelCount = 4
    static let overlayName = "layers-overlay.json"
    static let factoryName = "layers-factory.json", namesName = "layer-names.json"

    private static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// The board template being edited instead of the board (board-templates.md), as last read.
    private(set) var template: BoardTemplate?

    /// The layers file shown and saved: the template being edited, else this Mac's layers.json.
    static var layersFile: URL? { BoardTemplates.editing?.url ?? HomeBase.layersFile }

    /// The file a save writes: layers.json (or the template), or the overlay.
    var savedURL: URL? { source == .layerFile ? Self.layersFile : overlayFile }

    /// Which file the host builds the keyboard's layers from, as its layers-status.json says: the overlay only with
    /// firmware older than 5.18.0.
    private func readSource() -> Source {
        guard let configDir,
              let data = try? Data(contentsOf: configDir.appendingPathComponent("layers-status.json")),
              let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .layerFile }
        return status["source"] as? String == Self.overlayName ? .overlay : .layerFile
    }

    /// Rereads the layers and names if any of their files, the switch or the repo setting changed. Returns true if
    /// anything was reread.
    @discardableResult
    func reloadIfChanged() -> Bool {
        let template = BoardTemplates.editing
        // a template is a layer file, whatever the keyboard runs
        let source = template == nil ? readSource() : .layerFile
        let configDir = configDir ?? HomeBase.configDir
        let factoryFile = configDir.appendingPathComponent(Self.factoryName)
        let namesFile = configDir.appendingPathComponent(Self.namesName)
        let files: [URL?] = [HomeBase.layersFile, FirmwareRepo.layersFile, FirmwareRepo.templateFile, factoryFile, namesFile, overlayFile,
                             template?.url, BoardTemplates.gitIndex, BoardMarks.url(in: configDir)]
        let stamp = ["\(source)", "\(HomeBase.isOn)", template?.id ?? "-"] + files.map { url in
            url.map { "\($0.path) \(Self.modified($0)?.timeIntervalSince1970 ?? 0)" } ?? "-"
        }
        guard stamp != loaded else { return false }
        loaded = stamp
        self.source = source
        self.template = template
        problem = nil
        factory = []
        layers = []
        homeBase = nil
        let have = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        // the names: the keyboard's, else the repo's; a template's always the repo's, whose firmware it is
        if template != nil, let repo = FirmwareRepo.url {
            colours = LedColours(repo: repo)
            keymap = KeymapNames(repo: repo)
        } else if have(namesFile), let data = try? Data(contentsOf: namesFile), let names = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            colours = LedColours(names: names)
            keymap = KeymapNames(names: names)
        } else if let repo = FirmwareRepo.url, FirmwareRepo.problem == nil {
            colours = LedColours(repo: repo)
            keymap = KeymapNames(repo: repo)
        } else {
            colours = LedColours(defines: [:])
            keymap = KeymapNames()
        }
        do {
            switch source {
            case .overlay:
                if let problem = FirmwareRepo.problem { throw BadFile(errorDescription: problem) }
                let file = FirmwareRepo.layersFile!
                factory = try Self.parse(Data(contentsOf: file))
                overlay = overlayFile.flatMap { try? Data(contentsOf: $0) }
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                layers = factory.map(applied)
            case .layerFile where template != nil:
                let file = template!.url
                let data = try Data(contentsOf: file)
                doc = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
                layers = try Self.parse(data)
                // the change dots: against the template as last committed, so its unreleased edits show
                factory = BoardTemplates.committed(template!).flatMap { try? Self.parse($0) } ?? layers
            case .layerFile:
                guard let file = HomeBase.layersFile else { throw BadFile(errorDescription: FirmwareRepo.problem ?? "no firmware repo") }
                guard have(file) else {
                    throw BadFile(errorDescription: HomeBase.isOn ? (FirmwareRepo.problem ?? "no \(file.path)")
                        : "this Mac is away, so its layers come from the keyboard. Connect it, and the host brings them over.")
                }
                let data = try Data(contentsOf: file)
                doc = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
                layers = try Self.parse(data)
                if let home = doc["homeBase"] as? [String: Any], let id = home["id"] as? String {
                    homeBase = (home["name"] as? String ?? "another Mac", id)
                }
                // the dots: the template at the board's version (phase 4), else the keyboard's factory file, else the repo's
                let template = FirmwareRepo.templateFile.flatMap { have($0) ? $0 : nil }
                let factorySource = have(factoryFile) ? factoryFile : template ?? file
                factory = BoardTemplates.boardDefaults(doc).flatMap { try? Self.parse($0) }
                    ?? (try? Self.parse(Data(contentsOf: factorySource))) ?? layers
            }
        } catch {
            problem = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            factory = []
            layers = []
        }
        // an upgrade's marks: the cells that still have the value they came in with (none while editing a template)
        marks = nil
        if template == nil, source == .layerFile, let m = BoardMarks.read(in: configDir) {
            let now = TemplateMerge.cells(doc)
            let cells = Set(m.cells.filter { TemplateMerge.same(now[$0.key], $0.value) }.map(\.key))
            if !cells.isEmpty { marks = (m.reason, cells) }
        }
        savedFile = savedURL.map { ($0.path, Self.modified($0)) }
        return true
    }

    struct BadFile: LocalizedError {
        let errorDescription: String?
    }

    static let keyRows = [12, 12, 12, 12, 10, 6, 10], ledRows = [12, 12, 12, 12, 10] // gen-layers.py's KEY_ROWS, LED_ROWS

    // MARK: cells

    /// A cell's name: `layer.part.row.column`, in layers.json's rows, as the overlay and the host name them.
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

    /// The cells of a layer that differ from another, by name.
    static func differences(_ a: BaseLayer, _ b: BaseLayer) -> [String] {
        // Built up a part at a time: one long `+` chain is too much for older Swift's type checker.
        var fields: [String] = []
        if a.label != b.label { fields.append("\(a.name).label") }
        if a.colour != b.colour { fields.append("\(a.name).colour") }
        if a.animation != b.animation { fields.append("\(a.name).animation") }
        if a.trackball != b.trackball { fields.append("\(a.name).trackball") }
        if a.haptic != b.haptic { fields.append("\(a.name).haptic") }
        guard !a.host, !b.host else { return fields }
        var out = fields
        out.append(contentsOf: cells(of: a.name).filter { $0.get(a) != $0.get(b) }.map(\.key))
        for i in 0..<pedalCount {
            let at = "\(i / 4).\(i % 4)"
            if a.pedalKeys[i] != b.pedalKeys[i] { out.append("\(a.name).pedalKeys.\(at)") }
            if a.pedalLeds[i] != b.pedalLeds[i] { out.append("\(a.name).pedalLeds.\(at)") }
            if a.pedalAnims[i] != b.pedalAnims[i] { out.append("\(a.name).pedalAnims.\(at)") }
        }
        for i in 0..<panelCount where a.panelLeds[i] != b.panelLeds[i] { out.append("\(a.name).panelLeds.\(i / 2).\(i % 2)") }
        for i in 0..<ledCount where a.ledAnims[i] != b.ledAnims[i] { out.append(cell(a.name, "ledAnims", i, rows: ledRows)) }
        for i in 0..<dpadCount where a.dpadAnims[i] != b.dpadAnims[i] { out.append(cell(a.name, "dpadAnims", i, rows: [4, 4])) }
        for e in 0..<encoderCount where a.encoderAnims[e] != b.encoderAnims[e] { out.append("\(a.name).encoderAnims.0.\(e)") }
        for e in 0..<encoderCount where a.encoderTurns[e] != b.encoderTurns[e] { out.append("\(a.name).encoderTurns.0.\(e)") }
        for i in 0..<keyCount where a.haptics[i] != b.haptics[i] { out.append(cell(a.name, "haptics", i, rows: keyRows)) }
        for e in 0..<encoderCount {
            for d in 0..<2 where a.encoderHaptics[e][d] != b.encoderHaptics[e][d] { out.append("\(a.name).encoderHaptics.\(e).\(d)") }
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

    /// A layers.json led as the editor names it: its colour name, or `{h, s, 255}` for `[h, s]`, a colour without one.
    static func ledCell(_ value: Any) -> String? {
        if let s = value as? String { return s }
        guard let a = value as? [Int], a.count == 2, a.allSatisfy({ (0...255).contains($0) }) else { return nil }
        return "{\(a[0]), \(a[1]), 255}"
    }

    /// An editor led as layers.json writes it: a name as it is, `{h, s, 255}` as `[h, s]` (gen-layers.py's LED_HS).
    static func ledJSON(_ cell: String) -> Any {
        guard cell.hasPrefix("{") else { return cell }
        let numbers = cell.matches(of: #/\d+/#).compactMap { Int(cell[$0.range]) }
        return numbers.count >= 2 ? Array(numbers.prefix(2)) : cell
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

    /// Keys an upgrade brought in that still have the value it gave them (BoardMarks), and why: the board marks them.
    private(set) var marks: (reason: String, cells: Set<String>)?

    /// Whether a board part of a layer is one an upgrade brought in (any of its cells), for the board's marks.
    func isMarked(_ layer: String) -> ((BoardTarget) -> Bool)? {
        guard let marks, let saved = (doc["layers"] as? [[String: Any]])?.first(where: { $0["name"] as? String == layer }) else { return nil }
        // a flat index into a part's rows, as the file has them, to its cell name
        func cell(_ part: String, _ flat: Int) -> String {
            var i = flat
            for (r, row) in ((saved[part] as? [Any]) ?? []).enumerated() {
                let n = (row as? [Any])?.count ?? 0
                if i < n { return "\(layer).\(part).\(r).\(i)" }
                i -= n
            }
            return ""
        }
        return { target in
            let names: [String]
            switch target {
            case .key(let index, let led): names = [cell("keys", index), cell("haptics", index)] + (led.map { [cell("leds", $0), cell("ledAnims", $0)] } ?? [])
            case .dpad(let index, let led): names = [cell("keys", index), cell("haptics", index)] + (led.map { [cell("dpad", $0), cell("dpadAnims", $0)] } ?? [])
            case .encoder(let e):
                names = (0..<2).map { "\(layer).encoders.\(e).\($0)" } + (0..<3).map { "\(layer).encoderLeds.\(e).\($0)" }
                    + ["\(layer).encoderAnims.0.\(e)", "\(layer).encoderTurns.0.\(e)"]
                    + (0..<2).map { "\(layer).encoderHaptics.\(e).\($0)" }
            case .pedal(let i): names = [cell("pedalKeys", i), cell("pedalLeds", i), cell("pedalAnims", i)]
            case .panel(let i): names = [cell("panelLeds", i)]
            }
            return names.contains { marks.cells.contains($0) }
        }
    }

    /// Whether a layer's cell differs from the factory layer, for the board's marks.
    func isChanged(_ layer: BaseLayer, from factory: BaseLayer?) -> (BoardTarget) -> Bool {
        { target in
            guard let factory else { return false }
            switch target {
            case .key(let index, let led):
                return layer.keys[index] != factory.keys[index] || layer.haptics[index] != factory.haptics[index]
                    || led.map { layer.leds[$0] != factory.leds[$0] || layer.ledAnims[$0] != factory.ledAnims[$0] } == true
            case .dpad(let index, let led):
                return layer.keys[index] != factory.keys[index] || layer.haptics[index] != factory.haptics[index]
                    || led.map { layer.dpad[$0] != factory.dpad[$0] || layer.dpadAnims[$0] != factory.dpadAnims[$0] } == true
            case .encoder(let e):
                return layer.encoders[e] != factory.encoders[e] || layer.encoderLeds[e] != factory.encoderLeds[e]
                    || layer.encoderAnims[e] != factory.encoderAnims[e] || layer.encoderTurns[e] != factory.encoderTurns[e]
                    || layer.encoderHaptics[e] != factory.encoderHaptics[e]
            case .pedal(let i):
                return layer.pedalKeys[i] != factory.pedalKeys[i] || layer.pedalLeds[i] != factory.pedalLeds[i]
                    || layer.pedalAnims[i] != factory.pedalAnims[i]
            case .panel(let i): return layer.panelLeds[i] != factory.panelLeds[i]
            }
        }
    }

    /// Whether the file a save writes changed on disk since it was read, so edits made against the old one shouldn't
    /// be saved over it.
    var changedOnDisk: Bool {
        guard let url = savedURL else { return false }
        return savedFile?.path != url.path || savedFile?.modified != Self.modified(url)
    }

    /// Saves edited layers: into layers.json, each edited layer's cells replacing the file's, the rest of the file as
    /// it was; or, with older firmware, into the overlay. Throws a message to show; rereads the files after.
    func save(_ edited: [String: BaseLayer]) throws {
        // the Keycodes tab writes the same file's keycodes; a change to only those isn't one to refuse over
        let disk = source == .layerFile ? Self.layersFile.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } : nil
        let onlyKeycodes = disk.map { d in
            var a = d, b = doc
            a["keycodes"] = nil
            b["keycodes"] = nil
            return NSDictionary(dictionary: a).isEqual(to: b)
        } ?? false
        guard !changedOnDisk || onlyKeycodes else {
            throw BadFile(errorDescription: "\(savedURL?.lastPathComponent ?? "The file") changed on disk since it was read. Discard your changes to load it again.")
        }
        switch source {
        case .overlay: try saveOverlay(edited)
        case .layerFile:
            guard let url = Self.layersFile else { throw BadFile(errorDescription: "No layers.json to save to.") }
            var root = doc
            root["keycodes"] = disk?["keycodes"] ?? doc["keycodes"]
            var list = root["layers"] as? [[String: Any]] ?? []
            for i in list.indices {
                guard let name = list[i]["name"] as? String, let layer = edited[name] else { continue }
                // the layer's own fields, a host layer's too: left out when it has none, as gen-layers.py defaults them
                list[i]["label"] = layer.label
                list[i]["colour"] = layer.colour?.json
                guard !layer.host else { continue }
                list[i]["animation"] = layer.animation == "___t___" ? nil : Self.animJSON(layer.animation)
                list[i]["trackball"] = layer.trackball.json
                list[i]["haptic"] = layer.haptic.json
                list[i]["keys"] = LayerFile.rows(layer.keys, Self.keyRows)
                let json = { (cells: [String]) in cells.map(Self.ledJSON) }
                list[i]["leds"] = LayerFile.rows(layer.leds, Self.ledRows).map(json)
                list[i]["dpad"] = LayerFile.rows(layer.dpad, [4, 4]).map(json)
                list[i]["encoders"] = layer.encoders
                // optional in the file: kept if it was there, added once a colour isn't transparent
                if list[i]["encoderLeds"] != nil || layer.encoderLeds.joined().contains(where: { $0 != "___t___" }) {
                    list[i]["encoderLeds"] = layer.encoderLeds.map(json)
                }
                // the pedals' parts the same way: kept if there, added once a cell isn't transparent
                if list[i]["pedalKeys"] != nil || layer.pedalKeys.contains(where: { $0 != "_______" }) {
                    list[i]["pedalKeys"] = LayerFile.rows(layer.pedalKeys, [4, 4])
                }
                if list[i]["pedalLeds"] != nil || layer.pedalLeds.contains(where: { $0 != "___t___" }) {
                    list[i]["pedalLeds"] = LayerFile.rows(layer.pedalLeds, [4, 4]).map(json)
                }
                // and the wing panel's
                if list[i]["panelLeds"] != nil || layer.panelLeds.contains(where: { $0 != "___t___" }) {
                    list[i]["panelLeds"] = LayerFile.rows(layer.panelLeds, [2, 2]).map(json)
                }
                // and the led animations
                let anim = { (cells: [String]) in cells.map(Self.animJSON) }
                if list[i]["ledAnims"] != nil || layer.ledAnims.contains(where: { $0 != "___t___" }) {
                    list[i]["ledAnims"] = LayerFile.rows(layer.ledAnims, Self.ledRows).map(anim)
                }
                if list[i]["dpadAnims"] != nil || layer.dpadAnims.contains(where: { $0 != "___t___" }) {
                    list[i]["dpadAnims"] = LayerFile.rows(layer.dpadAnims, [4, 4]).map(anim)
                }
                if list[i]["encoderAnims"] != nil || layer.encoderAnims.contains(where: { $0 != "___t___" }) {
                    list[i]["encoderAnims"] = [anim(layer.encoderAnims)]
                }
                if list[i]["encoderTurns"] != nil || layer.encoderTurns.contains(where: { $0 != "___t___" }) {
                    list[i]["encoderTurns"] = [layer.encoderTurns]
                }
                if list[i]["pedalAnims"] != nil || layer.pedalAnims.contains(where: { $0 != "___t___" }) {
                    list[i]["pedalAnims"] = LayerFile.rows(layer.pedalAnims, [4, 4]).map(anim)
                }
                // and the haptics
                if list[i]["haptics"] != nil || layer.haptics.contains(where: { !$0.isTransparent }) {
                    list[i]["haptics"] = LayerFile.rows(layer.haptics, Self.keyRows).map { $0.map(\.json) }
                }
                if list[i]["encoderHaptics"] != nil || layer.encoderHaptics.joined().contains(where: { !$0.isTransparent }) {
                    list[i]["encoderHaptics"] = layer.encoderHaptics.map { $0.map(\.json) }
                }
            }
            root["layers"] = list
            try LayerFile.write(root, to: url)
        }
        reloadIfChanged()
    }

    /// Names this Mac as the keyboard's home base in layers.json (homeBase); the host pushes it, and the Mac that was the
    /// home base turns away on its next sync.
    func claimHomeBase(name: String, id: String) throws {
        guard source == .layerFile, template == nil, let url = HomeBase.layersFile, !doc.isEmpty else { return }
        var root = doc
        root["homeBase"] = ["name": name, "id": id]
        try LayerFile.format(root).write(to: url, options: .atomic)
        reloadIfChanged()
    }

    /// The overlay's save: each edited layer's cells that differ from the factory layer, replacing what the overlay
    /// had for it (a cell back to its factory value is dropped). The keymap's own names the cells use go in `defines`,
    /// so the host can build them.
    private func saveOverlay(_ edited: [String: BaseLayer]) throws {
        guard let overlayFile else { throw BadFile(errorDescription: "No place for \(Self.overlayName).") }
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
    }

    /// How many cells of a layer differ from the factory layer.
    func changeCount(_ name: String) -> Int {
        guard let layer = layers.first(where: { $0.name == name }), let base = factory.first(where: { $0.name == name }) else { return 0 }
        return Self.differences(layer, base).count
    }

    /// The pedals' own keycodes (KC_KB_RECT and the like), for a pedal's keycode search: as the pedals told the host
    /// (layers-status.json's pedals.keycodes), else from the pedals' keymap.h in the firmware repo. Never the keyboard's
    /// custom keycodes, whose numbers mean something else on the pedals.
    var pedalKeymap: KeymapNames {
        let detail = "the pedals' own keycode"
        if let configDir, let data = try? Data(contentsOf: configDir.appendingPathComponent("layers-status.json")),
           let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let names = (status["pedals"] as? [String: Any])?["keycodes"] as? [String], !names.isEmpty {
            return KeymapNames(entries: names.map { ($0, detail) })
        }
        guard let repo = FirmwareRepo.url,
              let text = try? String(contentsOf: repo.appendingPathComponent("keyboards/handwired/arcpedals_mk2/keymaps/christrotter/keymap.h"), encoding: .utf8),
              let line = text.split(separator: "\n").first(where: { $0.contains("define PEDAL_CUSTOM_KEYCODES") }) else { return KeymapNames() }
        let names = line.matches(of: #/X\(([A-Za-z0-9_]+)\)/#).map { String($0.output.1) }
        return KeymapNames(entries: names.map { ($0, detail) })
    }

    /// The text that names this Mac's layers, for the board's note.
    var sourceNote: String {
        switch source {
        case .overlay: return "the firmware's layout with your changes"
        case .layerFile: return HomeBase.isOn ? "the repo's layers.json" : "the keyboard's layers.json"
        }
    }

    /// An animation cell as BaseLayer keeps it: a name as it is, a tuned cell as its JSON text, fields sorted.
    static func animCell(_ value: Any) -> String? {
        switch value {
        case let s as String: return s
        case let d as [String: Any]: return LayerFile.pyValue(d)
        default: return nil
        }
    }

    /// An animation cell as layers.json has it.
    static func animJSON(_ cell: String) -> Any {
        guard cell.hasPrefix("{"), let data = cell.data(using: .utf8), let v = try? JSONSerialization.jsonObject(with: data) else { return cell }
        return v
    }

    /// The animation presets by name (layers.json's `animations`), the file's as read.
    var animationPresets: [String: [String: Any]] { doc["animations"] as? [String: [String: Any]] ?? [:] }

    static func parse(_ data: Data) throws -> [BaseLayer] {
        // a board (version 1) or a board template (format 1)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], root["version"] as? Int == 1 || root["format"] as? Int == 1,
              let list = root["layers"] as? [[String: Any]] else {
            throw BadFile(errorDescription: "expected {\"version\": 1, \"layers\": [...]}")
        }
        return try list.map { layer in
            guard let name = layer["name"] as? String else { throw BadFile(errorDescription: "a layer has no name") }
            let label = layer["label"] as? String, colour = LayerColour(json: layer["colour"])
            if layer["host"] as? Bool == true {
                return BaseLayer(name: name, host: true, label: label, colour: colour, keys: [], leds: [], dpad: [], encoders: [], encoderLeds: [])
            }
            // a led part's cells can be [h, s] too (a colour with no name), read as {h, s, 255}
            func row(_ value: Any, led: Bool = true) -> [String]? {
                guard let cells = value as? [Any] else { return nil }
                let out = led ? cells.compactMap(ledCell) : cells.compactMap { $0 as? String }
                return out.count == cells.count ? out : nil
            }
            func flat(_ field: String, _ count: Int) throws -> [String] {
                let led = ["leds", "dpad", "pedalLeds", "panelLeds"].contains(field)
                let cells = (layer[field] as? [Any])?.compactMap { row($0, led: led) }.flatMap { $0 } ?? []
                guard cells.count == count else { throw BadFile(errorDescription: "\(name): \(field) should have \(count) cells") }
                return cells
            }
            let encoders = layer["encoders"] as? [[String]] ?? []
            guard encoders.count == encoderCount, encoders.allSatisfy({ $0.count == 2 }) else {
                throw BadFile(errorDescription: "\(name): encoders should be \(encoderCount) [ccw, cw] pairs")
            }
            // optional: gen-layers.py takes a layer without it as all transparent
            let encoderLeds = (layer["encoderLeds"] as? [Any])?.compactMap { row($0) }
                ?? Array(repeating: Array(repeating: "___t___", count: encoderLedCount), count: encoderCount)
            guard encoderLeds.count == encoderCount, encoderLeds.allSatisfy({ $0.count == encoderLedCount }) else {
                throw BadFile(errorDescription: "\(name): encoderLeds should be \(encoderCount) [own, ccw, cw] triples")
            }
            var out = BaseLayer(name: name, host: false, label: label, colour: colour, keys: try flat("keys", keyCount), leds: try flat("leds", ledCount),
                                dpad: try flat("dpad", dpadCount), encoders: encoders, encoderLeds: encoderLeds)
            // optional: a layer without them has its pedals transparent
            if layer["pedalKeys"] != nil { out.pedalKeys = try flat("pedalKeys", pedalCount) }
            if layer["pedalLeds"] != nil { out.pedalLeds = try flat("pedalLeds", pedalCount) }
            if layer["panelLeds"] != nil { out.panelLeds = try flat("panelLeds", panelCount) }
            func anims(_ field: String, _ count: Int) throws -> [String]? {
                guard let rows = layer[field] as? [[Any]] else { return nil }
                let cells = rows.flatMap { $0 }.compactMap(animCell)
                guard cells.count == count else { throw BadFile(errorDescription: "\(name): \(field) should have \(count) cells") }
                return cells
            }
            if let a = try anims("ledAnims", ledCount) { out.ledAnims = a }
            if let a = layer["animation"].flatMap(animCell) { out.animation = a }
            out.trackball = LayerTrackball(json: layer["trackball"])
            out.haptic = LayerHaptic(json: layer["haptic"])
            if let rows = layer["haptics"] as? [[Any]] {
                let cells = rows.joined().map(HapticCell.init(json:))
                guard cells.count == keyCount else { throw BadFile(errorDescription: "\(name): haptics should have \(keyCount) cells") }
                out.haptics = cells
            }
            if let rows = layer["encoderHaptics"] as? [[Any]] {
                guard rows.count == encoderCount, rows.allSatisfy({ $0.count == 2 }) else {
                    throw BadFile(errorDescription: "\(name): encoderHaptics should be \(encoderCount) [ccw, cw] pairs")
                }
                out.encoderHaptics = rows.map { $0.map(HapticCell.init(json:)) }
            }
            if let a = try anims("dpadAnims", dpadCount) { out.dpadAnims = a }
            if let a = try anims("encoderAnims", encoderCount) { out.encoderAnims = a }
            if let a = try anims("pedalAnims", pedalCount) { out.pedalAnims = a }
            if let t = layer["encoderTurns"] as? [[Any]] {
                let cells = t.flatMap { $0 }.compactMap { $0 as? String }
                guard cells.count == encoderCount else { throw BadFile(errorDescription: "\(name): encoderTurns should have \(encoderCount) cells") }
                out.encoderTurns = cells
            }
            return out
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
    /// Each encoder's colours below the bottom layer, in the encoders' order: still, up, down, each `{h, s, v}`. The
    /// board template's `colours.encoders`, from layer-names.json's `encoders` (firmware 5.27.2); empty from older.
    let encoders: [[String]]
    /// The names a led can be set to in the editor, as the ledmaps use them: transparent, off and the base effect, the
    /// keyboard's colours (`RED` ... `BLACK`), then the keymap's (`TOG_NAV`, `SPACE`, ...), each in its file's order.
    let names: [String]

    init(defines: [String: String]) {
        self.defines = defines
        names = []
        encoders = []
    }

    /// From the keyboard's layer-names.json: each colour as `[h, s]`, in the file's order.
    init(names file: [String: Any]) {
        var defines: [String: String] = [:]
        var names: [String] = []
        for colour in file["colours"] as? [[String: Any]] ?? [] {
            guard let name = colour["name"] as? String, let v = colour["values"] as? [Int], v.count >= 2 else { continue }
            defines[name] = "{\(v[0]), \(v[1]), 255}"
            names.append(name)
        }
        let encoders = (file["encoders"] as? [[String: Any]] ?? []).map { e in
            ["still", "up", "down"].map { turn in
                guard let v = e[turn] as? [Int], v.count == 3 else { return "" }
                return "{\(v[0]), \(v[1]), \(v[2])}"
            }
        }
        self.init(defines: defines, names: names, encoders: encoders)
    }

    /// The repo's: its layer-names.json (gen-layers.py's, from the headers and the board template), else the headers.
    init(repo: URL) {
        let file = repo.appendingPathComponent(FirmwareRepo.keymapPath + "/layer-names.json")
        if let data = try? Data(contentsOf: file), let names = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            self.init(names: names)
            return
        }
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
        let special = ["___t___", "___o___", "___b___"]
        self.init(defines: defines, names: special.filter(names.contains) + names.filter { !special.contains($0) }, encoders: [])
    }

    private init(defines: [String: String], names: [String], encoders: [[String]]) {
        self.defines = defines
        self.names = names
        self.encoders = encoders
    }

    /// An encoder's colour below the bottom layer (0 still, 1 up, 2 down), or nil when it isn't known.
    func encoderDefault(_ encoder: Int, turn: Int = 0) -> Colour? {
        guard encoder < encoders.count, turn < encoders[encoder].count, !encoders[encoder][turn].isEmpty else { return nil }
        return colour(encoders[encoder][turn])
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

    /// A led cell as a person reads it: its name, or a colour of its own (`{h, s, 255}`, layers.json's [h, s]) by its
    /// hex code, as an app profile's custom colours are shown.
    func title(_ cell: String) -> String {
        guard cell.hasPrefix("{"), let hs = hueSat(cell) else { return cell }
        return colourHex(hue: hs[0], sat: hs[1])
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

    /// From the keyboard's layer-names.json, which gen-layers.py writes the way init(repo:) reads the headers.
    init(names file: [String: Any]) {
        entries = (file["keycodes"] as? [[String: Any]] ?? []).compactMap { k in
            (k["name"] as? String).map { ($0, k["detail"] as? String ?? "") }
        }
        defines = file["defines"] as? [String: String] ?? [:]
    }

    init(repo: URL) {
        var entries: [(String, String)] = []
        var defines: [String: String] = [:]
        func add(_ name: String, _ detail: String) {
            if !entries.contains(where: { $0.0 == name }) { entries.append((name, detail)) }
        }
        // factory_keycodes.h: the keymap's single keycodes, which gen-layers.py writes from layers.json (firmware 5.27.0)
        for path in [FirmwareRepo.keymapPath + "/keymap.h", FirmwareRepo.keymapPath + "/factory_keycodes.h", FirmwareRepo.keyboardPath + "/arcboard_mk22.h"] {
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
                              || CustomKeycodeStore.shared.keycode(name) != nil
                              || name.hasPrefix("MOD_") || ["_______", "XXXXXXX"].contains(name)) {
        return "\(name) isn't a QMK keycode, a layer, a custom keycode or one of the keymap's names."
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
