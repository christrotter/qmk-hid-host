import AppKit

// The keyboard backup, as the menu-bar app shows it (keyboard files phase 4b; the design is the firmware's
// keyboard-files.md). The host does the syncing (src/sync/) and reports in sync-status.json next to the config; this
// app shows that in the menu, asks the user when a profile changed on both sides and answers in sync-decision.json,
// and lets them restore a snapshot the host kept from before a pull or merge.

struct SyncConflict: Decodable, Equatable {
    let file: String
    let name: String            // a profile, "(version)" for a top-level setting, or "(whole file)"
    let keyboardWriter: String  // the Mac that wrote the keyboard's copy
    let keyboardMtime: UInt32
    let local: String           // pretty JSON, empty if deleted on that side
    let keyboard: String
}

struct SyncPull: Decodable, Equatable {
    let file: String
    let from: String
    let at: String
}

struct SyncProgress: Decodable, Equatable {
    let done: Double  // bytes moved so far in this pass
    let total: Double // bytes the pass moves in all
}

struct SyncStatus: Decodable, Equatable {
    let state: String // idle, syncing, synced, pulled, conflict, no-storage, offline, error
    let detail: String
    let at: String    // local time, "2026-12-09T14:02:33"
    let conflicts: [SyncConflict]
    let lastPull: SyncPull?
    let progress: SyncProgress? // set while a pass is moving files (host from 2026-12-11)
}

private let statusDecoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return decoder
}()

private let stampFormat: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
    return f
}()

/// The App Profiles tab's backup row, in the section along the bottom of the tab: after a save or Sync Now, how the
/// host's sync with the keyboard goes, as a progress bar like the keyboard's fins. It reads sync-status.json every 0.25 s
/// while the file changes. The host backs a file up 1.5 s after it last changed, and Sync Now (sync-request.json)
/// within its next 0.5 s tick; it writes "syncing" with the pass's progress as it goes, and the pass's last status
/// without progress when it's done. A status from before the save or request is never taken as its result.
final class BackupBar: NSStackView {
    private enum Follow { case save, syncNow }
    private let label = NSTextField(labelWithString: "")
    private let bar = PixelProgressBar()
    private let syncButton = ThemedButton(title: "Sync Now", target: nil, action: nil)
    private let url: URL
    private let requestURL: URL
    private var timer: Timer?
    private var modified: Date?
    private var status: SyncStatus?
    private var followFrom: Date? // a save or request whose sync is being followed
    private var follow = Follow.save
    private var themeObserver: NSObjectProtocol?
    private static let noAnswer: TimeInterval = 8 // after a save, how long before the keyboard counts as not answering

    init(configPath: String) {
        let dir = URL(fileURLWithPath: configPath).deletingLastPathComponent()
        url = dir.appendingPathComponent("sync-status.json")
        requestURL = dir.appendingPathComponent("sync-request.json")
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        distribution = .fill
        spacing = 12
        let text = NSStackView(views: [label, bar])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 4
        text.setContentHuggingPriority(.init(1), for: .horizontal) // the text takes the row, Sync Now at its right
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        for v in [label, bar] {
            v.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true
        }
        bar.heightAnchor.constraint(equalToConstant: 18).isActive = true
        syncButton.target = self
        syncButton.action = #selector(syncNow)
        syncButton.toolTip = "Compare every file with the keyboard's copy now"
        syncButton.setContentHuggingPriority(.required, for: .horizontal)
        addArrangedSubview(text)
        addArrangedSubview(syncButton)
        applyTheme()
        themeObserver = NotificationCenter.default.addObserver(forName: Theme.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.applyTheme()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.poll() }
        poll()
        update() // with no status file yet, poll sees no change
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        timer?.invalidate()
        themeObserver.map(NotificationCenter.default.removeObserver)
    }

    /// A profile was just saved: follow its backup.
    func saved() {
        followFrom = Date()
        follow = .save
        update()
    }

    /// Ask the host to compare every file with the keyboard now, and follow how it goes.
    @objc func syncNow() {
        do {
            try Data("{}".utf8).write(to: requestURL, options: .atomic)
        } catch {
            show("Couldn't ask the host to sync: \(error.localizedDescription)", nil, bar: false)
            return
        }
        followFrom = Date()
        follow = .syncNow
        update()
    }

    private func applyTheme() {
        label.font = Theme.label
        label.textColor = Theme.secondaryText
        bar.needsDisplay = true
    }

