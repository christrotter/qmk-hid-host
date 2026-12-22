import AppKit

// Editing a base layer (step 4c of the firmware's menu-bar-app-redesign.md): the part clicked on the board opens the
// key editor (KeyEditor.swift, the same popover an app profile's slot opens) with its keycode (an encoder's two turns)
// and its led (an encoder's three: its own and one per turn, as an app profile sets them), and the factory default to
// go back to. Each change goes into the window's draft of the layer at once, undoably; Save Layers writes the layers
// (BaseLayers.save), which the host puts on the keyboard: no flashing.

final class LayerEditController: NSObject, KeyEditorSource {
    /// The layer as edited so far.
    var layer: (String) -> BaseLayer? = { _ in nil }
    /// Changes a layer's draft, undoably; the string names the change for Undo.
    var change: (String, String, (inout BaseLayer) -> Void) -> Void = { _, _, _ in }
    var layerNames: () -> [String] = { [] }
    /// The layer as compiled into the firmware (layers.json), for Use Factory.
    var factory: (String) -> BaseLayer? = { _ in nil }
    var keymap = KeymapNames()
    /// The pedals' own keycodes, for a pedal's search and check in place of the keyboard's (BaseLayers.pedalKeymap).
    var pedalKeymap = KeymapNames()
    var colours = LedColours(defines: [:])
    /// The board's animation presets (layers.json's `animations`).
    var animationPresets: () -> [String: [String: Any]] = { [:] }
    /// The popover closed.
    var onClose: () -> Void = {}

    private let editor = KeyEditor()
    private var current: (layer: String, target: BoardTarget, name: String)?
    /// The half the part is on, for the haptic preview: 0 left, 1 right (by where it was clicked on the board).
    private var half = 2

    var isRecording: Bool { editor.isRecording }

    override init() {
        super.init()
        editor.source = self
        editor.onClose = { [weak self] in
            self?.current = nil
            self?.onClose()
        }
    }

    /// A part's editor as it would open, for render-board.
    func preview(layer: String, target: BoardTarget, name: String) -> NSView {
        current = (layer, target, name)
        return editor.content()
    }

    /// Opens a part's editor by it.
    func open(layer: String, target: BoardTarget, name: String, at rect: NSRect, of view: NSView) {
        close()
        current = (layer, target, name)
        half = rect.midX < view.bounds.midX ? 0 : 1
        editor.show(relativeTo: rect, of: view)
    }

    func close() { editor.close() }

    func stopRecording() { editor.stopRecording() }

    // MARK: the part's cells

    /// The keycode cells a part has: a key's or dpad button's one, an encoder's two turns; none for the wing panel.
    private func values(_ layer: BaseLayer, _ target: BoardTarget) -> [String] {
        switch target {
        case .key(let index, _), .dpad(let index, _): return [layer.keys[index]]
        case .encoder(let e): return layer.encoders[e]
        case .pedal(let i): return [layer.pedalKeys[i]]
        case .panel: return []
        }
    }

    private var isPedal: Bool { if case .pedal? = current?.target { true } else { false } }
    private var isPanel: Bool { if case .panel? = current?.target { true } else { false } }

    /// The led cells a part has: a key's or dpad button's one, an encoder's three (its own, then each turn's).
    private func leds(_ layer: BaseLayer, _ target: BoardTarget) -> [String] {
        switch target {
        case .key(_, let led?): return [layer.leds[led]]
        case .dpad(_, let led?): return [layer.dpad[led]]
        case .encoder(let e): return layer.encoderLeds[e]
        case .pedal(let i): return [layer.pedalLeds[i]]
        case .panel(let i): return [layer.panelLeds[i]]
        default: return []
        }
    }

    private func setLed(_ value: String, row: Int) {
        guard let (layer, target, name) = current else { return }
        change(layer, "Change \(name)'s LED") { l in Self.put(led: value, row: row, target: target, in: &l) }
    }

    private static func put(led value: String, row: Int, target: BoardTarget, in l: inout BaseLayer) {
        switch target {
        case .key(_, let led?): l.leds[led] = value
        case .dpad(_, let led?): l.dpad[led] = value
        case .encoder(let e): l.encoderLeds[e][row] = value
        case .pedal(let i): l.pedalLeds[i] = value
        case .panel(let i): l.panelLeds[i] = value
        default: break
        }
    }

