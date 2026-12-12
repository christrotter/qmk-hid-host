import AppKit

// The editor pane of the App Profiles window: one profile's name, label, colour, shortcuts page and slots. Each slot's
// menu offers the app's own menu-bar shortcuts (looked up live through Accessibility, or from the cache when the app
// isn't running), the keyboard's custom keycodes, any QMK keycode (docs.qmk.fm/keycodes' list, or typed), or a key
// recorded from any keyboard.

private struct Row {
    let slot: Slot
    let direction: String? // "ccw" or "cw" for an encoder, nil for a key
    let action = ThemedPopUpButton()
    let led = ThemedPopUpButton()
    let record = ThemedButton(title: "Record", target: nil, action: nil)
    var recorded: Keystroke?
    var current: String? // a keycode that isn't one of the menu's own: the profile's, or a QMK one picked or typed
    var selection: String? // the keycode chosen, nil to keep the base function
}

/// A QMK keycode picked from a row's submenu; a function (MO(layer)) opens the typing field to fill in its arguments.
private final class QMKPick: NSObject {
    let row: Int
    let keycode: String
    init(row: Int, keycode: String) { self.row = row; self.keycode = keycode }
}

/// One docs section's submenu, filled when it first opens, so rebuilding every row's menu stays quick.
private final class QMKSectionMenu: NSObject, NSMenuDelegate {
    let row: Int
    let entries: [(keycode: String, description: String)]
    weak var target: AnyObject?
    let action: Selector
    init(row: Int, entries: [(keycode: String, description: String)], target: AnyObject, action: Selector) {
        self.row = row
        self.entries = entries
        self.target = target
        self.action = action
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.items.isEmpty else { return }
        for e in entries {
            let function = e.keycode.contains("(")
            let it = NSMenuItem(title: "\(e.keycode)\(function ? "…" : "")    \(shortened(e.description))", action: action, keyEquivalent: "")
            it.target = target
            it.representedObject = QMKPick(row: row, keycode: e.keycode)
            it.toolTip = e.description
            menu.addItem(it)
        }
    }
}

private func shortened(_ text: String) -> String { text.count > 70 ? text.prefix(69) + "…" : text }

/// docs.qmk.fm/keycodes' descriptions by keycode, for the label of a keycode that came from the list or was typed.
private let qmkDescriptions: [String: String] = Dictionary(
    qmkKeycodeSections.flatMap { $0.entries.map { ($0.keycode, $0.description) } }, uniquingKeysWith: { a, _ in a })

/// The small field a QMK keycode is typed in, under a row's menu, checked as the host would read it.
private final class KeycodeEntry: NSViewController, NSTextFieldDelegate {
    let field = NSTextField()
    let message = NSTextField(wrappingLabelWithString: "")
    var check: ((String) -> String?)? // a problem with the text, or nil
    var done: ((String) -> Void)?
    weak var popover: NSPopover?

