import AppKit

func makeTextView(editable: Bool) -> (NSScrollView, NSTextView) {
    let scroll = NSTextView.scrollableTextView()
    let text = scroll.documentView as! NSTextView
    text.isEditable = editable
    text.isRichText = false
    text.allowsUndo = editable
    text.usesFindBar = true
    text.font = Theme.mono
    text.textColor = Theme.editorText
    text.backgroundColor = Theme.editorBackground
    text.insertionPointColor = Theme.editorText
    text.textContainerInset = NSSize(width: 6, height: 6)
    // Any of these would corrupt JSON while typing.
    text.isAutomaticQuoteSubstitutionEnabled = false
    text.isAutomaticDashSubstitutionEnabled = false
    text.isAutomaticTextReplacementEnabled = false
    text.isAutomaticSpellingCorrectionEnabled = false
    text.isContinuousSpellCheckingEnabled = false
    return (scroll, text)
}

/// A page's content above a bar of buttons, inset from its edges: a tab of the main window, or a window's content.
/// `inset` 0 for a page inside another (the Logs tab's Backup History).
func makePage(content: NSView, bar: [NSView], inset: CGFloat = Theme.windowInset) -> NSView {
    let buttons = NSStackView(views: bar)
    let root = NSView()
    for view in [content, buttons] as [NSView] {
        view.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(view)
        view.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: inset).isActive = true
        view.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -inset).isActive = true
    }
    NSLayoutConstraint.activate([
        content.topAnchor.constraint(equalTo: root.topAnchor, constant: inset),
        buttons.topAnchor.constraint(equalTo: content.bottomAnchor, constant: 10),
        buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -inset),
    ])
    return root
}

/// A window of its own for a page (Edit as JSON…; everything else is a tab of the main window).
func makeWindow(title: String, autosave: String, page: NSView) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 480),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    window.title = title
    window.isReleasedWhenClosed = false
    window.minSize = NSSize(width: 480, height: 240)
    window.contentView = page
    window.backgroundColor = Theme.windowBackground
    window.center()
    window.setFrameAutosaveName(autosave)
    return window
}

/// Keeps a page in the current look whenever it changes: its window's background (one of its own; the main window
/// keeps its own), its text views' background, and `also` for whatever else it set (text colours, labels). The pages
/// live as long as the app, so the observer is never removed.
func followTheme(_ window: NSWindow?, textViews: [NSTextView], also: @escaping () -> Void) {
    NotificationCenter.default.addObserver(forName: Theme.didChange, object: nil, queue: .main) { _ in
        window?.backgroundColor = Theme.windowBackground
        for text in textViews {
            text.backgroundColor = Theme.editorBackground
            text.insertionPointColor = Theme.editorText
        }
        also()
    }
}

func spacerLabel() -> NSTextField {
    let label = NSTextField(wrappingLabelWithString: "")
    label.textColor = Theme.secondaryText
    label.maximumNumberOfLines = 2
    label.setContentHuggingPriority(.init(1), for: .horizontal)
    label.setContentCompressionResistancePriority(.init(1), for: .horizontal)
    return label
}

// MARK: - Logs

/// The Logs tab: the app's log files on the left (the `qmk-*` files in the host log's folder, ~/Library/Logs: the host's,
/// Build & Flash's, the scan telemetry, the meeting doctor's reports, then the older files each log rolled over to),
/// with Backup History among them; the chosen one on the right. A file is read from disk and, while the tab shows,
/// followed (its new lines every 0.5 s; one that shrank, rolled over, is read again), so every log is the same view.
/// Search highlights every match; Return (or ▼, ⌘G) goes to the next, ⇧Return (▲, ⇧⌘G) the previous. The level
/// buttons show only the lines of the levels that are on (ERROR and WARN to begin with); a line with no level (a
/// message's second line) goes with the line before it, and a file with no levels at all (the scans, a report) is shown
/// whole, the buttons off.
final class LogWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, TabPage {
    private enum Item: Equatable {
        case file(URL)
        case backups
        case heading(String)
    }

