import AppKit

// The editor pane of the App Profiles window: one profile's name, label, colour, shortcuts page and slots. Each slot's
// menu offers the app's own menu-bar shortcuts (looked up live through Accessibility, or from the cache when the app
// isn't running), the keyboard's custom keycodes, any QMK keycode (docs.qmk.fm/keycodes' list, or typed), or a key
// recorded from any keyboard.

private struct Row {
    let slot: Slot
    let direction: String? // "ccw" or "cw" for an encoder, nil for a key
    var recorded: Keystroke?
    var current: String? // a keycode that isn't one of the app's own: the profile's, or a QMK one picked or typed
    var selection: String? // the keycode chosen, nil to keep the base function
    var led: Any? // its colour: a QMK name or [hue, sat]; nil for none
}

private func shortened(_ text: String) -> String { text.count > 70 ? text.prefix(69) + "…" : text }

/// docs.qmk.fm/keycodes' descriptions by keycode, for the label of a keycode that came from the list or was typed.
private let qmkDescriptions: [String: String] = Dictionary(
    qmkKeycodeSections.flatMap { $0.entries.map { ($0.keycode, $0.description) } }, uniquingKeysWith: { a, _ in a })


/// Whether a profile's matches name an app (bundle id or name); a profile with only domains is a site.
func appMatches(_ profile: [String: Any]) -> [[String: String]] {
    (profile["match"] as? [[String: String]] ?? []).filter { $0["bundleId"] != nil || $0["name"] != nil }
}

func domainMatches(_ profile: [String: Any]) -> [String] {
    (profile["match"] as? [[String: String]] ?? []).compactMap { $0["domain"] }
}

let chromeBundleId = "com.google.Chrome"

/// The running app a profile is for: its first running app match, or Chrome for a site.
func runningApp(for profile: [String: Any]) -> NSRunningApplication? {
    let running = NSWorkspace.shared.runningApplications
    for m in appMatches(profile) {
        if let id = m["bundleId"], let app = running.first(where: { $0.bundleIdentifier == id }) { return app }
        if let name = m["name"], let app = running.first(where: { $0.localizedName == name }) { return app }
    }
    if appMatches(profile).isEmpty, !domainMatches(profile).isEmpty {
        return running.first(where: { $0.bundleIdentifier == chromeBundleId })
    }
    return nil
}

/// The key a profile's menu shortcuts are cached under: its app's bundle id or name, or Chrome's for a site.
func cacheKey(for profile: [String: Any]) -> String? {
    if let m = appMatches(profile).first { return m["bundleId"] ?? m["name"] }
    return domainMatches(profile).isEmpty ? nil : chromeBundleId
}

