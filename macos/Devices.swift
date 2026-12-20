import AppKit

/// A device the board draws, from its definition file (`devices/<id>.json` in the repo, bundled into the app's
/// Resources/devices by install.sh; a copy in the config folder's `devices/` wins, so a board can be tried without a
/// rebuild). Everything is in the measured image's pixels for one half (`extent`), the other half its mirror (`mirror`).
/// ui-change-proposal.md, decision D and phase 3.
struct DeviceDefinition: Decodable {
    /// Something on the device a person presses or turns.
    struct Part: Decodable {
        let kind: String        // keyboard: key, thumb, paddle, dpad, wheel, ring; pedals: main, secondary, side
        let side: String        // left or right
        let slot: String?       // the profile slot it is (app-profiles.md), if a profile can set it
        let name: String        // for its tooltip, accessibility and the profile editor
        var base: String?       // what it does without a profile, where the board can't say (an encoder, the fixed dpad, a pedal)
        var layout: Int?        // its index in the keymap's LAYOUT (layers.json's keys)
        var led: Int?           // its index in the half's LEDMAP, DPADMAP (a dpad direction) or the foot's leds
        var encoder: Int?       // a wheel's or ring's index in ENCODER_CCW_CW's order
        var direction: String?  // a dpad's: up, right, down, left, press
        var cell: Int?          // a pedal's index in layers.json's pedal parts (foot * 4 + pedal)
        var at: [CGFloat]?      // the centre
        var size: [CGFloat]?    // width, height
        var rot: CGFloat?       // degrees, clockwise on screen
        var radii: [CGFloat]?   // a ring's inner and outer
        var arc: [CGFloat]?     // a ring's, degrees clockwise from 3 o'clock
        var rect: [CGFloat]?    // a pedal's button: x, y, width, height
        var hit: [CGFloat]?     // where a pedal is clicked, when more than its button (a side button's legend on its rail)

        var left: Bool { side == "left" }
        var centre: NSPoint { NSPoint(x: at?[0] ?? 0, y: at?[1] ?? 0) }
        var extent: NSSize { NSSize(width: size?[0] ?? 0, height: size?[1] ?? 0) }
        var rectangle: NSRect { DeviceDefinition.rect(rect) }
        var hitRect: NSRect { hit.map { DeviceDefinition.rect($0) } ?? rectangle }
    }

    struct Circle: Decodable {
        let at: [CGFloat]
        let radius: CGFloat
        var press: CGFloat? // the dpad's: its press button's radius
        var centre: NSPoint { NSPoint(x: at[0], y: at[1]) }
    }

    struct Fin: Decodable {
        let at: [CGFloat]
        let size: [CGFloat]
        let rot: CGFloat
    }

    /// The wing's led panel (the mk22's): each half's logo and the logo's surround, drawn as a bar each, in that order
    /// in layers.json's panelLeds.
    struct Panel: Decodable {
        struct Bar: Decodable {
            let at: [CGFloat]
            let size: [CGFloat]
        }
        let logo, surround: Bar
    }

    struct Indicators: Decodable {
        let leds: [Int]
        let posts: [[CGFloat]]
    }

    /// The parts that aren't pressed: the shell and what's drawn on it. Each device has its own.
    struct Case: Decodable {
        // the mk22
        var shell, face, wing: [[CGFloat]]?
        var housing, bowl, trackball, dpad: Circle?
        var fins: [Fin]?
        var display: [CGFloat]?
        var panel: Panel?
        // the pedals
        var plate: [CGFloat]?
        var rails: [[CGFloat]]?
        var indicators: Indicators?
    }

    let format: Int
    let id: String
    let name: String
    let kind: String          // keyboard or pedals
    let title: String         // the title bar's
    let mirror: String        // the half drawn mirrored
    let extent: [CGFloat]     // what a half shows: min x, min y, max x, max y
    let gap: CGFloat          // between the halves
    let titleBar: CGFloat
    let parts: [Part]
    let `case`: Case

