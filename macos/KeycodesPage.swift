import AppKit

// The Keycodes tab (the firmware's custom-keycodes.md): a create area at the top (the modifiers as toggles, the
// keycode, and the result), and under it every custom keycode, searchable. A first cut for the renders: two layouts to
// choose from (`Layout.a`, the user's sketch; `Layout.b`, the form beside the list), drawn from fixed sample data; not
// yet a tab, and nothing is read or saved.

/// A custom keycode as the tab lists it.
struct CustomKeycodeRow {
    enum Origin { case factory, user, action }
    let name: String
    let kind: String // Combination, Mod-tap, Text, ...
    let does: String // in the result's words
    let led: NSColor?
    let origin: Origin
    var changed = false
}

/// Today's keymap.h, as the factory set would bring it in, and one of the user's own.
let sampleCustomKeycodes: [CustomKeycodeRow] = [
    .init(name: "COPY_PATH", kind: "Combination", does: "⇧ Shift + ⌥ Option + KC_C", led: Theme.qmkColour("TEAL"), origin: .user),
    .init(name: "HOME_E", kind: "Mod-tap", does: "hold ⌃ Control, tap KC_E", led: Theme.qmkColour("BLUE"), origin: .factory),
    .init(name: "HOME_S", kind: "Mod-tap", does: "hold ⌥ Option, tap KC_S", led: Theme.qmkColour("YELLOW"), origin: .factory),
    .init(name: "HOME_D", kind: "Mod-tap", does: "hold ⌘ Command, tap KC_D", led: Theme.qmkColour("PURPLE"), origin: .factory),
    .init(name: "HOME_F", kind: "Mod-tap", does: "hold ⇧ Shift, tap KC_F", led: Theme.qmkColour("GREEN"), origin: .factory, changed: true),
    .init(name: "GDOCZMIN", kind: "Combination", does: "⌘ Command + ⌥ Option + KC_PPLS", led: nil, origin: .factory),
    .init(name: "KC_TAB_L", kind: "Combination", does: "⌘ Command + ⌥ Option + KC_LEFT", led: nil, origin: .factory),
    .init(name: "WHISP_REC", kind: "Combination", does: "⇧ Shift + ⌘ Command + ⌥ Option + KC_R", led: Theme.qmkColour("RED"), origin: .factory),
    .init(name: "KC_YAY", kind: "Text", does: "types \\o/", led: Theme.qmkColour("GOLD"), origin: .factory),
    .init(name: "MAGIPLAY", kind: "Tap / hold", does: "tap KC_MPLY, hold KC_MNXT", led: Theme.qmkColour("PINK"), origin: .factory),
    .init(name: "KC_FINDER", kind: "Macro", does: "tap ⌘ Command + KC_SPACE", led: nil, origin: .factory),
    .init(name: "KC_LAYRST", kind: "Layer", does: "TO _QWERTY", led: nil, origin: .factory),
    .init(name: "OS_CMD", kind: "One-shot", does: "one-shot ⌘ Command", led: Theme.qmkColour("PURPLE"), origin: .user),
    .init(name: "ALT_TAB", kind: "Keyboard action", does: "holds ⌘ and taps Tab until a pause", led: Theme.qmkColour("CYAN"), origin: .action),
    .init(name: "MTG_MIC", kind: "Keyboard action", does: "mutes the live meeting", led: nil, origin: .action),
    .init(name: "UI_SLEEP", kind: "Keyboard action", does: "sleeps the displays now", led: nil, origin: .action),
]

/// The modifiers, in the order the result names them.
enum Modifier: CaseIterable {
    case command, shift, control, option
    var title: String {
        switch self {
        case .command: return "⌘ Command"
        case .shift: return "⇧ Shift"
        case .control: return "⌃ Control"
        case .option: return "⌥ Option"
        }
    }
}