    private enum Level: CaseIterable {
        case error, warn, info, debug

        var title: String {
            switch self {
            case .error: return "ERROR"
            case .warn: return "WARN"
            case .info: return "INFO"
            case .debug: return "DEBUG"
            }
        }

        var colour: NSColor {
            switch self {
            case .error: return Theme.problem
            case .warn: return Theme.warning
            case .info: return .systemGreen
            case .debug: return .systemBlue
            }
        }

        /// The level a tracing line names (TRACE as DEBUG), the app's own `[tray]` lines as INFO.
        static func of(_ line: Substring) -> Level? {
            if line.hasPrefix("[tray]") { return .info }
            let head = line.prefix(40)
            if head.contains(" ERROR ") { return .error }
            if head.contains(" WARN ") { return .warn }
            if head.contains(" INFO ") { return .info }
            if head.contains(" DEBUG ") || head.contains(" TRACE ") { return .debug }
            return nil
        }
    }

    private struct Line {
        let level: Level?
        let text: Substring
    }

    static let maxRead = 8_000_000 // bytes from a file's end: a log rolls over at 5 MB
    static let maxMatches = 10_000

    let view: NSView
    let undoManager = UndoManager()
    private let folder: URL, hostLog: URL
    private let backups: BackupHistoryWindow
    private let table = NSTableView()
    private var items: [Item] = []
    private var selected: Item
    private let right = NSView()
    private let viewer: NSView
    private let text: NSTextView, scroll: NSScrollView
    private let search = NSSearchField()
    private let previous = NSButton(title: "▲", target: nil, action: nil)
    private let next = NSButton(title: "▼", target: nil, action: nil)
    private let found = NSTextField(labelWithString: "")
    private let pathLabel = spacerLabel()
    private let follow = NSButton(checkboxWithTitle: "Follow", target: nil, action: nil)
    private var offset: UInt64 = 0 // the bytes of the file read so far
    private var lines: [Line] = [] // every line read since the file was chosen (or the view cleared), shown or not
    private var lastLevel: Level?
    private var levelled = false // the file has lines with a level
    private var levels: Set<Level> = [.error, .warn]
    private var levelButtons: [Level: ThemedButton] = [:]
    private var timer: Timer?
    private var matches: [NSRange] = []
    private var match = -1

