import AppKit

/// The Settings tab's Host section: the host's `qmk-hid-host.json` as fields (WLED's address, the reconnect delay, the
/// devices), saved with Save & Restart Host. Only the keys it shows change: any other key in the file, and a device's
/// other fields (`usage`, `usagePage`), are kept as they are. Edit as JSON… is for the rest of the file.
/// Adding and removing a device are undoable (the tab's undo manager); Revert goes back to the file.
final class HostConfigForm: NSObject, NSTextFieldDelegate {
    let endpoint = NSTextField()
    let test = ThemedButton(title: "Test", target: nil, action: nil)
    let testResult = NSTextField(wrappingLabelWithString:
        "WLED's JSON state address: the layer, mouse, meeting and sleep colours go there.")
    let delay = NSTextField()
    let delayNote = NSTextField(labelWithString: "ms after a device goes, before the host looks for it again (1,000 if empty)")
    /// The device rows, then Add Device.
    let devices = NSStackView()
    let status = spacerLabel()
    let revert = ThemedButton(title: "Revert", target: nil, action: nil)
    let save = ThemedButton(title: "Save & Restart Host", target: nil, action: nil)
    var dirtyChanged: () -> Void = {}

    /// What the form shows, to compare with the file.
    private struct Values: Equatable {
        struct Device: Equatable {
            var name: String
            var productId: String
            /// the board to use when more than one is plugged in (the host's boards.rs); "" is Automatic
            var serial: String = ""
        }
        var endpoint: String
        var delay: String
        var devices: [Device]
    }

    private struct Row {
        let name: NSTextField
        let productId: NSTextField
        let remove: ThemedButton
        /// The device's other keys in the file, kept as they are; `template` ({id, version}) is the board a new device
        /// was asked to be made from (the firmware's board-templates.md, phase 4).
        var extra: [String: Any]
        /// A keyboard's board: its template and version, and Upgrade….
        let template = NSTextField(labelWithString: "")
        let upgrade = ThemedButton(title: "Upgrade…", target: nil, action: nil)
        /// Which board of this kind the host uses: Automatic, or one by its serial (the firmware's multiple-boards.md).
        let board = ThemedPopUpButton()
        /// What the host is doing now: the board in use, the others it tells they're inactive (usb-devices.json).
        let live = NSTextField(wrappingLabelWithString: "")
    }
    /// usb-devices.json as last read, to refill the board popups only when it changes.
    private var usbDevicesText: String?
    private var popover: NSPopover?
    /// While the tab shows: the boards' templates are worked out again when git or this Mac's board changes (a commit
    /// that adds a template version, an upgrade, a save), not only when the rows are built.
    private var templateWatch: Timer?
    private var templateSignature: [Date?] = []

    private let url: URL
    private let restart: (NSTextField) -> Void
    private let undoManager: UndoManager
    private let addDevice = ThemedButton(title: "Add Device", target: nil, action: nil)
    private var rows: [Row] = []
    private var file: [String: Any] = [:]
    private var fileText = ""
    private var fileValues = Values(endpoint: "", delay: "", devices: [])
    private var readable = false
    private var fields: [NSTextField] { [endpoint, delay] + rows.flatMap { [$0.name, $0.productId] } }
    private var usbDevicesURL: URL { url.deletingLastPathComponent().appendingPathComponent("usb-devices.json") }

    /// `restart` restarts the host after a save, reporting on the label it's given.
    init(path: String, undoManager: UndoManager, restart: @escaping (NSTextField) -> Void) {
        url = URL(fileURLWithPath: path)
        self.undoManager = undoManager
        self.restart = restart
        super.init()
        endpoint.placeholderString = "http://10.0.0.1/json/state"
        endpoint.widthAnchor.constraint(equalToConstant: 320).isActive = true
        delay.placeholderString = "1000"
        delay.widthAnchor.constraint(equalToConstant: 80).isActive = true
        for f in [endpoint, delay] { f.delegate = self }
        testResult.textColor = Theme.secondaryText
        test.target = self
        test.action = #selector(testClicked)
        test.toolTip = "Asks WLED for its state at this address"
        devices.orientation = .vertical
        devices.alignment = .leading
        devices.spacing = 6
        addDevice.target = self
        addDevice.action = #selector(addClicked)
        addDevice.toolTip = "A keyboard or pedals for the host to open: its name in the log, and its USB product id"
        revert.target = self
        revert.action = #selector(revertClicked)
        save.target = self
        save.action = #selector(saveClicked)
        save.toolTip = "Writes qmk-hid-host.json (the old one kept as .bak) and restarts the host, which reads it at start"
        reload()
    }