    private func poll() {
        let now = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if now != modified {
            modified = now
            status = (try? Data(contentsOf: url)).flatMap { try? statusDecoder.decode(SyncStatus.self, from: $0) }
            update()
        } else if followFrom != nil {
            update() // the wait for an answer runs out without the file changing
        }
    }

    private func show(_ text: String, _ fraction: Double?, bar shown: Bool = true) {
        label.stringValue = text
        bar.showsBar = shown
        bar.fraction = fraction
    }

    private func update() {
        syncButton.isEnabled = !(follow == .syncNow && followFrom != nil)
        guard let from = followFrom else {
            if label.stringValue.isEmpty || !bar.showsBar { idle() }
            return
        }
        let news: Bool
        switch follow {
        // the status is stamped to the second; one written in the second of the save could be from before it
        case .save: news = status.flatMap { stampFormat.date(from: $0.at) }.map { $0 >= from.addingTimeInterval(1).rounded(.down) } ?? false
        // the host answers within a second, so the file's own (sub-second) time tells
        case .syncNow: news = modified.map { $0 > from } ?? false
        }
        let saving = follow == .save
        guard let s = status, news else {
            if Date().timeIntervalSince(from) < Self.noAnswer {
                show(saving ? "Saved. Backing up to the keyboard…" : "Syncing with the keyboard…", nil)
            } else {
                show(saving ? "Saved on this Mac. The keyboard hasn't answered; it's backed up when it connects."
                            : "The host hasn't answered. Is it running?", nil, bar: false)
                done()
            }
            return
        }
        if let p = s.progress, p.total > 0 {
            show("\(saving ? "Backing up to" : "Syncing with") the keyboard…  \(Int(min(1, p.done / p.total) * 100))%", p.done / p.total)
            return
        }
        switch s.state {
        case "syncing": show(saving ? "Backing up to the keyboard…" : "Syncing with the keyboard…", nil)
        case "synced", "pulled", "idle":
            show(saving ? "Saved and backed up to the keyboard at \(hourMinute(s.at))."
                        : "Synced with the keyboard at \(hourMinute(s.at))\(s.state == "pulled" ? ": took \(s.detail)" : "").", 1)
            done()
        case "conflict":
            show("\(saving ? "Saved. " : "")The keyboard has a different change to it: see Keyboard backup in the menu.", nil, bar: false)
            done()
        default:
            show("\(saving ? "Saved on this Mac. " : "")Keyboard backup: \(s.detail).", nil, bar: false)
            done()
        }
    }

    private func done() {
        followFrom = nil
        syncButton.isEnabled = true
    }

    /// Nothing being followed: the last backup, as the menu shows it.
    private func idle() {
        guard let s = status else {
            show("Keyboard backup: no news from the host yet.", nil, bar: false)
            return
        }
        switch s.state {
        case "synced", "pulled", "idle": show("Keyboard backup: \(s.detail) (\(hourMinute(s.at))).", nil, bar: false)
        case "syncing": show("Backing up to the keyboard…", s.progress.map { $0.done / max(1, $0.total) })
        default: show("Keyboard backup: \(s.state), \(s.detail).", nil, bar: false)
        }
    }
}

private extension Date {
    func rounded(_ rule: FloatingPointRoundingRule) -> Date {
        Date(timeIntervalSinceReferenceDate: timeIntervalSinceReferenceDate.rounded(rule))
    }
}

private let wholeFile = "(whole file)"
private let syncedFiles = ["profiles.json", "profiles-history.json", "qmk-hid-host.json"] // the host's FILES
private let snapshotsKept = 5 // the host's SNAPSHOTS

private func hourMinute(_ stamp: String) -> String {
    // "2026-12-09T14:02:33" -> "14:02"
    String(stamp.suffix(8).prefix(5))
}

/// Reads sync-status.json every couple of seconds (the host rewrites it as it works). Main thread only.
final class SyncMonitor {
    private let dir: URL
    private(set) var status: SyncStatus?
    var onChange: (() -> Void)?
    var onNewConflict: ((SyncStatus) -> Void)?
    private var timer: Timer?
    private var shownConflicts: [SyncConflict] = []

