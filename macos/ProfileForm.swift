import AppKit

// The editor pane of the App Profiles window: one profile's name, label, colour, shortcuts page and slots. Each slot's
// menu offers the app's own menu-bar shortcuts (looked up live through Accessibility, or from the cache when the app
// isn't running), the keyboard's custom keycodes, or a shortcut recorded from the keyboard.

private struct Row {
    let slot: Slot
    let direction: String? // "ccw" or "cw" for an encoder, nil for a key
    let action = NSPopUpButton(frame: .zero, pullsDown: false)
    let led = NSPopUpButton(frame: .zero, pullsDown: false)
    let record = NSButton(title: "Record", target: nil, action: nil)
    var recorded: Keystroke?
    var current: String? // the keycode the profile had, if it's not one of the menu's
}

/// Whether a profile's matches name an app (bundle id or name); a profile with only domains is a site.
func appMatches(_ profile: [String: Any]) -> [[String: String]] {
    (profile["match"] as? [[String: String]] ?? []).filter { $0["bundleId"] != nil || $0["name"] != nil }
}

func domainMatches(_ profile: [String: Any]) -> [String] {
    (profile["match"] as? [[String: String]] ?? []).compactMap { $0["domain"] }
}

let chromeBundleId = "com.google.Chrome"

/// The running app a profile is for: its first running app match, or Chrome for a site.
func runningApp(for profile: [String: Any]) -> NSRunningApplication? {
    let running = NSWorkspace.shared.runningApplications
    for m in appMatches(profile) {
        if let id = m["bundleId"], let app = running.first(where: { $0.bundleIdentifier == id }) { return app }
        if let name = m["name"], let app = running.first(where: { $0.localizedName == name }) { return app }
    }
    if appMatches(profile).isEmpty, !domainMatches(profile).isEmpty {
        return running.first(where: { $0.bundleIdentifier == chromeBundleId })
    }
    return nil
}

/// The key a profile's menu shortcuts are cached under: its app's bundle id or name, or Chrome's for a site.
func cacheKey(for profile: [String: Any]) -> String? {
    if let m = appMatches(profile).first { return m["bundleId"] ?? m["name"] }
    return domainMatches(profile).isEmpty ? nil : chromeBundleId
}

final class ProfileForm: NSObject, NSTextFieldDelegate {
    let originalName: String
    let draft: Bool
    private(set) var match: [[String: String]]
    private let original: [String: Any]
    private let file: ProfilesFile
    private var baseline: (String, NSDictionary) = ("", [:])
    private var rows: [Row] = []
    private var shortcuts: [MenuShortcut] = []
    private let custom: [String]
    private var recordingRow: Int?
    private var keyMonitor: Any?

    var onChange: (() -> Void)?
    var onChangeMatch: (() -> Void)?
    var onLaunch: ((NSRunningApplication?) -> Void)?

    let view = NSStackView()
    private let nameField = NSTextField()
    private let labelField = NSTextField()
    private let colour = NSPopUpButton(frame: .zero, pullsDown: false)
    private let urlField = NSTextField()
    private let matchLabel = NSTextField(labelWithString: "")
    private let shortcutStatus = NSTextField(wrappingLabelWithString: "")
    private let accessButton = NSButton(title: "Open Accessibility Settings", target: nil, action: nil)
    private let launchButton = NSButton(title: "Launch", target: nil, action: nil)
    let status = NSTextField(wrappingLabelWithString: "")

    init(name: String, profile: [String: Any], draft: Bool, file: ProfilesFile) {
        originalName = name
        original = profile
        self.draft = draft
        self.file = file
        match = profile["match"] as? [[String: String]] ?? []
        custom = file.customKeycodes()
        super.init()
        build()
        prefill()
        baseline = snapshot()
        lookUpShortcuts()
    }

    deinit { stopRecording() }

    var name: String { nameField.stringValue.trimmingCharacters(in: .whitespaces) }
    var isRecording: Bool { recordingRow != nil }
    var isDirty: Bool {
        let now = snapshot()
        return draft || now.0 != baseline.0 || !now.1.isEqual(baseline.1)
    }