    var isDirty: Bool { readable && values() != fileValues }

    /// Picks up the file again if it changed on disk (the JSON window, the host), unless there are edits to lose.
    func refreshFromDisk() {
        if !isDirty, (try? String(contentsOf: url, encoding: .utf8)) != fileText { reload() }
    }

    func applyTheme() {
        for row in rows { row.live.font = Theme.label }
        for f in fields {
            f.font = Theme.field
            f.textColor = Theme.text
        }
        for note in [delayNote, testResult] {
            note.font = Theme.isPixel ? Theme.small : .systemFont(ofSize: NSFont.smallSystemFontSize)
            if note !== testResult { note.textColor = Theme.secondaryText }
        }
        update()
    }

    /// Asks before quitting with unsaved edits.
    func confirmDiscard() -> Bool {
        guard isDirty else { return true }
        let alert = NSAlert()
        alert.messageText = "Discard unsaved host settings?"
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: the file

    private func reload() {
        do {
            fileText = try String(contentsOf: url, encoding: .utf8)
            file = try JSONSerialization.jsonObject(with: Data(fileText.utf8)) as? [String: Any] ?? [:]
            readable = true
            status.stringValue = ""
        } catch {
            file = [:]
            readable = false
            let path = (url.path as NSString).abbreviatingWithTildeInPath
            status.stringValue = "Can't read \(path): \(error.localizedDescription). Edit as JSON… to fix it."
        }
        let list = file["devices"] as? [[String: Any]] ?? []
        fileValues = Values(endpoint: file["apiEndpoint"] as? String ?? "",
                            delay: (file["reconnectDelay"] as? NSNumber).map { "\($0.int64Value)" } ?? "",
                            devices: list.map { .init(name: $0["name"] as? String ?? "", productId: $0["productId"] as? String ?? "",
                                                      serial: $0["serial"] as? String ?? "") })
        show(fileValues, extras: list.map { $0.filter { !["name", "productId", "serial"].contains($0.key) } })
        for f in fields { f.isEnabled = readable }
        undoManager.removeAllActions(withTarget: self)
        update()
    }

    private func values() -> Values {
        Values(endpoint: endpoint.stringValue.trimmingCharacters(in: .whitespaces),
               delay: delay.stringValue.trimmingCharacters(in: .whitespaces),
               devices: rows.map { .init(name: $0.name.stringValue.trimmingCharacters(in: .whitespaces),
                                         productId: $0.productId.stringValue.trimmingCharacters(in: .whitespaces),
                                         serial: $0.board.selectedItem?.representedObject as? String ?? "") })
    }

    /// The file with the form's values in it, as the host writes JSON (two spaces, `"key": value`), keys sorted.
    private func text() -> String? {
        let v = values()
        var out = file
        out["apiEndpoint"] = v.endpoint
        if let ms = Int(v.delay) { out["reconnectDelay"] = ms } else { out.removeValue(forKey: "reconnectDelay") }
        out["devices"] = zip(rows, v.devices).map { row, d -> [String: Any] in
            var device = row.extra
            if !d.name.isEmpty { device["name"] = d.name }
            device["productId"] = d.productId
            if !d.serial.isEmpty { device["serial"] = d.serial }
            return device
        }
        guard let data = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return json.replacingOccurrences(of: #"(?m)^(\s*"(?:[^"\\]|\\.)*") : "#, with: "$1: ", options: .regularExpression) + "\n"
    }

    /// What's wrong with the form, in its own words, or nil.
    private func problem() -> String? {
        let v = values()
        guard let u = URL(string: v.endpoint), ["http", "https"].contains(u.scheme?.lowercased() ?? ""), u.host != nil else {
            return "WLED's address must be a web address, like http://10.0.0.1/json/state."
        }
        if !v.delay.isEmpty, Int(v.delay).map({ $0 >= 0 }) != true { return "The reconnect delay must be a whole number of ms." }
        if v.devices.isEmpty { return "The host needs at least one device." }
        for (i, d) in v.devices.enumerated() where d.productId.range(of: "^(0x)?[0-9a-fA-F]{1,4}$", options: .regularExpression) == nil {
            return "Device \(i + 1)'s product id must be hex, like 0xf022."
        }
        guard let text = text() else { return "The form couldn't be written as JSON." }
        return configProblem(text)
    }

    // MARK: the rows

    private func show(_ v: Values, extras: [[String: Any]]) {
        endpoint.stringValue = v.endpoint
        delay.stringValue = v.delay
        rows.forEach { row in [row.name, row.productId, row.remove, row.template, row.upgrade, row.board, row.live].forEach { $0.removeFromSuperview() } }
        devices.arrangedSubviews.forEach { $0.removeFromSuperview() }
        rows = zip(v.devices, extras).map { makeRow($0, extra: $1) }
        for row in rows {
            row.upgrade.target = self
            row.upgrade.action = #selector(upgradeClicked(_:))
            let line = NSStackView(views: [row.name, row.productId, row.remove, row.template, row.upgrade])
            line.spacing = 8
            devices.addArrangedSubview(line)
            let board = NSStackView(views: [row.board, row.live])
            board.spacing = 8
            board.alignment = .firstBaseline
            board.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 4, right: 0)
            devices.addArrangedSubview(board)
        }
        devices.addArrangedSubview(addDevice)
        usbDevicesText = nil
        refreshBoards()
        // the file's choice, now the popups have it
        for (row, d) in zip(rows, v.devices) { selectBoard(row, serial: d.serial) }
        applyTheme()
        refreshTemplates()
    }

    // MARK: the boards' templates

    func didShow() {
        refreshTemplatesIfChanged()
        templateWatch?.invalidate()
        templateWatch = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refreshTemplatesIfChanged()
            self?.refreshBoards()
        }
    }

