import AppKit

// Editing a base layer (step 4c of the firmware's menu-bar-app-redesign.md): a popover by the part clicked on the board,
// with its keycode (an encoder's two turns) and its led (an encoder's three: its own and one per turn, as an app
// profile sets them), and the factory default to go back to. Each change goes into
// the window's draft of the layer at once, undoably; Save Layers writes layers-overlay.json (BaseLayers.save), which
// the host puts on the keyboard: no flashing.

final class LayerEditController: NSObject, NSPopoverDelegate {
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
    /// The popover closed.
    var onClose: () -> Void = {}

    private var popover: NSPopover?
    private var searchPopover: NSPopover?
    private var colourPopover: NSPopover?
    private var ledPopups: [NSPopUpButton] = [] // each led row's popup, where Custom…'s wheel opens
    private var current: (layer: String, target: BoardTarget, name: String)?
    private let content = NSStackView()
    private var valueViews: [NSView] = [] // each row's keycode, where its search opens
    private var keyMonitor: Any?
    private var recording: Int?
    private var heldModifier: Int?

    var isRecording: Bool { recording != nil }

    /// Opens a part's editor by it.
    func open(layer: String, target: BoardTarget, name: String, at rect: NSRect, of view: NSView) {
        close()
        current = (layer, target, name)
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        content.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        let controller = NSViewController()
        controller.view = ThemedBackground(content)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        popover.delegate = self
        self.popover = popover
        refresh()
        popover.show(relativeTo: rect, of: view, preferredEdge: .maxY)
    }

    func close() {
        stopRecording()
        searchPopover?.close()
        colourPopover?.close()
        popover?.close()
    }

    func popoverDidClose(_ notification: Notification) {
        guard notification.object as? NSPopover === popover else { return }
        stopRecording()
        searchPopover?.close()
        colourPopover?.close()
        popover = nil
        current = nil
        onClose()
    }

    // MARK: the part's cells

    /// The keycode cells a part has: a key's or dpad button's one, an encoder's two turns.
    private func values(_ layer: BaseLayer, _ target: BoardTarget) -> [String] {
        switch target {
        case .key(let index, _), .dpad(let index, _): return [layer.keys[index]]
        case .encoder(let e): return layer.encoders[e]
        case .pedal(let i): return [layer.pedalKeys[i]]
        }
    }

    private var isPedal: Bool { if case .pedal? = current?.target { true } else { false } }

    /// The led cells a part has: a key's or dpad button's one, an encoder's three (its own, then each turn's).
    private func leds(_ layer: BaseLayer, _ target: BoardTarget) -> [String] {
        switch target {
        case .key(_, let led?): return [layer.leds[led]]
        case .dpad(_, let led?): return [layer.dpad[led]]
        case .encoder(let e): return layer.encoderLeds[e]
        case .pedal(let i): return [layer.pedalLeds[i]]
        default: return []
        }
    }

    private func setLed(_ value: String, row: Int) {
        guard let (layer, target, name) = current else { return }
        change(layer, "Change \(name)'s LED") { l in
            switch target {
            case .key(_, let led?): l.leds[led] = value
            case .dpad(_, let led?): l.dpad[led] = value
            case .encoder(let e): l.encoderLeds[e][row] = value
            case .pedal(let i): l.pedalLeds[i] = value
            default: break
            }
        }
        refresh()
    }

    private func setValue(_ value: String, row: Int) {
        guard let (layer, target, name) = current else { return }
        change(layer, "Change \(name)") { l in
            switch target {
            case .key(let index, _), .dpad(let index, _): l.keys[index] = value
            case .encoder(let e): l.encoders[e][row] = value
            case .pedal(let i): l.pedalKeys[i] = value
            }
        }
        refresh()
    }

    @objc private func ledChosen(_ sender: NSPopUpButton) {
        guard let value = sender.selectedItem?.representedObject as? String else { return }
        setLed(value, row: sender.tag)
    }

