import AppKit

// The Keycodes tab (the firmware's custom-keycodes.md), laid out as the user's sketch (layout A, 2026-12-18): a create
// area at the top (the kind, the modifiers as toggles that light when on, the keycode, and the result under them), and
// under it every custom keycode, searchable, a click opening the same form in a popover to edit one. The keycodes are
// layers.json's (CustomKeycodeStore); each save writes that section of the file straight away, undoably.

/// The result: what the keycode does in words, big, with its QMK expression under it and its default led as a bar.
final class KeycodeResultView: NSView {
    var words = "" { didSet { needsDisplay = true } }
    var expression = "" { didSet { needsDisplay = true } }
    var led: NSColor? { didSet { needsDisplay = true } }
    var tall: CGFloat = 96
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: tall) }

    override func draw(_ dirtyRect: NSRect) {
        let pixel = Theme.isPixel
        let box = bounds.insetBy(dx: 1, dy: 1)
        let shape = NSBezierPath(roundedRect: box, xRadius: pixel ? 0 : 10, yRadius: pixel ? 0 : 10)
        Theme.panelBackground.setFill()
        shape.fill()
        shape.lineWidth = pixel ? 2 : 1
        (pixel ? Theme.text : Theme.line).setStroke()
        shape.stroke()
        var inset: CGFloat = 20
        if let led {
            led.setFill()
            let bar = NSRect(x: box.minX + 14, y: box.minY + 14, width: 8, height: box.height - 28)
            NSBezierPath(roundedRect: bar, xRadius: pixel ? 0 : 3, yRadius: pixel ? 0 : 3).fill()
            inset = 38
        }
        let big = pixel ? NSFont(name: "VT323", size: tall > 90 ? 40 : 30) ?? Theme.heading
            : NSFont.systemFont(ofSize: tall > 90 ? 28 : 21, weight: .semibold)
        let small = pixel ? Theme.label : NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let top = NSAttributedString(string: words, attributes: [.font: big, .foregroundColor: Theme.text, .paragraphStyle: style])
        let under = NSAttributedString(string: expression, attributes: [.font: small, .foregroundColor: Theme.secondaryText, .paragraphStyle: style])
        let gap: CGFloat = 4, total = top.size().height + gap + under.size().height
        let y = box.midY - total / 2, width = box.width - inset - 14
        under.draw(in: NSRect(x: box.minX + inset, y: y, width: width, height: under.size().height))
        top.draw(in: NSRect(x: box.minX + inset, y: y + under.size().height + gap, width: width, height: top.size().height))
    }
}

/// A small colour block for a list row; dotted when the keycode has no default led.
final class LedBlock: NSView {
    var colour: NSColor? { didSet { needsDisplay = true } }
    override var intrinsicContentSize: NSSize { NSSize(width: 18, height: 18) }
    override func draw(_ dirtyRect: NSRect) {
        let pixel = Theme.isPixel
        let r = bounds.insetBy(dx: 1, dy: 1)
        let shape = NSBezierPath(roundedRect: r, xRadius: pixel ? 0 : 4, yRadius: pixel ? 0 : 4)
        if let colour {
            colour.setFill()
            shape.fill()
        } else {
            shape.lineWidth = 1.5
            shape.setLineDash([2.5, 2], count: 2, phase: 0)
            Theme.faintText.setStroke()
            shape.stroke()
        }
    }
}

/// One keycode's form: the create area (`.create`), or a keycode's popover (`.edit`).
final class KeycodeForm: NSView {
    enum Mode { case create, edit }
    let mode: Mode
    private let store: CustomKeycodeStore
    /// Saves an entry under a name; a problem to show, or nil once saved.
    var onSave: (String, [String: Any]) -> String? = { _, _ in nil }
    var onDelete: (String) -> String? = { _ in nil }
    /// Deletes it and takes it off the keys and profile slots that have it (offered by offerDeleteEverywhere).
    var onDeleteEverywhere: (String) -> String? = { _ in nil }
    var onCancel: () -> Void = {}

    private var name = ""
    private var kind: KeycodeKind = .combo
    private var loadedKind: KeycodeKind? // an existing keycode's kind, as it was
    private var mods: [String] = [] // the modifiers that are on, in the order they were turned on (left-hand ids)
    private var rightHand = false
    private var led: Any?
    private var extras: [String: Any] = [:] // fields this form doesn't edit, kept as they were
    /// A macro's steps as the form has them: a step kind (`macroStepKinds`) and its text, keycode or ms as typed.
    private var steps: [(kind: String, value: String)] = []

    private let nameField = NSTextField()
    private let detailField = NSTextField()
    private let keyField = NSTextField()
    private let holdField = NSTextField()
    private let doubleField = NSTextField()
    private let thenHoldField = NSTextField()
    private let termField = NSTextField()
    private let modePopup = ThemedPopUpButton(frame: .zero, pullsDown: false)
    private var stepFields: [NSTextField] = []
    private let stepsBox = NSStackView()
    private lazy var recordButton = ThemedButton(title: "● Record", target: self, action: #selector(recordPressed))
    private var recordMonitor: Any?
    private let layerPopup = ThemedPopUpButton(frame: .zero, pullsDown: false)
    private let opPopup = ThemedPopUpButton(frame: .zero, pullsDown: false)
    private let kindPicker = ThemedSegmentedControl()
    private let kindPopup = ThemedPopUpButton(frame: .zero, pullsDown: false)
    private let rightBox = NSButton(checkboxWithTitle: "Right hand", target: nil, action: nil)
    private let result = KeycodeResultView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let fieldsRow = NSStackView()
    private let ledRow = NSStackView()
    private let titleField = NSTextField(labelWithString: "")
    private let saveButton = ThemedButton(title: "", target: nil, action: nil)
    private var factoryButton: ThemedButton?
    private var deleteButton: ThemedButton?
    private var everywhereButton: ThemedButton?
    private var modButtons: [String: ThemedButton] = [:]
    private let suggestions = KeycodeSuggestions()
    private var keyWidth: NSLayoutConstraint?
    private var tapWidth: NSLayoutConstraint?
    private var optionalLabels: [NSTextField] = []
    private var built = false

    init(mode: Mode, store: CustomKeycodeStore) {
        self.mode = mode
        self.store = store
        super.init(frame: .zero)
        suggestions.candidates = { [weak self] in self?.suggestionCandidates() ?? [] }
        suggestions.picked = { [weak self] _ in self?.update() }
        build()
        update()
    }

    required init?(coder: NSCoder) { fatalError() }

    var firstField: NSView { mode == .create ? keyField : detailField }

    // MARK: the controls

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = Theme.label
        field.textColor = Theme.text
        return field
    }