    func didHide() {
        templateWatch?.invalidate()
        templateWatch = nil
    }

    // the git index (a commit, a checkout) and this Mac's board, by their modification times
    private func refreshTemplatesIfChanged() {
        let modified = { (url: URL?) in url.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date } }
        let now = [modified(BoardTemplates.gitIndex), modified(HomeBase.layersFile)] // the path alone: board parses the file
        guard now != templateSignature else { return }
        templateSignature = now
        refreshTemplates()
    }

    /// Whether a row is a keyboard's: its name is a keyboard definition's id, or it was given a template.
    private func isKeyboard(_ row: Row) -> Bool {
        let name = row.name.stringValue.trimmingCharacters(in: .whitespaces)
        return row.extra["template"] != nil || Devices.available("keyboard").contains { $0.id == name }
    }

    /// Each keyboard row's Template and Version: this Mac's board's (layers.json names them), what a new device asked
    /// for, and Upgrade… when the repo has a newer version, or the board names none.
    func refreshTemplates() {
        let board = BoardTemplates.board
        let image = BoardTemplates.image
        let templates = BoardTemplates.available
        for row in rows {
            let keyboard = isKeyboard(row)
            row.template.isHidden = !keyboard
            row.upgrade.isHidden = true
            guard keyboard else { continue }
            row.template.font = Theme.label
            row.template.textColor = Theme.secondaryText
            let wanted = row.extra["template"] as? [String: Any]
            let id = board?.id ?? wanted?["id"] as? String ?? templates.first?.id
            let template = templates.first { $0.id == id }
            let name = template?.name ?? id ?? "no template"
            var text = board?.version.map { "\(name) \($0)" } ?? "\(name), version unknown"
            if let w = wanted?["version"] as? String, w != board?.version { text += " (asked for \(w))" }
            row.template.stringValue = text
            row.template.toolTip = "The template and version this Mac's board (layers.json) is made from"
                + (image.map { ". The keyboard's firmware is built from \($0.version)" } ?? "")
            guard let template, FirmwareRepo.url != nil else { continue }
            let versions = BoardTemplates.versions(template.id)
            let newer = board?.version.map { v in versions.contains { BoardTemplates.newer($0.version, than: v) } } ?? !versions.isEmpty
            row.upgrade.isHidden = !newer
            let target = (wanted?["version"] as? String).flatMap { w in board?.version.map { BoardTemplates.newer(w, than: $0) } == true ? w : nil }
            row.upgrade.title = target.map { "Upgrade to \($0)…" } ?? "Upgrade…"
            row.upgrade.toolTip = "Take a newer version of the template into the board: keys you haven't changed take it, and you answer Yes or No for each you have"
            row.upgrade.wantsAttention = target != nil
        }
    }

    @objc private func upgradeClicked(_ sender: ThemedButton) {
        guard let row = rows.first(where: { $0.upgrade === sender }) else { return }
        let id = BoardTemplates.board?.id ?? (row.extra["template"] as? [String: Any])?["id"] as? String
        guard let template = BoardTemplates.available.first(where: { $0.id == id }) ?? BoardTemplates.available.first else { return }
        let wanted = (row.extra["template"] as? [String: Any])?["version"] as? String
        let controller = UpgradeController(template: template, preferred: wanted, undo: undoManager)
        let popover = NSPopover()
        popover.behavior = .semitransient
        popover.contentViewController = controller
        controller.popover = popover
        controller.done = { [weak self] text in
            self?.status.stringValue = text
            self?.refreshTemplates()
        }
        self.popover = popover
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    /// A new device: which template and version its board is made from, kept in its entry as `template`.
    private func askTemplate(for index: Int) {
        guard index < rows.count, !BoardTemplates.available.isEmpty else { return }
        let controller = NewDeviceTemplateController()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        controller.popover = popover
        controller.chosen = { [weak self] choice in
            guard let self, index < self.rows.count else { return }
            if let choice { self.rows[index].extra["template"] = ["id": choice.id, "version": choice.version] }
            else { self.rows[index].extra["template"] = nil }
            self.refreshTemplates()
            self.update()
        }
        self.popover = popover
        popover.show(relativeTo: addDevice.bounds, of: addDevice, preferredEdge: .maxY)
    }

    private func makeRow(_ d: Values.Device, extra: [String: Any]) -> Row {
        let name = NSTextField(string: d.name), productId = NSTextField(string: d.productId)
        name.placeholderString = "arcboard_mk22"
        name.toolTip = "The device's name in the host's log (<name>: connected), and the board the Keyboard tab draws for it"
        productId.placeholderString = "0xf022"
        productId.toolTip = "Its USB product id, in hex"
        name.widthAnchor.constraint(equalToConstant: 220).isActive = true
        productId.widthAnchor.constraint(equalToConstant: 90).isActive = true
        for f in [name, productId] {
            f.delegate = self
            f.isEnabled = readable
        }
        let remove = ThemedButton(title: "−", target: self, action: #selector(removeClicked(_:)))
        remove.toolTip = "Remove this device"
        let row = Row(name: name, productId: productId, remove: remove, extra: extra)
        row.board.target = self
        row.board.action = #selector(boardChanged(_:))
        row.board.toolTip = "Which of these the host uses when more than one is plugged in, by its board id: its left half's serial, which the config screen's GENERAL tab shows (SERIAL on the left half, OTHER on the right). "
            + "Automatic: the one connected, the only one plugged in, or the one this Mac synced with last. The others show INACTIVE"
        row.live.preferredMaxLayoutWidth = 420
        row.board.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        selectBoard(row, serial: d.serial)
        return row
    }

    /// Puts the rows back as they were before an add or a remove, and registers the way back again.
    private func change(to v: Values, extras: [[String: Any]]) {
        let before = values(), beforeExtras = rows.map(\.extra)
        undoManager.registerUndo(withTarget: self) { $0.change(to: before, extras: beforeExtras) }
        show(v, extras: extras)
        update()
    }

    @objc private func addClicked() {
        var v = values()
        v.devices.append(.init(name: "", productId: ""))
        undoManager.setActionName("Add Device")
        change(to: v, extras: rows.map(\.extra) + [[:]])
        if let last = rows.last { devices.window?.makeFirstResponder(last.name) }
        askTemplate(for: rows.count - 1)
    }

    @objc private func removeClicked(_ sender: NSButton) {
        guard let i = rows.firstIndex(where: { $0.remove === sender }) else { return }
        var v = values(), extras = rows.map(\.extra)
        v.devices.remove(at: i)
        extras.remove(at: i)
        undoManager.setActionName("Remove Device")
        change(to: v, extras: extras)
    }

    func controlTextDidChange(_ obj: Notification) { update() }

    private func update() {
        let dirty = isDirty
        let problem = readable ? self.problem() : nil
        save.isEnabled = dirty && problem == nil
        revert.isEnabled = dirty
        addDevice.isEnabled = readable
        rows.forEach { $0.remove.isEnabled = readable; $0.board.isEnabled = readable }
        if readable {
            status.stringValue = problem ?? (dirty ? "Unsaved changes" : "")
            status.textColor = problem == nil ? Theme.secondaryText : Theme.problem
        } else {
            status.textColor = Theme.problem
        }
        save.wantsAttention = dirty && problem == nil
        dirtyChanged()
    }

    // MARK: the boards (multiple-boards.md)

    @objc private func boardChanged(_ sender: NSPopUpButton) { update() }

    /// Fills a row's popup: Automatic, the board its entry names, and every one of its kind plugged in; then picks
    /// `serial` ("" Automatic).
    /// Boards are listed by board id (the left half's serial, once the host has learned it; else the serial plugged
    /// in), so a board is one item whichever half has the cable; a serial the entry names is shown as its board.
    private func selectBoard(_ row: Row, serial wanted: String) {
        let name = row.name.stringValue.trimmingCharacters(in: .whitespaces)
        let entry = UsbDevices.read(usbDevicesURL)?.entries.first { $0.name == name }
        let devices = (entry?.devices ?? []).filter { !$0.serial.isEmpty }
        let pickBoard = entry?.wanted.flatMap { $0.caseInsensitiveCompare(wanted) == .orderedSame ? entry?.wantedBoard : nil }
        let serial = devices.first { $0.serial.caseInsensitiveCompare(wanted) == .orderedSame }?.boardId ?? pickBoard ?? wanted
        var serials: [String] = []
        for d in devices where !serials.contains(where: { $0.caseInsensitiveCompare(d.boardId) == .orderedSame }) { serials.append(d.boardId) }
        if !serial.isEmpty, !serials.contains(where: { $0.caseInsensitiveCompare(serial) == .orderedSame }) { serials.insert(serial, at: 0) }
        let plugged = Set(devices.map { $0.boardId.uppercased() })
        row.board.removeAllItems()
        row.board.addItem(withTitle: "Board: Automatic")
        row.board.lastItem?.representedObject = ""
        for s in serials {
            row.board.addItem(withTitle: "Board: \(formatSerial(s))" + (plugged.contains(s.uppercased()) ? "" : " (not plugged in)"))
            row.board.lastItem?.representedObject = s
        }
        let index = serials.firstIndex { $0.caseInsensitiveCompare(serial) == .orderedSame }.map { $0 + 1 } ?? 0
        row.board.selectItem(at: index)
        row.board.isEnabled = readable
    }

    /// The live line under each row, and the popups' boards, from usb-devices.json when it changed.
    func refreshBoards() {
        let text = try? String(contentsOf: usbDevicesURL, encoding: .utf8)
        guard text != usbDevicesText || text == nil else { return }
        usbDevicesText = text
        let devices = text.flatMap { UsbDevices.parse(Data($0.utf8)) }
        for row in rows {
            let chosen = row.board.selectedItem?.representedObject as? String ?? ""
            selectBoard(row, serial: chosen)
            row.live.font = Theme.label
            let name = row.name.stringValue.trimmingCharacters(in: .whitespaces)
            guard let entry = devices?.entries.first(where: { $0.name == name }) else {
                row.live.stringValue = devices == nil ? "The host hasn't said which boards it sees (it isn't running, or is older)." : ""
                row.live.textColor = Theme.secondaryText
                continue
            }
            let others = entry.devices.filter { $0.state == "inactive" }.map { describeBoard($0.boardId, serial: $0.serial) }
            var line: String
            if let active = entry.active {
                line = "In use: \(describeBoard(entry.activeBoard ?? active, serial: active)) (\(entry.reason))."
            } else if entry.devices.isEmpty {
                line = entry.wanted == nil ? "Not plugged in." : "Its board isn't plugged in."
            } else {
                line = "None in use: \(entry.reason)."
            }
            if !others.isEmpty { line += " Also plugged in, shown INACTIVE: " + others.joined(separator: ", ") + "." }
            if entry.devices.contains(where: { $0.state == "unusable" }) { line += " One sends no serial, so it can't be told apart." }
            row.live.stringValue = line
            row.live.textColor = entry.active == nil && !entry.devices.isEmpty ? Theme.problem : Theme.secondaryText
        }
    }

    // MARK: actions

    @objc private func revertClicked() { reload() }

    @objc private func saveClicked() {
        guard isDirty, problem() == nil, let contents = text() else { return }
        do {
            let disk = try String(contentsOf: url, encoding: .utf8)
            guard disk == fileText else {
                status.stringValue = "The file changed on disk since it was read: Revert to load it, or Edit as JSON… to merge by hand."
                status.textColor = Theme.problem
                return
            }
            try Data(disk.utf8).write(to: URL(fileURLWithPath: url.path + ".bak"))
            try Data(contents.utf8).write(to: url) // in place, not atomic, to keep the file's permissions
            reload()
            restart(status)
        } catch {
            status.stringValue = "Not saved: \(error.localizedDescription)"
            status.textColor = Theme.problem
        }
    }

    @objc private func testClicked() {
        guard let u = URL(string: values().endpoint), u.host != nil else {
            testResult.stringValue = "Not a web address."
            testResult.textColor = Theme.problem
            return
        }
        testResult.stringValue = "Asking \(u.host ?? "")…"
        testResult.textColor = Theme.secondaryText
        var request = URLRequest(url: u)
        request.timeoutInterval = 2
        let start = Date()
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            let code = (response as? HTTPURLResponse)?.statusCode
            let state = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.testResult.stringValue = "No answer: \(error.localizedDescription)"
                    self.testResult.textColor = Theme.problem
                } else if code != 200 || state == nil {
                    self.testResult.stringValue =
                        "It answered in \(ms) ms, but not with WLED's state (HTTP \(code ?? 0)): is the address /json/state?"
                    self.testResult.textColor = Theme.problem
                } else {
                    let on = (state?["on"] as? Bool).map { $0 ? "on" : "off" } ?? "?"
                    let segments = (state?["seg"] as? [Any])?.count ?? 0
                    let bri = state?["bri"] as? Int ?? 0
                    self.testResult.stringValue = "WLED answered in \(ms) ms: \(on), brightness \(bri), \(segments) segments."
                    self.testResult.textColor = Theme.secondaryText
                }
            }
        }.resume()
    }
}