/// The result: what the keycode does in words, big, with its QMK expression under it.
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
            // the default led, as a key's bar
            led.setFill()
            let bar = NSRect(x: box.minX + 14, y: box.minY + 14, width: 8, height: box.height - 28)
            NSBezierPath(roundedRect: bar, xRadius: pixel ? 0 : 3, yRadius: pixel ? 0 : 3).fill()
            inset = 38
        }
        let big = pixel ? NSFont(name: "VT323", size: 40) ?? Theme.heading : NSFont.systemFont(ofSize: 28, weight: .semibold)
        let small = pixel ? Theme.label : NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let top = NSAttributedString(string: words, attributes: [.font: big, .foregroundColor: Theme.text])
        let under = NSAttributedString(string: expression, attributes: [.font: small, .foregroundColor: Theme.secondaryText])
        let gap: CGFloat = 4, total = top.size().height + gap + under.size().height
        let y = box.midY - total / 2
        under.draw(at: NSPoint(x: box.minX + inset, y: y))
        top.draw(at: NSPoint(x: box.minX + inset, y: y + under.size().height + gap))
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

final class KeycodesView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    enum Layout { case a, b }
    let layout: Layout
    private var rows: [CustomKeycodeRow]
    private let table = NSTableView()
    private var modifiers: [Modifier: ThemedButton] = [:]
    private let keycodeField = NSTextField()
    private let nameField = NSTextField()
    private let searchField = NSSearchField()
    private let result = KeycodeResultView()

    init(layout: Layout, rows: [CustomKeycodeRow] = sampleCustomKeycodes) {
        self.layout = layout
        self.rows = rows
        super.init(frame: .zero)
        build()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: the pieces

    private func label(_ text: String, secondary: Bool = false) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = Theme.label
        field.textColor = secondary ? Theme.secondaryText : Theme.text
        return field
    }

    private func heading(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: Theme.isPixel ? text.uppercased() : text)
        field.font = Theme.heading
        field.textColor = Theme.text
        return field
    }

    private func modifierButton(_ m: Modifier, on: Bool, height: CGFloat) -> ThemedButton {
        let b = ThemedButton(title: m.title, target: nil, action: nil)
        b.setButtonType(.pushOnPushOff)
        b.bezelStyle = .rounded
        b.controlSize = .large
        b.state = on ? .on : .off
        b.font = Theme.isPixel ? Theme.label : .systemFont(ofSize: 15, weight: on ? .semibold : .regular)
        if !Theme.isPixel {
            // lit when on: the accent colour with white text; off, a plain outlined cap (the 8-bit look inverts by itself)
            b.isBordered = false
            b.wantsLayer = true
            b.layer?.cornerRadius = 8
            b.layer?.borderWidth = on ? 0 : 1
            b.layer?.borderColor = Theme.cgColor(Theme.line, in: b)
            b.layer?.backgroundColor = Theme.cgColor(on ? Theme.accent : Theme.panelBackground, in: b)
            b.attributedTitle = NSAttributedString(string: m.title, attributes: [
                .font: b.font!, .foregroundColor: on ? NSColor.white : Theme.text])
        }
        b.translatesAutoresizingMaskIntoConstraints = false
        if !Theme.isPixel { b.heightAnchor.constraint(equalToConstant: height).isActive = true }
        modifiers[m] = b
        return b
    }

    private func kindPicker() -> ThemedSegmentedControl {
        let kinds = ["Combination", "Mod-tap", "Layer-tap", "Layer", "One-shot", "Text", "Macro", "Tap / hold"]
        let picker = ThemedSegmentedControl(labels: kinds, trackingMode: .selectOne, target: nil, action: nil)
        picker.selectedSegment = 0
        picker.font = Theme.control
        return picker
    }

    private func ledRow() -> NSView {
        // the default led: a few blocks and +, as the key editor's grid (the real one is SwatchGrid)
        let names = ["TEAL", "BLUE", "PURPLE", "GREEN", "RED", "ORANGE", "GOLD", "PINK", "CYAN", "WHITE"]
        var blocks: [NSView] = names.map { n in
            let b = SwatchButton(look: .colour(Theme.qmkColour(n) ?? .gray))
            b.isChosen = n == "TEAL"
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: 24).isActive = true
            b.heightAnchor.constraint(equalToConstant: 24).isActive = true
            return b
        }
        let plus = SwatchButton(look: nil)
        plus.translatesAutoresizingMaskIntoConstraints = false
        plus.widthAnchor.constraint(equalToConstant: 24).isActive = true
        plus.heightAnchor.constraint(equalToConstant: 24).isActive = true
        blocks.append(plus)
        let row = NSStackView(views: [label("Default led")] + blocks)
        row.spacing = 6
        return row
    }

    private func listView() -> NSView {
        searchField.placeholderString = "Search \(rows.count) keycodes"
        searchField.font = Theme.field
        let column = NSTableColumn(identifier: .init("row"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = Theme.isPixel ? 30 : 28
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = !Theme.isPixel
        table.backgroundColor = Theme.isPixel ? Theme.panelBackground : .controlBackgroundColor
        table.selectRowIndexes([0], byExtendingSelection: false)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .lineBorder
        let top = NSStackView(views: [heading("Keycodes"), searchField])
        top.spacing = 12
        searchField.setContentHuggingPriority(.init(1), for: .horizontal)
        let stack = NSStackView(views: [top, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        for v in [top, scroll] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        scroll.setContentHuggingPriority(.init(1), for: .vertical)
        return stack
    }

    private func fillCreateArea() {
        keycodeField.stringValue = "KC_C"
        nameField.stringValue = "COPY_PATH"
        for f in [keycodeField, nameField] { f.font = Theme.field }
        result.words = "⇧ Shift + ⌥ Option + KC_C"
        result.expression = "COPY_PATH = LSFT(LALT(KC_C))"
        result.led = Theme.qmkColour("TEAL")
    }

    // MARK: the layouts

    private func build() {
        fillCreateArea()
        let add = ThemedButton(title: "Add Keycode", target: nil, action: nil)
        add.isPrimary = true
        add.keyEquivalent = "\r"
        let content: NSView
        switch layout {
        case .a: content = buildA(add: add)
        case .b: content = buildB(add: add)
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        let inset = Theme.paneInset
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            content.topAnchor.constraint(equalTo: topAnchor, constant: inset),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset),
        ])
    }

    /// The sketch: the four modifiers in a 2 × 2 block, the keycode beside them, big; the result across under both;
    /// then the list across the whole tab.
    private func buildA(add: ThemedButton) -> NSView {
        let on: Set<Modifier> = [.shift, .option]
        let grid = NSGridView(views: [
            [modifierButton(.command, on: on.contains(.command), height: 44), modifierButton(.shift, on: on.contains(.shift), height: 44)],
            [modifierButton(.control, on: on.contains(.control), height: 44), modifierButton(.option, on: on.contains(.option), height: 44)],
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        for b in modifiers.values { b.widthAnchor.constraint(equalToConstant: 150).isActive = true }
        keycodeField.font = Theme.isPixel ? NSFont(name: "VT323", size: 40) : .systemFont(ofSize: 30, weight: .medium)
        keycodeField.placeholderString = "Keycode"
        keycodeField.setContentHuggingPriority(.init(1), for: .horizontal)
        let top = NSStackView(views: [grid, keycodeField])
        top.spacing = 20
        top.alignment = .centerY
        result.tall = 110
        let nameRow = NSStackView(views: [label("Name"), nameField, ledRow(), NSView(), add])
        nameRow.spacing = 10
        nameField.widthAnchor.constraint(equalToConstant: 200).isActive = true
        let kindRow = NSStackView(views: [heading("Create"), kindPicker()])
        kindRow.spacing = 16
        let line = NSBox()
        line.boxType = .separator
        let list = listView()
        let stack = NSStackView(views: [kindRow, top, result, nameRow, line, list])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.setCustomSpacing(22, after: nameRow)
        for v in [top, result, nameRow, line, list] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        list.setContentHuggingPriority(.init(1), for: .vertical)
        return stack
    }

    /// The form in a column at the left (kind, name, the modifiers in a row, keycode, the result as a keycap and words,
    /// the led), the list beside it filling the rest, so more of it shows.
    private func buildB(add: ThemedButton) -> NSView {
        let on: Set<Modifier> = [.shift, .option]
        let mods = NSStackView(views: Modifier.allCases.map { modifierButton($0, on: on.contains($0), height: 36) })
        mods.spacing = 6
        mods.distribution = .fillEqually
        keycodeField.placeholderString = "Keycode: type to search"
        keycodeField.font = Theme.isPixel ? NSFont(name: "VT323", size: 26) : .systemFont(ofSize: 18)
        let cap = KeycapView()
        cap.look = KeycapLook(label: "⇧⌥C", transparent: false, led: Theme.qmkColour("TEAL"))
        cap.translatesAutoresizingMaskIntoConstraints = false
        cap.widthAnchor.constraint(equalToConstant: 72).isActive = true
        cap.heightAnchor.constraint(equalToConstant: 72).isActive = true
        result.led = nil
        result.tall = 88
        let preview = NSStackView(views: [cap, result])
        preview.spacing = 10
        let kinds = NSPopUpButton()
        kinds.addItems(withTitles: ["Combination", "Mod-tap", "Layer-tap", "Layer", "One-shot", "Text", "Macro", "Tap / hold"])
        kinds.font = Theme.control
        let form = NSGridView(views: [
            [label("Kind"), kinds],
            [label("Name"), nameField],
            [label("Modifiers"), mods],
            [label("Keycode"), keycodeField],
        ])
        form.rowSpacing = 12
        form.columnSpacing = 12
        form.column(at: 0).xPlacement = .trailing
        form.rowAlignment = .firstBaseline
        form.row(at: 2).yPlacement = .center
        let ledLine = ledRow()
        let buttons = NSStackView(views: [NSView(), add])
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .vertical)
        form.setContentHuggingPriority(.required, for: .vertical)
        let left = NSStackView(views: [heading("Create"), form, preview, ledLine, buttons, spacer])
        left.orientation = .vertical
        left.alignment = .leading
        left.spacing = 16
        for v in [preview, buttons] { v.widthAnchor.constraint(equalTo: left.widthAnchor).isActive = true }
        mods.widthAnchor.constraint(equalToConstant: 470).isActive = true
        left.widthAnchor.constraint(equalToConstant: 560).isActive = true
        let line = NSBox()
        line.boxType = .separator
        let list = listView()
        let split = NSStackView(views: [left, line, list])
        split.spacing = 18
        split.alignment = .top
        list.heightAnchor.constraint(equalTo: split.heightAnchor).isActive = true
        line.heightAnchor.constraint(equalTo: split.heightAnchor).isActive = true
        return split
    }

    // MARK: the list

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        let block = LedBlock()
        block.colour = r.led
        let name = NSTextField(labelWithString: r.name)
        name.font = Theme.isPixel ? Theme.label : .monospacedSystemFont(ofSize: 13, weight: .semibold)
        name.textColor = r.origin == .action ? Theme.secondaryText : Theme.text
        name.translatesAutoresizingMaskIntoConstraints = false
        name.widthAnchor.constraint(equalToConstant: layout == .a ? 140 : 120).isActive = true
        let does = label(r.does, secondary: r.origin == .action)
        does.lineBreakMode = .byTruncatingTail
        does.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        does.setContentHuggingPriority(.init(1), for: .horizontal)
        let kind = NSTextField(labelWithString: r.kind.uppercased())
        kind.font = Theme.tag
        kind.textColor = Theme.secondaryText
        kind.alignment = .right
        kind.translatesAutoresizingMaskIntoConstraints = false
        kind.widthAnchor.constraint(equalToConstant: 120).isActive = true
        let dot = NSTextField(labelWithString: r.changed ? "●" : "")
        dot.font = Theme.small
        dot.textColor = Theme.accent
        dot.toolTip = r.changed ? "changed from the factory's" : nil
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 14).isActive = true
        let stack = NSStackView(views: [block, name, dot, does, kind])
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 10)
        return stack
    }
}