    private func snapshot() -> (String, NSDictionary) { (name, profile() as NSDictionary) }

    func setMatch(_ newMatch: [[String: String]]) {
        match = newMatch
        updateMatchLabel()
        onChange?()
        lookUpShortcuts()
    }

    // MARK: building

    private func build() {
        let form = NSGridView(views: [])
        func formRow(_ title: String, _ views: [NSView]) {
            let label = NSTextField(labelWithString: title)
            let stack = NSStackView(views: views)
            stack.orientation = .horizontal
            form.addRow(with: [label, stack])
        }
        let change = NSButton(title: "Change…", target: self, action: #selector(changeMatch))
        change.toolTip = "Pick the app (and Chrome tab) this profile is for, with the crosshair"
        formRow("For:", [matchLabel, change])
        nameField.placeholderString = "profile name"
        nameField.delegate = self
        formRow("Profile name:", [nameField])
        labelField.placeholderString = "up to 8 characters"
        labelField.delegate = self
        formRow("Display label:", [labelField])
        colour.addItem(withTitle: "None")
        colour.addItems(withTitles: colourNames)
        colour.target = self
        colour.action = #selector(changed)
        formRow("Layer colour:", [colour])
        urlField.placeholderString = "https://… (the app's keyboard shortcuts page, optional)"
        urlField.delegate = self
        formRow("Shortcuts page:", [urlField, NSButton(title: "Open", target: self, action: #selector(openShortcutsPage))])
        form.column(at: 0).xPlacement = .trailing
        nameField.widthAnchor.constraint(equalToConstant: 260).isActive = true
        labelField.widthAnchor.constraint(equalToConstant: 120).isActive = true
        urlField.widthAnchor.constraint(equalToConstant: 380).isActive = true

        let grid = NSGridView(views: [])
        grid.addRow(with: [bold("Control"), bold("Does"), bold("LED"), NSView()])
        for slot in editorSlots {
            if slot.pedal, !(rows.last?.slot.pedal ?? false) {
                grid.addRow(with: [bold("Foot pedals"), NSView(), NSView(), NSView()])
            }
            for direction in slot.encoder ? ["ccw", "cw"] : [nil] as [String?] {
                let row = Row(slot: slot, direction: direction)
                row.record.target = self
                row.record.action = #selector(recordPressed(_:))
                row.record.tag = rows.count
                row.action.target = self
                row.action.action = #selector(changed)
                row.led.target = self
                row.led.action = #selector(changed)
                row.led.addItem(withTitle: "No change")
                row.led.addItems(withTitles: colourNames)
                row.led.isHidden = slot.encoder
                row.action.widthAnchor.constraint(equalToConstant: 330).isActive = true
                let turn = direction == "ccw" ? "  ⟲" : direction == "cw" ? "  ⟳" : ""
                let title = NSTextField(labelWithString: slot.title + turn)
                title.toolTip = "Without a profile: \(slot.base)" + (direction == "ccw" ? " (counter-clockwise)" : direction == "cw" ? " (clockwise)" : "")
                grid.addRow(with: [title, row.action, row.led, row.record])
                rows.append(row)
            }
        }

        shortcutStatus.textColor = .secondaryLabelColor
        accessButton.target = self
        accessButton.action = #selector(openAccessibilitySettings)
        launchButton.target = self
        launchButton.action = #selector(launch)
        let shortcutBar = NSStackView(views: [shortcutStatus, launchButton, accessButton])
        status.textColor = .secondaryLabelColor

        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 12
        view.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 8, right: 16)
        for v in [form, shortcutBar, grid, status] as [NSView] { view.addArrangedSubview(v) }
    }

    private func bold(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        return field
    }

    private func updateMatchLabel() {
        let parts = match.compactMap { $0["bundleId"] ?? $0["name"] ?? $0["domain"] }
        matchLabel.stringValue = parts.isEmpty ? "nothing yet: use Change… to pick an app" : parts.joined(separator: ", ")
    }

    /// Fills each row's menu, keeping its selection.
    private func rebuildActionMenus() {
        for i in rows.indices {
            let row = rows[i]
            let selected = row.action.selectedItem?.representedObject as? String ?? row.current
            let menu = NSMenu()
            menu.autoenablesItems = false
            func item(_ title: String, _ keycode: String?, indent: Bool = false) {
                let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                it.representedObject = keycode
                it.indentationLevel = indent ? 1 : 0
                menu.addItem(it)
            }
            func header(_ title: String) {
                menu.addItem(.separator())
                let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                it.isEnabled = false
                menu.addItem(it)
            }
            item("Keep: \(row.slot.base)", nil)
            if let recorded = row.recorded { item("Recorded: \(recorded.display)", recorded.keycode) }
            if let current = row.current, row.recorded?.keycode != current,
               !shortcuts.contains(where: { $0.keystroke.keycode == current }),
               !(row.slot.pedal ? pedalKeycodes.contains(where: { $0.1 == current }) : custom.contains(current)) {
                item("Current: \(current)", current)
            }
            var lastMenu = ""
            for s in shortcuts {
                if s.menu != lastMenu {
                    header(s.menu)
                    lastMenu = s.menu
                }
                item("\(s.title)    \(s.keystroke.display)", s.keystroke.keycode, indent: true)
            }
            if row.slot.pedal {
                header("Mouse and modifiers")
                pedalKeycodes.forEach { item("\($0.0)    \($0.1)", $0.1, indent: true) }
            } else if !custom.isEmpty {
                header("Keyboard")
                custom.forEach { item($0, $0, indent: true) }
            }
            row.action.menu = menu
            select(row.action, selected)
        }
    }

    private func select(_ popup: NSPopUpButton, _ keycode: String?) {
        let index = popup.itemArray.firstIndex { ($0.representedObject as? String) == keycode && $0.isEnabled } ?? 0
        popup.selectItem(at: index)
    }

    private func prefill() {
        nameField.stringValue = originalName
        labelField.stringValue = original["label"] as? String ?? ""
        if let c = original["colour"] as? String, colourNames.contains(c.uppercased()) {
            colour.selectItem(withTitle: c.uppercased())
        }
        urlField.stringValue = original["shortcutsUrl"] as? String ?? ""
        updateMatchLabel()
        let slots = original["slots"] as? [String: [String: Any]] ?? [:]
        for i in rows.indices {
            let spec = slots[rows[i].slot.name] ?? [:]
            rows[i].current = spec[rows[i].direction ?? "keycode"] as? String
            if let led = spec["led"] as? String, colourNames.contains(led.uppercased()) {
                rows[i].led.selectItem(withTitle: led.uppercased())
            }
        }
        rebuildActionMenus()
    }

    /// The profile as the form has it, starting from the original so fields this editor doesn't know are kept.
    func profile() -> [String: Any] {
        var profile = original
        profile["match"] = match
        let label = labelField.stringValue.trimmingCharacters(in: .whitespaces)
        profile["label"] = label.isEmpty ? nil : label
        profile["colour"] = colour.indexOfSelectedItem <= 0 ? nil : colour.titleOfSelectedItem
        let url = urlField.stringValue.trimmingCharacters(in: .whitespaces)
        profile["shortcutsUrl"] = url.isEmpty ? nil : url
        var slots = original["slots"] as? [String: [String: Any]] ?? [:]
        for slot in editorSlots { slots.removeValue(forKey: slot.name) } // slots the editor doesn't show are kept
        for row in rows {
            var spec = slots[row.slot.name] ?? [:]
            spec[row.direction ?? "keycode"] = row.action.selectedItem?.representedObject as? String
            if !row.slot.encoder, row.led.indexOfSelectedItem > 0 { spec["led"] = row.led.titleOfSelectedItem }
            if !spec.isEmpty { slots[row.slot.name] = spec }
        }
        profile["slots"] = slots
        return profile
    }

    /// A reason the profile can't be saved, or nil.
    func problem(existingNames: Set<String>) -> String? {
        let label = labelField.stringValue.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return "The profile needs a name." }
        if label.count > 8 || !label.allSatisfy({ $0.isASCII }) { return "The display label can be up to 8 plain characters." }
        if name != originalName || draft, existingNames.contains(name) { return "There's already a profile called \(name)." }
        return nil
    }

    // MARK: shortcuts

    func lookUpShortcuts() {
        accessButton.isHidden = true
        launchButton.isHidden = true
        let p = profile()
        let key = cacheKey(for: p)
        let cached = key.flatMap { file.shortcutCache.get($0) }
        guard let app = runningApp(for: p) else {
            shortcuts = cached?.1 ?? []
            rebuildActionMenus()
            let appName = appMatches(p).first.flatMap { $0["name"] ?? $0["bundleId"] } ?? "The app"
            if let (date, list) = cached {
                let when = DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .none)
                shortcutStatus.stringValue = "\(appName) isn't running: showing its \(list.count) shortcuts from \(when)."
            } else {
                shortcutStatus.stringValue = key == nil ? "" : "\(appName) isn't running, so its menu shortcuts can't be listed. Record still works."
            }
            launchButton.isHidden = key == nil
            return
        }
        guard accessibilityTrusted(prompt: false) else {
            shortcuts = cached?.1 ?? []
            rebuildActionMenus()
            shortcutStatus.stringValue = "To list \(app.localizedName ?? "the app")'s shortcuts, allow QMK HID Host under Accessibility."
            accessButton.isHidden = false
            return
        }
        shortcutStatus.stringValue = "Looking up shortcuts…"
        let pid = app.processIdentifier, name = app.localizedName ?? "the app"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = discoverShortcuts(pid: pid) ?? []
            DispatchQueue.main.async {
                guard let self else { return }
                if let key, !found.isEmpty { self.file.shortcutCache.set(key, found) }
                self.shortcuts = found
                self.rebuildActionMenus()
                self.shortcutStatus.stringValue = found.isEmpty
                    ? "No shortcuts found in \(name)'s menus. Record one, or check its shortcuts page."
                    : "Found \(found.count) shortcuts in \(name)'s menus."
            }
        }
    }