    init(logPath: String, backups: BackupHistoryWindow) {
        hostLog = URL(fileURLWithPath: logPath)
        folder = hostLog.deletingLastPathComponent()
        self.backups = backups
        selected = .file(hostLog)
        (scroll, text) = makeTextView(editable: false)
        text.layoutManager?.allowsNonContiguousLayout = true

        search.placeholderString = "Search  ⌘F"
        search.font = Theme.field
        search.widthAnchor.constraint(equalToConstant: Theme.searchWidth).isActive = true
        found.textColor = Theme.secondaryText
        for button in [previous, next] { button.bezelStyle = .rounded }
        var buttons: [ThemedButton] = []
        for level in Level.allCases {
            let button = ThemedButton(title: level.title, target: nil, action: nil)
            button.setButtonType(.pushOnPushOff)
            button.bezelStyle = .rounded
            button.onColour = level.colour
            button.state = levels.contains(level) ? .on : .off
            button.toolTip = "Show the \(level.title) lines"
            levelButtons[level] = button
            buttons.append(button)
        }
        let searchRow = NSStackView(views: [search, previous, next, found] + buttons)
        searchRow.setCustomSpacing(16, after: found)
        let clear = NSButton(title: "Clear View", target: nil, action: nil)
        follow.state = .on
        let content = NSStackView(views: [searchRow, scroll])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        scroll.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        viewer = makePage(content: content, bar: [pathLabel, follow, clear], inset: 0)

        let column = NSTableColumn(identifier: .init("log"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 34
        let list = NSScrollView()
        list.documentView = table
        list.hasVerticalScroller = true
        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(list)
        split.addArrangedSubview(right)
        list.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        split.setHoldingPriority(.init(260), forSubviewAt: 0) // the list keeps its width; the log takes the rest
        let root = NSView()
        split.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(split)
        let inset = Theme.windowInset
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: root.topAnchor, constant: inset),
            split.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -inset),
            split.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: inset),
            split.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -inset),
        ])
        view = root
        super.init()
        followTheme(nil, textViews: [text]) { [weak self] in
            guard let self else { return }
            pathLabel.textColor = Theme.secondaryText
            found.textColor = Theme.secondaryText
            search.font = Theme.field
            colour(NSRange(location: 0, length: text.textStorage?.length ?? 0))
            highlight()
            table.reloadData()
        }
        table.dataSource = self
        table.delegate = self
        search.delegate = self
        search.target = self
        search.action = #selector(searchChanged)
        previous.target = self
        previous.action = #selector(goPrevious)
        next.target = self
        next.action = #selector(goNext)
        clear.target = self
        clear.action = #selector(clearView)
        for button in levelButtons.values {
            button.target = self
            button.action = #selector(levelToggled(_:))
        }
        follow.target = self
        follow.action = #selector(followChanged)
    }

    var firstResponder: NSView? { table }

    func willShow() {
        reloadList()
        show(selected)
    }

    func didShow() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.readNew() }
        followChanged()
    }

    func didHide() {
        timer?.invalidate()
        timer = nil
    }

    func handleShortcut(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .shift, .control])
        guard selected != .backups else { return backups.handleShortcut(event) }
        switch (mods, event.charactersIgnoringModifiers?.lowercased()) {
        case (.command, "f"): view.window?.makeFirstResponder(search)
        case (.command, "g"): goNext()
        case ([.command, .shift], "g"): goPrevious()
        default: return false
        }
        return true
    }

    /// The Host tab's Logs button: the host's log, whatever was chosen before.
    func showHostLog() {
        guard selected != .file(hostLog) else { return }
        selected = .file(hostLog)
        if view.window != nil { willShow() }
    }

    // MARK: the list

    /// A file's place in the list: the logs as they are now, Backup History, the meeting doctor's reports (newest
    /// first), then the older files the logs rolled over to.
    private func reloadList() {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("qmk-") }
        var current: [String] = [], doctor: [String] = [], older: [String] = []
        for name in Set(names + [hostLog.lastPathComponent]) {
            if name.hasPrefix("qmk-meeting-doctor-") { doctor.append(name) }
            else if Self.olderNumber(name) != nil { older.append(name) }
            else { current.append(name) }
        }
        let rank = { (name: String) in Self.kinds.firstIndex { $0.0 == Self.base(name) } ?? Self.kinds.count }
        current.sort { (rank($0), $0) < (rank($1), $1) }
        older.sort { (rank($0), Self.olderNumber($0) ?? 0) < (rank($1), Self.olderNumber($1) ?? 0) }
        let file = { (name: String) in Item.file(self.folder.appendingPathComponent(name)) }
        items = current.map(file) + [.backups]
        if !doctor.isEmpty { items += [.heading("Meeting doctor")] + doctor.sorted(by: >).map(file) }
        if !older.isEmpty { items += [.heading("Older")] + older.map(file) }
        if !items.contains(selected) { selected = .file(hostLog) }
        table.reloadData()
        if let row = items.firstIndex(of: selected) { table.selectRowIndexes([row], byExtendingSelection: false) }
    }

    private static let kinds = [("qmk-hid-host", "Host"), ("qmk-hid-host-flash", "Build & Flash"), ("qmk-hid-host-scans", "Scan telemetry")]

    /// qmk-hid-host for qmk-hid-host.3.log
    private static func base(_ name: String) -> String { String(name.prefix { $0 != "." }) }

    /// 3 for qmk-hid-host.3.log, nil for qmk-hid-host.log
    private static func olderNumber(_ name: String) -> Int? {
        let parts = name.split(separator: ".")
        return parts.count == 3 ? Int(parts[1]) : nil
    }

    private func title(_ item: Item) -> (String, String) {
        switch item {
        case .backups: return ("Backup History", "sync snapshots, with Restore")
        case .heading(let title): return (title, "")
        case .file(let url):
            let name = url.lastPathComponent
            var title = Self.kinds.first { $0.0 == Self.base(name) }?.1 ?? Self.doctorTitle(name) ?? Self.base(name)
            if let n = Self.olderNumber(name) { title += " .\(n)" }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = ByteCountFormatter.string(fromByteCount: Int64(values?.fileSize ?? 0), countStyle: .file)
            let date = values?.contentModificationDate.map { DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short) }
            return (title, [size, date].compactMap { $0 }.joined(separator: " · "))
        }
    }

    /// "12-11 05:32 tcc-first" for qmk-meeting-doctor-20261211-053242-tcc-first.log, "12-11 05:32 report" for its .txt
    private static func doctorTitle(_ name: String) -> String? {
        let rest = Self.base(name).dropFirst("qmk-meeting-doctor-".count)
        guard name.hasPrefix("qmk-meeting-doctor-"), rest.count >= 15 else { return nil }
        let d = Array(rest)
        let when = "\(String(d[4..<6]))-\(String(d[6..<8])) \(String(d[9..<11])):\(String(d[11..<13]))"
        return "\(when) \(rest.count > 16 ? String(rest.dropFirst(16)) : "report")"
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .heading = items[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { !self.tableView(tableView, isGroupRow: row) }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        self.tableView(tableView, isGroupRow: row) ? 22 : 34
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let (title, detail) = title(items[row])
        if detail.isEmpty {
            let label = NSTextField(labelWithString: title)
            label.font = Theme.sectionHeading
            label.textColor = Theme.secondaryText
            return label
        }
        let string = NSMutableAttributedString(string: title, attributes: [.font: Theme.label, .foregroundColor: Theme.text])
        string.append(NSAttributedString(string: "\n" + detail, attributes: [.font: Theme.small, .foregroundColor: Theme.secondaryText]))
        let label = NSTextField(wrappingLabelWithString: "")
        label.attributedStringValue = string
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        guard row >= 0, row < items.count, items[row] != selected else { return }
        selected = items[row]
        show(selected)
    }

    // MARK: the log

    private func show(_ item: Item) {
        let page = item == .backups ? backups.view : viewer
        if page.superview !== right {
            right.subviews.forEach { $0.removeFromSuperview() }
            page.translatesAutoresizingMaskIntoConstraints = false
            right.addSubview(page)
            NSLayoutConstraint.activate([
                page.topAnchor.constraint(equalTo: right.topAnchor),
                page.bottomAnchor.constraint(equalTo: right.bottomAnchor),
                page.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 10),
                page.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            ])
        }
        guard case .file(let url) = item else {
            backups.willShow()
            return
        }
        pathLabel.stringValue = (url.path as NSString).abbreviatingWithTildeInPath
        restart()
        readNew()
        followChanged()
    }

    /// The selected file's lines past `offset`; all of it (its last `maxRead` bytes) when it's new or rolled over.
    private func readNew() {
        guard case .file(let url) = selected else { return }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value ?? 0
        if size < offset { // rolled over: the older files have moved too
            reloadList()
            restart()
        }
        guard size > offset, let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        var start = offset
        if start == 0, size > UInt64(Self.maxRead) { start = size - UInt64(Self.maxRead) }
        guard (try? handle.seek(toOffset: start)) != nil, var data = try? handle.readToEnd() else { return }
        if start != offset, let first = data.firstIndex(of: 0x0A) { // from the middle of a line: from the next one
            start += UInt64(first + 1 - data.startIndex)
            data = data[(first + 1)...]
        }
        guard let last = data.lastIndex(of: 0x0A) else { return } // only whole lines; the rest next time
        let lines = data[data.startIndex...last]
        offset = start + UInt64(lines.count)
        var added: [Line] = []
        for part in String(decoding: lines, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).dropLast() {
            let level = Level.of(part) ?? lastLevel
            lastLevel = level
            added.append(Line(level: level, text: part))
        }
        self.lines += added
        if !levelled, added.contains(where: { $0.level != nil }) {
            levelled = true
            showLevels()
            rebuild()
        } else {
            show(added)
        }
    }

    /// Back to a file not yet read.
    private func restart() {
        offset = 0
        lastLevel = nil
        levelled = false
        showLevels()
        clearView()
    }

    private func shows(_ line: Line) -> Bool { !levelled || line.level.map(levels.contains) ?? true }

    /// Adds the lines the levels let through to the view.
    private func show(_ added: [Line]) {
        guard let storage = text.textStorage else { return }
        let new = added.filter(shows).map { $0.text + "\n" }.joined()
        guard !new.isEmpty else { return }
        let range = NSRange(location: storage.length, length: (new as NSString).length)
        storage.append(NSAttributedString(string: new, attributes: [.font: Theme.mono]))
        colour(range)
        if !search.stringValue.isEmpty {
            let before = matches.count
            find(in: range)
            highlight(from: before)
            showCount()
        }
        if follow.state == .on, text.window != nil { text.scrollToEndOfDocument(nil) }
    }

    /// The view again from every line read, for the levels now on.
    private func rebuild() {
        text.string = ""
        matches = []
        match = -1
        show(lines)
        showCount()
        followChanged()
    }

    /// The buttons on for the levels shown, off and dimmed for a file with no levels.
    private func showLevels() {
        for (level, button) in levelButtons {
            button.isEnabled = levelled
            button.state = levelled && levels.contains(level) ? .on : .off
        }
    }

    @objc private func levelToggled(_ sender: ThemedButton) {
        guard let level = levelButtons.first(where: { $0.value === sender })?.key else { return }
        if sender.state == .on { levels.insert(level) } else { levels.remove(level) }
        rebuild()
    }

    /// Each line's colour in `range`, from the current look.
    private func colour(_ range: NSRange) {
        guard let storage = text.textStorage, range.length > 0 else { return }
        let string = storage.string as NSString
        var location = range.location
        storage.beginEditing()
        while location < NSMaxRange(range) {
            let line = string.lineRange(for: NSRange(location: location, length: 0))
            storage.addAttribute(.foregroundColor, value: color(string.substring(with: line)), range: line)
            location = NSMaxRange(line)
        }
        storage.endEditing()
    }

    private func color(_ line: String) -> NSColor {
        if line.contains(" ERROR ") || line.contains("panicked") { return Theme.problem }
        if line.contains(" WARN ") { return Theme.warning }
        return line.hasPrefix("[tray]") ? Theme.secondaryText : Theme.editorText
    }

    @objc private func followChanged() {
        if follow.state == .on { text.scrollToEndOfDocument(nil) }
    }

    /// Empties the view; the file's new lines still come in.
    @objc private func clearView() {
        lines = []
        text.string = ""
        matches = []
        match = -1
        showCount()
    }

    // MARK: search

    func controlTextDidChange(_ obj: Notification) { searchChanged() }

    /// Return the next match, ⇧Return the previous.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === search, selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { goPrevious() } else { goNext() }
        return true
    }

    /// Every match again, and the last (the newest) shown.
    @objc private func searchChanged() {
        matches = []
        find(in: NSRange(location: 0, length: text.textStorage?.length ?? 0))
        highlight()
        match = matches.count - 1
        if match >= 0 { go(to: match) } else { showCount() }
    }

    private func find(in range: NSRange) {
        let query = search.stringValue
        guard !query.isEmpty, let storage = text.textStorage else { return }
        let string = storage.string as NSString
        var from = range.location
        while from < NSMaxRange(range), matches.count < Self.maxMatches {
            let hit = string.range(of: query, options: .caseInsensitive, range: NSRange(location: from, length: NSMaxRange(range) - from))
            if hit.location == NSNotFound { break }
            matches.append(hit)
            from = NSMaxRange(hit)
        }
    }

    /// The matches from `from` on marked; with 0, the old marks cleared first.
    private func highlight(from: Int = 0) {
        guard let layout = text.layoutManager, let storage = text.textStorage else { return }
        if from == 0 { layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: storage.length)) }
        let mark = Theme.warning.withAlphaComponent(0.35)
        for range in matches[min(from, matches.count)...] { layout.addTemporaryAttribute(.backgroundColor, value: mark, forCharacterRange: range) }
    }

    @objc private func goNext() {
        guard !matches.isEmpty else { return }
        go(to: (match + 1) % matches.count)
    }

    @objc private func goPrevious() {
        guard !matches.isEmpty else { return }
        go(to: (match - 1 + matches.count) % matches.count)
    }

    /// Stops following, so new lines don't scroll the match away.
    private func go(to index: Int) {
        match = index
        follow.state = .off
        let range = matches[index]
        text.scrollRangeToVisible(range)
        text.showFindIndicator(for: range)
        showCount()
    }

    private func showCount() {
        let more = matches.count >= Self.maxMatches ? "+" : ""
        found.stringValue = search.stringValue.isEmpty ? "" : matches.isEmpty ? "No matches"
            : match >= 0 ? "\(match + 1) of \(matches.count)\(more)" : "\(matches.count)\(more) matches"
        previous.isEnabled = !matches.isEmpty
        next.isEnabled = !matches.isEmpty
    }
}

