import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let log: LogStore, supervisor: Supervisor
    private let logWindow: LogWindow, configWindow: ConfigWindow
    private let picker = Picker(), profilesWindow: ProfilesWindow
    private let sync: SyncMonitor, backupWindow: BackupHistoryWindow
    private var statusItem: NSStatusItem!
    private let badgeView = NSImageView() // over the button, so the logo can stay a template image
    private var signals: [DispatchSourceSignal] = []
    private var quitWithoutAsking = false
    private let configPath: String

    init(host: String, config: String, logPath: String) {
        configPath = config
        log = LogStore(path: logPath)
        let supervisor = Supervisor(host: host, config: config, log: log)
        self.supervisor = supervisor
        logWindow = LogWindow(log: log, path: logPath)
        configWindow = ConfigWindow(path: config) { supervisor.restart() }
        profilesWindow = ProfilesWindow(configPath: config, picker: picker)
        sync = SyncMonitor(configPath: config)
        backupWindow = BackupHistoryWindow(configPath: config) { supervisor.restart() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Theme.start(configPath: configPath)
        NSApp.mainMenu = makeMainMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        if let button = statusItem.button {
            badgeView.translatesAutoresizingMaskIntoConstraints = false
            badgeView.setAccessibilityElement(false)
            button.addSubview(badgeView)
            NSLayoutConstraint.activate([
                badgeView.centerXAnchor.constraint(equalTo: button.centerXAnchor),
                badgeView.centerYAnchor.constraint(equalTo: button.centerYAnchor),
                badgeView.widthAnchor.constraint(equalToConstant: StatusIcon.size),
                badgeView.heightAnchor.constraint(equalToConstant: StatusIcon.size),
            ])
        }
        supervisor.onChange = { [weak self] in self?.updateIcon() }
        sync.onChange = { [weak self] in self?.updateIcon() }
        sync.onNewConflict = { [weak self] status in
            // not from inside the timer: the alerts run modally
            DispatchQueue.main.async { if let self { resolveSyncConflicts(status, monitor: self.sync) } }
        }
        sync.start()
        updateIcon()

        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                self?.quitWithoutAsking = true
                NSApp.terminate(nil)
            }
            source.resume()
            signals.append(source)
        }

        // A host left over from a crash of this app, or started by hand, would share the keyboard.
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-U", "\(getuid())", "-x", "qmk-hid-host"]
        if (try? pkill.run()) != nil { pkill.waitUntilExit() }
        supervisor.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        quitWithoutAsking || (configWindow.confirmDiscard() && profilesWindow.confirmDiscard()) ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) { supervisor.stopAndWait() }

    private var statusText: String {
        switch supervisor.state {
        case .running(let pid): return "Host running (pid \(pid))"
        case .stopping: return "Host stopping…"
        case .stopped: return "Host stopped"
        case .waiting(let seconds): return "Host exited, retrying (\(seconds)s delay)"
        }
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        var badge = StatusIcon.Badge.none
        var dimmed = false
        switch supervisor.state {
        case .running:
            let missing = supervisor.connectedDevices.isEmpty || !supervisor.missingDevices.isEmpty
            badge = sync.hasConflict ? .conflict : missing ? .deviceMissing : .none
        case .stopped, .stopping: dimmed = true
        case .waiting: badge = .hostDown
        }
        button.image = StatusIcon.logo(for: badge)
        badgeView.image = StatusIcon.image(for: badge)
        button.appearsDisabled = dimmed
        button.toolTip = "QMK HID Host: \(statusText)" + (sync.hasConflict ? "\nKeyboard backup needs a decision" : "")
            + (supervisor.connectedDevices.isEmpty ? "\nNo devices connected" : "")
            + (supervisor.missingDevices.isEmpty ? "" : "\nDisconnected: " + supervisor.missingDevices.joined(separator: ", "))
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        add(menu, statusText, nil)
        if case .running = supervisor.state {
            let devices = supervisor.connectedDevices
            for name in devices.isEmpty ? ["No devices connected"] : devices {
                add(menu, name, nil)
                menu.items.last?.indentationLevel = 1
            }
            menu.addItem(.separator())
            for line in sync.menuLines { add(menu, line, nil) }
            if sync.hasConflict { add(menu, "Resolve Sync Conflict…", #selector(resolveConflict)) }
        }
        menu.addItem(.separator())
        add(menu, "Customize an App…", #selector(customizeApp))
        menu.items.last?.image = NSImage(systemSymbolName: "scope", accessibilityDescription: "Customize an app")
        add(menu, "App Profiles…", #selector(showProfiles))
        menu.items.last?.image = NSImage(systemSymbolName: "list.bullet.rectangle", accessibilityDescription: "App profiles")
        add(menu, "Keyboard Backup History…", #selector(showBackupHistory))
        menu.items.last?.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: "Keyboard backup history")
        menu.addItem(.separator())
        add(menu, "Show Logs…", #selector(showLogs))
        add(menu, "Edit Configuration…", #selector(showConfig))
        let look = NSMenuItem(title: "Look", action: nil, keyEquivalent: "")
        look.submenu = NSMenu()
        for choice in Theme.Look.allCases {
            var title = choice.title
            if choice == .keyboard { title += Theme.keyboardPaletteName.map { " (\($0))" } ?? " (none from the keyboard yet)" }
            let item = NSMenuItem(title: title, action: #selector(setLook(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.rawValue
            item.state = Theme.look == choice ? .on : .off
            look.submenu?.addItem(item)
        }
        menu.addItem(look)
        let appearance = NSMenuItem(title: "Appearance", action: nil, keyEquivalent: "")
        appearance.submenu = NSMenu()
        for choice in Theme.Appearance.allCases {
            let item = NSMenuItem(title: choice.title, action: #selector(setAppearance(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.rawValue
            item.state = Theme.appearance == choice ? .on : .off
            appearance.submenu?.addItem(item)
        }
        menu.addItem(appearance)
        menu.addItem(.separator())
        if supervisor.state == .stopped {
            add(menu, "Start Host", #selector(restartHost))
        } else {
            add(menu, "Restart Host", #selector(restartHost))
            add(menu, "Stop Host", #selector(stopHost))
        }
        menu.addItem(.separator())
        add(menu, "Quit", #selector(quit))
    }

    private func add(_ menu: NSMenu, _ title: String, _ action: Selector?) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = action != nil
        menu.addItem(item)
    }

    @objc private func showLogs() { logWindow.show() }
    @objc private func showProfiles() { profilesWindow.show() }
    @objc private func customizeApp() {
        // the menu is still closing; start once it's gone so the overlay gets the next click
        DispatchQueue.main.async { [weak self] in
            self?.picker.start { target in
                if let target { self?.profilesWindow.open(target) }
            }
        }
    }
    @objc private func showConfig() { configWindow.show() }
    @objc private func setLook(_ sender: NSMenuItem) {
        if let choice = (sender.representedObject as? String).flatMap(Theme.Look.init) { Theme.look = choice }
    }
    @objc private func setAppearance(_ sender: NSMenuItem) {
        if let choice = (sender.representedObject as? String).flatMap(Theme.Appearance.init) { Theme.appearance = choice }
    }
    @objc private func showBackupHistory() { backupWindow.show() }
    @objc private func resolveConflict() {
        guard let status = sync.status else { return }
        DispatchQueue.main.async { [weak self] in if let self { resolveSyncConflicts(status, monitor: self.sync) } }
    }
    @objc private func restartHost() { supervisor.restart() }
    @objc private func stopHost() { supervisor.stop() }
    @objc private func quit() { NSApp.terminate(nil) }

    /// Never visible for a menu bar app, but it makes the editing shortcuts work.
    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [(String, String, String)]) {
            let menu = NSMenu(title: title)
            for (title, action, key) in items { menu.addItem(withTitle: title, action: Selector((action)), keyEquivalent: key) }
            let item = NSMenuItem()
            item.submenu = menu
            main.addItem(item)
        }
        submenu("App", [("Quit", "terminate:", "q")])
        submenu("Edit", [
            ("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"),
            ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a"),
        ])
        let find = NSMenuItem(title: "Find", action: #selector(NSTextView.performFindPanelAction(_:)), keyEquivalent: "f")
        find.tag = NSTextFinder.Action.showFindInterface.rawValue
        main.items.last?.submenu?.addItem(find)
        submenu("Window", [("Close", "performClose:", "w")])
        return main
    }
}
