import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let log: LogStore, supervisor: Supervisor
    private let logWindow: LogWindow
    private let picker = Picker(), profilesWindow: ProfilesWindow
    private let sync: SyncMonitor, backupWindow: BackupHistoryWindow
    private let settingsWindow: SettingsWindow
    private let mainWindow: MainWindow
    private let hostPage: HostPage
    private let flashPage: FlashPage
    private let keycodesPage: KeycodesPage
    private let firmware: FirmwareMonitor
    private var statusItem: NSStatusItem!
    private let badgeView = NSImageView() // over the button, so the logo can stay a template image
    private var signals: [DispatchSourceSignal] = []
    private var quitWithoutAsking = false
    private var openedOnce = false
    private let configPath: String

    init(host: String, config: String, logPath: String) {
        configPath = config
        HomeBase.configDir = URL(fileURLWithPath: config).deletingLastPathComponent()
        // a repo chosen in Settings before the switch existed: the host reads it from home-base.json
        if !HomeBase.decided, UserDefaults.standard.string(forKey: FirmwareRepo.defaultsKey) != nil { HomeBase.set(HomeBase.isOn) }
        log = LogStore(path: logPath)
        let supervisor = Supervisor(host: host, config: config, log: log)
        self.supervisor = supervisor
        let sync = SyncMonitor(configPath: config)
        self.sync = sync
        let hostPage = HostPage(supervisor: supervisor, log: log, sync: sync, hostPath: host, configPath: config)
        self.hostPage = hostPage
        settingsWindow = SettingsWindow(configPath: config, logFolder: URL(fileURLWithPath: logPath).deletingLastPathComponent(),
                                        openLogs: [log, LogStore.flash], status: hostPage) {
            supervisor.restart()
        }
        profilesWindow = ProfilesWindow(configPath: config, picker: picker)
        backupWindow = BackupHistoryWindow(configPath: config) { supervisor.restart() }
        logWindow = LogWindow(logPath: logPath, backups: backupWindow)
        flashPage = FlashPage(configPath: config)
        firmware = FirmwareMonitor(configPath: config)
        flashPage.hostRunning = { if case .running = supervisor.state { return true } else { return false } }
        keycodesPage = KeycodesPage()
        mainWindow = MainWindow(pages: [.profiles: profilesWindow, .keycodes: keycodesPage, .flash: flashPage, .logs: logWindow,
                                        .settings: settingsWindow])
        super.init()
        let main = mainWindow
        profilesWindow.present = { main.show(.profiles) }
        profilesWindow.hide = { main.orderOut() }
        profilesWindow.dirtyChanged = { main.updateEdited() }
        settingsWindow.dirtyChanged = { main.updateEdited() }
        settingsWindow.present = { main.show(.settings) }
        settingsWindow.restartWatch.host = { (supervisor.state, supervisor.startedAt) }
        let logs = logWindow
        hostPage.showLogs = {
            logs.showHostLog()
            main.show(.logs)
        }
        settingsWindow.onHomeBaseChange = { main.followHomeBase() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Theme.start(configPath: configPath)
        NSApp.mainMenu = makeMainMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // a left click opens the window; a right (or control-) click shows the short menu (statusClicked)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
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
        supervisor.onChange = { [weak self] in
            self?.updateIcon()
            self?.hostPage.refresh()
            // a keyboard or pedals with a definition: the board's Automatic follows it
            if let self { Devices.seen(self.supervisor.connectedDevices) }
        }
        sync.onChange = { [weak self] in self?.updateIcon() }
        firmware.onChange = { [weak self] in self?.updateIcon() }
        sync.onNewConflict = { [weak self] status in
            // not from inside the timer: the alerts run modally
            DispatchQueue.main.async { if let self { resolveSyncConflicts(status, monitor: self.sync) } }
        }
        sync.start()
        firmware.start()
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
        quitWithoutAsking || (confirmQuitDuringFlash() && settingsWindow.confirmDiscard() && profilesWindow.confirmDiscard()) ? .terminateNow : .terminateCancel
    }

    /// Quitting stops the host, which the flash walkthrough needs for every step after the copy.
    private func confirmQuitDuringFlash() -> Bool {
        guard flashPage.isFlashing else { return true }
        mainWindow.show(.flash)
        let alert = NSAlert()
        alert.messageText = "A flash is in progress"
        alert.informativeText = "Quitting stops the host, and the walkthrough with it. A half in its bootloader stays there until a build is copied to it."
        alert.addButton(withTitle: "Keep Flashing")
        alert.addButton(withTitle: "Quit")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func applicationWillTerminate(_ notification: Notification) {
        flashPage.endFlashRun()
        supervisor.stopAndWait()
    }

    private var statusText: String {
        switch supervisor.state {
        case .running(let pid): return "Host running (pid \(pid))"
        case .stopping: return "Host stopping…"
        case .stopped: return "Host stopped"
        case .waiting(let seconds): return "Host exited, retrying (\(seconds)s delay)"
        }
    }

    /// Only while the host runs: a stopped host leaves its last firmware-status.json behind.
    private var firmwareMismatch: String? {
        if case .running = supervisor.state { return firmware.mismatch }
        return nil
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        var badge = StatusIcon.Badge.none
        var dimmed = false
        switch supervisor.state {
        case .running:
            let missing = supervisor.connectedDevices.isEmpty || !supervisor.missingDevices.isEmpty
            badge = firmwareMismatch != nil ? .firmwareMismatch : sync.hasConflict ? .conflict : missing ? .deviceMissing : .none
        case .stopped, .stopping: dimmed = true
        case .waiting: badge = .hostDown
        }
        button.image = StatusIcon.logo(for: badge)
        badgeView.image = StatusIcon.image(for: badge)
        button.appearsDisabled = dimmed
        mainWindow.setFirmwareMismatch(firmwareMismatch, flashing: firmware.flashOther)
        var tip: String = "QMK HID Host: \(statusText)"
        if let mismatch = firmwareMismatch { tip += "\nFirmware mismatch: \(mismatch)" }
        if sync.hasConflict { tip += "\nKeyboard backup needs a decision" }
        if supervisor.connectedDevices.isEmpty { tip += "\nNo devices connected" }
        if !supervisor.missingDevices.isEmpty { tip += "\nDisconnected: " + supervisor.missingDevices.joined(separator: ", ") }
        button.toolTip = tip
    }

    @objc private func statusClicked() {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            // shown by the button itself, so it sits under the icon like any status menu, then taken off again so
            // the next left click opens the window instead
            statusItem.menu = makeStatusMenu()
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            openApp()
        }
    }

    /// The right-click menu: open the app, the host (its state, then start or restart and stop), a sync conflict
    /// left for later, quit. Everything else is in the window.
    private func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        add(menu, "Open QMK HID Host", #selector(openApp))
        let host = NSMenu()
        host.autoenablesItems = false
        add(host, statusText, #selector(showHost))
        host.addItem(.separator())
        if supervisor.state == .stopped {
            add(host, "Start Host", #selector(restartHost))
        } else {
            add(host, "Restart Host", #selector(restartHost))
            add(host, "Stop Host", #selector(stopHost))
        }
        let hostItem = NSMenuItem(title: "Host", action: nil, keyEquivalent: "")
        hostItem.submenu = host
        menu.addItem(hostItem)
        if sync.hasConflict { add(menu, "Resolve Sync Conflict…", #selector(resolveConflict)) }
        menu.addItem(.separator())
        add(menu, "Quit", #selector(quit))
        return menu
    }

    private func add(_ menu: NSMenu, _ title: String, _ action: Selector?) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = action != nil
        menu.addItem(item)
    }

    /// The window: the first time, on App Profiles with the profile of the app in front (the one IN USE) selected;
    /// after that, on whichever tab was showing.
    @objc private func openApp() {
        if openedOnce {
            mainWindow.show()
        } else {
            openedOnce = true
            profilesWindow.showInUse()
        }
    }

    @objc private func showHost() { // the host's state is at the top of Settings
        mainWindow.show(.settings)
        settingsWindow.scrollToTop()
    }
    @objc private func showSettings() { mainWindow.show(.settings) } // the main menu's Settings… (⌘,)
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
        submenu("App", [("Settings…", "showSettings", ","), ("Quit", "terminate:", "q")])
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