    private func setValue(_ value: String, row: Int) {
        guard let (layer, target, name) = current else { return }
        // a custom keycode's default led comes with it onto a key, a dpad button or a pedal (custom-keycodes.md:
        // copied once, not followed), in the same change; an encoder's three colours stay as they are
        var led: String? = nil
        let isEncoder: Bool
        if case .encoder = target { isEncoder = true } else { isEncoder = false }
        if !isEncoder, let found = CustomKeycodeStore.shared.led(for: value) { led = BaseLayers.ledCell(found) }
        change(layer, "Change \(name)") { l in
            Self.put(key: value, row: row, target: target, in: &l)
            if let led { Self.put(led: led, row: 0, target: target, in: &l) }
        }
    }

    private static func put(key value: String, row: Int, target: BoardTarget, in l: inout BaseLayer) {
        switch target {
        case .key(let index, _), .dpad(let index, _): l.keys[index] = value
        case .encoder(let e): l.encoders[e][row] = value
        case .pedal(let i): l.pedalKeys[i] = value
        case .panel: break
        }
    }

    /// A picked colour as a led can take it: [254, 255] is ___o___ (off) and [0, 0] ___b___ (the base effect) in the
    /// keyboard's ledmaps (rgb_ledmaps.h), so they move a step to the colour that looks the same.
    static func ledHueSat(_ h: Int, _ s: Int) -> (Int, Int) {
        switch (h, s) {
        case (254, 255): return (253, 255)
        case (0, 0): return (1, 0)
        default: return (h, s)
        }
    }

    // MARK: in words

    /// A keycode cell as a person reads it.
    private static func shown(_ value: String) -> String {
        if value == "_______" { return "Transparent: the layer below's key" }
        let label = keyLabel(value)
        return label.isEmpty || label == value ? value : "\(label)  (\(value))"
    }

    private static let specialTitles = ["___t___": "Transparent", "___o___": "Off", "___b___": "Base effect"]

    /// A led cell as the editor shows it: transparent, off and the base effect in words, a colour by its hex code,
    /// whether layers.json names it (`RED`, the keymap's `TOG_NAV`) or has it as [h, s]; a name it can't follow as is.
    private func ledTitle(_ cell: String) -> String {
        if let t = Self.specialTitles[cell] { return t }
        switch look(cell) {
        case .transparent: return colours.colour(cell) == nil ? cell : "Transparent"
        case .off: return "Off"
        case .base: return "Base effect"
        case .colour: return colours.hueSat(cell).map { colourHex(hue: $0[0], sat: $0[1]) } ?? cell
        }
    }

    private func look(_ cell: String) -> SwatchLook {
        switch colours.colour(cell) {
        case .transparent?, nil: return .transparent
        case .off?: return .off
        case .base?: return .base
        case .hsv(let c)?: return .colour(c)
        }
    }

    private var ledHelp: [String: String] {
        if case .encoder? = current?.target {
            // an encoder's: below the bottom layer, and for ___b___, is the colour the firmware's config.h gives it
            return ["___t___": "the layer below's colour, or the encoder's usual one", "___o___": "off",
                    "___b___": "the encoder's usual colour (the firmware's config.h)"]
        }
        if isPanel {
            return ["___t___": "the layer below's colour, or the firmware's usual one", "___o___": "off", "___b___": "the keyboard's base effect"]
        }
        return ["___t___": "the layer below's colour", "___o___": "off", "___b___": "the keyboard's base effect"]
    }

    // MARK: KeyEditorSource

    func editorHeader() -> KeyEditorHeader {
        guard let (layerName, target, name) = current, let layer = layer(layerName) else { return KeyEditorHeader(title: "") }
        let cells = values(layer, target)
        let ledCells = leds(layer, target)
        var header = KeyEditorHeader(title: name)
        header.lines = [isPanel
            ? "On \(layer.title). Save Layers puts it on the keyboard (firmware 5.28.0 or later), no flashing needed."
            : isPedal
            ? "On \(layer.title), on the foot pedals. Save Layers puts it in the keyboard's layers, and the host sends the pedals theirs, no flashing needed."
            : "On \(layer.title). Save Layers puts it on the keyboard, no flashing needed."]
        header.warnings = Set(cells.compactMap(Self.warning)).sorted()
        if cells.count == 1 {
            let led: NSColor? = ledCells.first.flatMap { if case .colour(let c) = look($0) { c } else if case .off = look($0) { .black } else { nil } }
            header.keycap = KeycapLook(label: keyLabel(cells[0]), transparent: cells[0] == "_______", led: led)
        }
        if let base = factory(layerName) {
            let was = values(base, target), wasLeds = leds(base, target)
            var parts: [String] = []
            for (i, v) in was.enumerated() where i < cells.count && cells[i] != v {
                parts.append((was.count > 1 ? (i == 0 ? "⟲ " : "⟳ ") : "") + (v == "_______" ? "Transparent" : v))
            }
            for (i, v) in wasLeds.enumerated() where i < ledCells.count && ledCells[i] != v {
                parts.append((wasLeds.count > 1 ? ["LED still ", "LED ⟲ ", "LED ⟳ "][i] : "LED ") + ledTitle(v).lowercased())
            }
            if let was = haptics(base, target), let now = haptics(layer, target), was != now {
                parts.append(was.compactMap(\.summary).first.map { "haptic \($0.lowercased())" } ?? "no haptic of its own")
            }
            if let was = anim(base, target), let now = anim(layer, target), was != now {
                parts.append(was == LedAnims.none ? "no animation" : "animation \(LedAnims.resolve(was, presets: animationPresets())?.preset ?? was)")
            }
            if case .encoder(let e) = target, e < base.encoderTurns.count, e < layer.encoderTurns.count,
               base.encoderTurns[e] != layer.encoderTurns[e] {
                parts.append(base.encoderTurns[e] == LedAnims.none ? "turn transparent" : "turn \(base.encoderTurns[e])")
            }
            header.factory = parts.isEmpty ? nil : parts.joined(separator: ", ")
            header.canReset = !parts.isEmpty
        }
        return header
    }