// MARK: - Config

final class ConfigWindow: NSObject, NSTextViewDelegate, NSWindowDelegate, TabPage {
    let view: NSView
    let undoManager = UndoManager()
    var dirtyChanged: () -> Void = {}
    /// Brings the page to the front: its tab in the main window (set by it), or its own window.
    var present: () -> Void = {}
    private var window: NSWindow? // only for a page of its own (Edit as JSON…)
    let text: NSTextView
    let status = spacerLabel()
    private let url: URL
    private let restart: () -> Void
    private let problem: (String) -> String?
    private let savedMessage: String
    private var loaded = ""
    private var readable = false
    private let save: NSButton
    private let revert = NSButton(title: "Revert", target: nil, action: nil)

    var isDirty: Bool { readable && text.string != loaded }

    /// Edits a JSON file: the host's config by default, which restarts the host on save. `problem` checks the text
    /// before it's saved; `restart` runs after a save. With a `title` it's a window of its own, otherwise a tab. `header`
    /// goes above the text (the Configuration tab's logging rules).
    init(path: String, title: String? = nil, header: NSView? = nil, saveTitle: String = "Save & Restart Host",
         autosave: String = "config", savedMessage: String = "Saved. Restarting host.",
         problem: @escaping (String) -> String? = configProblem, restart: @escaping () -> Void) {
        url = URL(fileURLWithPath: path)
        self.restart = restart
        self.problem = problem
        self.savedMessage = savedMessage
        save = NSButton(title: saveTitle, target: nil, action: nil)
        let scroll: NSScrollView
        (scroll, text) = makeTextView(editable: true)
        var content: NSView = scroll
        if let header {
            let stack = NSStackView(views: [header, scroll])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 10
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            content = stack
        }
        view = makePage(content: content, bar: [status, revert, save])
        if let title { window = makeWindow(title: title, autosave: autosave, page: view) }
        super.init()
        followTheme(window, textViews: [text]) { [weak self] in
            self?.text.textColor = Theme.editorText
            self?.update()
        }
        text.delegate = self
        if let window {
            window.delegate = self
            present = { [weak self, weak window] in
                self?.willShow()
                NSApp.activate(ignoringOtherApps: true)
                window?.makeKeyAndOrderFront(nil)
            }
        }
        save.target = self
        save.action = #selector(saveDocument)
        save.keyEquivalent = "s"
        save.keyEquivalentModifierMask = .command
        revert.target = self
        revert.action = #selector(reload)
    }