    /// Custom…: the hue and saturation wheel an app profile's colours use (ColourPicker), saved in layers.json as
    /// [h, s] (gen-layers.py's LED_HS), shown here as `{h, s, 255}`.
    @objc private func customLed(_ sender: NSMenuItem) {
        guard let (layerName, target, _) = current, let layer = layer(layerName), sender.tag < ledPopups.count else { return }
        let popup = ledPopups[sender.tag]
        let currentLed = leds(layer, target)[sender.tag]
        // the system's popup selects Custom… before sending its action; show the led it had until one's picked
        if let item = popup.itemArray.first(where: { $0.representedObject as? String == currentLed }) { popup.select(item) }
        let start = colours.hueSat(currentLed).map { ($0[0] % 255, $0[1]) } ?? (0, 255)
        colourPopover?.close()
        let picker = ColourPicker(hue: start.0, sat: start.1)
        let colourPopover = NSPopover()
        colourPopover.behavior = .transient
        colourPopover.contentViewController = picker
        picker.popover = colourPopover
        let row = sender.tag
        picker.done = { [weak self] h, s in
            let (h, s) = Self.ledHueSat(h, s)
            self?.setLed("{\(h), \(s), 255}", row: row)
        }
        self.colourPopover = colourPopover
        colourPopover.show(relativeTo: popup.bounds, of: popup, preferredEdge: .maxY)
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


    // MARK: the popover

    /// Rebuilds the popover's content from the layer's draft.
    private func refresh() {
        guard let (layerName, target, name) = current, let layer = layer(layerName) else { return }
        content.arrangedSubviews.forEach { $0.removeFromSuperview() }
        valueViews = []
        let title = NSTextField(labelWithString: name)
        title.font = Theme.heading
        content.addArrangedSubview(title)
        content.addArrangedSubview(secondary(isPedal
            ? "On \(layer.title), on the foot pedals. Save Layers puts it in the keyboard's layers, and the host sends the pedals theirs, no flashing needed."
            : "On \(layer.title). Save Layers puts it on the keyboard, no flashing needed."))
        let cells = values(layer, target)
        let base = factory(layerName)
        let factoryCells = base.map { values($0, target) }
        for warning in Set(cells.compactMap(Self.warning)).sorted() {
            let field = NSTextField(wrappingLabelWithString: warning)
            field.font = Theme.label
            field.textColor = Theme.problem
            field.preferredMaxLayoutWidth = 460
            content.addArrangedSubview(field)
        }
        let grid = NSGridView(views: [])
        grid.rowAlignment = .firstBaseline
        grid.columnSpacing = 8
        for (row, value) in cells.enumerated() {
            let label = self.label(cells.count == 1 ? "Does:" : row == 0 ? "⟲  Counter-clockwise:" : "⟳  Clockwise:")
            let shown = NSTextField(labelWithString: value == "_______" ? "transparent (_______)" : value)
            shown.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            shown.toolTip = keyLabel(value).isEmpty ? "Transparent: the layer below's key" : "On the board: \(keyLabel(value))"
            shown.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
            valueViews.append(shown)
            let search = ThemedButton(title: "Search…", target: self, action: #selector(searchPressed(_:)))
            search.tag = row
            search.toolTip = "Search for a keycode, a layer key or one of the keymap's own, or type any keycode expression"
            let record = ThemedButton(title: recording == row ? "Press keys…" : "Record", target: self, action: #selector(recordPressed(_:)))
            record.tag = row
            record.toolTip = "Press a shortcut on any keyboard to set it; Esc cancels"
            let clear = ThemedButton(title: "Transparent", target: self, action: #selector(transparentPressed(_:)))
            clear.tag = row
            clear.isEnabled = value != "_______"
            clear.toolTip = "Let the layer below's key through (_______)"
            var row5: NSView = NSGridCell.emptyContentView
            if let was = factoryCells?[row], was != value {
                let reset = ThemedButton(title: "Use Factory", target: self, action: #selector(factoryPressed(_:)))
                reset.tag = row
                reset.toolTip = "Go back to the firmware's \(was == "_______" ? "transparent (_______)" : was)"
                row5 = reset
            }
            grid.addRow(with: [label, shown, search, record, clear, row5])
        }
        let ledCells = leds(layer, target)
        let factoryLeds = base.map { leds($0, target) }
        let encoder = if case .encoder = target { true } else { false }
        ledPopups = []
        for (row, current) in ledCells.enumerated() {
            let popup = ThemedPopUpButton()
            var names = colours.names
            // the pedals' block has no base effect (the pedals' layer_block.c): transparent, off or a colour
            if isPedal { names.removeAll { ["___b___", "___n___"].contains($0) } }
            let custom = current.hasPrefix("{")
            if !names.contains(current), !custom { names.insert(current, at: 0) }
            let help = encoder ? Self.encoderLedHelp : Self.ledHelp
            for n in names {
                popup.addItem(withTitle: n)
                popup.lastItem?.image = swatch(n)
                popup.lastItem?.toolTip = help[n]
                popup.lastItem?.representedObject = n
            }
            // a colour of its own (layers.json's [h, s]), after the names, as an app profile's colour popup has it
            if custom {
                let item = NSMenuItem(title: colours.title(current), action: nil, keyEquivalent: "")
                item.image = swatch(current)
                item.toolTip = "A colour of its own, picked with Custom…"
                item.representedObject = current
                popup.menu?.addItem(item)
            }
            popup.menu?.addItem(.separator())
            let customItem = NSMenuItem(title: "Custom…", action: #selector(customLed(_:)), keyEquivalent: "")
            customItem.target = self
            customItem.tag = row
            customItem.toolTip = "Pick any colour on a wheel, or type a hex code"
            popup.menu?.addItem(customItem)
            if let item = popup.itemArray.first(where: { $0.representedObject as? String == current }) { popup.select(item) }
            ledPopups.append(popup)
            popup.target = self
            popup.action = #selector(ledChosen(_:))
            popup.tag = row
            let title = !encoder ? "LED:" : ["◯  LED, still:", "⟲  LED, turning:", "⟳  LED, turning:"][row]
            let rowLabel = label(title)
            if encoder { rowLabel.toolTip = row == 0 ? Self.stillLedHelp : Self.turnLedHelp }
            var views: [NSView] = [rowLabel, popup]
            if let was = factoryLeds?[row], was != current {
                let reset = ThemedButton(title: "Use Factory", target: self, action: #selector(factoryLedPressed(_:)))
                reset.tag = row
                reset.toolTip = "Go back to the firmware's \(colours.title(was))"
                views += [NSGridCell.emptyContentView, NSGridCell.emptyContentView, NSGridCell.emptyContentView, reset]
            }
            grid.addRow(with: views)
        }
        grid.column(at: 0).xPlacement = .trailing
        content.addArrangedSubview(grid)
    }

    @objc private func factoryPressed(_ sender: NSButton) {
        guard let (layer, target, _) = current, let base = factory(layer) else { return }
        setValue(values(base, target)[sender.tag], row: sender.tag)
    }

    @objc private func factoryLedPressed(_ sender: NSButton) {
        guard let (layer, target, _) = current, let base = factory(layer) else { return }
        let was = leds(base, target)
        guard sender.tag < was.count else { return }
        setLed(was[sender.tag], row: sender.tag)
    }

    private static let ledHelp = ["___t___": "Transparent: the layer below's colour", "___o___": "Off", "___b___": "The keyboard's base effect"]
    /// An encoder's: below the bottom layer, and for ___b___, is the colour the firmware's config.h gives it.
    private static let encoderLedHelp = ["___t___": "Transparent: the layer below's colour, or the encoder's usual one",
                                         "___o___": "Off", "___b___": "The encoder's usual colour (the firmware's config.h)"]
    private static let stillLedHelp = "The encoder's leds while it isn't turning"
    private static let turnLedHelp = "The encoder's leds on the side it's turning towards, for a moment after each step this way"

    /// A led colour name's swatch, from the firmware's #defines, for the native menu.
    private func swatch(_ name: String) -> NSImage? {
        guard case .hsv(let colour)? = colours.colour(name) else { return nil }
        return NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            colour.setFill()
            rect.fill()
            NSColor.black.withAlphaComponent(0.4).setStroke()
            NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
            return true
        }
    }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = Theme.label
        return field
    }

    private func secondary(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = Theme.label
        field.textColor = Theme.secondaryText
        field.preferredMaxLayoutWidth = 460
        return field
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

    // MARK: search

    @objc private func searchPressed(_ sender: NSButton) {
        guard let (layerName, target, _) = current, let layer = layer(layerName) else { return }
        let row = sender.tag
        searchPopover?.close()
        let entry = KeycodeEntry()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = entry
        entry.popover = popover
        _ = entry.view
        entry.candidates = candidates()
        let names = layerNames()
        let keymap = isPedal ? pedalKeymap : self.keymap
        entry.check = { text in layerCellProblem(text, layers: names, keymap: keymap) }
        entry.done = { [weak self] text in self?.setValue(text.trimmingCharacters(in: .whitespaces), row: row) }
        searchPopover = popover
        let anchor = row < valueViews.count ? valueViews[row] : sender
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        popover.contentViewController?.view.window?.makeFirstResponder(entry.field)
        let value = values(layer, target)[row]
        entry.fill(value == "_______" ? "" : value)
    }

    /// What the search lists on a base layer: the layer keys for each layer, the keymap's own names, then every QMK
    /// keycode.
    private func candidates() -> [KeycodeCandidate] {
        var list: [KeycodeCandidate] = []
        for layer in layerNames() where layer != "_APP" {
            let t = layer.hasPrefix("_") ? String(layer.dropFirst()) : layer
            list += [("MO", "held: \(t)"), ("TG", "toggles \(t) on and off"), ("TO", "switches to \(t)"),
                     ("OSL", "the next key from \(t)"), ("TT", "held: \(t); tapped often, toggles it")]
                .map { KeycodeCandidate(keycode: "\($0.0)(\(layer))", title: "\($0.0)(\(layer))", detail: $0.1) }
            list.append(KeycodeCandidate(keycode: "LT(\(layer), kc)", title: "LT(\(layer), kc)", detail: "held: \(t); tapped: a key"))
        }
        list += (isPedal ? pedalKeymap : keymap).entries.map { KeycodeCandidate(keycode: $0.name, title: $0.name, detail: $0.detail) }
        list += qmkKeycodeSections.flatMap { section in
            section.entries.map { KeycodeCandidate(keycode: $0.keycode, title: $0.keycode, detail: $0.description) }
        }
        return list
    }

    @objc private func transparentPressed(_ sender: NSButton) { setValue("_______", row: sender.tag) }

    // MARK: record

    @objc private func recordPressed(_ sender: NSButton) {
        stopRecording()
        recording = sender.tag
        refresh()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, let row = self.recording else { return event }
            if event.type == .flagsChanged {
                // a modifier let go with nothing pressed while it was down is recorded on its own
                let code = Int(event.keyCode)
                if modifierIsDown(virtualKey: code, flags: event.modifierFlags) {
                    self.heldModifier = code
                } else if self.heldModifier == code, let k = modifierKeystroke(virtualKey: code) {
                    self.finishRecording(k.keycode, row: row)
                }
                return nil
            }
            self.heldModifier = nil
            let mods = Modifiers(event.modifierFlags)
            if event.keyCode == 53 && mods.isEmpty { // Esc
                self.stopRecording()
                self.refresh()
                return nil
            }
            if let k = keystroke(virtualKey: Int(event.keyCode), modifiers: mods) { self.finishRecording(k.keycode, row: row) }
            return nil
        }
    }

    private func finishRecording(_ keycode: String, row: Int) {
        stopRecording()
        setValue(keycode, row: row)
    }

    func stopRecording() {
        if let monitor = keyMonitor { NSEvent.removeMonitor(monitor) }
        keyMonitor = nil
        heldModifier = nil
        recording = nil
    }
}