    func editorCells() -> [KeyEditorCell] {
        guard let (layerName, target, _) = current, let layer = layer(layerName) else { return [] }
        let cells = values(layer, target)
        return cells.enumerated().map { i, v in
            KeyEditorCell(title: cells.count == 1 ? "" : i == 0 ? "⟲ Turn" : "⟳ Turn", shown: Self.shown(v),
                          keycode: v == "_______" ? nil : v, transparentTip: "the layer below's key (_______)")
        }
    }

    func editorLeds() -> [KeyEditorLed] {
        guard let (layerName, target, _) = current, let layer = layer(layerName) else { return [] }
        let cells = leds(layer, target)
        return cells.enumerated().map { i, v in
            // a name that looks like another's block (TOG_NAV as CHART) rings that block
            let shown = ledTitle(v)
            let block = editorSwatches(led: i).first { $0.id == v || $0.title == shown }
            return KeyEditorLed(title: cells.count == 1 ? "" : ["Still", "⟲ Turning", "⟳ Turning"][i], selected: block?.id ?? v, shown: shown)
        }
    }

    /// Each look once as a block: transparent, off and the base effect, the firmware's and the keymap's colours (the
    /// first name with a look is what a block saves, so layers.json keeps its names), then the custom palette and the
    /// led's own colour, saved as [h, s].
    func editorSwatches(led: Int) -> [LedSwatch] {
        var names = colours.names
        // the pedals' block has no base effect (the pedals' layer_block.c): transparent, off or a colour
        if isPedal { names.removeAll { ["___b___", "___n___"].contains($0) } }
        var own: [String] = []
        if let current, let layer = layer(current.layer) {
            let cells = leds(layer, current.target)
            if led < cells.count, cells[led].hasPrefix("{") { own.append(cells[led]) }
        }
        let custom = CustomLedColours.all.map { hs -> (String, [Int]?) in
            let (h, s) = Self.ledHueSat(hs[0], hs[1])
            return ("{\(h), \(s), 255}", hs)
        }
        let help = ledHelp
        var seen: Set<String> = []
        var list: [LedSwatch] = []
        // (cell, mine, the palette entry it came from)
        for (n, mine, hs) in names.map({ ($0, false, nil as [Int]?) }) + (custom + own.map { ($0, nil) }).map({ ($0.0, true, $0.1) }) {
            let title = ledTitle(n)
            guard colours.colour(n) != nil || mine, seen.insert(title).inserted else { continue }
            list.append(LedSwatch(id: n, title: title, tip: help[n] ?? (mine ? "a colour of your own, picked with +" : title), look: look(n),
                                  palette: hs))
        }
        return list
    }