    @objc private func launch() {
        let p = profile()
        let id = appMatches(p).first?["bundleId"] ?? (appMatches(p).isEmpty ? chromeBundleId : nil)
        guard let id, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
            status.stringValue = "Can't find the app to launch."
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] app, _ in
            DispatchQueue.main.async {
                // its menus take a moment to appear after launch
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self?.lookUpShortcuts() }
                self?.onLaunch?(app)
            }
        }
    }

    // MARK: actions

    @objc private func changed() { onChange?() }
    func controlTextDidChange(_ obj: Notification) { onChange?() }

    @objc private func changeMatch() { onChangeMatch?() }

    @objc private func openShortcutsPage() {
        let text = urlField.stringValue.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: text), url.scheme?.hasPrefix("http") == true else {
            status.stringValue = "The shortcuts page needs a full http(s) address."
            return
        }
        NSWorkspace.shared.open(url)
    }

    @objc private func openAccessibilitySettings() {
        _ = accessibilityTrusted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func recordPressed(_ sender: NSButton) {
        stopRecording()
        recordingRow = sender.tag
        sender.title = "Press keys…"
        status.stringValue = "Press the shortcut on the keyboard; Esc cancels."
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, let index = self.recordingRow else { return event }
            let mods = Modifiers(event.modifierFlags)
            if event.keyCode == 53 && mods.isEmpty { // Esc
                self.stopRecording()
                self.status.stringValue = ""
                return nil
            }
            guard let k = keystroke(virtualKey: Int(event.keyCode), modifiers: mods) else {
                self.status.stringValue = "That key can't be used here; try another."
                return nil
            }
            self.rows[index].recorded = k
            self.stopRecording()
            self.rebuildActionMenus()
            self.select(self.rows[index].action, k.keycode)
            self.status.stringValue = "Recorded \(k.display) as \(k.keycode)."
            self.onChange?()
            return nil
        }
    }

    func stopRecording() {
        if let monitor = keyMonitor { NSEvent.removeMonitor(monitor) }
        keyMonitor = nil
        if let index = recordingRow { rows[index].record.title = "Record" }
        recordingRow = nil
    }
}