    init(configPath: String) {
        dir = URL(fileURLWithPath: configPath).deletingLastPathComponent()
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.poll() }
        poll()
    }

    private func poll() {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let latest = (try? Data(contentsOf: dir.appendingPathComponent("sync-status.json"))).flatMap { try? decoder.decode(SyncStatus.self, from: $0) }
        guard latest != status else { return }
        status = latest
        onChange?()
        // ask once per conflict; "Decide Later" leaves it in the menu
        if let latest, latest.state == "conflict", !latest.conflicts.isEmpty, latest.conflicts != shownConflicts {
            shownConflicts = latest.conflicts
            onNewConflict?(latest)
        }
    }

    var hasConflict: Bool { status?.state == "conflict" && !(status?.conflicts.isEmpty ?? true) }

    /// The menu's lines about the backup.
    var menuLines: [String] {
        guard let s = status else { return ["Keyboard backup: not started yet"] }
        let time = hourMinute(s.at)
        var lines: [String]
        switch s.state {
        case "idle": lines = ["Keyboard backup: waiting for the keyboard"]
        case "syncing": lines = ["Keyboard backup: syncing \(s.detail)…"]
        case "synced": lines = ["Keyboard backup: up to date (\(time))"]
        case "pulled": lines = ["Keyboard backup: pulled \(s.detail) (\(time))"]
        case "conflict": lines = ["Keyboard backup: needs a decision"]
        case "no-storage": lines = ["Keyboard backup: no storage on the keyboard"]
        case "offline": lines = ["Keyboard backup: keyboard not answering"]
        default: lines = ["Keyboard backup: error, \(s.detail)"]
        }
        if let pull = s.lastPull, s.state != "pulled" {
            lines.append("Last pulled \(pull.file) from \(pull.from) at \(hourMinute(pull.at))")
        }
        return lines
    }

    /// The user's answer: names to take from the keyboard; the rest keep this Mac's side.
    func decide(file: String, keepKeyboard: [String]) {
        let decision: [String: Any] = ["file": file, "keep_keyboard": keepKeyboard]
        guard let data = try? JSONSerialization.data(withJSONObject: decision) else { return }
        try? data.write(to: dir.appendingPathComponent("sync-decision.json"), options: .atomic)
    }
}

// MARK: - Conflicts

private func sideBySide(_ left: String, _ leftTitle: String, _ right: String, _ rightTitle: String) -> NSView {
    func column(_ text: String, _ title: String) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = Theme.heading
        let (scroll, view) = makeTextView(editable: false)
        view.string = text.isEmpty ? "(deleted)" : text
        scroll.heightAnchor.constraint(equalToConstant: 260).isActive = true
        let stack = NSStackView(views: [label, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }
    let row = NSStackView(views: [column(left, leftTitle), column(right, rightTitle)])
    row.distribution = .fillEqually
    row.spacing = 12
    row.frame = NSRect(x: 0, y: 0, width: 680, height: 290)
    return row
}

/// One alert per conflict, each showing both sides; the answers go to the host together. Decide Later stops without
/// answering, and the conflict stays in the menu.
func resolveSyncConflicts(_ status: SyncStatus, monitor: SyncMonitor) {
    guard let file = status.conflicts.first?.file else { return }
    var keepKeyboard: [String] = []
    for (index, c) in status.conflicts.enumerated() {
        let alert = NSAlert()
        let what = c.name == wholeFile ? c.file : (c.name.hasPrefix("(") ? "The \(c.name) setting in \(c.file)" : "The “\(c.name)” profile")
        alert.messageText = "\(what) changed on this Mac and on \(c.keyboardWriter)"
        var info = "Keep which version? It goes to both this Mac and the keyboard."
        if status.conflicts.count > 1 { info += " (\(index + 1) of \(status.conflicts.count))" }
        info += "\n\nThe one you don't keep can still be recovered: this Mac's from Backup History, the keyboard's as an older version on the keyboard."
        alert.informativeText = info
        alert.addButton(withTitle: "Keep This Mac's")
        alert.addButton(withTitle: "Keep \(c.keyboardWriter)'s")
        alert.addButton(withTitle: "Decide Later")
        alert.accessoryView = sideBySide(c.local, "This Mac", c.keyboard, "\(c.keyboardWriter) (on the keyboard)")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: break
        case .alertSecondButtonReturn: keepKeyboard.append(c.name)
        default: return
        }
    }
    monitor.decide(file: file, keepKeyboard: keepKeyboard)
}

// MARK: - Backup history

/// The snapshots the host keeps in sync/snapshots/<file>/ (this Mac's copy from just before a pull or merge replaced it),
/// newest first, with a preview and Restore.
final class BackupHistoryWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate, TabPage {
    private struct Snapshot {
        let file: String
        let url: URL
        let title: String
    }