    /// What the search lists on a base layer: the layer keys for each layer, the keymap's own names, then every QMK
    /// keycode.
    func editorCandidates(cell: Int) -> [KeycodeCandidate] {
        var list: [KeycodeCandidate] = []
        for layer in layerNames() where layer != "_APP" {
            let t = layer.hasPrefix("_") ? String(layer.dropFirst()) : layer
            list += [("MO", "held: \(t)"), ("TG", "toggles \(t) on and off"), ("TO", "switches to \(t)"),
                     ("OSL", "the next key from \(t)"), ("TT", "held: \(t); tapped often, toggles it")]
                .map { KeycodeCandidate(keycode: "\($0.0)(\(layer))", title: "\($0.0)(\(layer))", detail: $0.1, group: "Layer keys") }
            list.append(KeycodeCandidate(keycode: "LT(\(layer), kc)", title: "LT(\(layer), kc)", detail: "held: \(t); tapped: a key",
                                         group: "Layer keys"))
        }
        let own = isPedal ? "The pedals' own" : "The keymap's own"
        let store = CustomKeycodeStore.shared
        store.reloadIfChanged()
        if !isPedal { list += store.candidates() }
        list += (isPedal ? pedalKeymap : keymap).entries.filter { isPedal || store.keycode($0.name) == nil }
            .map { KeycodeCandidate(keycode: $0.name, title: $0.name, detail: $0.detail, group: own) }
        list += qmkKeycodeSections.flatMap { section in
            section.entries.map { KeycodeCandidate(keycode: $0.keycode, title: $0.keycode, detail: $0.description, group: "QMK keycodes") }
        }
        return list
    }

    func editorCheck(_ text: String, cell: Int) -> String? {
        layerCellProblem(text, layers: layerNames(), keymap: isPedal ? pedalKeymap : keymap)
    }

    func editorSet(_ keycode: String?, cell: Int) {
        setValue(keycode?.trimmingCharacters(in: .whitespaces) ?? "_______", row: cell)
    }

    func editorRecorded(_ keystroke: Keystroke, cell: Int) { setValue(keystroke.keycode, row: cell) }

    func editorSetLed(_ id: String, led: Int) { setLed(id, row: led) }

    func editorLedStart(led: Int) -> (hue: Int, sat: Int) {
        guard let (layerName, target, _) = current, let layer = layer(layerName) else { return (0, 255) }
        let cells = leds(layer, target)
        guard led < cells.count, let hs = colours.hueSat(cells[led]) else { return (0, 255) }
        return (hs[0] % 255, hs[1])
    }

    /// Custom…: the hue and saturation wheel an app profile's colours use (ColourPicker), saved in layers.json as
    /// [h, s] (gen-layers.py's LED_HS), shown here as `{h, s, 255}`.
    func editorSetLedCustom(hue: Int, sat: Int, led: Int) {
        let (h, s) = Self.ledHueSat(hue, sat)
        setLed("{\(h), \(s), 255}", row: led)
    }

    // MARK: the led's animation (the firmware's led-animations.md, R1: a key or dpad led)

    private func anim(_ layer: BaseLayer, _ target: BoardTarget) -> String? {
        switch target {
        case .key(_, let led?): return layer.ledAnims[led]
        case .dpad(_, let led?): return layer.dpadAnims[led]
        case .encoder(let e): return layer.encoderAnims[e] // its still colour's, whichever led is chosen
        case .pedal(let i): return layer.pedalAnims[i] // the pedals 1.6.0 (R6)
        default: return nil
        }
    }

    func editorAnim(led: Int) -> KeyEditorAnim? {
        guard let (layerName, target, _) = current, let layer = layer(layerName), let cell = anim(layer, target) else { return nil }
        let presets = animationPresets()
        let r = LedAnims.resolve(cell, presets: presets)
        let effect = r?.effect ?? LedAnims.effects.first
        var turn: String?
        if case .encoder(let e) = target { turn = layer.encoderTurns[e] }
        return KeyEditorAnim(preset: r?.preset, presets: presets.keys.sorted(), effectWords: r.map { $0.effect?.words ?? "not one of the board's presets" } ?? "",
                             period: r?.period ?? effect?.period ?? 1000, depth: r?.depth ?? effect?.depth ?? 60, stagger: r?.stagger ?? false,
                             tuned: Set(r?.tuning.keys.map { $0 } ?? []), turn: turn)
    }

    func editorSetTurn(_ turn: String) {
        guard let (layerName, target, name) = current, case .encoder(let e) = target else { return }
        change(layerName, "Set \(name)'s Turn") { l in l.encoderTurns[e] = turn }
    }

    func editorSetAnim(preset: String?, tuning: [String: Any], led: Int) {
        guard let (layerName, target, name) = current else { return }
        let cell = preset.map { LedAnims.cell(preset: $0, tuning: tuning, presets: animationPresets()) } ?? LedAnims.none
        change(layerName, preset == nil ? "Stop \(name)'s Animation" : "Animate \(name)") { l in
            switch target {
            case .key(_, let i?): l.ledAnims[i] = cell
            case .dpad(_, let i?): l.dpadAnims[i] = cell
            case .encoder(let e): l.encoderAnims[e] = cell
            case .pedal(let i): l.pedalAnims[i] = cell
            default: break
            }
        }
    }