    private func heading(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: Theme.isPixel ? text.uppercased() : text)
        field.font = Theme.heading
        field.textColor = Theme.text
        return field
    }

    private func field(_ f: NSTextField, placeholder: String, width: CGFloat? = nil) {
        f.font = Theme.field
        f.placeholderString = placeholder
        f.target = self
        f.action = #selector(fieldChanged)
        f.delegate = self
        if let width { f.widthAnchor.constraint(equalToConstant: width).isActive = true }
    }

    private func modifierButton(_ m: KeycodeModifier) -> ThemedButton {
        let b = ThemedButton(title: m.shown, target: self, action: #selector(modifierPressed(_:)))
        b.setButtonType(.pushOnPushOff)
        b.identifier = NSUserInterfaceItemIdentifier(m.id)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: mode == .create ? 150 : 130).isActive = true
        if !Theme.isPixel { b.heightAnchor.constraint(equalToConstant: mode == .create ? 44 : 34).isActive = true }
        modButtons[m.id] = b
        return b
    }

    /// The System look's toggles: lit (the accent colour, white text) when on, an outlined cap when off; the 8-bit
    /// look's ThemedButton inverts by itself.
    private func style(_ b: ThemedButton, on: Bool) {
        b.state = on ? .on : .off
        guard !Theme.isPixel else { return }
        let font = NSFont.systemFont(ofSize: mode == .create ? 15 : 13, weight: on ? .semibold : .regular)
        b.isBordered = false
        b.wantsLayer = true
        b.layer?.cornerRadius = 8
        b.layer?.borderWidth = on ? 0 : 1
        b.layer?.borderColor = Theme.cgColor(Theme.line, in: b)
        b.layer?.backgroundColor = Theme.cgColor(on ? Theme.accent : Theme.panelBackground, in: b)
        b.attributedTitle = NSAttributedString(string: b.title, attributes: [.font: font, .foregroundColor: on ? NSColor.white : Theme.text])
    }

    private lazy var modGrid: NSView = {
        let m = KeycodeModifier.left
        let grid = NSGridView(views: [[modifierButton(m[0]), modifierButton(m[1])], [modifierButton(m[2]), modifierButton(m[3])]])
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        rightBox.target = self
        rightBox.action = #selector(rightPressed)
        rightBox.font = Theme.label
        rightBox.toolTip = "The right-hand modifiers (QMK can't mix the hands in one mod-tap or one-shot)"
        let stack = NSStackView(views: [grid, rightBox])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        return stack
    }()

    private lazy var keyBox: NSStackView = {
        keyField.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [keyField])
        row.spacing = 8
        row.alignment = .centerY
        return row
    }()

    private func fillLedRow() {
        ledRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        ledRow.spacing = 6
        ledRow.addArrangedSubview(label("Default led"))
        var choices: [(id: Any?, look: SwatchLook)] = [(nil, .transparent)]
        for n in ["RED", "ORANGE", "GOLD", "YELLOW", "CHARTREUSE", "GREEN", "SPRINGGREEN", "CYAN", "AZURE", "BLUE", "PURPLE", "MAGENTA", "PINK", "WHITE"] {
            choices.append((n, .colour(Theme.qmkColour(n) ?? .gray)))
        }
        for hs in CustomLedColours.all {
            choices.append((hs, .colour(NSColor(hue: CGFloat(hs[0]) / 255, saturation: CGFloat(hs[1]) / 255, brightness: 1, alpha: 1))))
        }
        // one the keycode has that isn't offered above
        if let led, !choices.contains(where: { Self.same($0.id, led) }) {
            choices.append((led, .colour(CustomKeycode(name: "", entry: ["led": led]).ledColour ?? .gray)))
        }
        func block(_ b: SwatchButton) {
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: 22).isActive = true
            b.heightAnchor.constraint(equalToConstant: 22).isActive = true
            ledRow.addArrangedSubview(b)
        }
        for c in choices {
            let b = SwatchButton(look: c.look)
            b.isChosen = Self.same(c.id, led)
            b.toolTip = c.id.map { "\($0)" } ?? "No default led: a key keeps its own"
            b.onPress = { [weak self] in
                self?.led = c.id
                self?.fillLedRow()
                self?.update()
            }
            block(b)
        }
        let plus = SwatchButton(look: nil)
        plus.toolTip = "Custom…: any colour, on a wheel or as a hex code"
        plus.onPress = { [weak self, weak plus] in
            guard let self, let plus else { return }
            self.customColour(plus)
        }
        block(plus)
    }

    private static func same(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (x as String, y as String): return x == y
        case let (x as [Int], y as [Int]): return x == y
        default: return false
        }
    }

    private func customColour(_ anchor: NSView) {
        let start = (led as? [Int]).map { ($0[0], $0[1]) } ?? (0, 255)
        let picker = ColourPicker(hue: start.0, sat: start.1)
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = picker
        picker.popover = p
        picker.done = { [weak self] h, s in
            CustomLedColours.add(hue: h, sat: s)
            self?.led = [h, s]
            self?.fillLedRow()
            self?.update()
        }
        p.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    private func build() {
        field(nameField, placeholder: "NAME", width: 200)
        field(detailField, placeholder: "What it's for (optional)", width: mode == .create ? 240 : 320)
        field(keyField, placeholder: "Keycode")
        field(holdField, placeholder: "Held: a keycode", width: 220)
        field(doubleField, placeholder: "Optional", width: 220)
        field(thenHoldField, placeholder: "Optional", width: 220)
        field(termField, placeholder: "The keyboard's", width: 120)
        modePopup.addItems(withTitles: keycodeHoldModes.map(\.title))
        modePopup.font = Theme.control
        modePopup.target = self
        modePopup.action = #selector(fieldChanged)
        modePopup.toolTip = "When a press counts as a hold. Vial: the key still down at the term. QMK permissive: also when another key "
            + "is pressed and let go while it's down. The keyboard's: its hold mode setting."
        termField.toolTip = "How long the key must be down to count as held, in ms (up to \(BehaviourLimits.termMs)); empty for the keyboard's tapping term"
        stepsBox.orientation = .vertical
        stepsBox.alignment = .leading
        stepsBox.spacing = 6
        recordButton.toolTip = "Record: each key you press (with its modifiers) is added as a Tap step; Esc or Record again stops"
        recordButton.setButtonType(.pushOnPushOff) // down while recording (update() sets it from recordMonitor)
        for p in [layerPopup, opPopup, kindPopup] {
            p.font = Theme.control
            p.target = self
        }
        layerPopup.action = #selector(fieldChanged)
        opPopup.action = #selector(fieldChanged)
        opPopup.addItems(withTitles: keycodeLayerOps.map { "\($0.op): \($0.does)" })
        kindPicker.segmentCount = KeycodeKind.creatable.count
        for (i, k) in KeycodeKind.creatable.enumerated() { kindPicker.setLabel(k.title, forSegment: i) }
        kindPicker.trackingMode = .selectOne
        kindPicker.font = Theme.control
        kindPicker.target = self
        kindPicker.action = #selector(kindPicked(_:))
        kindPopup.addItems(withTitles: KeycodeKind.creatable.map(\.title))
        kindPopup.action = #selector(kindPicked(_:))
        message.font = Theme.label
        message.textColor = Theme.secondaryText
        result.tall = mode == .create ? 110 : 76
        fieldsRow.spacing = 20
        fieldsRow.alignment = .centerY
        saveButton.title = mode == .create ? "Add Keycode" : "Save"
        saveButton.target = self
        saveButton.action = #selector(savePressed)
        saveButton.keyEquivalent = "\r"
        titleField.font = Theme.heading
        fillLedRow()

        let rows: [NSView]
        switch mode {
        case .create:
            let head = NSStackView(views: [heading("Create"), kindPicker])
            head.spacing = 16
            let foot = NSStackView(views: [label("Name"), nameField, label("Description"), detailField, ledRow, NSView(), saveButton])
            foot.spacing = 10
            rows = [head, fieldsRow, result, message, foot]
        case .edit:
            let factory = ThemedButton(title: "Reset", target: self, action: #selector(factoryPressed))
            factory.danger = .fill
            factory.toolTip = "This keycode as the template has it, before you changed it; Save to keep that"
            factoryButton = factory
            let head = NSStackView(views: [titleField, NSView(), label("Kind"), kindPopup, factory])
            head.spacing = 10
            let describe = NSStackView(views: [label("Description"), detailField])
            describe.spacing = 10
            let delete = ThemedButton(title: "Delete", target: self, action: #selector(deletePressed))
            deleteButton = delete
            let everywhere = ThemedButton(title: "Take Off and Delete", target: self, action: #selector(deleteEverywherePressed))
            everywhere.isHidden = true
            everywhereButton = everywhere
            let cancel = ThemedButton(title: "Cancel", target: self, action: #selector(cancelPressed))
            cancel.keyEquivalent = "\u{1b}"
            let buttons = NSStackView(views: [delete, everywhere, NSView(), cancel, saveButton])
            buttons.spacing = 8
            rows = [head, fieldsRow, result, message, describe, ledRow, buttons]
        }
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = mode == .create ? 14 : 12
        for v in rows { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        built = true
        layoutFields()
    }

    /// The kind's own fields, in the row under the kind.
    private func layoutFields() {
        guard built else { return }
        fieldsRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        suggestions.hide()
        var views: [NSView]
        switch kind {
        case .combo:
            keyField.placeholderString = "Keycode"
            views = [modGrid, keyBox]
        case .modTap:
            keyField.placeholderString = "Tapped: a keycode"
            views = [modGrid, column([keyBox, labelled("Hold mode", modePopup)])]
        case .oneShot:
            let note = label("The next key pressed gets these modifiers.")
            note.textColor = Theme.secondaryText
            views = [modGrid, note]
        case .layerTap:
            keyField.placeholderString = "Tapped: a keycode"
            views = [labelled("Held", layerPopup), column([keyBox, labelled("Hold mode", modePopup)])]
        case .layer:
            views = [labelled("Layer", layerPopup), labelled("Key", opPopup)]
        case .alias:
            keyField.placeholderString = "Any QMK keycode"
            views = [keyBox]
        case .text:
            keyField.placeholderString = "Text to type"
            views = [keyBox]
        case .macro:
            fillSteps()
            let add = ThemedButton(title: "Add Step", target: self, action: #selector(addStepPressed))
            let buttons = NSStackView(views: [add, recordButton])
            buttons.spacing = 8
            views = [column([stepsBox, buttons])]
        case .tapHold:
            // what it does tapped or held first; the rest open once it has one of those (update), so the order to fill
            // it in is the order on the screen
            keyField.placeholderString = "A keycode"
            holdField.placeholderString = "A keycode"
            let (tl, hl, dl, thl) = (label("Tapped"), label("Held"), label("Double tapped"), label("Tapped, then held"))
            let first = NSStackView(views: [labelled(tl, keyField), labelled(hl, holdField)])
            first.spacing = 20
            let then = label("Optional, once it does something tapped or held:")
            let more = NSStackView(views: [labelled(dl, doubleField), labelled(thl, thenHoldField)])
            more.spacing = 20
            let (termL, ms, modeL) = (label("Term"), label("ms"), label("Hold mode"))
            let timing = NSStackView(views: [termL, termField, ms, modeL, modePopup])
            timing.spacing = 8
            timing.setCustomSpacing(28, after: ms)
            optionalLabels = [then, dl, thl, termL, ms, modeL]
            views = [column([first, then, more, timing])]
            // the columns' labels one width, once they're in one view
            tl.widthAnchor.constraint(equalTo: dl.widthAnchor).isActive = true
            hl.widthAnchor.constraint(equalTo: thl.widthAnchor).isActive = true
        case .action, .qmk:
            views = []
        }
        // a tap / hold's tap is one of its four small fields; every other kind's keycode is the big one, in keyBox
        keyField.font = kind == .tapHold ? Theme.field
            : Theme.isPixel ? NSFont(name: "VT323", size: mode == .create ? 40 : 28) : .systemFont(ofSize: mode == .create ? 30 : 20, weight: .medium)
        tapWidth?.isActive = false
        if kind == .tapHold {
            tapWidth = keyField.widthAnchor.constraint(equalToConstant: 220)
            tapWidth?.isActive = true
        } else if keyField.superview !== keyBox {
            keyBox.addArrangedSubview(keyField)
        }
        views.forEach(fieldsRow.addArrangedSubview)
        fieldsRow.isHidden = views.isEmpty
        keyWidth?.isActive = false
        if views.contains(where: { $0 === keyBox }) {
            keyWidth = keyBox.widthAnchor.constraint(greaterThanOrEqualToConstant: mode == .create ? 420 : 300)
            keyWidth?.isActive = true
        }
        let selected = layerPopup.titleOfSelectedItem
        layerPopup.removeAllItems()
        layerPopup.addItems(withTitles: store.layerNames.filter { $0 != "_APP" })
        if let selected { layerPopup.selectItem(withTitle: selected) }
    }

    private func labelled(_ title: String, _ control: NSView) -> NSView { labelled(label(title), control) }

    private func labelled(_ title: NSTextField, _ control: NSView) -> NSView {
        let row = NSStackView(views: [title, control])
        row.spacing = 8
        return row
    }

    private func column(_ views: [NSView]) -> NSView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        // the keycode's field fills the row's width (Mod-tap, Layer-tap), else nothing says how wide it is
        if views.contains(where: { $0 === keyBox }) {
            stack.setHuggingPriority(.init(1), for: .horizontal)
            keyBox.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    // MARK: a macro's steps

    /// One row per step: what it does, its text, keycode or ms, and buttons to move it up or down or remove it.
    private func fillSteps() {
        stepsBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        stepFields = []
        for (i, step) in steps.enumerated() {
            let number = label("\(i + 1).")
            number.textColor = Theme.secondaryText
            number.alignment = .right
            number.translatesAutoresizingMaskIntoConstraints = false
            number.widthAnchor.constraint(equalToConstant: 24).isActive = true
            let popup = ThemedPopUpButton(frame: .zero, pullsDown: false)
            popup.font = Theme.control
            popup.addItems(withTitles: macroStepKinds.map(\.title))
            popup.selectItem(at: macroStepKinds.firstIndex { $0.id == step.kind } ?? 0)
            popup.tag = i
            popup.target = self
            popup.action = #selector(stepKindPicked(_:))
            let f = NSTextField()
            let placeholder = ["text": "Text to type", "wait": "ms, up to \(BehaviourLimits.waitMs)"][step.kind] ?? "A keycode"
            field(f, placeholder: placeholder, width: mode == .create ? 420 : 300)
            f.stringValue = step.value
            f.tag = i
            stepFields.append(f)
            let up = ThemedButton(title: "↑", target: self, action: #selector(moveStepUp(_:)))
            let down = ThemedButton(title: "↓", target: self, action: #selector(moveStepDown(_:)))
            let remove = ThemedButton(title: "−", target: self, action: #selector(removeStep(_:)))
            for (b, tip) in [(up, "Move it up"), (down, "Move it down"), (remove, "Remove this step")] {
                b.tag = i
                b.toolTip = tip
            }
            up.isEnabled = i > 0
            down.isEnabled = i < steps.count - 1
            let row = NSStackView(views: [number, popup, f, up, down, remove])
            row.spacing = 6
            stepsBox.addArrangedSubview(row)
        }
        if steps.isEmpty {
            let none = label("No steps yet: Add Step, or Record the keys to tap.")
            none.textColor = Theme.secondaryText
            stepsBox.addArrangedSubview(none)
        }
    }

    /// Takes what's typed into the step fields.
    private func readSteps() {
        for f in stepFields where f.tag < steps.count { steps[f.tag].value = f.stringValue }
    }

    private func stepsChanged(focus: Int? = nil) {
        fillSteps()
        update()
        if let focus, focus < stepFields.count { window?.makeFirstResponder(stepFields[focus]) }
    }

    @objc private func addStepPressed() {
        readSteps()
        steps.append(("tap", ""))
        stepsChanged(focus: steps.count - 1)
    }

    @objc private func stepKindPicked(_ sender: NSPopUpButton) {
        readSteps()
        guard sender.tag < steps.count, sender.indexOfSelectedItem >= 0 else { return }
        steps[sender.tag].kind = macroStepKinds[sender.indexOfSelectedItem].id
        stepsChanged(focus: sender.tag)
    }

    @objc private func moveStepUp(_ sender: NSButton) {
        readSteps()
        let i = sender.tag
        guard i > 0, i < steps.count else { return }
        steps.swapAt(i, i - 1)
        stepsChanged()
    }

    @objc private func moveStepDown(_ sender: NSButton) {
        readSteps()
        let i = sender.tag
        guard i + 1 < steps.count else { return }
        steps.swapAt(i, i + 1)
        stepsChanged()
    }

    @objc private func removeStep(_ sender: NSButton) {
        readSteps()
        guard sender.tag < steps.count else { return }
        steps.remove(at: sender.tag)
        stepsChanged()
    }

    // Record: each key pressed, with its modifiers, becomes a Tap step (as the key editor's Record reads a key), until
    // Esc or Record again
    @objc private func recordPressed() {
        if recordMonitor != nil { return stopRecording() }
        readSteps()
        window?.makeFirstResponder(nil)
        recordMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self else { return event }
            let mods = Modifiers(event.modifierFlags)
            if event.keyCode == 53 && mods.isEmpty { // Esc
                self.stopRecording()
                return nil
            }
            if let k = keystroke(virtualKey: Int(event.keyCode), modifiers: mods) {
                self.steps.append(("tap", k.keycode))
                self.stepsChanged()
            }
            return nil
        }
        update()
    }

    private func stopRecording() {
        if let m = recordMonitor { NSEvent.removeMonitor(m) }
        recordMonitor = nil
        update()
    }

    // MARK: the values

    /// Fills the form from a keycode: an existing one in a popover, or a draft in the create area.
    func load(_ k: CustomKeycode) {
        name = k.name
        kind = k.kind ?? .combo
        loadedKind = mode == .edit ? k.kind : nil
        let ids = k.entry["mods"] as? [String] ?? []
        rightHand = ids.contains { $0.hasPrefix("r") }
        mods = ids.map { $0.hasPrefix("r") ? String($0.dropFirst()) : $0 }
        led = k.led
        let managed: Set<String> = ["kind", "mods", "key", "tap", "hold", "doubleTap", "tapThenHold", "term", "holdMode", "layer", "op",
                                    "keycode", "text", "steps", "detail", "led"]
        extras = k.entry.filter { !managed.contains($0.key) }
        nameField.stringValue = k.name
        detailField.stringValue = k.detail ?? ""
        switch kind {
        case .combo: keyField.stringValue = k.text("key")
        case .modTap, .layerTap, .tapHold: keyField.stringValue = k.text("tap")
        case .alias: keyField.stringValue = k.text("keycode")
        case .text: keyField.stringValue = k.entry["text"] as? String ?? ""
        default: keyField.stringValue = ""
        }
        holdField.stringValue = k.text("hold")
        doubleField.stringValue = k.text("doubleTap")
        thenHoldField.stringValue = k.text("tapThenHold")
        termField.stringValue = (k.entry["term"] as? Int).map(String.init) ?? ""
        modePopup.selectItem(at: keycodeHoldModes.firstIndex { $0.id == k.entry["holdMode"] as? String } ?? 0)
        steps = (k.entry["steps"] as? [[String: Any]] ?? []).compactMap { step in
            guard let (key, value) = step.first else { return nil }
            return (key, (value as? Int).map(String.init) ?? "\(value)")
        }
        if kind == .macro && steps.isEmpty { steps = [("tap", "")] }
        layoutFields()
        if !k.text("layer").isEmpty { layerPopup.selectItem(withTitle: k.text("layer")) }
        if let i = keycodeLayerOps.firstIndex(where: { $0.op == k.text("op") }) { opPopup.selectItem(at: i) }
        titleField.stringValue = mode == .edit ? (Theme.isPixel ? k.name : "Edit \(k.name)") : ""
        fillLedRow()
        update()
    }

    /// Empties the create area for the next keycode, keeping the kind.
    func clear() {
        load(CustomKeycode(name: "", entry: ["kind": kind.rawValue]))
    }

    private var modIds: [String] { mods.map { rightHand ? "r" + $0 : $0 } }

    /// The entry as layers.json will have it.
    var entry: [String: Any] {
        var e = extras
        e["kind"] = kind.rawValue
        let key = keyField.stringValue.trimmingCharacters(in: .whitespaces)
        let layer = layerPopup.titleOfSelectedItem ?? ""
        switch kind {
        case .combo: e["mods"] = modIds; e["key"] = key
        case .modTap: e["mods"] = modIds; e["tap"] = key
        case .oneShot: e["mods"] = modIds
        case .layerTap: e["layer"] = layer; e["tap"] = key
        case .layer: e["op"] = keycodeLayerOps[max(0, opPopup.indexOfSelectedItem)].op; e["layer"] = layer
        case .alias: e["keycode"] = key
        case .text: e["text"] = keyField.stringValue
        case .macro:
            e["steps"] = steps.map { step -> [String: Any] in
                switch step.kind {
                case "text": return ["text": step.value]
                case "wait": return ["wait": Int(step.value.trimmingCharacters(in: .whitespaces)) ?? -1]
                default: return [step.kind: step.value.trimmingCharacters(in: .whitespaces)]
                }
            }
        case .tapHold:
            // an action left empty isn't written (the host takes a missing one as none)
            for (f, field) in [("tap", keyField), ("hold", holdField), ("doubleTap", doubleField), ("tapThenHold", thenHoldField)] {
                let v = field.stringValue.trimmingCharacters(in: .whitespaces)
                if !v.isEmpty { e[f] = v }
            }
            let term = termField.stringValue.trimmingCharacters(in: .whitespaces)
            if !term.isEmpty { e["term"] = Int(term) ?? -1 }
        case .action, .qmk: break
        }
        if kind.hasHoldMode, let m = keycodeHoldModes[max(0, modePopup.indexOfSelectedItem)].id { e["holdMode"] = m }
        let detail = detailField.stringValue.trimmingCharacters(in: .whitespaces)
        if !detail.isEmpty { e["detail"] = detail }
        if let led { e["led"] = led }
        return e
    }

    private var currentName: String {
        mode == .create ? nameField.stringValue.trimmingCharacters(in: .whitespaces) : name
    }

    /// Why it can't be saved yet, or nil.
    private var problem: String? {
        let k = CustomKeycode(name: currentName, entry: entry)
        if mode == .create {
            if currentName.isEmpty { return "Name it to add it." }
            if let p = store.nameProblem(currentName, kind: kind) { return p }
            if store.keycode(currentName) != nil { return "\(currentName) is a keycode already: click it in the list to change it." }
        }
        if kind == .text, let p = CustomKeycode.textProblem(keyField.stringValue) { return p }
        if kind == .macro {
            if steps.isEmpty { return "Add a step: a key to tap, press or let go, text to type, or a wait." }
            for (i, step) in steps.enumerated() {
                let what = "Step \(i + 1)"
                switch step.kind {
                case "text":
                    if let p = CustomKeycode.textProblem(step.value) { return "\(what): \(p)" }
                case "wait":
                    guard let ms = Int(step.value.trimmingCharacters(in: .whitespaces)), (0...BehaviourLimits.waitMs).contains(ms) else {
                        return "\(what): a wait is a number of ms, up to \(BehaviourLimits.waitMs)."
                    }
                default:
                    if let p = actionProblem(step.value, what) { return p }
                }
            }
        }
        if kind == .tapHold {
            let actions = [("Tapped", keyField), ("Held", holdField), ("Double tapped", doubleField), ("Tapped, then held", thenHoldField)]
            if keyField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty && holdField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty {
                return "Start with what it does tapped or held: the rest open once it has one."
            }
            for (what, f) in actions where !f.stringValue.trimmingCharacters(in: .whitespaces).isEmpty {
                if let p = actionProblem(f.stringValue, what) { return p }
            }
            let term = termField.stringValue.trimmingCharacters(in: .whitespaces)
            if !term.isEmpty, Int(term).map({ !(0...BehaviourLimits.termMs).contains($0) }) ?? true {
                return "The term is a number of ms, up to \(BehaviourLimits.termMs), or empty for the keyboard's."
            }
        }
        if kind.isBehaviour, let p = store.limitProblem(currentName, entry) { return p }
        do {
            if let expr = try k.expression() { _ = try store.value(of: expr, custom: store.keyboardNumbers) }
        } catch let e as KeycodeError {
            return e.message
        } catch {
            return "\(error)"
        }
        return nil
    }

    /// Why a tap / hold's action or a macro's key step can't be used, or nil: a keycode, a custom keycode's name (a text
    /// or macro too, which the keyboard numbers), not a tap / hold, which don't nest, nor this keycode itself.
    private func actionProblem(_ text: String, _ what: String) -> String? {
        let v = text.trimmingCharacters(in: .whitespaces)
        if v.isEmpty { return "\(what): choose a keycode." }
        if v == currentName { return "\(what) can't be \(v) itself." }
        if let k = store.keycode(v), k.kind?.isBehaviour == true {
            return k.kind == .tapHold ? "\(what) is \(v), a tap / hold: they don't nest." : nil
        }
        do {
            _ = try store.value(of: v, custom: store.keyboardNumbers)
        } catch let e as KeycodeError {
            return "\(what): \(e.message)"
        } catch {
            return "\(what): \(error)"
        }
        return nil
    }

    private func update() {
        guard built else { return }
        readSteps()
        let k = CustomKeycode(name: currentName, entry: entry)
        result.words = k.words
        let expr = (try? k.expression()) ?? nil
        let shownName = currentName.isEmpty ? "NAME" : currentName
        switch kind {
        case .action: result.expression = "\(shownName): the keyboard's own"
        case .qmk: result.expression = "\(shownName): its default led"
        default: result.expression = expr.map { "\(shownName) = \($0)" } ?? (kind.isBehaviour ? "\(shownName): runs on the keyboard" : "\(shownName) = …")
        }
        result.led = k.ledColour
        for m in KeycodeModifier.left {
            if let b = modButtons[m.id] { style(b, on: mods.contains(m.id)) }
        }
        rightBox.state = rightHand ? .on : .off
        let p = problem
        let plainText = "Stored as plain text: in layers.json, on the keyboard and in the backups."
        let behaviourNote: String
        switch kind {
        case .text: behaviourNote = "The keyboard types it (firmware 5.27.0 or later). \(plainText)"
        case .macro: behaviourNote = recordMonitor != nil ? "Recording: press the keys to tap, with their modifiers; Esc stops."
            : "The keyboard plays it (firmware 5.27.0 or later), letting go of anything still pressed at the end. Its text is \(plainText.lowercased())"
        case .tapHold: behaviourNote = "The keyboard runs it (firmware 5.27.0 or later). A hold that's a modifier or a layer key is held as long as "
            + "the key is; anything else is tapped once."
        default: behaviourNote = ""
        }
        // a tap / hold's options open once it does something tapped or held
        let tapOrHold = !keyField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty || !holdField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
        for f in [doubleField, thenHoldField, termField] { f.isEnabled = kind != .tapHold || tapOrHold }
        modePopup.isEnabled = kind != .tapHold || tapOrHold
        for l in optionalLabels { l.textColor = kind != .tapHold || tapOrHold ? Theme.text : Theme.faintText }
        message.stringValue = p ?? [behaviourNote, tryIt()].filter { !$0.isEmpty }.joined(separator: "\n")
        message.textColor = p == nil ? Theme.secondaryText : Theme.problem
        // the fields whose text looks like a password: a text keycode's, or a macro's text steps
        var password: [NSTextField] = []
        if p == nil && kind == .text && CustomKeycode.looksLikePassword(keyField.stringValue) { password = [keyField] }
        if p == nil && kind == .macro {
            password = stepFields.filter { $0.tag < steps.count && steps[$0.tag].kind == "text" && CustomKeycode.looksLikePassword(steps[$0.tag].value) }
        }
        if !password.isEmpty {
            message.stringValue = "This looks like a password. It will be stored as plain text: in layers.json, on the keyboard and in the backups."
        }
        warn(password)
        recordButton.state = recordMonitor != nil ? .on : .off
        saveButton.isEnabled = p == nil
        kindPicker.selectedSegment = KeycodeKind.creatable.firstIndex(of: kind) ?? -1
        kindPopup.isEnabled = kind != .action && kind != .qmk
        if let i = KeycodeKind.creatable.firstIndex(of: kind) { kindPopup.selectItem(at: i) }
        factoryButton?.isEnabled = store.factoryEntry(name) != nil && store.isChanged(name)
        deleteButton?.isEnabled = store.keycode(name) != nil
        everywhereButton?.isHidden = true
    }

    /// How to try a tap / hold, mod-tap or layer-tap on the keyboard, from what's set: what each way of pressing it does.
    private func tryIt() -> String {
        guard kind.hasHoldMode else { return "" }
        let v = { (f: NSTextField) in f.stringValue.trimmingCharacters(in: .whitespaces) }
        let term = kind == .tapHold && !v(termField).isEmpty ? "\(v(termField)) ms" : "the keyboard's tapping term (225 ms unless it's set)"
        let held: String
        switch kind {
        case .modTap: held = mods.compactMap { KeycodeModifier.named(rightHand ? "r" + $0 : $0)?.shown }.joined(separator: " + ")
        case .layerTap: held = layerPopup.titleOfSelectedItem.map { "\($0) while it's down" } ?? ""
        default: held = v(holdField)
        }
        var ways: [String] = []
        let tap = v(keyField)
        if !tap.isEmpty { ways.append("tap it and let go within \(term): \(tap)") }
        if !held.isEmpty { ways.append("hold it past \(term): \(held)") }
        if kind == .tapHold, !v(doubleField).isEmpty { ways.append("tap it twice, the second within \(term) of the first: \(v(doubleField))") }
        if kind == .tapHold, !v(thenHoldField).isEmpty { ways.append("tap it, then press it again and hold it: \(v(thenHoldField))") }
        guard !ways.isEmpty else { return "" }
        let mode = keycodeHoldModes[max(0, modePopup.indexOfSelectedItem)].id
        let modeNote = mode == "permissive"
            ? " Permissive: holding it while you tap another key counts as held too, before the term."
            : mode == "vial" ? " Vial: only the time counts; a key pressed meanwhile waits until it's decided."
            : " Hold mode is the keyboard's setting: Vial unless it's set to permissive."
        return "Try it: " + ways.joined(separator: "; ") + "." + (held.isEmpty ? "" : modeNote)
    }

    // MARK: the password warning

    private var warnTimer: Timer?
    private var warnOn = false
    private var warned: [NSTextField] = []

    // the fields and the message line flash red and white while a text looks like a password, as Build & Flash's band
    // blinks (with Reduce Motion too: it's a warning, custom-keycodes.md)
    private func warn(_ fields: [NSTextField]) {
        for f in warned where !fields.contains(f) {
            f.drawsBackground = false
            f.textColor = Theme.text
        }
        warned = fields
        guard !fields.isEmpty else {
            warnTimer?.invalidate()
            warnTimer = nil
            message.drawsBackground = false
            return
        }
        if warnTimer == nil {
            warnTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.flash() }
            flash()
        } else {
            paint() // a field just started or stopped looking like one: the same colours as the rest, no extra blink
        }
    }

    private func flash() {
        warnOn.toggle()
        paint()
    }

    private func paint() {
        let (back, fore) = warnOn ? (NSColor.systemRed, NSColor.white) : (NSColor.white, NSColor.systemRed)
        for f in warned + [message] {
            f.drawsBackground = true
            f.backgroundColor = back
            f.textColor = fore
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            warn([])
            if recordMonitor != nil { stopRecording() }
        } else {
            update()
        }
    }

    // MARK: actions

    @objc private func fieldChanged() { update() }

    @objc private func modifierPressed(_ sender: ThemedButton) {
        guard let id = sender.identifier?.rawValue else { return }
        if let i = mods.firstIndex(of: id) { mods.remove(at: i) } else { mods.append(id) }
        update()
    }

    @objc private func rightPressed() {
        rightHand = rightBox.state == .on
        update()
    }

    @objc private func kindPicked(_ sender: NSControl) {
        let i = sender === kindPicker ? kindPicker.selectedSegment : kindPopup.indexOfSelectedItem
        guard i >= 0, i < KeycodeKind.creatable.count else { return }
        let was = kind
        kind = KeycodeKind.creatable[i]
        if kind == .macro && steps.isEmpty {
            // a text becoming a macro keeps its text as the first step
            let text = keyField.stringValue
            steps = was == .text && !text.isEmpty ? [("text", text)] : [("tap", "")]
        }
        if kind != .macro && recordMonitor != nil { stopRecording() }
        layoutFields()
        update()
    }

    @objc private func savePressed() {
        readSteps()
        guard problem == nil else { return update() }
        if let p = onSave(currentName, entry) {
            message.stringValue = p
            message.textColor = Theme.problem
        }
    }

    @objc private func deletePressed() {
        if let p = onDelete(name) {
            message.stringValue = p
            message.textColor = Theme.problem
        }
    }

    /// Delete found the keycode in use: says where, and offers to take it off those places and delete it.
    func offerDeleteEverywhere(_ text: String) {
        message.stringValue = text
        message.textColor = Theme.problem
        everywhereButton?.isHidden = false
    }

    @objc private func deleteEverywherePressed() {
        if let p = onDeleteEverywhere(name) {
            message.stringValue = p
            message.textColor = Theme.problem
        }
    }

    @objc private func factoryPressed() {
        guard let f = store.factoryEntry(name) else { return }
        load(CustomKeycode(name: name, entry: f))
    }

    @objc private func cancelPressed() { onCancel() }

    /// What the keycode fields suggest: the custom keycodes (not this one) and QMK's.
    private func suggestionCandidates() -> [KeycodeCandidate] {
        let me = currentName
        // a tap / hold can't be inside another or a macro
        let nests = kind == .tapHold || kind == .macro
        return store.candidates().filter { $0.keycode != me && !(nests && store.keycode($0.keycode)?.kind == .tapHold) } + qmkKeycodeSections.flatMap { section in
            section.entries.map { KeycodeCandidate(keycode: $0.keycode, title: $0.keycode, detail: $0.description, group: "QMK keycodes") }
        }
    }
}

extension KeycodeForm: NSTextFieldDelegate {
    /// The keycode fields (not a text keycode's text, a term or a macro's text and waits) suggest as they're typed in.
    private func suggests(_ field: Any?) -> NSTextField? {
        guard let f = field as? NSTextField else { return nil }
        if f === holdField || f === doubleField || f === thenHoldField || (f === keyField && kind != .text) { return f }
        // a macro's key steps, not its text or waits
        if kind == .macro, stepFields.contains(f), f.tag < steps.count, !["text", "wait"].contains(steps[f.tag].kind) { return f }
        return nil
    }

    func controlTextDidChange(_ obj: Notification) {
        if let f = suggests(obj.object) { suggestions.textChanged(f) }
        update()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if suggests(obj.object) != nil { suggestions.endEditing() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        suggests(control) != nil && suggestions.command(selector)
    }
}

/// The tab.
final class KeycodesPage: NSObject, TabPage, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    let view = NSView()
    let undoManager = UndoManager()
    private let store: CustomKeycodeStore
    private var create: KeycodeForm!
    private let table = NSTableView()
    private let searchField = NSSearchField()
    private var shown: [CustomKeycode] = []
    private var editPopover: NSPopover?
    private var observers: [NSObjectProtocol] = []

    init(store: CustomKeycodeStore = .shared) {
        self.store = store
        super.init()
        store.reloadIfChanged()
        table.addTableColumn(NSTableColumn(identifier: .init("row")))
        table.headerView = nil
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(searched)
        build()
        observers.append(NotificationCenter.default.addObserver(forName: Theme.didChange, object: nil, queue: .main) { [weak self] _ in self?.build() })
        observers.append(NotificationCenter.default.addObserver(forName: CustomKeycodeStore.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.reloadList()
        })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    var firstResponder: NSView? { create.firstField }

    func willShow() {
        if store.reloadIfChanged() { reloadList() }
    }

    func windowDidBecomeKey() {
        if store.reloadIfChanged() { reloadList() }
    }

    func handleShortcut(_ event: NSEvent) -> Bool {
        // ⌘F: the list's search
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.charactersIgnoringModifiers == "f" {
            view.window?.makeFirstResponder(searchField)
            return true
        }
        return false
    }

    /// The create area filled with a draft (the renders).
    func draft(_ k: CustomKeycode) { create.load(k) }

    private func build() {
        view.subviews.forEach { $0.removeFromSuperview() }
        create = KeycodeForm(mode: .create, store: store)
        create.onSave = { [weak self] name, entry in
            guard let self else { return nil }
            if let p = self.apply(name, entry, action: "Add \(name)") { return p }
            self.create.clear()
            self.select(name)
            return nil
        }
        create.clear()
        searchField.font = Theme.field
        table.rowHeight = Theme.isPixel ? 30 : 28
        table.usesAlternatingRowBackgroundColors = !Theme.isPixel
        table.backgroundColor = Theme.isPixel ? Theme.panelBackground : .controlBackgroundColor
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .lineBorder
        let heading = NSTextField(labelWithString: Theme.isPixel ? "KEYCODES" : "Keycodes")
        heading.font = Theme.heading
        let top = NSStackView(views: [heading, searchField])
        top.spacing = 12
        searchField.setContentHuggingPriority(.init(1), for: .horizontal)
        let line = NSBox()
        line.boxType = .separator
        let stack = NSStackView(views: [create, line, top, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.setCustomSpacing(22, after: create)
        for v in [create!, line, top, scroll] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        scroll.setContentHuggingPriority(.init(1), for: .vertical)
        let inner = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        inner.addSubview(stack)
        let inset = Theme.paneInset
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: inner.leadingAnchor, constant: inset),
            stack.trailingAnchor.constraint(equalTo: inner.trailingAnchor, constant: -inset),
            stack.topAnchor.constraint(equalTo: inner.topAnchor, constant: inset),
            stack.bottomAnchor.constraint(equalTo: inner.bottomAnchor, constant: -inset),
        ])
        let background = ThemedBackground(inner)
        background.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(background)
        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            background.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            background.topAnchor.constraint(equalTo: view.topAnchor),
            background.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        reloadList()
    }

    // MARK: saving

    /// Writes one keycode (nil deletes it), undoably. A problem to show, or nil.
    private func apply(_ name: String, _ entry: [String: Any]?, action: String) -> String? {
        let old = store.keycodes[name]
        do { try store.set(name, entry) } catch let e as KeycodeError { return e.message } catch { return "\(error)" }
        undoManager.registerUndo(withTarget: self) { page in _ = page.apply(name, old, action: action) }
        undoManager.setActionName(action)
        return nil
    }

    /// Deletes a keycode and takes it off its keys and profile slots (CustomKeycodeStore.deleteEverywhere), undoably.
    private func removeEverywhere(_ name: String) -> String? {
        let removal: CustomKeycodeStore.Removal
        do { removal = try store.deleteEverywhere(name) } catch let e as KeycodeError { return e.message } catch { return "\(error)" }
        undoManager.registerUndo(withTarget: self) { page in page.putBack(removal) }
        undoManager.setActionName("Delete \(name)")
        return nil
    }

    private func putBack(_ removal: CustomKeycodeStore.Removal) {
        do { try store.restore(removal) } catch { NSSound.beep(); return }
        undoManager.registerUndo(withTarget: self) { page in _ = page.removeEverywhere(removal.name) }
        undoManager.setActionName("Delete \(removal.name)")
    }

    // MARK: the list

    private func reloadList() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        let all = store.all
        if query.isEmpty {
            shown = all
        } else {
            let ranked: [(CustomKeycode, Int)] = all.compactMap { k in
                let c = KeycodeCandidate(keycode: k.name, title: k.name, detail: "\(k.words) \(k.detail ?? "") \(k.kind?.title ?? "")")
                return c.rank(query).map { (k, $0) }
            }
            shown = ranked.sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0.name < $1.0.name }.map(\.0)
        }
        table.reloadData()
        searchField.placeholderString = store.problem ?? "Search \(all.count) keycodes"
    }

    private func select(_ name: String) {
        if let i = shown.firstIndex(where: { $0.name == name }) {
            table.selectRowIndexes([i], byExtendingSelection: false)
            table.scrollRowToVisible(i)
        }
    }

    @objc private func searched() { reloadList() }
    func controlTextDidChange(_ obj: Notification) { reloadList() }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let k = shown[row]
        let action = k.kind == .action
        let block = LedBlock()
        block.colour = k.ledColour
        let name = NSTextField(labelWithString: k.name)
        name.font = Theme.isPixel ? Theme.label : .monospacedSystemFont(ofSize: 13, weight: .semibold)
        name.textColor = action ? Theme.secondaryText : Theme.text
        name.translatesAutoresizingMaskIntoConstraints = false
        name.widthAnchor.constraint(equalToConstant: 150).isActive = true
        let changed = store.isChanged(k.name)
        let dot = NSTextField(labelWithString: changed ? "●" : "")
        dot.font = Theme.small
        dot.textColor = Theme.accent
        dot.toolTip = changed ? (store.factoryEntry(k.name) == nil ? "yours: not in the template" : "changed from the template's") : nil
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 14).isActive = true
        let does = NSTextField(labelWithString: k.words)
        does.font = Theme.label
        does.textColor = action ? Theme.secondaryText : Theme.text
        does.lineBreakMode = .byTruncatingTail
        does.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        does.setContentHuggingPriority(.init(1), for: .horizontal)
        let detail = NSTextField(labelWithString: action ? "" : k.detail ?? "")
        detail.font = Theme.small
        detail.textColor = Theme.secondaryText
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let tag = NSTextField(labelWithString: (k.kind?.title ?? "?").uppercased())
        tag.font = Theme.tag
        tag.textColor = Theme.secondaryText
        tag.alignment = .right
        tag.translatesAutoresizingMaskIntoConstraints = false
        tag.widthAnchor.constraint(equalToConstant: 120).isActive = true
        let stack = NSStackView(views: [block, name, dot, does, detail, tag])
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 10)
        return stack
    }

    /// A click opens the keycode's form in a popover.
    @objc private func clicked() {
        let row = table.clickedRow
        guard row >= 0, row < shown.count else { return }
        open(shown[row], at: table.rect(ofRow: row))
    }

    private func open(_ k: CustomKeycode, at rect: NSRect) {
        editPopover?.close()
        let form = KeycodeForm(mode: .edit, store: store)
        form.load(k)
        let p = NSPopover()
        p.behavior = .transient
        form.onCancel = { [weak p] in p?.close() }
        form.onSave = { [weak self, weak p] name, entry in
            guard let self else { return nil }
            if let problem = self.apply(name, entry, action: "Change \(name)") { return problem }
            p?.close()
            return nil
        }
        form.onDelete = { [weak self, weak p, weak form] name in
            guard let self else { return nil }
            let uses = self.store.uses(name)
            let using = self.store.keycodesUsing(name)
            if !using.isEmpty { return "\(name) is part of \(using.joined(separator: ", ")): change those first." }
            if !uses.isEmpty {
                let places = uses.count == 1 ? uses[0] : uses.dropLast().joined(separator: ", ") + " and " + uses.last!
                form?.offerDeleteEverywhere("\(name) is on \(places). Take Off and Delete puts each of those keys back to the template's "
                    + "key (transparent where that was \(name) too), takes it out of the profiles, and deletes it. ⌘Z puts it all back.")
                return nil
            }
            if let problem = self.apply(name, nil, action: "Delete \(name)") { return problem }
            p?.close()
            return nil
        }
        form.onDeleteEverywhere = { [weak self, weak p] name in
            guard let self else { return nil }
            if let problem = self.removeEverywhere(name) { return problem }
            p?.close()
            return nil
        }
        let holder = NSViewController()
        let width: CGFloat = Theme.isPixel ? 780 : 720
        holder.view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        form.translatesAutoresizingMaskIntoConstraints = false
        holder.view.addSubview(form)
        NSLayoutConstraint.activate([
            form.leadingAnchor.constraint(equalTo: holder.view.leadingAnchor, constant: 16),
            form.trailingAnchor.constraint(equalTo: holder.view.trailingAnchor, constant: -16),
            form.topAnchor.constraint(equalTo: holder.view.topAnchor, constant: 16),
            form.bottomAnchor.constraint(equalTo: holder.view.bottomAnchor, constant: -16),
            holder.view.widthAnchor.constraint(equalToConstant: width),
        ])
        p.contentViewController = holder
        editPopover = p
        p.show(relativeTo: rect, of: table, preferredEdge: .maxY)
        holder.view.window?.makeFirstResponder(form.firstField)
    }
}