    override func loadView() {
        let hint = NSTextField(wrappingLabelWithString: "Any QMK keycode, e.g. KC_F13, MO(3), LT(2, KC_SPC), MT(MOD_LCTL, KC_ESC), OSM(MOD_LSFT).")
        hint.textColor = Theme.secondaryText
        hint.font = Theme.label
        message.textColor = Theme.problem
        message.font = Theme.label
        field.font = Theme.field
        field.delegate = self
        field.target = self
        field.action = #selector(ok)
        field.widthAnchor.constraint(equalToConstant: 320).isActive = true
        let link = ThemedButton(title: "QMK's keycode list", target: self, action: #selector(openDocs))
        link.bezelStyle = .inline
        let okButton = ThemedButton(title: "OK", target: self, action: #selector(ok))
        okButton.keyEquivalent = "\r"
        let buttons = NSStackView(views: [link, NSView(), ThemedButton(title: "Cancel", target: self, action: #selector(cancel)), okButton])
        let stack = NSStackView(views: [hint, field, message, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        for v in [hint, message, buttons] { v.widthAnchor.constraint(equalTo: field.widthAnchor).isActive = true }
        view = ThemedBackground(stack)
    }

    func controlTextDidChange(_ obj: Notification) { message.stringValue = "" }

    @objc private func ok() {
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        if let problem = check?(text) {
            message.stringValue = problem
            return
        }
        done?(text)
        popover?.close()
    }

    @objc private func cancel() { popover?.close() }

    @objc private func openDocs() {
        if let url = URL(string: "https://docs.qmk.fm/keycodes") { NSWorkspace.shared.open(url) }
    }
}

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

final class ProfileForm: NSObject, NSTextFieldDelegate, NSPopoverDelegate {
    let originalName: String
    let draft: Bool
    private(set) var match: [[String: String]]
    private let original: [String: Any]
    private let file: ProfilesFile
    private var baseline: (String, NSDictionary) = ("", [:])
    private var rows: [Row] = []
    // each encoder's own colour, its leds while it isn't turning (the turn colours are on its two rows), by slot name
    private var stillLeds: [String: NSPopUpButton] = [:]
    private var shortcuts: [MenuShortcut] = []
    private let custom: [String: Int]
    private var recordingRow: Int?
    private var keyMonitor: Any?
    private var heldModifier: Int? // a modifier pressed while recording, recorded on its own if it's let go first
    private var sectionMenus: [QMKSectionMenu] = [] // the submenus' delegates, which NSMenu doesn't keep
    private var entryPopover: NSPopover?
    private var themeObserver: NSObjectProtocol?
    private var menuObservers: [NSObjectProtocol] = []

    // the controls: the board (the whole keyboard, true to life, and the pedals under it); a click opens that control's
    // editor in a popover. Each control's popups and Record button live in listGrid, which isn't shown (it was the List
    // view until 2026-12-12): the popover borrows them and gives them back when it closes
    private let keyboardBoard = LayerBoardView()
    private let board = BoardView() // the pedals
    private lazy var boards = NSStackView(views: [keyboardBoard, board])
    /// The keyboard's bottom layer (QWERTY, from the firmware repo's layers.json): what a key does without a profile.
    var bottomLayer: BaseLayer? {
        get { keyboardBoard.below }
        set {
            keyboardBoard.below = newValue
            rebuildActionMenus() // their Keep items name it
        }
    }
    /// Rows whose action menu is built in full: a slot's, once its popover has opened. The rest hold only Keep and
    /// the current choice, so a form with every key's rows stays quick to make (each full menu lists every shortcut).
    private var fullMenus: Set<Int> = []
    private let listGrid = NSGridView(views: [])
    private var headings: [NSTextField] = []
    private var labels: [NSTextField] = [] // labels and messages in the label font, set again when the look changes
    private var slotPopover: NSPopover?
    private var popoverGrid: NSGridView?
    private var borrowed: [(cell: NSGridCell, view: NSView)] = []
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
    private let matchTitle = NSTextField(labelWithString: "For")
    private let shortcutStatus = NSTextField(wrappingLabelWithString: "")
    private let accessButton = ThemedButton(title: "Open Accessibility Settings", target: nil, action: nil)
    private let launchButton = ThemedButton(title: "Launch", target: nil, action: nil)
    let status = NSTextField(wrappingLabelWithString: "")

    init(name: String, profile: [String: Any], draft: Bool, file: ProfilesFile) {
        originalName = name
        original = profile
        self.draft = draft
        self.file = file
        match = profile["match"] as? [[String: String]] ?? []
        custom = file.customKeycodes()
        super.init()
        build()
        prefill()
        baseline = snapshot()
        lookUpShortcuts()
        themeObserver = NotificationCenter.default.addObserver(forName: Theme.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.applyTheme()
        }
        // a popup's 8-bit menu is another window, and a click in it would close a transient control popover
        for (name, behavior) in [(ThemedPopUpButton.menuWillOpen, NSPopover.Behavior.applicationDefined),
                                 (ThemedPopUpButton.menuDidClose, .transient)] {
            menuObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, let popover = self.slotPopover, let button = note.object as? NSView,
                      button.window === popover.contentViewController?.view.window else { return }
                popover.behavior = behavior
            })
        }
    }

    deinit {
        stopRecording()
        themeObserver.map(NotificationCenter.default.removeObserver)
        menuObservers.forEach(NotificationCenter.default.removeObserver)
    }

    var name: String { nameField.stringValue.trimmingCharacters(in: .whitespaces) }
    var isRecording: Bool { recordingRow != nil }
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
        let form = NSGridView(views: [])
        func formRow(_ title: String, _ views: [NSView]) {
            let label = self.label(title)
            let stack = NSStackView(views: views)
            stack.orientation = .horizontal
            form.addRow(with: [label, stack])
        }
        nameField.placeholderString = "profile name"
        nameField.delegate = self
        labelField.placeholderString = "up to 8 characters"
        labelField.delegate = self
        // the label first: it's what the keyboard's screens show (on the board above)
        formRow("Display label:", [labelField, label("Profile name:"), nameField])
        colour.addItem(withTitle: "None")
        colour.addItems(withTitles: colourNames)
        colour.target = self
        colour.action = #selector(changed)
        formRow("Layer colour:", [colour])
        urlField.placeholderString = "https://… (the app's keyboard shortcuts page, optional)"
        urlField.delegate = self
        form.column(at: 0).xPlacement = .trailing
        form.rowAlignment = .firstBaseline
        // the pane's spare height goes below the editor, not between the form's rows
        form.setContentHuggingPriority(.defaultHigh, for: .vertical)
        form.setContentHuggingPriority(.defaultHigh, for: .horizontal) // or the label column takes the pane's spare width
        listGrid.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        listGrid.setContentHuggingPriority(.defaultHigh, for: .vertical)
        listGrid.rowAlignment = .none
        listGrid.yPlacement = .center
        for field in [nameField, labelField, urlField] { field.font = Theme.field }
        nameField.widthAnchor.constraint(equalToConstant: 260).isActive = true
        labelField.widthAnchor.constraint(equalToConstant: 120).isActive = true
        urlField.widthAnchor.constraint(equalToConstant: 380).isActive = true

        let grid = listGrid
        grid.addRow(with: [bold("Control"), bold("Does"), bold("LED"), NSView()])
        for slot in editorSlots {
            if slot.pedal, !(rows.last?.slot.pedal ?? false) {
                grid.addRow(with: [bold("Foot pedals"), NSView(), NSView(), NSView()])
            }
            for direction in slot.encoder ? ["ccw", "cw"] : [nil] as [String?] {
                let row = Row(slot: slot, direction: direction)
                row.record.target = self
                row.record.action = #selector(recordPressed(_:))
                row.record.tag = rows.count
                row.action.target = self
                row.action.action = #selector(actionChanged(_:))
                row.action.tag = rows.count
                row.led.target = self
                row.led.action = #selector(changed)
                row.led.addItem(withTitle: "No change")
                row.led.addItems(withTitles: colourNames)
                row.action.widthAnchor.constraint(equalToConstant: 330).isActive = true
                let turn = direction == "ccw" ? "  ⟲" : direction == "cw" ? "  ⟳" : ""
                let title = label(slot.title + turn)
                title.toolTip = "Without a profile: \(baseText(slot))" + (direction == "ccw" ? " (counter-clockwise)" : direction == "cw" ? " (clockwise)" : "")
                if direction != nil { row.led.toolTip = Self.turnLedHelp }
                grid.addRow(with: [title, row.action, row.led, row.record])
                rows.append(row)
            }
            if slot.encoder {
                let still = ledPopup()
                still.toolTip = Self.stillLedHelp
                stillLeds[slot.name] = still
                grid.addRow(with: [label(slot.title + "  ◯"), NSView(), still, NSView()])
            }
        }

        shortcutStatus.textColor = Theme.secondaryText
        accessButton.target = self
        accessButton.action = #selector(openAccessibilitySettings)
        launchButton.target = self
        launchButton.action = #selector(launch)
        status.textColor = Theme.secondaryText
        labels += [shortcutStatus, status]

        board.state = { [weak self] slot in self?.boardState(slot) ?? BoardView.ControlState(set: false, led: nil, summary: "") }
        board.onSelect = { [weak self] slot, rect in
            guard let self else { return }
            self.openSlot(slot, at: rect, of: self.board)
        }
        keyboardBoard.slotState = { [weak self] slot in self?.boardState(slot) ?? BoardView.ControlState(set: false, led: nil, summary: "") }
        keyboardBoard.onSelect = { [weak self] slot, rect in
            guard let self else { return }
            self.openSlot(slot, at: rect, of: self.keyboardBoard)
        }
        // the keyboard's screens show the profile's label in place of the layer's name, as the keyboard does
        keyboardBoard.screenTitle = { [weak self] in
            let label = self?.labelField.stringValue.trimmingCharacters(in: .whitespaces) ?? ""
            return label.isEmpty ? "APP" : label
        }
        boards.orientation = .vertical
        boards.alignment = .centerX
        boards.spacing = 16
        keyboardBoard.translatesAutoresizingMaskIntoConstraints = false
        keyboardBoard.heightAnchor.constraint(equalTo: keyboardBoard.widthAnchor, multiplier: 1 / LayerBoardView.aspect).isActive = true
        keyboardBoard.widthAnchor.constraint(equalTo: boards.widthAnchor).isActive = true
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
        view.spacing = 12
        view.edgeInsets = NSEdgeInsets(top: Theme.paneInset, left: Theme.paneInset, bottom: 8, right: Theme.paneInset)
        for v in [form, boards, status] as [NSView] { view.addView(v, in: .top) }
        boards.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -2 * Theme.paneInset).isActive = true
        view.addView(shortcutsSection(), in: .bottom)
        view.addView(matchBar(), in: .bottom)
    }

    /// The app's shortcuts, at the bottom of the pane above For:: its shortcuts page, and how the lookup of its menu
    /// shortcuts went, with Launch and Accessibility when they'd help.
    private func shortcutsSection() -> NSView {
        let open = ThemedButton(title: "Open", target: self, action: #selector(openShortcutsPage))
        let page = NSStackView(views: [label("Shortcuts page:"), urlField, open])
        page.alignment = .firstBaseline
        let lookup = NSStackView(views: [shortcutStatus, launchButton, accessButton])
        let section = NSStackView(views: [page, lookup])
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 8
        return section
    }

    /// What the profile is for, at the bottom of the pane: set when it's made and seldom changed after.
    private func matchBar() -> NSView {
        let change = ThemedButton(title: "Change…", target: self, action: #selector(changeMatch))
        change.toolTip = "Pick the app (and Chrome tab) this profile is for, with the crosshair"
        matchTitle.font = Theme.sectionHeading
        labels.append(matchLabel)
        matchLabel.lineBreakMode = .byTruncatingMiddle
        matchLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let line = NSBox()
        line.boxType = .separator
        let row = NSStackView(views: [matchTitle, matchLabel, change])
        row.alignment = .firstBaseline
        let bar = NSStackView(views: [line, row])
        bar.orientation = .vertical
        bar.alignment = .leading
        bar.spacing = 8
        line.widthAnchor.constraint(equalTo: bar.widthAnchor).isActive = true
        applyMatchColours()
        return bar
    }

    private func applyMatchColours() {
        matchTitle.textColor = Theme.secondaryText
        matchLabel.textColor = Theme.secondaryText
    }

    // firmware 5.9.0: an encoder lights its top or bottom leds in the turn's colour for a moment after each step, and
    // shows its own colour the rest of the time; "No change" keeps the keyboard's colours from its config.h
    private static let turnLedHelp = "The encoder's leds on the side it's turning towards, for a moment after each step this way"
    private static let stillLedHelp = "The encoder's leds while it isn't turning"

    private func ledPopup() -> NSPopUpButton {
        let popup = ThemedPopUpButton()
        popup.target = self
        popup.action = #selector(changed)
        popup.addItem(withTitle: "No change")
        popup.addItems(withTitles: colourNames)
        return popup
    }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = Theme.label
        labels.append(field)
        return field
    }

    private func bold(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = Theme.heading
        headings.append(field)
        return field
    }

    /// Fonts and colours that don't follow the look by themselves.
    private func applyTheme() {
        headings.forEach { $0.font = Theme.heading }
        labels.forEach { $0.font = Theme.label }
        for field in [nameField, labelField, urlField] { field.font = Theme.field }
        matchTitle.font = Theme.sectionHeading
        applyMatchColours()
        shortcutStatus.textColor = Theme.secondaryText
        status.textColor = Theme.secondaryText
        board.needsDisplay = true
        keyboardBoard.needsDisplay = true
    }

    /// Tells the window, and redraws the board, whenever the profile changes.
    private func notifyChange() {
        board.needsDisplay = true
        keyboardBoard.needsDisplay = true
        onChange?()
    }

    // MARK: board

    /// What the board shows for a control: set if any of its actions is (an encoder has two), its LED colour, and what
    /// each action does, for the tooltip.
    private func boardState(_ slot: String) -> BoardView.ControlState {
        let slotRows = rows.filter { $0.slot.name == slot }
        // a key shows its led; an encoder its own colour, the one it has while still
        let ledPopup = stillLeds[slot] ?? slotRows.first { !$0.slot.encoder }?.led
        let led = ledPopup.flatMap { $0.indexOfSelectedItem > 0 ? Theme.qmkColour($0.titleOfSelectedItem) : nil }
        let set = slotRows.contains { $0.selection != nil }
        var summary = !set && !slotRows.contains(where: { $0.led.indexOfSelectedItem > 0 })
            ? ["Without a profile: \(slotRows.first.map { baseText($0.slot) } ?? "")"] : slotRows.map { row in
            (row.direction == "ccw" ? "⟲ " : row.direction == "cw" ? "⟳ " : "") + (row.action.titleOfSelectedItem ?? "")
                + (row.slot.led && row.led.indexOfSelectedItem > 0 ? " (\(row.led.titleOfSelectedItem ?? ""))" : "")
        }
        if let still = stillLeds[slot], still.indexOfSelectedItem > 0 { summary.append("◯ \(still.titleOfSelectedItem ?? "")") }
        // a ring is labelled with its name; what its turns do is in the tooltip
        if let field = ringNames[slot] {
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { summary.insert("Named \"\(name)\" on the board", at: 0) }
            return BoardView.ControlState(set: set, led: led, summary: summary.joined(separator: "\n"),
                                          label: name.isEmpty ? Self.ringDefault : name, named: !name.isEmpty)
        }
        // the board's label: what the profile has it do (an encoder's two turns), or what it does without a profile
        let label = !set ? slotRows.first.map { baseLabel($0.slot) } ?? ""
            : slotRows.map { row in
                (row.direction == "ccw" ? "⟲ " : row.direction == "cw" ? "⟳ " : "") + (row.selection.map(shortLabel) ?? "–")
            }.joined(separator: "  ")
        return BoardView.ControlState(set: set, led: led, summary: summary.joined(separator: "\n"), label: label)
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

    /// The control's editor, in a popover by the control: its own rows' popups and Record buttons, borrowed from the list.
    private func openSlot(_ slot: String, at rect: NSRect, of anchor: NSView) {
        closeSlotEditor()
        let indices = rows.indices.filter { rows[$0].slot.name == slot }
        guard let first = indices.first else { return }
        for i in indices where !fullMenus.contains(i) {
            fullMenus.insert(i)
            buildMenu(i)
        }
        let grid = NSGridView(views: [])
        for i in indices {
            let row = rows[i]
            var views: [NSView] = []
            if let direction = row.direction {
                views.append(popoverLabel(direction == "ccw" ? "⟲  counter-clockwise" : "⟳  clockwise"))
            }
            // a colour only where the firmware shows one (not the paddles or a dpad's press)
            for v in [row.action, row.slot.led ? row.led : nil, row.record] as [NSView?] {
                views.append(v.map(borrow) ?? NSView())
            }
            grid.addRow(with: views)
        }
        if let still = stillLeds[slot] {
            grid.addRow(with: [popoverLabel("◯  still"), NSView(), borrow(still)])
        }
        if let name = ringNames[slot] {
            grid.addRow(with: [popoverLabel("Name on the board"), name])
            grid.cell(for: name)?.row?.mergeCells(in: NSRange(location: 1, length: max(1, grid.numberOfColumns - 1)))
        }
        let title = NSTextField(labelWithString: rows[first].slot.title)
        title.font = Theme.heading
        let base = popoverLabel("Without a profile: \(baseText(rows[first].slot))")
        base.textColor = Theme.secondaryText
        var views: [NSView] = [title, base]
        if let warning = layerKeyWarning(rows[first].slot) {
            let field = NSTextField(wrappingLabelWithString: warning)
            field.font = Theme.label
            field.textColor = Theme.problem
            field.preferredMaxLayoutWidth = 420
            views.append(field)
        }
        let stack = NSStackView(views: views + [grid])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        let controller = NSViewController()
        controller.view = ThemedBackground(stack)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        popover.delegate = self
        slotPopover = popover
        popoverGrid = grid
        board.openSlot = slot
        keyboardBoard.openSlot = slot
        popover.show(relativeTo: rect, of: anchor, preferredEdge: .maxY)
    }

    private func popoverLabel(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = Theme.label
        return field
    }

    /// Takes a control out of its list cell for the popover; returnBorrowed puts it back.
    private func borrow(_ view: NSView) -> NSView {
        if let cell = listGrid.cell(for: view) {
            borrowed.append((cell, view))
            cell.contentView = nil
        }
        return view
    }

    /// Closes the control's editor, if one is open, and puts its controls back in the list.
    func closeSlotEditor() {
        guard let popover = slotPopover else { return }
        slotPopover = nil
        popover.close()
        returnBorrowed()
    }

    func popoverDidClose(_ notification: Notification) {
        guard notification.object as? NSPopover === slotPopover else { return }
        slotPopover = nil
        returnBorrowed()
    }

    private func returnBorrowed() {
        if let index = recordingRow, borrowed.contains(where: { $0.view === rows[index].record }) {
            stopRecording()
            status.stringValue = ""
        }
        for (cell, view) in borrowed {
            popoverGrid?.cell(for: view)?.contentView = nil
            cell.contentView = view
        }
        borrowed = []
        popoverGrid = nil
        board.openSlot = nil
        keyboardBoard.openSlot = nil
    }

    private func updateMatchLabel() {
        let parts = match.compactMap { $0["bundleId"] ?? $0["name"] ?? $0["domain"] }
        matchLabel.stringValue = parts.isEmpty ? "nothing yet: use Change… to pick an app" : parts.joined(separator: ", ")
    }

    /// Fills each row's menu, keeping its selection.
    private func rebuildActionMenus() {
        sectionMenus = []
        for i in rows.indices { buildMenu(i) }
    }

    /// A row's action menu: in full once its slot's popover has opened (fullMenus), else only Keep and its choice.
    private func buildMenu(_ i: Int) {
        do {
            let row = rows[i]
            let full = fullMenus.contains(i)
            let menu = NSMenu()
            menu.autoenablesItems = false
            func item(_ title: String, _ keycode: String?, indent: Bool = false) {
                if !full && (keycode == nil || keycode != row.selection) { return }
                let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                it.representedObject = keycode
                it.indentationLevel = indent ? 1 : 0
                menu.addItem(it)
            }
            func header(_ title: String) {
                guard full else { return }
                menu.addItem(.separator())
                let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                it.isEnabled = false
                menu.addItem(it)
            }
            let keep = NSMenuItem(title: "Keep: \(baseText(row.slot))", action: nil, keyEquivalent: "")
            menu.addItem(keep)
            if let recorded = row.recorded { item("Recorded: \(recorded.display)", recorded.keycode) }
            if let current = row.current, row.recorded?.keycode != current,
               !shortcuts.contains(where: { $0.keystroke.keycode == current }),
               !(row.slot.pedal ? pedalKeycodes.contains(where: { $0.1 == current }) : custom[current] != nil) {
                item("Keycode: \(current)" + (qmkDescriptions[current].map { "    \(shortened($0))" } ?? ""), current)
            }
            var lastMenu = ""
            for s in shortcuts {
                if s.menu != lastMenu {
                    header(s.menu)
                    lastMenu = s.menu
                }
                item("\(s.title)    \(s.keystroke.display)", s.keystroke.keycode, indent: true)
            }
            if row.slot.pedal {
                header("Mouse and modifiers")
                pedalKeycodes.forEach { item("\($0.0)    \($0.1)", $0.1, indent: true) }
            } else if !custom.isEmpty {
                header("Keyboard")
                custom.keys.sorted().forEach { item($0, $0, indent: true) }
            }
            guard full else {
                row.action.menu = menu
                select(row.action, row.selection)
                return
            }
            menu.addItem(.separator())
            let qmk = NSMenuItem(title: "QMK keycodes", action: nil, keyEquivalent: "")
            qmk.submenu = NSMenu()
            for section in qmkKeycodeSections {
                let sub = NSMenuItem(title: section.title, action: nil, keyEquivalent: "")
                let delegate = QMKSectionMenu(row: i, entries: section.entries, target: self, action: #selector(pickQMK(_:)))
                sectionMenus.append(delegate)
                sub.submenu = NSMenu()
                sub.submenu?.delegate = delegate
                qmk.submenu?.addItem(sub)
            }
            menu.addItem(qmk)
            let type = NSMenuItem(title: "Type a keycode…", action: #selector(typeKeycode(_:)), keyEquivalent: "")
            type.target = self
            type.tag = i
            menu.addItem(type)
            row.action.menu = menu
            select(row.action, row.selection)
        }
    }

    /// Makes a keycode the row's choice, adding it to the menu if it isn't one of the menu's own.
    private func choose(_ keycode: String, row index: Int) {
        rows[index].current = keycode
        rows[index].selection = keycode
        rebuildActionMenus()
        notifyChange()
    }

    private func select(_ popup: NSPopUpButton, _ keycode: String?) {
        let index = popup.itemArray.firstIndex { ($0.representedObject as? String) == keycode && $0.isEnabled } ?? 0
        popup.selectItem(at: index)
    }

    private func prefill() {
        nameField.stringValue = originalName
        labelField.stringValue = original["label"] as? String ?? ""
        if let c = original["colour"] as? String, colourNames.contains(c.uppercased()) {
            colour.selectItem(withTitle: c.uppercased())
        }
        urlField.stringValue = original["shortcutsUrl"] as? String ?? ""
        updateMatchLabel()
        let slots = original["slots"] as? [String: [String: Any]] ?? [:]
        for i in rows.indices {
            let spec = slots[rows[i].slot.name] ?? [:]
            rows[i].current = spec[rows[i].direction ?? "keycode"] as? String
            rows[i].selection = rows[i].current
            let ledKey = rows[i].direction.map { $0 + "Led" } ?? "led"
            if let led = spec[ledKey] as? String, colourNames.contains(led.uppercased()) {
                rows[i].led.selectItem(withTitle: led.uppercased())
            }
        }
        for (name, popup) in stillLeds {
            if let led = slots[name]?["led"] as? String, colourNames.contains(led.uppercased()) {
                popup.selectItem(withTitle: led.uppercased())
            }
        }
        for (name, field) in ringNames { field.stringValue = slots[name]?["label"] as? String ?? "" }
        rebuildActionMenus()
    }

    /// The profile as the form has it, starting from the original so fields this editor doesn't know are kept.
    func profile() -> [String: Any] {
        var profile = original
        profile["match"] = match
        let label = labelField.stringValue.trimmingCharacters(in: .whitespaces)
        profile["label"] = label.isEmpty ? nil : label
        profile["colour"] = colour.indexOfSelectedItem <= 0 ? nil : colour.titleOfSelectedItem
        let url = urlField.stringValue.trimmingCharacters(in: .whitespaces)
        profile["shortcutsUrl"] = url.isEmpty ? nil : url
        var slots = original["slots"] as? [String: [String: Any]] ?? [:]
        for slot in editorSlots { slots.removeValue(forKey: slot.name) } // slots the editor doesn't show are kept
        for row in rows {
            var spec = slots[row.slot.name] ?? [:]
            spec[row.direction ?? "keycode"] = row.selection
            if row.led.indexOfSelectedItem > 0 { spec[row.direction.map { $0 + "Led" } ?? "led"] = row.led.titleOfSelectedItem }
            if !spec.isEmpty { slots[row.slot.name] = spec }
        }
        for (name, popup) in stillLeds where popup.indexOfSelectedItem > 0 {
            var spec = slots[name] ?? [:]
            spec["led"] = popup.titleOfSelectedItem
            slots[name] = spec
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
            rebuildActionMenus()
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
            rebuildActionMenus()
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
                self.rebuildActionMenus()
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
            status.stringValue = "Can't find the app to launch."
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

    @objc private func changed() { notifyChange() }

    @objc private func actionChanged(_ sender: NSPopUpButton) {
        rows[sender.tag].selection = sender.selectedItem?.representedObject as? String
        notifyChange()
    }

    @objc private func pickQMK(_ sender: NSMenuItem) {
        guard let pick = sender.representedObject as? QMKPick else { return }
        if pick.keycode.contains("(") {
            showKeycodeEntry(row: pick.row, text: pick.keycode)
        } else {
            choose(pick.keycode, row: pick.row)
            status.stringValue = ""
        }
    }

    @objc private func typeKeycode(_ sender: NSMenuItem) {
        let index = sender.tag
        select(rows[index].action, rows[index].selection) // the menu shows this item until something's chosen
        showKeycodeEntry(row: index, text: rows[index].selection ?? "")
    }

    private func showKeycodeEntry(row index: Int, text: String) {
        entryPopover?.close()
        let entry = KeycodeEntry()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = entry
        entry.popover = popover
        _ = entry.view
        entry.field.stringValue = text
        let custom = rows[index].slot.pedal ? [:] : self.custom
        entry.check = { text in
            if text.isEmpty { return "Type a keycode." }
            do { _ = try keycodeValue(text, custom: custom) } catch let e as KeycodeError { return e.message } catch { return "\(error)" }
            return nil
        }
        entry.done = { [weak self] text in
            self?.choose(text, row: index)
            self?.status.stringValue = ""
        }
        entryPopover = popover
        popover.show(relativeTo: rows[index].action.bounds, of: rows[index].action, preferredEdge: .maxY)
        popover.contentViewController?.view.window?.makeFirstResponder(entry.field)
        // a function's placeholder arguments (MO(layer)) are selected, ready to type over
        if let open = text.firstIndex(of: "("), text.hasSuffix(")") {
            let start = text.distance(from: text.startIndex, to: open) + 1
            entry.field.currentEditor()?.selectedRange = NSRange(location: start, length: text.count - start - 1)
        }
    }
    func controlTextDidChange(_ obj: Notification) { notifyChange() }

    @objc private func changeMatch() { onChangeMatch?() }

    @objc private func openShortcutsPage() {
        let text = urlField.stringValue.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: text), url.scheme?.hasPrefix("http") == true else {
            status.stringValue = "The shortcuts page needs a full http(s) address."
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

    @objc private func recordPressed(_ sender: NSButton) {
        stopRecording()
        recordingRow = sender.tag
        sender.title = "Press keys…"
        status.stringValue = "Press the shortcut on any keyboard, or a modifier on its own to hold it; Esc cancels."
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, let index = self.recordingRow else { return event }
            if event.type == .flagsChanged {
                // a modifier let go with nothing pressed while it was down is recorded on its own (Hold ⌘)
                let code = Int(event.keyCode)
                if modifierIsDown(virtualKey: code, flags: event.modifierFlags) {
                    self.heldModifier = code
                } else if self.heldModifier == code, let k = modifierKeystroke(virtualKey: code) {
                    self.finishRecording(k, row: index)
                }
                return nil
            }
            self.heldModifier = nil
            let mods = Modifiers(event.modifierFlags)
            if event.keyCode == 53 && mods.isEmpty { // Esc
                self.stopRecording()
                self.status.stringValue = ""
                return nil
            }
            guard let k = keystroke(virtualKey: Int(event.keyCode), modifiers: mods) else {
                self.status.stringValue = "That key can't be used here; try another."
                return nil
            }
            self.finishRecording(k, row: index)
            return nil
        }
    }

    private func finishRecording(_ k: Keystroke, row index: Int) {
        rows[index].recorded = k
        rows[index].selection = k.keycode
        stopRecording()
        rebuildActionMenus()
        status.stringValue = "Recorded \(k.display) as \(k.keycode)."
        notifyChange()
    }

    func stopRecording() {
        if let monitor = keyMonitor { NSEvent.removeMonitor(monitor) }
        keyMonitor = nil
        heldModifier = nil
        if let index = recordingRow { rows[index].record.title = "Record" }
        recordingRow = nil
    }
}