    // MARK: the haptic (the firmware's trackball-and-haptics.md, T2: a key's, or each of an encoder's turns)

    private func haptics(_ layer: BaseLayer, _ target: BoardTarget) -> [HapticCell]? {
        switch target {
        case .key(let index, _), .dpad(let index, _): return [layer.haptics[index]]
        case .encoder(let e): return layer.encoderHaptics[e]
        default: return nil
        }
    }

    /// The layer's own field a part falls through to: keys, or the encoder's kind (the keyboard's config.h: on each
    /// half the lower top encoder, the upper, then the ring).
    private static func hapticField(_ target: BoardTarget) -> String {
        guard case .encoder(let e) = target else { return "keys" }
        return ["lower", "upper", "ring"][e % 3]
    }

    func editorHaptic(cell: Int) -> KeyEditorHaptic? {
        guard let (layerName, target, _) = current, let layer = layer(layerName), let cells = haptics(layer, target), cells.indices.contains(cell)
        else { return nil }
        let field = Self.hapticField(target)
        let below = "the layers below, else the keyboard's own (Settings)"
        let inherited = layer.haptic.effects[field].map { "this layer's: \(Haptics.title($0).lowercased())" } ?? below
        let inheritedWhen = layer.haptic.when.flatMap { Haptics.whens.firstIndex(of: $0) }
            .map { "this layer's, \(Haptics.whenTitles[$0].lowercased())" } ?? below + "; press if none sets it"
        var side = half
        if case .encoder(let e) = target { side = e < 3 ? 0 : 1 }
        let isKey: Bool
        if case .encoder = target { isKey = false } else { isKey = true }
        return KeyEditorHaptic(cell: cells[cell], inherited: inherited, inheritedWhen: inheritedWhen, hasWhen: isKey, half: side)
    }

    func editorSetHaptic(_ haptic: HapticCell, cell: Int) {
        guard let (layerName, target, name) = current else { return }
        change(layerName, "Set \(name)'s Haptic") { l in
            switch target {
            case .key(let index, _), .dpad(let index, _): l.haptics[index] = haptic
            case .encoder(let e): l.encoderHaptics[e][cell] = haptic
            default: break
            }
        }
    }

    /// The part's key and leds as the firmware has them, in one change.
    func editorReset() {
        guard let (layerName, target, name) = current, let base = factory(layerName) else { return }
        let keys = values(base, target), ledCells = leds(base, target)
        let anim = self.anim(base, target), haptic = haptics(base, target)
        change(layerName, "Reset \(name)") { l in
            switch (target, haptic) {
            case (.key(let index, _), let h?), (.dpad(let index, _), let h?): l.haptics[index] = h[0]
            case (.encoder(let e), let h?): l.encoderHaptics[e] = h
            default: break
            }
            for (i, v) in keys.enumerated() { Self.put(key: v, row: i, target: target, in: &l) }
            for (i, v) in ledCells.enumerated() { Self.put(led: v, row: i, target: target, in: &l) }
            switch (target, anim) {
            case (.key(_, let i?), let a?): l.ledAnims[i] = a
            case (.dpad(_, let i?), let a?): l.dpadAnims[i] = a
            case (.encoder(let e), let a?):
                l.encoderAnims[e] = a
                l.encoderTurns[e] = base.encoderTurns[e]
            case (.pedal(let i), let a?): l.pedalAnims[i] = a
            default: break
            }
        }
    }

    /// Why changing a cell needs care (the guards of step 4c): the keyboard's maintenance keys, the way to _MGMT, and
    /// layer keys. Shown before anything's changed.
    static func warning(_ value: String) -> String? {
        let v = value.trimmingCharacters(in: .whitespaces)
        if ["QK_BOOT", "QK_BOOTLOADER", "QK_RBT", "QK_REBOOT", "EE_CLR", "QK_CLEAR_EEPROM"].contains(v) {
            return "\(v) is one of the keyboard's maintenance keys: without it, the bootloader (QK_BOOT) or clearing its settings (EE_CLR) needs the reset button."
        }
        if v.contains("_MGMT") {
            return "This key reaches _MGMT, the layer with QK_BOOT, EE_CLR and the config screen. Make sure another key still does before changing it."
        }
        if ["MO(", "TG(", "TO(", "TT(", "OSL(", "DF("].contains(where: v.hasPrefix) || (v.hasPrefix("LT(_")) {
            return "\(v) is a layer key: the layer's keys are only reachable through keys like it."
        }
        return nil
    }
}
