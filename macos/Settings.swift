import AppKit

private let demoAboutText = "Runs each of the board's animation presets in turn on the keys, fins, encoders and WLED, "
    + "until a key is pressed or the keyboard sleeps. Firmware 5.34.0."

/// The Settings tab (Settings…, ⌘,): one form in sections. Host: the host's state, with Start / Restart / Stop
/// (`HostPage`). App: the look, whether 8-bit takes the keyboard's colour
/// palette, light / dark. This Mac: the firmware repo and home base, and the keyboard and pedals the board draws. Host
/// settings: the host's config, `qmk-hid-host.json`. Keyboard: its tap settings, trackball CPIs and haptic effects (`KeyboardSettingsForm`). Logging: the rules, read-only. App and This Mac take effect at once; the
/// host's section has its own save, which restarts the host. A Config / JSON switch at the top shows the whole config file
/// as JSON instead (`ConfigWindow`), with its own save; each side keeps its edits while the other shows.
/// New app-wide settings go here, not in the menu.
final class SettingsWindow: NSObject, TabPage {
    private(set) lazy var view: NSView = build()
    /// The form's undo, or the JSON editor's while it shows.
    var undoManager: UndoManager { showingJSON ? json.undoManager : formUndo }
    private let formUndo = UndoManager()
    private let json: ConfigWindow
    private let switcher = ThemedSegmentedControl(labels: ["Config", "JSON"], trackingMode: .selectOne, target: nil, action: nil)
    private let pane = NSView()
    private var form: NSView?
    private var showingJSON: Bool { switcher.selectedSegment == 1 }
    private let look = ThemedSegmentedControl(labels: Theme.Look.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private let match = NSButton(checkboxWithTitle: "Match keyboard colour palette", target: nil, action: nil)
    private let swatches = PaletteSwatches()
    private let paletteNote = NSTextField(labelWithString: "")
    private let appearance = ThemedSegmentedControl(labels: Theme.Appearance.allCases.map(\.title), trackingMode: .selectOne,
                                                target: nil, action: nil)
    private var labels: [NSTextField] = []
    private var headings: [NSTextField] = []
    private var notes: [NSTextField] { [repoNote, homeNote, deviceNote, hostNote, clearNote] }
    private let repoPath = NSTextField(labelWithString: "")
    private let repoNote = NSTextField(wrappingLabelWithString: "")
    private let chooseRepo = ThemedButton(title: "Choose…", target: nil, action: nil)
    private let homeBase = NSButton(checkboxWithTitle: "Home base: I make firmware changes on this Mac", target: nil, action: nil)
    private let homeNote = NSTextField(wrappingLabelWithString: "")
    private let keyboardDevice = ThemedPopUpButton(), pedalDevice = ThemedPopUpButton()
    private let deviceNote = NSTextField(wrappingLabelWithString: "")
    private let configPath: String
    private let configFile = NSTextField(labelWithString: "")
    private let editJSON = ThemedButton(title: "Edit as JSON…", target: nil, action: nil)
    private let hostNote = NSTextField(wrappingLabelWithString: "")
    private let logging: LoggingSummary
    private let logFolder: URL
    private let openLogs: [LogStore]
    private let clear = ThemedButton(title: "Clear Temp Files and Logs…", target: nil, action: nil)
    private let cancelClear = ThemedButton(title: "Cancel", target: nil, action: nil)
    private let clearNote = NSTextField(wrappingLabelWithString: "")
    /// Start Demo, or Stop Demo while the keyboard's demo runs (demo-status.json, which the host writes from the
    /// keyboard's layer state; read every second while the tab shows, R6).
    private let demoButton = ThemedButton(title: "Start Demo", target: nil, action: nil)
    private var demoOn = false
    private var demoWatch: Timer?
    private let demoNote = NSTextField(wrappingLabelWithString: demoAboutText)
    private static let demoAbout = demoAboutText
    /// What the first click found, waiting for the second to delete it.
    private var toClear: [Cleanup.Item]?
    private var disarm: Timer?
    /// The last clean-up's result is showing, until the tab is left.
    private var showingClearResult = false
    private let host: HostConfigForm
    private let keyboardSettings: KeyboardSettingsForm
    /// The host's state at the top (the Host tab until 2026-12-19); nil in the render.
    private let status: HostPage?
    /// Follows a save's restart of the host; the app gives it the supervisor's state.
    let restartWatch: RestartWatch
    /// Brings the Settings tab to the front (the main window's), for the JSON side's quit question.
    var present: () -> Void = {}

    /// `restart` restarts the host, after the Host section's save.
    /// `openLogs`: the logs the app has open (the host's, Build & Flash's), which the clean-up empties instead.
    init(configPath: String, logFolder: URL, openLogs: [LogStore] = [], status: HostPage? = nil, restart: @escaping () -> Void = {}) {
        self.configPath = configPath
        self.status = status
        self.logFolder = logFolder
        self.openLogs = openLogs
        logging = LoggingSummary(folder: logFolder)
        let watch = RestartWatch(restart: restart)
        restartWatch = watch
        host = HostConfigForm(path: configPath, undoManager: formUndo) { label in watch.restartHost(reportingOn: label) }
        keyboardSettings = KeyboardSettingsForm(configDir: URL(fileURLWithPath: configPath).deletingLastPathComponent())
        var jsonStatus: NSTextField?
        json = ConfigWindow(path: configPath) { jsonStatus.map { watch.restartHost(reportingOn: $0) } }
        jsonStatus = json.status
        super.init()
        host.dirtyChanged = { [weak self] in self?.dirtyChanged() }
        keyboardSettings.dirtyChanged = { [weak self] in self?.dirtyChanged() }
        json.dirtyChanged = { [weak self] in self?.dirtyChanged() }
        json.present = { [weak self] in
            self?.present()
            self?.show(json: true)
        }
    }

    /// The Host section or the JSON has unsaved edits.
    var isDirty: Bool { host.isDirty || json.isDirty || keyboardSettings.isDirty }
    var dirtyChanged: () -> Void = {}
    func confirmDiscard() -> Bool {
        if host.isDirty {
            present()
            show(json: false)
        }
        return host.confirmDiscard() && json.confirmDiscard() && keyboardSettings.confirmDiscard()
    }

    /// The other side or the host may have rewritten the file.
    func windowDidBecomeKey() {
        host.refreshFromDisk()
        json.windowDidBecomeKey()
    }

    func willShow() {
        _ = view // the labels and headings are made with it
        host.refreshFromDisk()
        if showingJSON { json.willShow() }
        refresh()
    }
    /// The switch moved: the window dims Build & Flash away from home base.
    var onHomeBaseChange: (() -> Void)?

    private func build() -> NSView {
        look.target = self
        look.action = #selector(lookChanged)
        match.target = self
        match.action = #selector(matchChanged)
        match.toolTip = "8-bit in the keyboard's sparkle palette (UI_PALETTE on _MGMT), following it when it changes"
        appearance.target = self
        appearance.action = #selector(appearanceChanged)
        paletteNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        func label(_ text: String) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            labels.append(field)
            return field
        }
        let palette = NSStackView(views: [swatches, paletteNote])
        palette.spacing = 8
        chooseRepo.target = self
        chooseRepo.action = #selector(chooseRepoClicked)
        chooseRepo.toolTip = "The qmk_firmware folder with the arcboard_mk22 keyboard: the Keyboard tab reads its layers from there"
        repoPath.lineBreakMode = .byTruncatingMiddle
        repoPath.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let repo = NSStackView(views: [repoPath, chooseRepo])
        repo.spacing = 8
        homeBase.target = self
        homeBase.action = #selector(homeBaseChanged)
        homeBase.toolTip = "At home base, layer changes go into the repo's layers.json; away, they go to the keyboard, and Build & Flash is off"
        homeNote.preferredMaxLayoutWidth = 460
        for popup in [keyboardDevice, pedalDevice] {
            popup.target = self
            popup.action = #selector(deviceChanged(_:))
        }
        keyboardDevice.toolTip = "The keyboard the Keyboard tab draws; Automatic is the one last connected. A template edits the keyboard's defaults in the repo: nothing on the keyboard changes"
        pedalDevice.toolTip = "The foot pedals drawn under it; None hides them, and a profile's pedal slots are kept as they are"
        deviceNote.preferredMaxLayoutWidth = 460
        editJSON.target = self
        editJSON.action = #selector(editJSONClicked)
        editJSON.toolTip = "The host's whole config file, on the JSON side of this tab; saving it restarts the host"
        configFile.lineBreakMode = .byTruncatingMiddle
        configFile.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let config = NSStackView(views: [configFile, editJSON])
        config.spacing = 8
        let wled = NSStackView(views: [host.endpoint, host.test])
        wled.spacing = 8
        let delay = NSStackView(views: [host.delay, host.delayNote])
        delay.spacing = 8
        host.testResult.preferredMaxLayoutWidth = 460
        let k = keyboardSettings
        let termRow = NSStackView(views: [k.term, k.termNote])
        termRow.spacing = 8
        let oneShotRow = NSStackView(views: [k.oneShot, k.oneShotNote])
        oneShotRow.spacing = 8
        let cpiRows = zip(k.cpi, k.cpiNotes).map { field, note -> NSView in
            let row = NSStackView(views: [field, note])
            row.spacing = 8
            return row
        }
        k.explain.preferredMaxLayoutWidth = 460
        let keyboardBar = NSStackView(views: [k.status, k.revert, k.write])
        keyboardBar.spacing = 8
        keyboardBar.widthAnchor.constraint(equalToConstant: 560).isActive = true
        let hostBar = NSStackView(views: [host.status, host.revert, host.save])
        hostBar.spacing = 8
        hostBar.widthAnchor.constraint(equalToConstant: 560).isActive = true
        hostNote.preferredMaxLayoutWidth = 460
        logging.preferredMaxLayoutWidth = 460
        repoNote.preferredMaxLayoutWidth = 460
        clear.target = self
        clear.action = #selector(clearClicked)
        clear.toolTip = "Deletes the app's logs and temp files; asks again first, saying what and how much"
        cancelClear.target = self
        cancelClear.action = #selector(cancelClearClicked)
        cancelClear.isHidden = true
        let clearButtons = NSStackView(views: [clear, cancelClear])
        clearButtons.spacing = 8
        clearNote.preferredMaxLayoutWidth = 460
        demoButton.target = self
        demoButton.action = #selector(demoClicked(_:))
        showDemo()
        let demoButtons = NSStackView(views: [demoButton])
        demoNote.preferredMaxLayoutWidth = 460

        func heading(_ text: String) -> [NSView] {
            let field = NSTextField(labelWithString: text)
            headings.append(field)
            return [field, NSGridCell.emptyContentView]
        }
        let none = NSGridCell.emptyContentView
        let status = self.status.map { [heading("Host")] + $0.rows } ?? []
        let rows: [[NSView]] = status + [
            heading("App"),
            [label("Look"), look],
            [none, match],
            [none, palette],
            [label("Appearance"), appearance],
            heading("This Mac"),
            [label("Firmware repo"), repo],
            [none, repoNote],
            [none, homeBase],
            [none, homeNote],
            [label("Keyboard"), keyboardDevice],
            [label("Pedals"), pedalDevice],
            [none, deviceNote],
            heading("Host settings"),
            [label("WLED"), wled],
            [none, host.testResult],
            [label("Reconnect delay"), delay],
            [label("Devices"), host.devices],
            [label("Config file"), config],
            [none, hostNote],
            [none, hostBar],
            heading("Keyboard"),
            [label("Hold mode"), k.holdMode],
            [label("Tapping term"), termRow],
            [label("One-shot timeout"), oneShotRow],
            [label("Right trackball"), cpiRows[0]],
            [label("Left trackball"), cpiRows[1]],
            [label("Drag-scroll"), cpiRows[2]],
            [label("Buzz: keys"), k.effects[KeyboardSettingsForm.Device.keys.rawValue]],
            [label("Keys buzz on"), k.hapticWhen],
            [label("Buzz: ring encoders"), k.effects[KeyboardSettingsForm.Device.ring.rawValue]],
            [label("Buzz: upper encoders"), k.effects[KeyboardSettingsForm.Device.topUpper.rawValue]],
            [label("Buzz: lower encoders"), k.effects[KeyboardSettingsForm.Device.topLower.rawValue]],
            [none, k.explain],
            [none, keyboardBar],
            [label("Demo"), demoButtons],
            [none, demoNote],
            heading("Logs and temp files"),
            [none, logging],
            [none, clearButtons],
            [none, clearNote],
        ]
        let grid = NSGridView(views: rows)
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        for (i, row) in rows.enumerated() where row.first.map({ v in headings.contains { $0 === v } }) == true {
            grid.mergeCells(inHorizontalRange: NSRange(location: 0, length: 2), verticalRange: NSRange(location: i, length: 1))
            grid.cell(atColumnIndex: 0, rowIndex: i).xPlacement = .leading
            if i > 0 { grid.row(at: i).topPadding = 22 }
        }
        func row(_ view: NSView) -> NSGridRow? { rows.firstIndex { $0.last === view }.map { grid.row(at: $0) } }
        row(palette)?.rowAlignment = .none // the palette's swatches
        row(palette)?.yPlacement = .center
        row(appearance)?.topPadding = 8
        row(keyboardDevice)?.topPadding = 8 // after the home base rows
        row(cpiRows[0])?.topPadding = 8 // the trackballs, after the tap settings
        row(k.effects[KeyboardSettingsForm.Device.keys.rawValue])?.topPadding = 8 // the buzzes
        if let demo = rows.firstIndex(where: { $0.last === demoNote }) { grid.row(at: demo - 1).topPadding = 12 } // after the keyboard's bar
        if let devices = rows.firstIndex(where: { $0.last === host.devices }) { grid.row(at: devices + 1).topPadding = 8 } // Config file
        grid.columnSpacing = 12
        grid.rowSpacing = 10
        grid.translatesAutoresizingMaskIntoConstraints = false

        // the form scrolls when the window is shorter than it
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(grid)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = document
        form = scroll
        switcher.selectedSegment = 0
        switcher.target = self
        switcher.action = #selector(switched)
        switcher.setToolTip("The settings, each with its own control", forSegment: 0)
        switcher.setToolTip("The host's whole config file, qmk-hid-host.json, as JSON", forSegment: 1)
        let root = NSView()
        for v in [switcher, pane] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        NSLayoutConstraint.activate([
            switcher.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            switcher.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            pane.topAnchor.constraint(equalTo: switcher.bottomAnchor, constant: 4),
            pane.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            pane.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            pane.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            grid.topAnchor.constraint(equalTo: document.topAnchor, constant: 20),
            // a centred block, its rows left-aligned in it
            grid.centerXAnchor.constraint(equalTo: document.centerXAnchor),
            grid.leadingAnchor.constraint(greaterThanOrEqualTo: document.leadingAnchor, constant: 20),
            grid.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -20),
        ])
        followTheme(nil, textViews: []) { [weak self] in self?.refresh() }
        put(scroll)
        return root
    }

    /// Shows one side in the pane; the other leaves the view, so its ⌘S doesn't answer.
    private func put(_ side: NSView) {
        pane.subviews.forEach { $0.removeFromSuperview() }
        side.translatesAutoresizingMaskIntoConstraints = false
        pane.addSubview(side)
        NSLayoutConstraint.activate([
            side.topAnchor.constraint(equalTo: pane.topAnchor),
            side.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
            side.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            side.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
        ])
    }

    private func show(json showJSON: Bool) {
        _ = view
        switcher.selectedSegment = showJSON ? 1 : 0
        if showJSON {
            json.willShow()
            put(json.view)
            view.window?.makeFirstResponder(json.text)
        } else if let form {
            host.refreshFromDisk()
            put(form)
        }
    }

    @objc private func switched() { show(json: showingJSON) }

    /// The controls from the current settings, and the colours and fonts that don't follow the look by themselves.
    private func refresh() {
        look.selectedSegment = Theme.Look.allCases.firstIndex(of: Theme.look) ?? 0
        appearance.selectedSegment = Theme.Appearance.allCases.firstIndex(of: Theme.appearance) ?? 0
        match.state = Theme.matchesKeyboard ? .on : .off
        match.isEnabled = Theme.isPixel
        match.attributedTitle = NSAttributedString(string: match.title, attributes: [
            .foregroundColor: Theme.isPixel ? Theme.text : Theme.faintText, .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
        ])
        labels.forEach {
            $0.textColor = Theme.secondaryText
            $0.font = Theme.label
        }
        headings.forEach {
            $0.textColor = Theme.text
            $0.font = Theme.sectionHeading
        }
        let name = Theme.keyboardPaletteName
        paletteNote.stringValue = name.map { "\($0), from the keyboard" } ?? "none from the keyboard yet (firmware 5.6.0)"
        paletteNote.textColor = Theme.secondaryText
        paletteNote.font = Theme.isPixel ? Theme.small : .systemFont(ofSize: NSFont.smallSystemFontSize)
        swatches.colours = Theme.keyboardColours
        repoPath.stringValue = FirmwareRepo.url.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "not set"
        repoPath.font = Theme.label
        repoPath.textColor = Theme.text
        repoNote.stringValue = FirmwareRepo.problem ?? (HomeBase.isOn ? "The Keyboard tab's layers are its layers.json." : "Not used: this Mac is away.")
        repoNote.textColor = FirmwareRepo.problem == nil || !HomeBase.isOn ? Theme.secondaryText : Theme.problem
        repoNote.font = paletteNote.font
        demoNote.font = paletteNote.font
        demoNote.textColor = Theme.secondaryText
        homeBase.state = HomeBase.isOn ? .on : .off
        homeBase.attributedTitle = NSAttributedString(string: homeBase.title, attributes: [
            .foregroundColor: Theme.text, .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
        ])
        if let h = HomeBase.handedOver {
            homeNote.stringValue = "\(h.name) became the home base\(h.at.isEmpty ? "" : " on \(h.at.prefix(10))"), so this Mac is away."
        } else {
            homeNote.stringValue = HomeBase.isOn
                ? "Layer changes go into the repo's layers.json, and the keyboard gets them from there. One Mac should be the home base: two would each write changes into their own repo."
                : "Away: the layers come from the keyboard, and changes are saved to it. Build & Flash is for the home base."
        }
        homeNote.textColor = Theme.secondaryText
        homeNote.font = paletteNote.font
        fillDevices(keyboardDevice, kind: "keyboard", none: false)
        fillDevices(pedalDevice, kind: "pedals", none: true)
        deviceNote.stringValue = "Automatic follows the keyboard and pedals connected, and keeps the last ones seen. "
            + "Definitions are the app's devices/*.json; one in the config folder's devices/ is used instead."
        configFile.stringValue = (configPath as NSString).abbreviatingWithTildeInPath
        configFile.font = Theme.label
        configFile.textColor = Theme.text
        hostNote.stringValue = "Edit as JSON… (or JSON at the top) for the whole file. Saving either restarts the host."
        host.applyTheme()
        keyboardSettings.applyTheme()
        if toClear == nil, !showingClearResult { describeClear() }
        notes.forEach {
            $0.textColor = $0 === repoNote || $0 === clearNote ? $0.textColor : Theme.secondaryText
            $0.font = paletteNote.font
        }
    }

    /// A kind's choices: Automatic (naming what it is now), each definition found, and None for the pedals.
    private func fillDevices(_ popup: NSPopUpButton, kind: String, none: Bool) {
        popup.removeAllItems()
        let definitions = Devices.available(kind)
        func add(_ title: String, _ value: String) {
            popup.addItem(withTitle: title)
            popup.lastItem?.representedObject = value
        }
        let auto = Devices.automaticId(kind)
        let autoName = definitions.first { $0.id == auto }?.name ?? auto
        let seen = Devices.detected(kind) == nil ? "default" : "last connected"
        add("Automatic: \(autoName) (\(seen))", Devices.automatic)
        for d in definitions { add(d.name, d.id) }
        // the board templates, picked like a device: editing one changes nothing on the keyboard (board-templates.md)
        if kind == "keyboard" {
            for t in BoardTemplates.available { add(t.title, BoardTemplates.choicePrefix + t.id) }
        }
        if none { add("None", Devices.none) }
        let choice = Devices.choice(kind)
        popup.selectItem(at: max(0, popup.itemArray.firstIndex { $0.representedObject as? String == choice } ?? 0))
    }

    @objc private func deviceChanged(_ sender: NSPopUpButton) {
        guard let value = sender.selectedItem?.representedObject as? String else { return }
        Devices.setChoice(sender === keyboardDevice ? "keyboard" : "pedals", value)
        refresh()
    }

    @objc private func chooseRepoClicked() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose your qmk_firmware folder"
        panel.directoryURL = FirmwareRepo.url
        guard let window = view.window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            FirmwareRepo.url = url
            HomeBase.set(HomeBase.isOn) // the host reads the repo from home-base.json
            self?.refresh()
        }
    }

    // MARK: demo mode (the firmware's led-animations.md, R5)

    /// Start Demo or Stop: demo-request.json next to the config, which the host takes and deletes (providers/demo.rs).
    @objc private func demoClicked(_ sender: NSButton) {
        let start = !demoOn
        let url = configDir.appendingPathComponent("demo-request.json")
        do {
            try Data("{\"action\": \"\(start ? "start" : "stop")\"}\n".utf8).write(to: url, options: .atomic)
            demoNote.stringValue = start ? "Asked the keyboard for the demo: a key press ends it. " + Self.demoAbout : "Asked the keyboard to end the demo."
            demoNote.textColor = Theme.secondaryText
            demoOn = start // until the keyboard says otherwise
            showDemo()
        } catch {
            demoNote.stringValue = "Couldn't write \(url.path): \(error.localizedDescription)"
            demoNote.textColor = Theme.problem
        }
    }

    private var demoStatusURL: URL { configDir.appendingPathComponent("demo-status.json") }

    /// The keyboard's demo state from the host's demo-status.json: off without the file (no keyboard, or older firmware).
    private func readDemo() {
        let data = try? Data(contentsOf: demoStatusURL)
        let on = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["on"] as? Bool ?? false
        guard on != demoOn else { return }
        demoOn = on
        showDemo()
        if !on { demoNote.stringValue = Self.demoAbout }
    }

    private func showDemo() {
        demoButton.title = demoOn ? "Stop Demo" : "Start Demo"
        demoButton.toolTip = demoOn ? "Ends demo mode, as a key press does" : "Asks the keyboard for demo mode (the host's demo-request.json)"
    }

    // MARK: clear temp files and logs

    private var configDir: URL { URL(fileURLWithPath: configPath).deletingLastPathComponent() }

    /// What the button would delete now, before it's pressed.
    private func describeClear() {
        let found = Cleanup.found(logFolder: logFolder, configDir: configDir)
        clearNote.stringValue = "Deletes the logs (every qmk-* in \((logFolder.path as NSString).abbreviatingWithTildeInPath); "
            + "the host's and Build & Flash's are emptied), the tests' temp folders and leftover .tmp files: "
            + "\(Cleanup.summary(found)) now. Keeps the config, profiles, layers, backups (.bak, settings-backups, sync) "
            + "and issue-logs."
        clearNote.textColor = Theme.secondaryText
    }

    /// The first click finds what to delete and asks for a second; the second deletes it. Cancel, 15 s or leaving the
    /// tab puts it back.
    @objc private func clearClicked() {
        guard let items = toClear else {
            let found = Cleanup.found(logFolder: logFolder, configDir: configDir)
            guard !found.isEmpty else {
                clearNote.stringValue = "Nothing to clear."
                return
            }
            toClear = found
            clear.title = "Delete \(Cleanup.summary(found))"
            cancelClear.isHidden = false
            clearNote.stringValue = "Press Delete again to delete them. This can't be undone."
            clearNote.textColor = Theme.problem
            disarm?.invalidate()
            disarm = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in self?.cancelClearClicked() }
            return
        }
        let (removed, failed) = Cleanup.remove(items, openLogs: openLogs)
        endClear()
        var text = "Deleted \(Cleanup.summary(removed))."
        if let (item, why) = failed.first {
            text += " \(failed.count) couldn't be: \(item.url.lastPathComponent), \(why)"
            clearNote.textColor = Theme.problem
        } else {
            clearNote.textColor = Theme.secondaryText
        }
        clearNote.stringValue = text
        showingClearResult = true
        openLogs.first?.append("[tray] settings: cleared temp files and logs: \(Cleanup.summary(removed)), \(failed.count) failed")
        logging.needsLayout = true
        refresh()
    }

    @objc private func cancelClearClicked() {
        endClear()
        describeClear()
    }

    private func endClear() {
        disarm?.invalidate()
        disarm = nil
        toClear = nil
        clear.title = "Clear Temp Files and Logs…"
        cancelClear.isHidden = true
    }

    func didShow() {
        readDemo()
        demoWatch?.invalidate()
        demoWatch = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.readDemo() }
        status?.didShow()
        keyboardSettings.didShow()
        host.didShow()
    }

    /// The host's rows are at the top: the menu's Host item scrolls there.
    func scrollToTop() {
        _ = view
        form.flatMap { ($0 as? NSScrollView)?.documentView }?.scroll(.zero)
    }

    func didHide() {
        demoWatch?.invalidate()
        demoWatch = nil
        status?.didHide()
        keyboardSettings.didHide()
        host.didHide()
        showingClearResult = false
        if toClear != nil { endClear() }
    }

    @objc private func editJSONClicked() { show(json: true) }

    @objc private func homeBaseChanged() {
        HomeBase.set(homeBase.state == .on)
        refresh()
        onHomeBaseChange?()
    }

    @objc private func lookChanged() {
        Theme.look = Theme.Look.allCases[max(0, look.selectedSegment)]
    }

    @objc private func matchChanged() {
        Theme.matchesKeyboard = match.state == .on
    }

    @objc private func appearanceChanged() {
        Theme.appearance = Theme.Appearance.allCases[max(0, appearance.selectedSegment)]
        refresh()
    }
}

/// The keyboard's palette colours as squares, for Settings.
private final class PaletteSwatches: NSView {
    var colours: [NSColor] = [] {
        didSet {
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    private static let size: CGFloat = 16, gap: CGFloat = 4

    override var intrinsicContentSize: NSSize {
        NSSize(width: colours.isEmpty ? 0 : CGFloat(colours.count) * (Self.size + Self.gap) - Self.gap, height: Self.size)
    }

    override func draw(_ dirtyRect: NSRect) {
        for (i, colour) in colours.enumerated() {
            let r = NSRect(x: CGFloat(i) * (Self.size + Self.gap), y: 0, width: Self.size, height: Self.size)
            colour.setFill()
            r.fill()
            Theme.text.setFill()
            r.frame(withWidth: Theme.isPixel ? 2 : 1)
        }
    }
}