    static func rect(_ r: [CGFloat]?) -> NSRect {
        guard let r, r.count == 4 else { return .zero }
        return NSRect(x: r[0], y: r[1], width: r[2], height: r[3])
    }

    static func points(_ l: [[CGFloat]]?) -> [NSPoint] { (l ?? []).map { NSPoint(x: $0[0], y: $0[1]) } }

    /// Drawn when a definition can't be read: nothing but the title bar.
    static func missing(_ id: String) -> DeviceDefinition {
        DeviceDefinition(format: 1, id: id, name: id, kind: "", title: "\(id.uppercased()): NO DEFINITION", mirror: "left",
                         extent: [0, 0, 1000, 600], gap: 0, titleBar: 64, parts: [], case: Case())
    }
}

enum Devices {
    /// Where the bundled definitions are; the render tool points it at the repo's `devices/`.
    static var folder: URL? = Bundle.main.resourceURL?.appendingPathComponent("devices")
    /// Whether the config folder's copies, the Settings choice and the devices seen count (not for the render tool,
    /// which draws the repo's definitions, the defaults).
    static var useConfigFolder = true

    /// Posted when the keyboard or the pedals shown change, or a template starts or stops being edited: a choice in
    /// Settings, or another device seen.
    static let didChange = Notification.Name("DevicesDidChange")

    /// The definitions drawn by default, before any device is seen.
    static let defaults = ["keyboard": "arcboard_mk22", "pedals": "arcpedals_mk2"]
    /// A choice in Settings: follow what's connected, or one definition by id; `none` (the pedals only) shows none.
    static let automatic = "auto", none = "none"

    /// The keyboard shown, and the pedals (`hasPedals` false when Settings says None).
    private(set) static var keyboard = resolve("keyboard") ?? .missing(defaults["keyboard"]!)
    private(set) static var pedals = resolve("pedals") ?? .missing(defaults["pedals"]!)
    private(set) static var hasPedals = choice("pedals") != none
    /// The board template being edited (Settings' Keyboard row), by id: `BoardTemplates.editing`.
    private(set) static var templateId = BoardTemplates.editing?.id
    /// Every slot a profile can set on the devices shown (editorSlots).
    private(set) static var slots = buildSlots()

    /// Every definition found, the config folder's winning over the bundle's with the same id, by name.
    static var available: [DeviceDefinition] {
        var found: [String: DeviceDefinition] = [:]
        let folders = [folder, useConfigFolder ? HomeBase.configDir.appendingPathComponent("devices") : nil].compactMap { $0 }
        for dir in folders {
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for url in files where url.pathExtension == "json" {
                if let d = try? JSONDecoder().decode(DeviceDefinition.self, from: Data(contentsOf: url)), d.format == 1, d.extent.count == 4 {
                    found[d.id] = d
                }
            }
        }
        return found.values.sorted { $0.name < $1.name }
    }

    static func available(_ kind: String) -> [DeviceDefinition] { available.filter { $0.kind == kind } }

    /// Settings' choice for a kind: `automatic`, a definition's id, or `none`.
    static func choice(_ kind: String) -> String {
        guard useConfigFolder else { return automatic }
        return UserDefaults.standard.string(forKey: "device.\(kind)") ?? automatic
    }

    static func setChoice(_ kind: String, _ value: String) {
        UserDefaults.standard.set(value, forKey: "device.\(kind)")
        refresh()
    }

    /// The device of a kind last seen connected, by id: what Automatic shows, plugged in or not.
    static func detected(_ kind: String) -> String? {
        useConfigFolder ? UserDefaults.standard.string(forKey: "device.\(kind).seen") : nil
    }

    /// The host's devices connected now (their names, as the host's log has them: its config's names, which are the
    /// definitions' ids): one with a definition is remembered as its kind's, for Automatic.
    static func seen(_ names: [String]) {
        guard useConfigFolder else { return }
        var changed = false
        for definition in available where names.contains(definition.id) && detected(definition.kind) != definition.id {
            UserDefaults.standard.set(definition.id, forKey: "device.\(definition.kind).seen")
            changed = true
        }
        if changed { refresh() }
    }