/// Follows a restart of the host after a save, on the label that said "Saved. Restarting host.", until the new host has
/// stayed up 2.5 s (a config it can't load makes it exit at once), it exited, or 20 s went by.
final class RestartWatch {
    /// The host's state and when it last started, from the app's supervisor; nil before it's set (the render).
    var host: (() -> (state: Supervisor.State, startedAt: Date))?
    private let restart: () -> Void
    private var timer: Timer?

    init(restart: @escaping () -> Void) { self.restart = restart }

    func restartHost(reportingOn label: NSTextField) {
        timer?.invalidate()
        guard let host else { return restart() }
        let before = host().state
        let asked = Date()
        restart()
        label.stringValue = "Saved. Restarting host…"
        label.textColor = Theme.secondaryText
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self, weak label] timer in
            guard let label, let (state, startedAt) = self?.host?() else { return timer.invalidate() }
            let done = { (text: String, problem: Bool) in
                label.stringValue = text
                label.textColor = problem ? Theme.problem : Theme.secondaryText
                timer.invalidate()
            }
            let waited = Date().timeIntervalSince(asked)
            switch state {
            case .running(let pid) where state != before && startedAt > asked:
                guard Date().timeIntervalSince(startedAt) >= 2.5 else { return }
                let time = DateFormatter.localizedString(from: startedAt, dateStyle: .none, timeStyle: .medium)
                done("Saved. The host restarted at \(time) (pid \(pid)) and is running.", false)
            case .waiting(let seconds):
                done("Saved, but the host exited at once (is the config right?): it tries again in \(seconds) s. See the Logs tab.", true)
            case .stopped where waited > 3:
                done("Saved, but the host is stopped: start it at the top of this tab.", true)
            default:
                if waited > 20 { done("Saved, but the host hasn't come back after 20 s: see the top of this tab and the Logs tab.", true) }
            }
        }
    }
}