    func show() { present() }

    func willShow() {
        if !isDirty { reload() }
    }

    /// The host can rewrite its config, so pick that up unless there are edits to lose.
    func windowDidBecomeKey() {
        if !isDirty, let disk = try? String(contentsOf: url, encoding: .utf8), disk != loaded { reload() }
    }

    func windowDidBecomeKey(_ notification: Notification) { windowDidBecomeKey() }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { undoManager }

    /// Only for a window of its own: a tab keeps its edits when the window closes, and only quitting asks.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard confirmDiscard() else { return false }
        reload()
        return true
    }

    func textDidChange(_ notification: Notification) { update() }

    func confirmDiscard() -> Bool {
        guard isDirty else { return true }
        present()
        return ask("Discard unsaved configuration changes?", "Discard")
    }

    @objc func reload() {
        do {
            loaded = try String(contentsOf: url, encoding: .utf8)
            readable = true
            text.string = loaded
        } catch {
            loaded = ""
            readable = false
            text.string = ""
            status.stringValue = error.localizedDescription
        }
        text.isEditable = readable
        text.undoManager?.removeAllActions()
        update()
    }

    @objc func saveDocument() {
        guard isDirty else { return }
        if let problem = problem(text.string) {
            status.stringValue = problem
            return
        }
        do {
            let disk = try String(contentsOf: url, encoding: .utf8)
            if disk != loaded, !ask("The file changed on disk since you opened it. Overwrite it?", "Overwrite") { return }
            try Data(disk.utf8).write(to: URL(fileURLWithPath: url.path + ".bak"))
            // In place, not atomic, to keep the file's permissions and attributes.
            let contents = text.string
            try Data(contents.utf8).write(to: url)
            loaded = contents
            update()
            status.stringValue = savedMessage
            restart()
        } catch {
            status.stringValue = "Not saved: \(error.localizedDescription)"
        }
    }

    private func update() {
        save.isEnabled = isDirty
        revert.isEnabled = isDirty
        window?.isDocumentEdited = isDirty
        dirtyChanged()
        guard readable else { return }
        let problem = self.problem(text.string)
        status.stringValue = problem ?? (isDirty ? "Unsaved changes" : "")
        status.textColor = problem == nil ? Theme.secondaryText : Theme.problem
    }

    private func ask(_ message: String, _ button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// The logging rules, above the Configuration tab's JSON: fixed in the code (`LogStore`, `telemetry.rs`,
/// `meeting-doctor.sh`; CLAUDE.md, "Diagnostic output"), so shown, not edited. Read again each time the tab shows.
final class LoggingSummary: NSTextField {
    private var folder: URL = URL(fileURLWithPath: "/")

    convenience init(folder: URL) {
        self.init(wrappingLabelWithString: "")
        self.folder = folder
        followTheme(nil, textViews: []) { [weak self] in self?.refresh() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { refresh() }
    }

    private func refresh() {
        let files = FileManager.default
        let names = ((try? files.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("qmk-") }
        let bytes = names.reduce(Int64(0)) { sum, name in
            sum + (((try? files.attributesOfItem(atPath: folder.appendingPathComponent(name).path))?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        let size = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        let perLog = size(Int64(LogStore.maxFileSize) * Int64(LogStore.keep))
        let heading = NSAttributedString(string: "Logging  ", attributes: [.font: Theme.sectionHeading, .foregroundColor: Theme.text])
        let rules = "\((folder.path as NSString).abbreviatingWithTildeInPath)/qmk-*. Each log rolls over at \(size(Int64(LogStore.maxFileSize))) "
            + "to <name>.1, .2 …, \(LogStore.keep) files at most (~\(perLog) a log). Meeting doctor reports: the newest "
            + "\(LogStore.keep) files, \(perLog) at most. Now: \(size(bytes)) in \(names.count) files. Fixed in the app, not set here."
        let text = NSMutableAttributedString(attributedString: heading)
        text.append(NSAttributedString(string: rules, attributes: [.font: Theme.small, .foregroundColor: Theme.secondaryText]))
        attributedStringValue = text
    }
}