    let view: NSView
    let undoManager = UndoManager()
    private let dir: URL
    private let restartHost: () -> Void
    private let table = NSTableView()
    private let preview: NSTextView
    private let status = spacerLabel()
    private let restore = NSButton(title: "Restore…", target: nil, action: nil)
    private var snapshots: [Snapshot] = []

    init(configPath: String, restartHost: @escaping () -> Void) {
        dir = URL(fileURLWithPath: configPath).deletingLastPathComponent()
        self.restartHost = restartHost
        let column = NSTableColumn(identifier: .init("snapshot"))
        column.title = "Saved before"
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 34
        let list = NSScrollView()
        list.documentView = table
        list.hasVerticalScroller = true
        let (previewScroll, previewText) = makeTextView(editable: false)
        preview = previewText
        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(list)
        split.addArrangedSubview(previewScroll)
        list.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        split.setHoldingPriority(.init(260), forSubviewAt: 0) // the list keeps its width; the preview takes the rest
        view = makePage(content: split, bar: [status, restore])
        super.init()
        followTheme(nil, textViews: [preview]) { [weak self] in
            self?.preview.textColor = Theme.editorText
            self?.status.textColor = Theme.secondaryText
        }
        table.dataSource = self
        table.delegate = self
        restore.target = self
        restore.action = #selector(restoreSelected)
        restore.isEnabled = false
    }

    func willShow() { reload() }

    private func reload() {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let shown = DateFormatter()
        shown.dateStyle = .medium
        shown.timeStyle = .medium
        let reasons = ["pull": "a pull", "merge": "a merge", "decision": "a sync decision", "restore": "a restore"]
        var all: [(Date, Snapshot)] = []
        for file in syncedFiles {
            let folder = dir.appendingPathComponent("sync/snapshots/\(file)")
            for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                let name = url.lastPathComponent // 20261209-140233-pull
                guard let date = formatter.date(from: String(name.prefix(15))) else { continue }
                let reason = reasons[String(name.dropFirst(16))] ?? String(name.dropFirst(16))
                all.append((date, Snapshot(file: file, url: url, title: "\(file)\n\(shown.string(from: date)), before \(reason)")))
            }
        }
        snapshots = all.sorted { $0.0 > $1.0 }.map { $0.1 }
        table.reloadData()
        preview.string = ""
        restore.isEnabled = false
        status.stringValue = snapshots.isEmpty ? "No snapshots yet: one is kept each time a pull or merge replaces a file here." : ""
    }

    func numberOfRows(in tableView: NSTableView) -> Int { snapshots.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let label = NSTextField(wrappingLabelWithString: snapshots[row].title)
        label.maximumNumberOfLines = 2
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        guard row >= 0, row < snapshots.count else {
            preview.string = ""
            restore.isEnabled = false
            return
        }
        preview.string = (try? String(contentsOf: snapshots[row].url, encoding: .utf8)) ?? "(can't read this snapshot)"
        restore.isEnabled = true
    }

    @objc private func restoreSelected() {
        let row = table.selectedRow
        guard row >= 0, row < snapshots.count else { return }
        let snap = snapshots[row]
        let alert = NSAlert()
        alert.messageText = "Replace this Mac's \(snap.file) with this version?"
        alert.informativeText = "The current \(snap.file) is saved here first, and the host then backs the restored one up to the keyboard."
            + (snap.file == "qmk-hid-host.json" ? " The host restarts to use it." : "")
        alert.addButton(withTitle: "Restore")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let target = dir.appendingPathComponent(snap.file)
        do {
            let data = try Data(contentsOf: snap.url)
            if let current = try? Data(contentsOf: target), current != data { saveSnapshot(current, of: snap.file) }
            try data.write(to: target, options: .atomic)
            if snap.file == "qmk-hid-host.json" { restartHost() }
            reload()
            status.stringValue = "Restored \(snap.file)."
        } catch {
            status.stringValue = "Couldn't restore: \(error.localizedDescription)"
        }
    }

    /// Named like the host's, so the two sort together, and pruned to the same count.
    private func saveSnapshot(_ data: Data, of file: String) {
        let folder = dir.appendingPathComponent("sync/snapshots/\(file)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        try? data.write(to: folder.appendingPathComponent("\(formatter.string(from: Date()))-restore"))
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        for old in names.dropLast(snapshotsKept) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(old))
        }
    }
}