/// A USB serial as the keyboard's config screen shows it: in fours, without the zero padding at its end (QMK sends the
/// chip id padded to 16 bytes: the STM32's is 12, the RP2040's 8).
func formatSerial(_ serial: String) -> String {
    var s = serial.uppercased()
    while s.count > 8, s.hasSuffix("00000000") { s.removeLast(8) }
    var groups: [String] = []
    var rest = Substring(s)
    while !rest.isEmpty {
        groups.append(String(rest.prefix(4)))
        rest = rest.dropFirst(4)
    }
    return groups.joined(separator: " ")
}

/// A board for the live line: its board id, and the half with the cable when that's the other one (the right half).
func describeBoard(_ board: String, serial: String) -> String {
    board.caseInsensitiveCompare(serial) == .orderedSame ? formatSerial(board) : "\(formatSerial(board)) (by its right half, \(formatSerial(serial)))"
}

/// usb-devices.json, the host's list of the boards it sees for each device entry (boards.rs).
struct UsbDevices {
    struct Device {
        let serial: String
        let product: String
        /// the board it's a half of (its left half's serial), or its serial while the host hasn't learned it
        let board: String
        /// "active", "inactive" or "unusable"
        let state: String
        var boardId: String { board.isEmpty ? serial : board }
    }
    struct Entry {
        let name: String
        var productId: String = ""
        let wanted: String?
        let wantedBoard: String?
        let active: String?
        let activeBoard: String?
        /// Build & Flash's pick, while the host follows it (flash-board.json), and the board it uses without it
        var flashPick: String? = nil
        var defaultActive: String? = nil
        var defaultBoard: String? = nil
        let reason: String
        let devices: [Device]
    }
    let entries: [Entry]

    static func read(_ url: URL) -> UsbDevices? { (try? Data(contentsOf: url)).flatMap(parse) }

    static func parse(_ data: Data) -> UsbDevices? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let list = root["entries"] as? [[String: Any]] else { return nil }
        return UsbDevices(entries: list.map { e in
            Entry(name: e["name"] as? String ?? "", productId: e["product_id"] as? String ?? "", wanted: e["wanted"] as? String,
                  wantedBoard: e["wanted_board"] as? String, active: e["active"] as? String, activeBoard: e["active_board"] as? String,
                  flashPick: e["flash_pick"] as? String, defaultActive: e["default_active"] as? String, defaultBoard: e["default_board"] as? String,
                  reason: e["reason"] as? String ?? "",
                  devices: (e["devices"] as? [[String: Any]] ?? []).map {
                      Device(serial: $0["serial"] as? String ?? "", product: $0["product"] as? String ?? "",
                             board: $0["board"] as? String ?? "", state: $0["state"] as? String ?? "")
                  })
        })
    }

    /// Entries with more than one board plugged in and none in use: the host is waiting for a pick in Settings.
    var waiting: [Entry] { entries.filter { $0.active == nil && $0.devices.count > 1 } }
}
