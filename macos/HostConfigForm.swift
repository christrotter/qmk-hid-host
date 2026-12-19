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
        }
        var endpoint: String
        var delay: String
        var devices: [Device]
    }

    private struct Row {
        let name: NSTextField
        let productId: NSTextField
        let remove: ThemedButton
        /// The device's other keys in the file, kept as they are.
        let extra: [String: Any]
    }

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
                            devices: list.map { .init(name: $0["name"] as? String ?? "", productId: $0["productId"] as? String ?? "") })
        show(fileValues, extras: list.map { $0.filter { $0.key != "name" && $0.key != "productId" } })
        for f in fields { f.isEnabled = readable }
        undoManager.removeAllActions(withTarget: self)
        update()
    }

    private func values() -> Values {
        Values(endpoint: endpoint.stringValue.trimmingCharacters(in: .whitespaces),
               delay: delay.stringValue.trimmingCharacters(in: .whitespaces),
               devices: rows.map { .init(name: $0.name.stringValue.trimmingCharacters(in: .whitespaces),
                                         productId: $0.productId.stringValue.trimmingCharacters(in: .whitespaces)) })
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
        rows.forEach { row in [row.name, row.productId, row.remove].forEach { $0.removeFromSuperview() } }
        devices.arrangedSubviews.forEach { $0.removeFromSuperview() }
        rows = zip(v.devices, extras).map { makeRow($0, extra: $1) }
        for row in rows {
            let line = NSStackView(views: [row.name, row.productId, row.remove])
            line.spacing = 8
            devices.addArrangedSubview(line)
        }
        devices.addArrangedSubview(addDevice)
        applyTheme()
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
        return Row(name: name, productId: productId, remove: remove, extra: extra)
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
        rows.forEach { $0.remove.isEnabled = readable }
        if readable {
            status.stringValue = problem ?? (dirty ? "Unsaved changes" : "")
            status.textColor = problem == nil ? Theme.secondaryText : Theme.problem
        } else {
            status.textColor = Theme.problem
        }
        save.wantsAttention = dirty && problem == nil
        dirtyChanged()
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
