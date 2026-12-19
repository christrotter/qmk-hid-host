import AppKit

/// A text field's keycode autocomplete: as it's typed in, a list drops down under it, best match first and selected
/// (`KeycodeCandidate.rank`, as the key editor's search), in a panel that never takes the focus, so the typing stays in
/// the field. ↑ and ↓ move through it, Return or a click takes one into the field (a function with arguments still
/// to type, `LT(layer, kc)`, goes in with them selected), Escape closes it. The field's delegate passes it the text
/// changes, the end of editing and the commands (`textChanged`, `endEditing`, `command`).
final class KeycodeSuggestions: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    var candidates: () -> [KeycodeCandidate] = { [] }
    /// After a pick put a keycode in the field.
    var picked: ((NSTextField) -> Void)?

    private weak var field: NSTextField?
    private var shown: [KeycodeCandidate] = []
    private let table = FirstClickTable()
    private lazy var panel: NSPanel = makePanel()
    private static let rowHeight: CGFloat = 24, maxRows = 8, maxShown = 40

    override init() {
        super.init()
        table.addTableColumn(NSTableColumn(identifier: .init("keycode")))
        table.headerView = nil
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = .zero
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.refusesFirstResponder = true
    }

    var isShowing: Bool { panel.parent != nil && panel.isVisible }

    // MARK: the field's delegate calls these

    func textChanged(_ field: NSTextField) {
        self.field = field
        let query = field.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return hide() }
        shown = candidates().enumerated()
            .compactMap { i, c in c.rank(query).map { (rank: $0, length: c.keycode.count, order: i, c: c) } }
            .sorted { ($0.rank, $0.length, $0.order) < ($1.rank, $1.length, $1.order) }
            .prefix(Self.maxShown).map(\.c)
        // what's typed is the whole keycode already (or a function being filled in): nothing more to suggest
        if shown.isEmpty || (shown.count == 1 && shown[0].keycode.lowercased() == query) { return hide() }
        table.reloadData()
        if query.contains("(") {
            table.deselectAll(nil)
        } else {
            table.selectRowIndexes([0], byExtendingSelection: false)
        }
        table.scrollRowToVisible(0)
        show(under: field)
    }

    func endEditing() { hide() }

    /// True when it used the key: ↑ ↓ move the selection, Return takes it, Escape closes.
    func command(_ selector: Selector) -> Bool {
        guard isShowing else { return false }
        switch selector {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            let step = selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let row = table.selectedRow < 0 ? (step > 0 ? 0 : shown.count - 1) : min(max(table.selectedRow + step, 0), shown.count - 1)
            table.selectRowIndexes([row], byExtendingSelection: false)
            table.scrollRowToVisible(row)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            guard table.selectedRow >= 0 else { hide(); return false }
            pick(table.selectedRow)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            hide()
            return true
        default:
            return false
        }
    }

    func hide() {
        guard panel.parent != nil || panel.isVisible else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    // MARK: the list

    private func makePanel() -> NSPanel {
        let p = SuggestionPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.hasShadow = true
        p.isReleasedWhenClosed = false
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .lineBorder
        p.contentView = scroll
        return p
    }

    private func show(under field: NSTextField) {
        guard let window = field.window else { return }
        table.backgroundColor = Theme.isPixel ? Theme.panelBackground : .controlBackgroundColor
        let rect = window.convertToScreen(field.convert(field.bounds, to: nil))
        let height = CGFloat(min(shown.count, Self.maxRows)) * Self.rowHeight + 2
        let width = max(rect.width, 360)
        panel.appearance = window.effectiveAppearance
        panel.setFrame(NSRect(x: rect.minX, y: rect.minY - height - 2, width: width, height: height), display: true)
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
    }

    @objc private func clicked() {
        guard table.clickedRow >= 0 else { return }
        pick(table.clickedRow)
    }

    private func pick(_ row: Int) {
        guard let field, row >= 0, row < shown.count else { return }
        let c = shown[row]
        hide()
        field.stringValue = c.keycode
        if let editor = field.currentEditor() {
            if c.needsArguments, let open = c.keycode.firstIndex(of: "(") {
                // its arguments are still to be typed: selected, ready to type over
                let start = c.keycode.distance(from: c.keycode.startIndex, to: open) + 1
                editor.selectedRange = NSRange(location: start, length: c.keycode.count - start - 1)
            } else {
                editor.selectedRange = NSRange(location: c.keycode.count, length: 0)
            }
        }
        picked?(field)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let c = shown[row]
        let selected = tableView.selectedRow == row
        let text = NSMutableAttributedString(string: c.title + (c.needsArguments ? "…" : ""), attributes: [
            .font: Theme.field, .foregroundColor: selected ? Theme.onSelection : Theme.text])
        let detail = [c.title == c.keycode ? "" : c.keycode, c.detail, c.group == "QMK keycodes" ? "" : c.group].filter { !$0.isEmpty }.joined(separator: " · ")
        if !detail.isEmpty {
            text.append(NSAttributedString(string: "    " + detail, attributes: [
                .font: Theme.label, .foregroundColor: selected ? Theme.onSelection : Theme.secondaryText]))
        }
        let label = NSTextField(labelWithAttributedString: text)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let cell = NSTableCellView()
        cell.addSubview(label)
        label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { KeycodeRowView() }

    func tableViewSelectionDidChange(_ notification: Notification) {
        table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<shown.count), columnIndexes: [0])
    }
}

/// Never key: the field it hangs under keeps the focus while the list is clicked.
private final class SuggestionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Takes the click that picks a row though its panel isn't key.
private final class FirstClickTable: NSTableView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