final class ProfileForm: NSObject, NSTextFieldDelegate, KeyEditorSource {
    let originalName: String
    let draft: Bool
    private(set) var match: [[String: String]]
    private let original: [String: Any]
    private let file: ProfilesFile
    private var baseline: (String, NSDictionary) = ("", [:])
    private var rows: [Row] = []
    // each encoder's own colour, its leds while it isn't turning (the turn colours are on its two rows), by slot name;
    // a QMK name or [hue, sat], absent for none
    private var stillLeds: [String: Any] = [:]
    // the led animations (the firmware's led-animations.md, R3, 5.32.0): each key or dpad slot's cell by slot name
    // (`___t___` none, a preset's name or a tuned cell's JSON text), and the profile's own with its targets
    private var slotAnims: [String: String] = [:]
    // each encoder's turn style (R4, 5.33.0), `sides` or `meter`, by slot name; absent for the layer below's
    private var slotTurns: [String: String] = [:]
    private var profileAnim = LedAnims.none
    private let animation = AnimationControls()
    private let animTargets = [("leds", "Keys", "The keys whose colour falls through the profile to the layer below"),
                               ("fin", "Fin", "The layer fin, in front"),
                               ("wled", "WLED", "WLED's layer segment, as WLED's nearest effect")].map { name, title, tip -> NSButton in
        let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        box.identifier = NSUserInterfaceItemIdentifier(name)
        box.toolTip = tip
        return box
    }
    private let animRow = NSStackView()
    // the profile's trackball (the firmware's trackball-and-haptics.md, T3, 5.37.0), shaped as a layer's: the same
    // popover a base layer's opens, from a click on a trackball on the board
    private var trackball = LayerTrackball()
    private let trackballEditor = TrackballEditor()
    private var trackballPopover: NSPopover?
    private var trackballSide = false
    // haptics (the firmware's trackball-and-haptics.md, T3, 5.39.0): each key slot's cell by slot name, each encoder
    // turn's by `name.ccw` / `name.cw` (an effect only), and the profile's own, shaped as a layer's
    private var slotHaptics: [String: HapticCell] = [:]
    private var haptic = LayerHaptic()
    private let hapticEditor = LayerHapticEditor()
    private var hapticPopover: NSPopover?
    private lazy var hapticButton = ThemedButton(title: "Haptics…", target: self, action: #selector(openHaptics(_:)))
    /// The board's animation presets (layers.json's `animations`).
    var animationPresets: () -> [String: [String: Any]] = { [:] } {
        didSet { showAnimation() }
    }
    private let encoders = Set(editorSlots.filter(\.encoder).map(\.name))
    /// The wing panel's parts: only a colour each, kept with the encoders' still colours (`stillLeds`)
    private let panels = Set(editorSlots.filter(\.panel).map(\.name))
    private var shortcuts: [MenuShortcut] = []
    private let custom: [String: Int]
    private var colourPopover: NSPopover?
    private var colourShown: [ObjectIdentifier: Int] = [:] // each colour popup's choice, for Custom… to put back
    private var themeObserver: NSObjectProtocol?

    // the controls: the board (the whole keyboard, true to life, and the pedals under it); a click opens that control's
    // editor (KeyEditor) in a popover, which shows and changes the rows through KeyEditorSource
    private let keyboardBoard = DeviceBoardView(device: Devices.keyboard)
    private let board = DeviceBoardView(device: Devices.pedals) // the pedals
    private lazy var boards = NSStackView(views: [keyboardBoard, board, elsewhere])
    /// The profile's slots on no device shown (another keyboard's, or the pedals' while Settings says None): kept as
    /// they are, and listed here.
    private let elsewhere = NSTextField(wrappingLabelWithString: "")
    /// The keyboard's bottom layer (QWERTY, from the firmware repo's layers.json): what a key does without a profile.
    var bottomLayer: BaseLayer? {
        get { keyboardBoard.below }
        set {
            keyboardBoard.below = newValue
            board.below = newValue // the pedals: a led the profile leaves alone shows this layer's
            updateNote()
            slotEditor.reload() // its Transparent names it
        }
    }
    /// The keymap's led colour names and config.h's encoder colours, for the leds a profile leaves to the layers below.
    var ledColours: LedColours {
        get { keyboardBoard.colours }
        set {
            keyboardBoard.colours = newValue
            board.colours = newValue
        }
    }
    private var labels: [NSTextField] = [] // labels and messages in the label font, set again when the look changes
    /// The open slot's editor, and the slot.
    private let slotEditor = KeyEditor()
    private var openSlotName: String?
    /// A ring's name on the board ("volume"), in its popover; "ring encoder" when it has none.
    private var ringNames: [String: NSTextField] = [:]
    private static let ringDefault = "ring encoder"

    var onChange: (() -> Void)?
    var onChangeMatch: (() -> Void)?
    var onLaunch: ((NSRunningApplication?) -> Void)?

    let view = NSStackView()
    private let nameField = NSTextField()
    private let labelField = NSTextField()
    private let colour = ThemedPopUpButton()
    private let urlField = NSTextField()
    private let matchLabel = NSTextField(labelWithString: "")
    private let matchTitle = NSTextField(labelWithString: "For:")
    private let shortcutStatus = NSTextField(labelWithString: "")
    private let accessButton = ThemedButton(title: "Open Accessibility Settings", target: nil, action: nil)
    private let launchButton = ThemedButton(title: "Launch", target: nil, action: nil)
    /// Recording's and the shortcuts page's messages: the window shows it in its save section, with its own.
    let status = NSTextField(labelWithString: "")
    var onStatus: (() -> Void)?
    private func setStatus(_ text: String) {
        status.stringValue = text
        onStatus?()
    }
    /// For:, the shortcuts page and the shortcut lookup: the window puts it in its save section, on the row with
    /// Revert / Discard / Save, as a base layer's status line, so the pane holds only the fields, the note and the board.
    private(set) lazy var infoBar: NSView = buildInfoBar()
    /// What the page is, under the fields: a base layer's page has the same line.
    private let note = NSTextField(wrappingLabelWithString: "")

    init(name: String, profile: [String: Any], draft: Bool, file: ProfilesFile) {
        originalName = name
        original = profile
        self.draft = draft
        self.file = file
        match = profile["match"] as? [[String: String]] ?? []
        custom = file.customKeycodes()
        super.init()
        build()
        applyTheme() // the labels' fonts: label() sets its own, the rest only follow a change of look
        prefill()
        baseline = snapshot()
        lookUpShortcuts()
        themeObserver = NotificationCenter.default.addObserver(forName: Theme.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.applyTheme()
        }
        slotEditor.source = self
        slotEditor.onClose = { [weak self] in
            guard let self else { return }
            self.openSlotName = nil
            self.board.openSlot = nil
            self.keyboardBoard.openSlot = nil
        }
    }

    deinit {
        stopRecording()
        themeObserver.map(NotificationCenter.default.removeObserver)
    }

    var name: String { nameField.stringValue.trimmingCharacters(in: .whitespaces) }
    var isRecording: Bool { slotEditor.isRecording }
    var isDirty: Bool {
        let now = snapshot()
        return draft || now.0 != baseline.0 || !now.1.isEqual(baseline.1)
    }

    private func snapshot() -> (String, NSDictionary) { (name, profile() as NSDictionary) }

    func setMatch(_ newMatch: [[String: String]]) {
        match = newMatch
        updateMatchLabel()
        notifyChange()
        lookUpShortcuts()
    }

    // MARK: building

    private func build() {
        // the label, name and colour in one row, then a line on what the page is, as a base layer's page has them
        let form = NSStackView()
        nameField.placeholderString = "profile name"
        nameField.delegate = self
        labelField.placeholderString = "up to 8 characters"
        labelField.delegate = self
        fillColours(colour, none: "None")
        colour.target = self
        colour.action = #selector(changed(_:))
        // the label first: it's what the keyboard's screens show (on the board above)
        for v in [label("Display label:"), labelField, label("Profile name:"), nameField, label("Layer colour:"), colour, hapticButton] {
            form.addArrangedSubview(v)
        }
        form.setCustomSpacing(20, after: colour)
        hapticEditor.onChange = { [weak self] value, _ in
            guard let self else { return }
            self.haptic = value
            self.showHaptics()
            self.notifyChange()
        }
        form.setCustomSpacing(20, after: labelField)
        form.setCustomSpacing(20, after: nameField)
        form.alignment = .firstBaseline
        form.spacing = 8
        note.textColor = Theme.secondaryText
        note.font = Theme.label
        labels.append(note)
        urlField.placeholderString = "https://… (optional)"
        urlField.delegate = self
        form.setContentHuggingPriority(.defaultHigh, for: .vertical)
        for field in [nameField, labelField, urlField] { field.font = Theme.field }
        nameField.widthAnchor.constraint(equalToConstant: 200).isActive = true
        labelField.widthAnchor.constraint(equalToConstant: 120).isActive = true
        urlField.widthAnchor.constraint(equalToConstant: 240).isActive = true

        // a row per action: a key's one, an encoder's two turns, in editorSlots' order
        for slot in editorSlots where !slot.panel {
            for direction in slot.encoder ? ["ccw", "cw"] : [nil] as [String?] { rows.append(Row(slot: slot, direction: direction)) }
        }

        shortcutStatus.textColor = Theme.secondaryText
        accessButton.target = self
        accessButton.action = #selector(openAccessibilitySettings)
        launchButton.target = self
        launchButton.action = #selector(launch)
        status.textColor = Theme.secondaryText
        labels += [shortcutStatus, status]

        board.slotState = { [weak self] slot in self?.boardState(slot) ?? BoardSlotState(set: false, led: nil, summary: "") }
        board.onSelect = { [weak self] slot, rect in
            guard let self else { return }
            self.openSlot(slot, at: rect, of: self.board)
        }
        keyboardBoard.slotState = { [weak self] slot in self?.boardState(slot) ?? BoardSlotState(set: false, led: nil, summary: "") }
        keyboardBoard.onSelect = { [weak self] slot, rect in
            guard let self else { return }
            self.openSlot(slot, at: rect, of: self.keyboardBoard)
        }
        // the layer fin shows the profile's colour, as the keyboard does
        keyboardBoard.layerColour = { [weak self] in
            guard let self, self.colour.indexOfSelectedItem > 0 else { return nil }
            return Theme.qmkColour(self.colour.titleOfSelectedItem)
        }
        // the title bar shows the profile's label, as the keyboard's layer cell does
        keyboardBoard.screenTitle = { [weak self] in
            let label = self?.labelField.stringValue.trimmingCharacters(in: .whitespaces) ?? ""
            return label.isEmpty ? "APP" : label
        }
        boards.orientation = .vertical
        boards.alignment = .centerX
        boards.spacing = 12 // as the base layer page's keyboard and pedals
        keyboardBoard.translatesAutoresizingMaskIntoConstraints = false
        keyboardBoard.heightAnchor.constraint(equalTo: keyboardBoard.widthAnchor, multiplier: 1 / keyboardBoard.aspect).isActive = true
        // the pane's width when there's room, narrower (and so shorter) when the pane is too short for it. Below the split's
        // holding priorities (250, 260): required, the editor's fit to the pane's height narrowed the whole pane instead,
        // pushing the list to about half the window and leaving the divider immovable
        keyboardBoard.widthAnchor.constraint(lessThanOrEqualTo: boards.widthAnchor).isActive = true
        let fill = keyboardBoard.widthAnchor.constraint(equalTo: boards.widthAnchor)
        fill.priority = .init(240)
        fill.isActive = true
        // the pedals under it, at a share of its width (their panel is smaller, as they are), their own shape
        board.translatesAutoresizingMaskIntoConstraints = false
        board.heightAnchor.constraint(equalTo: board.widthAnchor, multiplier: 1 / board.aspect).isActive = true
        board.widthAnchor.constraint(equalTo: keyboardBoard.widthAnchor, multiplier: DeviceBoardView.pedalShare).isActive = true
        board.layerColour = { [weak self] in self?.keyboardBoard.layerColour?() }
        board.screenTitle = { [weak self] in self?.keyboardBoard.screenTitle?() ?? "APP" }
        board.isHidden = !Devices.hasPedals
        let shown = Set(editorSlots.map(\.name))
        let away = (original["slots"] as? [String: Any] ?? [:]).keys.filter { !shown.contains($0) }.sorted()
        elsewhere.stringValue = away.isEmpty ? "" : "Not on this device, kept as they are: \(away.joined(separator: ", "))"
            + (Devices.hasPedals ? "" : " (the pedals are set to None in Settings)")
        elsewhere.textColor = Theme.secondaryText
        elsewhere.font = Theme.small
        elsewhere.preferredMaxLayoutWidth = 600
        elsewhere.isHidden = away.isEmpty
        for slot in editorSlots where slot.name.hasSuffix("_RING") {
            let field = NSTextField()
            field.placeholderString = Self.ringDefault
            field.delegate = self
            field.font = Theme.field
            field.widthAnchor.constraint(equalToConstant: 200).isActive = true
            ringNames[slot.name] = field
        }

        view.orientation = .vertical
        view.alignment = .leading
        // the base layer page's margins and gaps (ProfilesWindow's buildLayerPage), so the two pages line up
        view.spacing = 8
        view.edgeInsets = NSEdgeInsets(top: 8, left: Theme.windowInset, bottom: 8, right: Theme.windowInset)
        buildAnimRow()
        buildTrackball()
        for v in [form, animRow, note, boards] as [NSView] { view.addView(v, in: .top) }
        view.setCustomSpacing(12, after: boards)
        note.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -2 * Theme.windowInset).isActive = true
        boards.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -2 * Theme.windowInset).isActive = true
        updateNote()
    }

    /// For: (what the profile is for, set when it's made and seldom changed after), the app's shortcuts page, and how
    /// the lookup of its menu shortcuts went, with Launch and Accessibility when they'd help: one row.
    private func buildInfoBar() -> NSView {
        let change = ThemedButton(title: "Change…", target: self, action: #selector(changeMatch))
        change.toolTip = "Pick the app (and Chrome tab) this profile is for, with the crosshair"
        let open = ThemedButton(title: "Open", target: self, action: #selector(openShortcutsPage))
        open.toolTip = "Open the app's keyboard shortcuts page"
        labels.append(matchLabel)
        matchTitle.font = Theme.label
        matchLabel.lineBreakMode = .byTruncatingMiddle
        matchLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        shortcutStatus.lineBreakMode = .byTruncatingTail
        shortcutStatus.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        shortcutStatus.toolTip = nil
        let row = NSStackView(views: [matchTitle, matchLabel, change, label("Shortcuts page:"), urlField, open,
                                      shortcutStatus, launchButton, accessButton])
        row.alignment = .firstBaseline
        row.spacing = 8
        row.setCustomSpacing(20, after: change)
        row.setCustomSpacing(20, after: open)
        applyMatchColours()
        applyTheme()
        return row
    }

    private func applyMatchColours() {
        matchLabel.textColor = Theme.secondaryText
    }

    // firmware 5.9.0: an encoder lights its top or bottom leds in the turn's colour for a moment after each step, and
    // shows its own colour the rest of the time; Transparent keeps the keyboard's colours from its config.h

    // MARK: colours

    /// A colour popup's items: none, QMK's colour names, then any custom colours (added as they're picked) and
    /// Custom…, which opens the wheel.
    private func fillColours(_ popup: NSPopUpButton, none: String) {
        popup.addItem(withTitle: none)
        popup.addItems(withTitles: colourNames)
        popup.menu?.addItem(.separator())
        let custom = NSMenuItem(title: "Custom…", action: #selector(customColour(_:)), keyEquivalent: "")
        custom.target = self
        custom.representedObject = popup
        popup.menu?.addItem(custom)
        colourShown[ObjectIdentifier(popup)] = 0
    }

    /// Shows a colour value from the profile (a QMK name, or [hue, sat]) in a colour popup, adding a custom colour's
    /// item if it hasn't one; nothing, or a value it can't read, shows the popup's first item.
    private func showColour(_ value: Any?, in popup: NSPopUpButton) {
        guard let choice = colourChoice(value) else {
            popup.selectItem(at: 0)
            colourShown[ObjectIdentifier(popup)] = 0
            return
        }
        if popup.item(withTitle: choice.title) == nil, let hs = choice.hueSat, let menu = popup.menu {
            let item = NSMenuItem(title: choice.title, action: nil, keyEquivalent: "")
            item.representedObject = hs
            menu.insertItem(item, at: 1 + colourNames.count) // after the names, before the separator
        }
        popup.selectItem(withTitle: choice.title)
        colourShown[ObjectIdentifier(popup)] = popup.indexOfSelectedItem
    }

    /// A colour popup's choice as the profile saves it: a QMK name, [hue, sat] for a custom colour, nil for none.
    private func colourValue(_ popup: NSPopUpButton) -> Any? {
        guard popup.indexOfSelectedItem > 0, let item = popup.selectedItem else { return nil }
        return item.representedObject as? [Int] ?? item.title
    }

    @objc private func customColour(_ sender: NSMenuItem) {
        guard let popup = sender.representedObject as? NSPopUpButton else { return }
        // the system's popup selects Custom… before sending its action; show the choice it had until one's picked
        popup.selectItem(at: colourShown[ObjectIdentifier(popup)] ?? 0)
        let start = (colourValue(popup) as? [Int]).map { ($0[0], $0[1]) }
            ?? (popup.selectedItem.flatMap { Theme.qmkColour($0.title) }).map { c -> (Int, Int) in
                let rgb = c.usingColorSpace(.sRGB) ?? c
                return (Int((rgb.hueComponent * 255).rounded()) % 255, Int((rgb.saturationComponent * 255).rounded()))
            } ?? (0, 255)
        colourPopover?.close()
        let picker = ColourPicker(hue: start.0, sat: start.1)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = picker
        picker.popover = popover
        picker.done = { [weak self, weak popup] h, s in
            guard let self, let popup else { return }
            self.showColour([h, s], in: popup)
            self.notifyChange()
        }
        colourPopover = popover
        popover.show(relativeTo: popup.bounds, of: popup, preferredEdge: .maxY)
    }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = Theme.label
        labels.append(field)
        return field
    }

    /// Fonts and colours that don't follow the look by themselves.
    private func applyTheme() {
        animation.restyle()
        animTargets.forEach { $0.font = Theme.label }
        labels.forEach { $0.font = Theme.label }
        for field in [nameField, labelField, urlField] { field.font = Theme.field }
        matchTitle.font = Theme.label
        applyMatchColours()
        shortcutStatus.textColor = Theme.secondaryText
        status.textColor = Theme.secondaryText
        note.textColor = Theme.secondaryText
        board.needsDisplay = true
        keyboardBoard.needsDisplay = true
    }

    /// Tells the window, and redraws the board, whenever the profile changes.
    private func notifyChange() {
        updateNote()
        board.needsDisplay = true
        keyboardBoard.needsDisplay = true
        onChange?()
    }

    private func updateNote() {
        let title = name.isEmpty ? "This profile" : name
        let below = bottomLayer.map { " Faint labels are keys it leaves alone, showing \($0.title)'s." } ?? ""
        let text = "\(title): profiles.json, the keys it sets notched. Click a key, dpad, encoder, trackball or pedal to change it." + below
        if note.stringValue != text { note.stringValue = text }
    }

    // MARK: board

    /// A colour from profiles.json as the form keeps it: a QMK name in capitals, or [hue, sat]; nil for none, or for
    /// one it can't read.
    private static func storedColour(_ value: Any?) -> Any? { colourChoice(value).map { c -> Any in c.hueSat.map { $0 as Any } ?? c.title } }

    private func colourOf(_ value: Any?) -> NSColor? { colourChoice(value).flatMap { Theme.qmkColour($0.title) } }

    /// What the board shows for a control: set if any of its actions is (an encoder has two), its LED colour, and what
    /// each action does, for the tooltip.
    private func boardState(_ slot: String) -> BoardSlotState {
        if panels.contains(slot) {
            let choice = colourChoice(stillLeds[slot])
            return BoardSlotState(set: false, led: colourOf(stillLeds[slot]),
                                  summary: choice.map { "◯ \($0.title)" } ?? "Without a profile: the layers' colour")
        }
        let slotRows = rows.filter { $0.slot.name == slot }
        // a key shows its led; an encoder its own colour, the one it has while still
        let ledValue: Any? = encoders.contains(slot) ? stillLeds[slot] : slotRows.first { !$0.slot.encoder }.flatMap { $0.led }
        let led = colourOf(ledValue)
        let set = slotRows.contains { $0.selection != nil }
        var summary = !set && !slotRows.contains(where: { $0.led != nil })
            ? ["Without a profile: \(slotRows.first.map { baseText($0.slot) } ?? "")"] : slotRows.map { row in
            (row.direction == "ccw" ? "⟲ " : row.direction == "cw" ? "⟳ " : "") + actionText(row)
                + (row.slot.led && row.led != nil ? " (\(colourChoice(row.led)?.title ?? ""))" : "")
        }
        if let still = colourChoice(stillLeds[slot]) { summary.append("◯ \(still.title)") }
        // a ring is labelled with its name; what its turns do is in the tooltip
        if let field = ringNames[slot] {
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { summary.insert("Named \"\(name)\" on the board", at: 0) }
            return BoardSlotState(set: set, led: led, summary: summary.joined(separator: "\n"),
                                          label: name.isEmpty ? Self.ringDefault : name, named: !name.isEmpty)
        }
        // the board's label: what the profile has it do (an encoder's two turns), or what it does without a profile
        let label = !set ? slotRows.first.map { baseLabel($0.slot) } ?? ""
            : slotRows.map { row in
                (row.direction == "ccw" ? "⟲ " : row.direction == "cw" ? "⟳ " : "") + (row.selection.map(shortLabel) ?? "–")
            }.joined(separator: "  ")
        return BoardSlotState(set: set, led: led, summary: summary.joined(separator: "\n"), label: label)
    }

    /// What a row does, in words: the app's menu item it's the shortcut for, a recorded keystroke, a pedal's own
    /// keycode, or the keycode with QMK's description of it; Transparent when it keeps what the key does without a
    /// profile.
    private func actionText(_ row: Row) -> String {
        guard let k = row.selection else { return "Transparent: \(baseText(row.slot))" }
        if let s = shortcuts.first(where: { $0.keystroke.keycode == k }) { return "\(s.title)  \(s.keystroke.display)" }
        if let r = row.recorded, r.keycode == k { return "\(r.display)  (\(k))" }
        if row.slot.pedal, let p = pedalKeycodes.first(where: { $0.1 == k }) { return "\(p.0)  (\(k))" }
        return qmkDescriptions[k].map { "\(k)  \(shortened($0))" } ?? k
    }

    /// What a slot does without a profile, in words: the editor's own words for the encoders and the left dpad, else
    /// the bottom layer's keycode from layers.json.
    private func baseText(_ slot: Slot) -> String {
        if !slot.base.isEmpty { return slot.base }
        guard let index = slot.layoutIndex, let bottom = bottomLayer, index < bottom.keys.count else { return "the keyboard's own key" }
        let keycode = bottom.keys[index]
        let label = keyLabel(keycode)
        return label.isEmpty || label == keycode ? keycode : "\(label)  (\(keycode))"
    }

    /// The same, short, for the board.
    private func baseLabel(_ slot: Slot) -> String {
        if !slot.base.isEmpty { return slot.base }
        guard let index = slot.layoutIndex, let bottom = bottomLayer, index < bottom.keys.count else { return "" }
        return keyLabel(bottom.keys[index])
    }

    /// A chosen keycode, short, for the board: the app's menu item it's the shortcut for, or the keycode's label.
    private func shortLabel(_ keycode: String) -> String {
        shortcuts.first { $0.keystroke.keycode == keycode }?.title ?? keyLabel(keycode)
    }

    /// Why changing a key could cost something: the bottom layer has a layer key or a reset there, which the profile
    /// would cover while it's on.
    private func layerKeyWarning(_ slot: Slot) -> String? {
        guard let index = slot.layoutIndex, let bottom = bottomLayer, index < bottom.keys.count else { return nil }
        let keycode = bottom.keys[index]
        let layerKey = ["MO(", "TG(", "TO(", "TT(", "OSL(", "DF(", "LT("].contains { keycode.hasPrefix($0) } && !keycode.hasPrefix("LT(0")
        guard layerKey || ["QK_BOOT", "EE_CLR", "QK_RBT"].contains(keycode) else { return nil }
        return "On \(bottom.title) this key is \(keycode). Set here, it does this profile's action instead while the profile is on."
    }

    /// The control's editor, in a popover by the control.
    private func openSlot(_ slot: String, at rect: NSRect, of anchor: NSView) {
        closeSlotEditor()
        guard rows.contains(where: { $0.slot.name == slot }) || panels.contains(slot) else { return }
        openSlotName = slot
        board.openSlot = slot
        keyboardBoard.openSlot = slot
        slotEditor.show(relativeTo: rect, of: anchor)
    }

    /// Closes the control's editor, if one is open.
    func closeSlotEditor() { slotEditor.close() }

    private func updateMatchLabel() {
        let parts = match.compactMap { $0["bundleId"] ?? $0["name"] ?? $0["domain"] }
        matchLabel.stringValue = parts.isEmpty ? "nothing yet: use Change… to pick an app" : parts.joined(separator: ", ")
    }

    /// Makes a keycode the row's choice.
    private func choose(_ keycode: String, row index: Int) {
        rows[index].current = keycode
        rows[index].selection = keycode
        notifyChange()
    }

    private func prefill() {
        nameField.stringValue = originalName
        labelField.stringValue = original["label"] as? String ?? ""
        showColour(original["colour"], in: colour)
        urlField.stringValue = original["shortcutsUrl"] as? String ?? ""
        updateMatchLabel()
        let slots = original["slots"] as? [String: [String: Any]] ?? [:]
        for i in rows.indices {
            let spec = slots[rows[i].slot.name] ?? [:]
            rows[i].current = spec[rows[i].direction ?? "keycode"] as? String
            rows[i].selection = rows[i].current
            rows[i].led = Self.storedColour(spec[rows[i].direction.map { $0 + "Led" } ?? "led"])
        }
        stillLeds = [:]
        for name in encoders.union(panels) { stillLeds[name] = Self.storedColour(slots[name]?["led"]) }
        for (name, field) in ringNames { field.stringValue = slots[name]?["label"] as? String ?? "" }
        slotAnims = [:]
        for (name, spec) in slots { if let cell = spec["anim"].flatMap(BaseLayers.animCell) { slotAnims[name] = cell } }
        slotTurns = [:]
        for (name, spec) in slots { if let turn = spec["turn"] as? String { slotTurns[name] = turn } }
        profileAnim = original["animation"].flatMap(BaseLayers.animCell) ?? LedAnims.none
        showAnimation()
        trackball = LayerTrackball(json: original["trackball"])
        if trackballPopover?.isShown == true { showTrackball() }
        slotHaptics = [:]
        for (name, spec) in slots {
            if let cell = spec["haptic"] { slotHaptics[name] = HapticCell(json: cell) }
            for turn in ["ccw", "cw"] {
                if let effect = spec[turn + "Haptic"] as? String, effect != Haptics.transparent { slotHaptics["\(name).\(turn)"] = HapticCell(effect: effect) }
            }
        }
        haptic = LayerHaptic(json: original["haptic"])
        showHaptics()
    }

    // MARK: haptics

    /// The profile's own haptics: the layer's popover, from the Haptics button in the top fields.
    @objc private func openHaptics(_ sender: NSButton) {
        hapticPopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = hapticEditor
        hapticPopover = popover
        showHaptics()
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    private func showHaptics() {
        hapticEditor.show(haptic, layer: name.isEmpty ? "This profile" : name, editable: true)
        hapticButton.toolTip = haptic.summary.map { "This profile's haptics: \($0)" }
            ?? "This profile's haptics: none of its own, so the layers under it, else the keyboard's own (Settings). Firmware 5.39.0"
    }

    /// The open slot's haptic cell's key: the slot's name, or an encoder turn's `name.ccw` / `name.cw`; nil for a pedal.
    private func hapticKey(cell: Int) -> (key: String, turn: Bool)? {
        let indices = openRows
        guard cell < indices.count, let slotName = openSlotName,
              let slot = editorSlots.first(where: { $0.name == slotName }), !slot.pedal, !slot.panel else { return nil }
        if let direction = rows[indices[cell]].direction { return ("\(slotName).\(direction)", true) }
        return (slotName, false)
    }

    /// A slot's own haptic in words, for the board: a key's cell, or an encoder's turns.
    private func hapticWords(_ slot: String) -> String? {
        if let cell = slotHaptics[slot] { return cell.summary }
        let turns = zip(["⟲", "⟳"], ["ccw", "cw"]).compactMap { arrow, t in slotHaptics["\(slot).\(t)"]?.summary.map { "\(arrow) \($0.lowercased())" } }
        return turns.isEmpty ? nil : turns.joined(separator: ", ")
    }

    func editorHaptic(cell: Int) -> KeyEditorHaptic? {
        guard let (key, turn) = hapticKey(cell: cell) else { return nil }
        let below = "the layers under this profile, else the keyboard's own (Settings)"
        let field = turn ? (key.contains("RING") ? "ring" : key.contains("UPPER") ? "upper" : "lower") : "keys"
        let inherited = haptic.effects[field].map { "this profile's: \(Haptics.title($0).lowercased())" } ?? below
        let inheritedWhen = haptic.when.flatMap { Haptics.whens.firstIndex(of: $0) }
            .map { "this profile's, \(Haptics.whenTitles[$0].lowercased())" } ?? below + "; press if none sets it"
        return KeyEditorHaptic(cell: slotHaptics[key] ?? HapticCell(), inherited: inherited, inheritedWhen: inheritedWhen, hasWhen: !turn,
                               half: key.hasPrefix("L_") ? 0 : 1)
    }

    func editorSetHaptic(_ value: HapticCell, cell: Int) {
        guard let (key, _) = hapticKey(cell: cell) else { return }
        slotHaptics[key] = value.isTransparent ? nil : value
        notifyChange()
        slotEditor.reload()
    }

    // MARK: trackball

    private func buildTrackball() {
        trackballEditor.onChange = { [weak self] value, _ in
            guard let self else { return }
            self.trackball = value
            self.showTrackball() // the popover is open: it changed it
            self.notifyChange()
        }
        keyboardBoard.onTrackball = { [weak self] rect, left in
            guard let self else { return }
            self.openTrackball(at: rect, of: self.keyboardBoard, left: left)
        }
    }

    private func openTrackball(at rect: NSRect, of view: NSView, left: Bool) {
        trackballPopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = trackballEditor
        trackballPopover = popover
        trackballSide = left
        showTrackball()
        popover.show(relativeTo: rect, of: view, preferredEdge: .maxY)
    }

    /// Puts the profile's trackball in the editor, for the ball clicked; before its popover shows, so the first change
    /// goes to that ball.
    private func showTrackball() {
        let title = name.isEmpty ? "this profile" : name
        // a profile's default is none: everything inherited from the layers under it
        trackballEditor.show(trackball, factory: LayerTrackball(), layer: title, left: trackballSide, editable: true, firmware: "5.37.0")
    }

    // MARK: animations

    private func buildAnimRow() {
        animation.animateTip = "Animate the profile itself while it's on: the keys that fall through it, the fin, WLED, as ticked"
        animation.onChange = { [weak self] preset, tuning in self?.setProfileAnimation(preset: preset, tuning: tuning) }
        let targets = NSStackView()
        targets.spacing = 10
        targets.addArrangedSubview(label("On:"))
        for box in animTargets {
            box.target = self
            box.action = #selector(animTargetToggled(_:))
            box.font = Theme.label
            targets.addArrangedSubview(box)
        }
        animRow.addArrangedSubview(animation.view)
        animRow.addArrangedSubview(targets)
        animRow.alignment = .top
        animRow.spacing = 20
        for b in [keyboardBoard, board] { // the pedals animate too (R6)
            b.profileAnimation = { [weak self] in self?.profileAnim ?? LedAnims.none }
            b.slotAnimation = { [weak self] slot in self?.slotAnims[slot] }
            b.slotHaptic = { [weak self] slot in self?.hapticWords(slot) }
        }
    }

    private func showAnimation() {
        let presets = animationPresets()
        keyboardBoard.animationPresets = presets
        board.animationPresets = presets
        let r = LedAnims.resolve(profileAnim, presets: presets)
        animation.show(Self.editorAnim(r, presets: presets))
        let targets = LedAnims.targets(profileAnim)
        for box in animTargets {
            box.state = targets.contains(box.identifier?.rawValue ?? "") ? .on : .off
            box.isEnabled = r != nil
        }
    }

    private static func editorAnim(_ r: LedAnims.Resolved?, presets: [String: [String: Any]]) -> KeyEditorAnim {
        let effect = r?.effect ?? LedAnims.effects.first
        return KeyEditorAnim(preset: r?.preset, presets: presets.keys.sorted(),
                             effectWords: r.map { $0.effect?.words ?? "not one of the board's presets" } ?? "",
                             period: r?.period ?? effect?.period ?? 1000, depth: r?.depth ?? effect?.depth ?? 60,
                             stagger: r?.stagger ?? false, tuned: Set(r?.tuning.keys.filter { $0 != "targets" } ?? []))
    }

    private func setProfileAnimation(preset: String?, tuning: [String: Any], targets: [String]? = nil) {
        var tuning = tuning
        let targets = targets ?? LedAnims.targets(profileAnim)
        if targets != LedAnims.defaultTargets { tuning["targets"] = targets }
        profileAnim = preset.map { LedAnims.cell(preset: $0, tuning: tuning, presets: animationPresets()) } ?? LedAnims.none
        showAnimation()
        notifyChange()
    }

    @objc private func animTargetToggled(_ sender: NSButton) {
        guard let r = LedAnims.resolve(profileAnim, presets: animationPresets()) else { return }
        let ticked = animTargets.filter { $0.state == .on }.compactMap { $0.identifier?.rawValue }
        guard !ticked.isEmpty else {
            sender.state = .on // at least one
            return
        }
        setProfileAnimation(preset: r.preset, tuning: r.tuning.filter { $0.key != "targets" }, targets: ticked)
    }

    /// The profile as the form has it, starting from the original so fields this editor doesn't know are kept.
    func profile() -> [String: Any] {
        var profile = original
        profile["match"] = match
        let label = labelField.stringValue.trimmingCharacters(in: .whitespaces)
        profile["label"] = label.isEmpty ? nil : label
        profile["colour"] = colourValue(colour)
        let url = urlField.stringValue.trimmingCharacters(in: .whitespaces)
        profile["shortcutsUrl"] = url.isEmpty ? nil : url
        var slots = original["slots"] as? [String: [String: Any]] ?? [:]
        // only the slots this form shows are replaced: the rest (a device not shown, slots this editor doesn't know) are kept
        let own = Set(rows.map(\.slot.name)).union(encoders).union(panels).union(ringNames.keys)
        for name in own { slots.removeValue(forKey: name) }
        for row in rows {
            var spec = slots[row.slot.name] ?? [:]
            spec[row.direction ?? "keycode"] = row.selection
            if let led = row.led { spec[row.direction.map { $0 + "Led" } ?? "led"] = led }
            if !spec.isEmpty { slots[row.slot.name] = spec }
        }
        for (name, led) in stillLeds {
            var spec = slots[name] ?? [:]
            spec["led"] = led
            slots[name] = spec
        }
        for (name, cell) in slotAnims where cell != LedAnims.none {
            var spec = slots[name] ?? [:]
            spec["anim"] = BaseLayers.animJSON(cell)
            slots[name] = spec
        }
        for (name, turn) in slotTurns where turn != LedAnims.none {
            var spec = slots[name] ?? [:]
            spec["turn"] = turn
            slots[name] = spec
        }
        profile["animation"] = profileAnim == LedAnims.none ? nil : BaseLayers.animJSON(profileAnim)
        profile["trackball"] = trackball.json
        profile["haptic"] = haptic.json
        for (key, cell) in slotHaptics where !cell.isTransparent {
            let bits = key.split(separator: ".").map(String.init)
            var spec = slots[bits[0]] ?? [:]
            if bits.count == 2 { spec[bits[1] + "Haptic"] = cell.effect } else { spec["haptic"] = cell.json }
            slots[bits[0]] = spec
        }
        for (name, field) in ringNames {
            let text = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            var spec = slots[name] ?? [:]
            spec["label"] = text
            slots[name] = spec
        }
        profile["slots"] = slots
        return profile
    }

    /// A reason the profile can't be saved, or nil.
    func problem(existingNames: Set<String>) -> String? {
        let label = labelField.stringValue.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return "The profile needs a name." }
        if label.count > 8 || !label.allSatisfy({ $0.isASCII }) { return "The display label can be up to 8 plain characters." }
        if name != originalName || draft, existingNames.contains(name) { return "There's already a profile called \(name)." }
        return nil
    }

    // MARK: shortcuts

    func lookUpShortcuts() {
        accessButton.isHidden = true
        launchButton.isHidden = true
        let p = profile()
        let key = cacheKey(for: p)
        let cached = key.flatMap { file.shortcutCache.get($0) }
        guard let app = runningApp(for: p) else {
            shortcuts = cached?.1 ?? []
            slotEditor.reload()
            let appName = appMatches(p).first.flatMap { $0["name"] ?? $0["bundleId"] } ?? "The app"
            if let (date, list) = cached {
                let when = DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .none)
                shortcutStatus.stringValue = "\(appName) isn't running: showing its \(list.count) shortcuts from \(when)."
            } else {
                shortcutStatus.stringValue = key == nil ? "" : "\(appName) isn't running, so its menu shortcuts can't be listed. Record still works."
            }
            launchButton.isHidden = key == nil
            return
        }
        guard accessibilityTrusted(prompt: false) else {
            shortcuts = cached?.1 ?? []
            slotEditor.reload()
            shortcutStatus.stringValue = "To list \(app.localizedName ?? "the app")'s shortcuts, allow QMK HID Host under Accessibility."
            accessButton.isHidden = false
            return
        }
        shortcutStatus.stringValue = "Looking up shortcuts…"
        let pid = app.processIdentifier, name = app.localizedName ?? "the app"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = discoverShortcuts(pid: pid) ?? []
            DispatchQueue.main.async {
                guard let self else { return }
                if let key, !found.isEmpty { self.file.shortcutCache.set(key, found) }
                self.shortcuts = found
                self.slotEditor.reload()
                self.shortcutStatus.stringValue = found.isEmpty
                    ? "No shortcuts found in \(name)'s menus. Record one, or check its shortcuts page."
                    : "Found \(found.count) shortcuts in \(name)'s menus."
            }
        }
    }

    @objc private func launch() {
        let p = profile()
        let id = appMatches(p).first?["bundleId"] ?? (appMatches(p).isEmpty ? chromeBundleId : nil)
        guard let id, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
            setStatus("Can't find the app to launch.")
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] app, _ in
            DispatchQueue.main.async {
                // its menus take a moment to appear after launch
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self?.lookUpShortcuts() }
                self?.onLaunch?(app)
            }
        }
    }

    // MARK: actions

    @objc private func changed(_ sender: Any?) {
        if let popup = sender as? NSPopUpButton, colourShown[ObjectIdentifier(popup)] != nil {
            colourShown[ObjectIdentifier(popup)] = popup.indexOfSelectedItem
        }
        notifyChange()
    }

    func controlTextDidChange(_ obj: Notification) { notifyChange() }

    @objc private func changeMatch() { onChangeMatch?() }

    @objc private func openShortcutsPage() {
        let text = urlField.stringValue.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: text), url.scheme?.hasPrefix("http") == true else {
            setStatus("The shortcuts page needs a full http(s) address.")
            return
        }
        NSWorkspace.shared.open(url)
    }

    @objc private func openAccessibilitySettings() {
        _ = accessibilityTrusted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func stopRecording() { slotEditor.stopRecording() }

    // MARK: the slot's editor (KeyEditorSource)

    /// The open slot's rows: a key's one, an encoder's two turns.
    private var openRows: [Int] { rows.indices.filter { rows[$0].slot.name == openSlotName } }

    private enum LedTarget {
        case row(Int)
        case still(String)
    }

    /// The open slot's leds: a key's one (none on the paddles or a dpad's press), an encoder's three (still, then
    /// each turn's).
    private var openLeds: [LedTarget] {
        guard let slot = openSlotName else { return [] }
        let indices = openRows
        if encoders.contains(slot) || panels.contains(slot) { return [.still(slot)] + indices.map { .row($0) } }
        return indices.filter { rows[$0].slot.led }.map { .row($0) }
    }

    private func ledValue(_ target: LedTarget) -> Any? {
        switch target {
        case .row(let i): return rows[i].led
        case .still(let slot): return stillLeds[slot]
        }
    }

    private func setLedValue(_ value: Any?, _ target: LedTarget) {
        switch target {
        case .row(let i): rows[i].led = value
        case .still(let slot): stillLeds[slot] = value
        }
        notifyChange()
    }

    /// A colour as a swatch's id: "" for none, a QMK name, or a colour of its own by its hex code.
    private static func swatchId(_ value: Any?) -> String { colourChoice(value)?.title ?? "" }

    /// A swatch's id as the editor shows it: Transparent, or the colour's hex code (QMK's names are blocks, not words).
    private static func colourTitle(_ id: String) -> String {
        if id.isEmpty { return "Transparent" }
        if id.hasPrefix("#") { return id }
        if let hs = customHueSat(id) { return colourHex(hue: hs[0], sat: hs[1]) }
        return Theme.qmkColour(id).map(colourHex) ?? id
    }

    /// A custom palette block's id, `hs:h,s`, as [h, s]: kept exact, where a hex code would round.
    private static func customHueSat(_ id: String) -> [Int]? {
        guard id.hasPrefix("hs:") else { return nil }
        let hs = id.dropFirst(3).split(separator: ",").compactMap { Int($0) }
        return hs.count == 2 ? hs : nil
    }

    func editorHeader() -> KeyEditorHeader {
        if let slot = openSlotName, panels.contains(slot) {
            var header = KeyEditorHeader(title: editorSlots.first { $0.name == slot }?.title ?? slot)
            header.lines = ["Without a profile: the layers' colour. Shown from keyboard firmware 5.29.0."]
            header.canReset = openSlotSets
            return header
        }
        guard let first = openRows.first else { return KeyEditorHeader(title: "") }
        let row = rows[first]
        var header = KeyEditorHeader(title: row.slot.title)
        header.lines = ["Without a profile: \(baseText(row.slot))"]
        header.warnings = layerKeyWarning(row.slot).map { [$0] } ?? []
        header.canReset = openSlotSets
        if !row.slot.encoder {
            header.keycap = KeycapLook(label: row.selection.map(shortLabel) ?? baseLabel(row.slot), transparent: row.selection == nil,
                                       led: row.slot.led ? colourOf(row.led) : nil)
        }
        if let field = ringNames[row.slot.name] {
            let label = NSTextField(labelWithString: "Name on the board")
            label.font = Theme.label
            let line = NSStackView(views: [label, field])
            line.alignment = .firstBaseline
            line.spacing = 8
            header.accessory = line
        }
        return header
    }

    func editorCells() -> [KeyEditorCell] {
        openRows.map { i in
            let row = rows[i]
            return KeyEditorCell(title: row.direction == "ccw" ? "⟲ Turn" : row.direction == "cw" ? "⟳ Turn" : "",
                                 shown: actionText(row), keycode: row.selection,
                                 transparentTip: "what it does without a profile, \(baseText(row.slot))")
        }
    }

    func editorLeds() -> [KeyEditorLed] {
        let targets = openLeds
        return targets.enumerated().map { n, t in
            let id = Self.swatchId(ledValue(t))
            let shown = Self.colourTitle(id)
            // a colour of its own that looks like a block (RED picked as #FF0000) rings that block
            let block = editorSwatches(led: n).first { $0.id == id || $0.title == shown }
            return KeyEditorLed(title: targets.count == 1 ? "" : ["Still", "⟲ Turning", "⟳ Turning"][n], selected: block?.id ?? id,
                                shown: shown)
        }
    }

    /// Transparent (the keyboard's own colours), QMK's colours as blocks (saved by name), then the custom palette and
    /// the led's own colour (saved as [h, s]), each look once.
    func editorSwatches(led: Int) -> [LedSwatch] {
        let encoder = openSlotName.map(encoders.contains) ?? false
        var list = [LedSwatch(id: "", title: "Transparent", tip: encoder ? "the encoder's usual colours (the firmware's config.h)"
                                : "the keyboard's own colour", look: .transparent)]
        var seen: Set<String> = []
        func add(_ id: String, tip: String?, palette: [Int]? = nil) {
            let title = Self.colourTitle(id)
            guard seen.insert(title).inserted else { return }
            list.append(LedSwatch(id: id, title: title, tip: tip ?? title, look: .colour(Theme.qmkColour(title) ?? .gray), palette: palette))
        }
        colourNames.forEach { add($0, tip: nil) }
        let mine = "a colour of your own, picked with +"
        CustomLedColours.all.forEach { add("hs:\($0[0]),\($0[1])", tip: mine, palette: $0) }
        let targets = openLeds
        if led < targets.count, let hs = colourChoice(ledValue(targets[led]))?.hueSat {
            add(colourHex(hue: hs[0], sat: hs[1]), tip: mine)
        }
        return list
    }

    /// What the search lists for a row: the app's menu shortcuts, then the pedal's mouse and modifier keys or the
    /// keyboard's own keycodes, then every QMK keycode.
    func editorCandidates(cell: Int) -> [KeycodeCandidate] {
        let indices = openRows
        guard cell < indices.count else { return [] }
        let app = match.first { $0["name"] != nil }?["name"] ?? (match.contains { $0["domain"] != nil } ? "Chrome" : "The app")
        var list = shortcuts.map {
            KeycodeCandidate(keycode: $0.keystroke.keycode, title: $0.title, detail: "\($0.keystroke.display)    \($0.menu) menu",
                             group: "\(app)'s menus")
        }
        if rows[indices[cell]].slot.pedal {
            list += pedalKeycodes.map { KeycodeCandidate(keycode: $0.1, title: $0.0, detail: $0.1, group: "Mouse and modifiers") }
        } else {
            CustomKeycodeStore.shared.reloadIfChanged()
            list += CustomKeycodeStore.shared.candidates()
            list += custom.keys.sorted().filter { CustomKeycodeStore.shared.keycode($0) == nil }
                .map { KeycodeCandidate(keycode: $0, title: $0, detail: "the keyboard's own", group: "The keyboard's own") }
        }
        list += qmkKeycodeSections.flatMap { section in
            section.entries.map { KeycodeCandidate(keycode: $0.keycode, title: $0.keycode, detail: $0.description, group: "QMK keycodes") }
        }
        return list
    }

    func editorCheck(_ text: String, cell: Int) -> String? {
        let indices = openRows
        let pedal = cell < indices.count && rows[indices[cell]].slot.pedal
        // the Keycodes tab's single keycodes count as the keyboard's (the host numbers them the same way)
        let custom = pedal ? [:] : self.custom.merging(CustomKeycodeStore.shared.numbers(custom: self.custom)) { mine, _ in mine }
        if text.isEmpty { return "Type a keycode." }
        do { _ = try keycodeValue(text, custom: custom) } catch let e as KeycodeError { return e.message } catch { return "\(error)" }
        return nil
    }

    func editorSet(_ keycode: String?, cell: Int) {
        let indices = openRows
        guard cell < indices.count else { return }
        if let keycode {
            let keycode = keycode.trimmingCharacters(in: .whitespaces)
            choose(keycode, row: indices[cell])
            // a custom keycode's default led comes with it (copied once), onto a slot with a led of its own
            if !rows[indices[cell]].slot.encoder, rows[indices[cell]].slot.led, let led = CustomKeycodeStore.shared.led(for: keycode) {
                setLedValue(led, .row(indices[cell]))
                notifyChange()
            }
        } else {
            rows[indices[cell]].selection = nil
            notifyChange()
        }
        setStatus("")
    }

    func editorRecorded(_ keystroke: Keystroke, cell: Int) {
        let indices = openRows
        guard cell < indices.count else { return }
        rows[indices[cell]].recorded = keystroke
        rows[indices[cell]].selection = keystroke.keycode
        setStatus("Recorded \(keystroke.display) as \(keystroke.keycode).")
        notifyChange()
    }

    func editorSetLed(_ id: String, led: Int) {
        let targets = openLeds
        guard led < targets.count else { return }
        let now = ledValue(targets[led])
        if id.isEmpty { return setLedValue(nil, targets[led]) }
        if let hs = Self.customHueSat(id) { return setLedValue(hs, targets[led]) }
        if id.hasPrefix("#") {
            // a colour of its own: the one it has, or one typed as hex
            if Self.swatchId(now) == id { return }
            return setLedValue(hueSat(hex: id).map { [$0.hue, $0.sat] }, targets[led])
        }
        setLedValue(id, targets[led])
    }

    func editorLedStart(led: Int) -> (hue: Int, sat: Int) {
        let targets = openLeds
        guard led < targets.count, let choice = colourChoice(ledValue(targets[led])) else { return (0, 255) }
        if let hs = choice.hueSat { return (hs[0], hs[1]) }
        guard let c = Theme.qmkColour(choice.title) else { return (0, 255) }
        let rgb = c.usingColorSpace(.sRGB) ?? c
        return (Int((rgb.hueComponent * 255).rounded()) % 255, Int((rgb.saturationComponent * 255).rounded()))
    }

    func editorSetLedCustom(hue: Int, sat: Int, led: Int) {
        let targets = openLeds
        guard led < targets.count else { return }
        setLedValue([hue, sat], targets[led])
    }

    /// The open slot's own settings, each as the key it's kept under: what Reset empties.
    private var openSlotSets: Bool {
        guard let slot = openSlotName else { return false }
        return openRows.contains { rows[$0].selection != nil || rows[$0].led != nil }
            || stillLeds[slot] != nil || slotAnims[slot] != nil || slotTurns[slot] != nil
            || [slot, "\(slot).ccw", "\(slot).cw"].contains { slotHaptics[$0] != nil }
            || ringNames[slot].map { !$0.stringValue.isEmpty } == true
    }

    /// Reset: the slot as a profile just added has it, nothing set (Revert, at the bottom of the tab, goes back to the
    /// saved version instead).
    func editorReset() {
        guard let slot = openSlotName else { return }
        for i in openRows {
            rows[i].selection = nil
            rows[i].recorded = nil
            rows[i].led = nil
        }
        stillLeds[slot] = nil
        slotAnims[slot] = nil
        slotTurns[slot] = nil
        for key in [slot, "\(slot).ccw", "\(slot).cw"] { slotHaptics[key] = nil }
        ringNames[slot]?.stringValue = ""
        setStatus("")
        notifyChange()
    }

    // a key or dpad direction animates (R3), an encoder's still colour (R4) and a pedal (R6); the wing panel not yet
    private var openAnimSlot: String? {
        guard let name = openSlotName, let slot = editorSlots.first(where: { $0.name == name }),
              !slot.panel, slot.led || slot.encoder else { return nil }
        return name
    }

    private var openIsEncoder: Bool { openSlotName.flatMap { n in editorSlots.first { $0.name == n } }?.encoder == true }

    func editorAnim(led: Int) -> KeyEditorAnim? {
        guard let name = openAnimSlot else { return nil }
        let presets = animationPresets()
        var anim = Self.editorAnim(LedAnims.resolve(slotAnims[name] ?? LedAnims.none, presets: presets), presets: presets)
        if openIsEncoder { anim.turn = slotTurns[name] ?? LedAnims.none }
        return anim
    }

    func editorSetTurn(_ turn: String) {
        guard let name = openAnimSlot, openIsEncoder else { return }
        slotTurns[name] = turn == LedAnims.none ? nil : turn
        notifyChange()
        slotEditor.reload()
    }

    func editorSetAnim(preset: String?, tuning: [String: Any], led: Int) {
        guard let name = openAnimSlot else { return }
        slotAnims[name] = preset.map { LedAnims.cell(preset: $0, tuning: tuning, presets: animationPresets()) }
        notifyChange()
        slotEditor.reload()
    }
}