    /// What Automatic is for a kind now: the device last seen, else the default.
    static func automaticId(_ kind: String) -> String { detected(kind) ?? defaults[kind] ?? "" }

    private static func resolve(_ kind: String) -> DeviceDefinition? {
        var id = choice(kind)
        if id == automatic || id == none { id = automaticId(kind) }
        // a template is drawn on its device
        if id.hasPrefix(BoardTemplates.choicePrefix) { id = BoardTemplates.editing?.device ?? automaticId(kind) }
        let definition = load(id)
        // a definition gone (a copy taken out of the config folder) falls back to the default
        if definition.kind == kind { return definition }
        let fallback = load(defaults[kind] ?? "")
        return fallback.kind == kind ? fallback : nil
    }

    /// Picks the devices again; posts `didChange` when the ones shown changed.
    static func refresh() {
        let k = resolve("keyboard") ?? keyboard, p = resolve("pedals") ?? pedals, has = choice("pedals") != none
        let template = BoardTemplates.editing?.id
        guard k.id != keyboard.id || p.id != pedals.id || has != hasPedals || template != templateId else { return }
        keyboard = k
        pedals = p
        hasPedals = has
        templateId = template
        slots = buildSlots()
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    /// The keyboard's keys by their place in the keymap's LAYOUT (its keywell row by row across the board, the thumbs,
    /// the paddles, the dpads), its encoders in ENCODER_CCW_CW's order, then the pedals by cell.
    private static func buildSlots() -> [Slot] {
        func slots(_ device: DeviceDefinition) -> [Slot] {
            let pedals = device.kind == "pedals"
            let parts = device.parts.filter { $0.slot != nil }
            let keys = parts.filter { $0.layout != nil }.sorted { $0.layout! < $1.layout! }
            let encoders = parts.filter { $0.encoder != nil }.sorted { $0.encoder! < $1.encoder! }
            let cells = parts.filter { $0.cell != nil }.sorted { $0.cell! < $1.cell! }
            return (keys + encoders + cells).map { p in
                // the firmware shows a profile's colour on a part with a led, and on the encoders (their own ring of leds)
                Slot(name: p.slot!, title: p.name, base: p.base ?? "", encoder: p.encoder != nil, pedal: pedals, layoutIndex: p.layout,
                     led: p.led != nil || p.encoder != nil)
            }
        }
        // the wing panel's parts, from the case: only a colour each (the host's PANEL_SLOTS)
        var panel: [Slot] = []
        if keyboard.case.panel != nil {
            for side in ["L", "R"] {
                let half = side == "L" ? "Left" : "Right"
                panel += [Slot(name: "\(side)_PANEL_LOGO", title: "\(half) wing panel's logo", base: "", encoder: false, panel: true),
                          Slot(name: "\(side)_PANEL_SURROUND", title: "\(half) wing panel's logo surround", base: "", encoder: false, panel: true)]
            }
        }
        return slots(keyboard) + panel + (hasPedals ? slots(pedals) : [])
    }

    /// The config folder's copy, else the bundled one; a definition that can't be read draws as missing.
    static func load(_ id: String) -> DeviceDefinition {
        let candidates = [useConfigFolder ? HomeBase.configDir.appendingPathComponent("devices/\(id).json") : nil,
                          folder?.appendingPathComponent("\(id).json")]
        for url in candidates.compactMap({ $0 }) where FileManager.default.fileExists(atPath: url.path) {
            do {
                let definition = try JSONDecoder().decode(DeviceDefinition.self, from: Data(contentsOf: url))
                guard definition.format == 1, definition.extent.count == 4 else {
                    NSLog("devices: \(url.path): format \(definition.format) isn't one this app reads")
                    continue
                }
                return definition
            } catch {
                NSLog("devices: \(url.path): \(error)")
            }
        }
        NSLog("devices: no definition for \(id)")
        return .missing(id)
    }
}
