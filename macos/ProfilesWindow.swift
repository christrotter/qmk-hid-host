import AppKit

// The App Profiles window: every profile in profiles.json in a list on the left (apps, then sites; running ones first,
// ones that aren't running dimmed at the bottom; the profile the keyboard is using now marked), and the selected one's
// editor on the right. "Customize an App…" opens it on the picked app. Saving writes the file; the host reloads it on
// the next app switch, so a profile picked with the crosshair brings its app back to the front to take effect.
// It's built to stay out of the way: no dialogs while you work. Unsaved edits stay with their profile while you look
// at others (a dot marks them), delete, revert and discard happen at once and can be undone (⌘Z, or the Undo button in
// the message bar), and everything has a shortcut (handleShortcut). Only quitting with unsaved edits asks.

private struct Entry {
    var name: String
    var profile: [String: Any]
    var draft: Bool
    var picked: Target? // set when it came from the crosshair, so Save can bring the app back
}

private enum ListRow {
    case header(String)
    case entry(Int)
}

private final class ProfileCell: NSTableCellView {
    let icon = NSImageView()
    let title = NSTextField(labelWithString: "")
    let subtitle = NSTextField(labelWithString: "")
    let swatch = NSView()
    let live = NSTextField(labelWithString: "IN USE")
    private let stripe = NSView()

    /// The profile the keyboard is using now: an accent stripe down the row's edge and an "IN USE" pill.
    var isLive = false {
        didSet {
            live.isHidden = !isLive
            stripe.isHidden = !isLive
        }
    }

    /// The layer's colour, kept so it can be resolved again when the appearance changes.
    var swatchColour: NSColor? {
        didSet { swatch.layer?.backgroundColor = swatchColour.map { Theme.cgColor($0, in: self) } ?? NSColor.clear.cgColor }
    }

    /// Whether the profile's app is running; one that isn't is drawn faint.
    var running = true { didSet { applyTextColours() } }

    // a selected row in an 8-bit look is the palette's selection colour, so its text takes the colour that reads on it.
    // the system look's labels already switch for themselves
    override var backgroundStyle: NSView.BackgroundStyle { didSet { applyTextColours() } }

    func applyTextColours() {
        let selected = Theme.isPixel && backgroundStyle == .emphasized
        title.textColor = selected ? Theme.onSelection : running ? Theme.text : Theme.faintText
        subtitle.textColor = selected ? Theme.onSelection : Theme.secondaryText
    }

    /// Fonts and colours from the current look; the list sets them on every reload.
    func applyTheme() {
        title.font = Theme.body
        subtitle.font = running ? Theme.small : Theme.smallItalic
        live.font = Theme.pill
        live.textColor = Theme.onAccent
        swatch.layer?.cornerRadius = Theme.isPixel ? 0 : Theme.swatchSize / 2
        applyTextColours()
        applyLayerColours()
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        title.lineBreakMode = .byTruncatingTail
        subtitle.lineBreakMode = .byTruncatingTail
        icon.imageScaling = .scaleProportionallyUpOrDown // so the symbol fallbacks fill the icon's size too
        swatch.wantsLayer = true
        live.alignment = .center
        live.wantsLayer = true
        live.layer?.cornerRadius = 7
        live.toolTip = "The keyboard is using this profile now"
        stripe.wantsLayer = true
        stripe.layer?.cornerRadius = 1.5
        stripe.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stripe)
        let text = NSStackView(views: [title, subtitle])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        let stack = NSStackView(views: [icon, text, NSView(), live, swatch])
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: Theme.listIconSize),
            icon.heightAnchor.constraint(equalToConstant: Theme.listIconSize),
            swatch.widthAnchor.constraint(equalToConstant: Theme.swatchSize),
            swatch.heightAnchor.constraint(equalToConstant: Theme.swatchSize),
            live.widthAnchor.constraint(equalToConstant: 46),
            live.heightAnchor.constraint(equalToConstant: 14),
            stripe.leadingAnchor.constraint(equalTo: leadingAnchor),
            stripe.widthAnchor.constraint(equalToConstant: 3),
            stripe.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stripe.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
        text.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError() }

    // layers hold a fixed CGColor, so switching light / dark needs them set again
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColours()
    }

    private func applyLayerColours() {
        live.layer?.backgroundColor = Theme.cgColor(Theme.accent, in: self)
        stripe.layer?.backgroundColor = Theme.cgColor(Theme.accent, in: self)
        swatch.layer?.backgroundColor = swatchColour.map { Theme.cgColor($0, in: self) } ?? NSColor.clear.cgColor
    }
}

/// A list row. In an 8-bit look the selection is a square block of the palette's selection colour, and its cell is
/// told it's on an emphasized background even when the window isn't key, so its text keeps reading on that colour.
private final class ProfileRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard Theme.isPixel else { return super.drawSelection(in: dirtyRect) }
        Theme.selection.setFill()
        bounds.insetBy(dx: 4, dy: 2).fill()
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        Theme.isPixel && isSelected ? .emphasized : super.interiorBackgroundStyle
    }
}

private extension NSToolbarItem.Identifier {
    static let addProfile = Self("addProfile")
    static let searchProfiles = Self("searchProfiles")
    static let deleteProfile = Self("deleteProfile")
    static let editJSON = Self("editJSON")
}

final class ProfilesWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSMenuDelegate,
    NSToolbarDelegate {
    private let file: ProfilesFile
    private let picker: Picker
    private var window: NSWindow?
    private let table = NSTableView()
    private let search = NSSearchField()
    private let searchItem = NSSearchToolbarItem(itemIdentifier: .searchProfiles)
    private var sourceListBackground: NSColor? // the list's own background in the System look, put back on leaving an 8-bit one
    private var messageIsProblem = false
    // flipped, and at least as tall and as wide as the scroll view, so a short profile starts at the top-left instead of
    // sinking to the bottom of an unflipped clip view, and the editor's For: footer can sit at the bottom of the pane
    private let detail = FlippedView()
    private var entries: [Entry] = []
    private var rows: [ListRow] = []
    private var selectedName: String?
    /// Open editors by profile name. A profile's unsaved edits stay here while another one is shown, so switching never
    /// has to ask; its row shows a dot until it's saved or discarded.
    private var forms: [String: ProfileForm] = [:]
    private var form: ProfileForm? { selectedName.flatMap { forms[$0] } }
    private var loadedAt: Date?
    private var lastFront: (bundleId: String?, name: String?, domain: String?) = (nil, nil, nil)
    private var observers: [NSObjectProtocol] = []
    private var keyMonitor: Any?
    private let undo = UndoManager()
    private let saveButton = ThemedButton(title: "Save", target: nil, action: nil)
    private let discardButton = ThemedButton(title: "Discard Changes", target: nil, action: nil)
    private let revertButton = ThemedButton(title: "Revert to Previous", target: nil, action: nil)
    private let message = NSTextField(labelWithString: "")
    private let undoButton = ThemedButton(title: "Undo", target: nil, action: nil)
    // in an 8-bit look the toolbar is swapped for this bar of the window's own: macOS 26 puts toolbar buttons on glass
    // capsules that can't be turned off (neither a plain container view nor a tinted prominent style hides them)
    private let pixelBar = NSStackView()
    private let windowTitle = NSTextField(labelWithString: "App Profiles")
    private let pixelSearch = NSSearchField()
    private var toolbar: NSToolbar?
    private let backupBar: BackupBar
    private lazy var jsonWindow = ConfigWindow(path: file.url.path, title: "App Profiles (JSON)", saveTitle: "Save",
                                               autosave: "profiles-json",
                                               savedMessage: "Saved. It takes effect on the next app switch.",
                                               problem: profilesProblem) { [weak self] in
        self?.reloadIfChanged()
    }

    init(configPath: String, picker: Picker) {
        file = ProfilesFile(configPath: configPath)
        backupBar = BackupBar(configPath: configPath)
        self.picker = picker
        super.init()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.refreshList() })
        }
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != getpid() else { return }
            // Chrome's tab is only asked for while the window is open, since it's an AppleScript call
            let domain = app.bundleIdentifier == chromeBundleId && self?.window?.isVisible == true ? activeChromeDomain() : nil
            self?.lastFront = (app.bundleIdentifier, app.localizedName, domain)
            self?.refreshList()
        })
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() {
            lastFront = (app.bundleIdentifier, app.localizedName, nil)
        }
        observers.append(NotificationCenter.default.addObserver(forName: Theme.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.applyTheme()
        })
    }

    private var dirtyNames: [String] { forms.filter { $0.value.isDirty }.map(\.key).sorted() }
    var hasUnsavedChanges: Bool { !dirtyNames.isEmpty }

    // MARK: opening

    func show() {
        buildWindowIfNeeded()
        if loadedAt == nil || (file.modified != loadedAt && !hasUnsavedChanges) { reloadFromFile() }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Shows the picked app's (or site's) profile, starting a new one if it has none.
    func open(_ target: Target) {
        show()
        if let i = entries.firstIndex(where: { matches($0.profile, target) }) {
            entries[i].picked = target
            select(entries[i].name)
            return
        }
        let base = target.domain ?? target.name
        let name = uniqueName(base)
        let label = String(base.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(8))
        entries.append(Entry(name: name, profile: ["match": matchFor(target), "label": label], draft: true, picked: target))
        select(name)
    }

    private func matchFor(_ target: Target) -> [[String: String]] {
        target.domain.map { [["domain": $0]] } ?? target.bundleId.map { [["bundleId": $0]] } ?? [["name": target.name]]
    }

    private func matches(_ profile: [String: Any], _ target: Target) -> Bool {
        let list = profile["match"] as? [[String: String]] ?? []
        if let domain = target.domain { return list.contains { $0["domain"] == domain } }
        return list.contains { ($0["bundleId"] != nil && $0["bundleId"] == target.bundleId) || $0["name"] == target.name }
    }

    private func uniqueName(_ base: String) -> String {
        var name = base, n = 2
        while entries.contains(where: { $0.name == name }) { name = "\(base) \(n)"; n += 1 }
        return name
    }

    /// On quit: unsaved edits only live in memory, so they're the one thing worth a question.
    func confirmDiscard() -> Bool {
        guard jsonWindow.confirmDiscard() else { return false }
        let dirty = dirtyNames
        guard !dirty.isEmpty else { return true }
        show()
        let alert = NSAlert()
        alert.messageText = dirty.count == 1 ? "\(dirty[0]) has unsaved changes." : "\(dirty.count) profiles have unsaved changes."
        alert.informativeText = dirty.joined(separator: ", ")
        alert.addButton(withTitle: "Save All")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            for name in dirty {
                select(name)
                guard save(refocus: false) else { return false }
            }
            return true
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }

    // MARK: window

    private func buildWindowIfNeeded() {
        guard window == nil else { return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "App Profiles"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 860, height: 520)
        window.autorecalculatesKeyViewLoop = true

        // search, add and delete centred in the toolbar, Edit as JSON… at its right; the 8-bit bar has them the same way
        search.placeholderString = "Search  ⌘F"
        search.delegate = self
        searchItem.searchField = search
        searchItem.preferredWidthForSearchField = Theme.searchWidth
        let toolbar = NSToolbar(identifier: "profiles")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.centeredItemIdentifiers = [.searchProfiles, .addProfile, .deleteProfile]
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        self.toolbar = toolbar
        buildPixelBar()

        let column = NSTableColumn(identifier: .init("profile"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = Theme.listRowHeight
        table.style = .sourceList
        sourceListBackground = table.backgroundColor
        table.dataSource = self
        table.delegate = self
        let context = NSMenu()
        context.delegate = self
        table.menu = context
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        let sidebar = NSStackView(views: [scroll])
        sidebar.orientation = .vertical
        sidebar.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        sidebar.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true

        saveButton.target = self
        saveButton.action = #selector(saveClicked)
        saveButton.toolTip = "Save this profile  ⌘S"
        saveButton.isPrimary = true
        discardButton.target = self
        discardButton.action = #selector(discard)
        discardButton.toolTip = "Throw away this profile's unsaved changes; Undo brings them back  ⌘."
        revertButton.target = self
        revertButton.action = #selector(revertToPrevious)
        message.textColor = Theme.secondaryText
        message.lineBreakMode = .byTruncatingTail
        message.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        undoButton.target = self
        undoButton.action = #selector(undoClicked)
        undoButton.toolTip = "⌘Z"
        undoButton.isHidden = true
        let messageBar = NSStackView(views: [message, undoButton, NSView()])
        messageBar.edgeInsets = NSEdgeInsets(top: 6, left: Theme.paneInset, bottom: 0, right: Theme.paneInset)
        let buttons = NSStackView(views: [revertButton, NSView(), discardButton, saveButton])
        buttons.edgeInsets = NSEdgeInsets(top: 6, left: Theme.paneInset, bottom: 12, right: Theme.paneInset)
        let detailScroll = NSScrollView()
        detailScroll.documentView = detail
        detailScroll.hasVerticalScroller = true
        detailScroll.drawsBackground = false
        detail.translatesAutoresizingMaskIntoConstraints = false
        let right = NSStackView(views: [detailScroll, backupBar, messageBar, buttons])
        right.orientation = .vertical
        right.alignment = .width
        right.spacing = 0
        // each section the pane's full width: without this the editor sat centred, or right, in the pane
        for v in [detailScroll, backupBar, messageBar, buttons] as [NSView] {
            v.leadingAnchor.constraint(equalTo: right.leadingAnchor).isActive = true
            v.trailingAnchor.constraint(equalTo: right.trailingAnchor).isActive = true
        }

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(sidebar)
        split.addArrangedSubview(right)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        let root = NSView()
        for v in [pixelBar, split] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
            v.leadingAnchor.constraint(equalTo: root.leadingAnchor).isActive = true
            v.trailingAnchor.constraint(equalTo: root.trailingAnchor).isActive = true
        }
        pixelBar.topAnchor.constraint(equalTo: root.topAnchor).isActive = true
        split.bottomAnchor.constraint(equalTo: root.bottomAnchor).isActive = true
        // the split starts under the bar in an 8-bit look, at the top otherwise
        splitUnderBar = split.topAnchor.constraint(equalTo: pixelBar.bottomAnchor)
        splitAtTop = split.topAnchor.constraint(equalTo: root.topAnchor)
        splitAtTop?.isActive = true // applyTheme picks the right one
        window.contentView = root
        detail.topAnchor.constraint(equalTo: detailScroll.contentView.topAnchor).isActive = true
        detail.leadingAnchor.constraint(equalTo: detailScroll.contentView.leadingAnchor).isActive = true
        detail.widthAnchor.constraint(equalTo: detailScroll.contentView.widthAnchor).isActive = true
        detail.heightAnchor.constraint(greaterThanOrEqualTo: detailScroll.contentView.heightAnchor).isActive = true
        let fit = detail.heightAnchor.constraint(equalTo: detailScroll.contentView.heightAnchor)
        fit.priority = .init(500) // taller only when the editor needs it, then it scrolls
        fit.isActive = true
        window.center()
        window.setFrameAutosaveName("profiles")
        split.setPosition(300, ofDividerAt: 0)
        self.window = window

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window, self.form?.isRecording != true else { return event }
            return self.handleShortcut(event) ? nil : event
        }
        updateButtons()
        applyTheme()
    }

    private var splitUnderBar: NSLayoutConstraint?
    private var splitAtTop: NSLayoutConstraint?

    /// The 8-bit look's bar along the top, under the traffic lights: the title at the left, search, add and delete
    /// centred, Edit as JSON… at the right.
    private func buildPixelBar() {
        pixelSearch.placeholderString = "Search  ⌘F"
        pixelSearch.delegate = self
        pixelSearch.widthAnchor.constraint(equalToConstant: Theme.searchWidth).isActive = true
        let add = ThemedButton(title: "+", target: self, action: #selector(addProfile))
        add.toolTip = "New profile: pick an app (and Chrome tab) with the crosshair  ⌘N"
        add.setAccessibilityLabel("Add")
        let delete = ThemedButton(title: "−", target: self, action: #selector(deleteSelected))
        delete.toolTip = "Delete the selected profile; Undo brings it back  ⌘⌫"
        delete.setAccessibilityLabel("Delete")
        let json = ThemedButton(title: "Edit as JSON…", target: self, action: #selector(editJSON))
        json.toolTip = "Edit profiles.json as text"
        pixelBar.orientation = .horizontal
        pixelBar.spacing = 8
        // the traffic lights sit over the bar's left end
        pixelBar.edgeInsets = NSEdgeInsets(top: 4, left: 84, bottom: 4, right: Theme.windowInset)
        pixelBar.addView(windowTitle, in: .leading)
        for v in [pixelSearch, add, delete] as [NSView] { pixelBar.addView(v, in: .center) }
        pixelBar.addView(json, in: .trailing)
        pixelBar.heightAnchor.constraint(equalToConstant: 36).isActive = true
    }

    /// The search field in use: the toolbar's, or the 8-bit bar's.
    private var activeSearch: NSSearchField { Theme.isPixel ? pixelSearch : search }

    /// The look's window and list colours; the rows and editors restyle themselves on the reload and their own notice.
    private func applyTheme() {
        guard let window else { return }
        window.backgroundColor = Theme.windowBackground
        let pixel = Theme.isPixel
        // 8-bit: no toolbar, and the content (the bar first) runs up under the transparent title bar
        if pixel, window.toolbar != nil {
            pixelSearch.stringValue = search.stringValue
            window.toolbar = nil
            window.styleMask.insert(.fullSizeContentView)
        } else if !pixel, window.toolbar == nil {
            search.stringValue = pixelSearch.stringValue
            window.styleMask.remove(.fullSizeContentView)
            window.toolbar = toolbar
        }
        window.titlebarAppearsTransparent = pixel
        window.titleVisibility = pixel ? .hidden : .visible
        pixelBar.isHidden = !pixel
        splitAtTop?.isActive = false
        splitUnderBar?.isActive = false
        (pixel ? splitUnderBar : splitAtTop)?.isActive = true
        windowTitle.font = Theme.heading
        windowTitle.textColor = Theme.text
        search.font = Theme.field
        pixelSearch.font = Theme.field
        message.font = Theme.label
        table.style = Theme.isPixel ? .plain : .sourceList
        table.backgroundColor = Theme.isPixel ? Theme.sidebarBackground : sourceListBackground ?? table.backgroundColor
        message.textColor = messageIsProblem ? Theme.problem : Theme.secondaryText
        refreshList()
    }

    // MARK: toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, .searchProfiles, .addProfile, .deleteProfile, .flexibleSpace, .editJSON]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        func button(_ symbol: String, _ label: String, _ action: Selector, _ tip: String) -> NSToolbarItem {
            let item = NSToolbarItem(itemIdentifier: id)
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            item.label = label
            item.isBordered = true
            item.target = self
            item.action = action
            item.toolTip = tip
            return item
        }
        switch id {
        case .addProfile:
            return button("plus", "Add", #selector(addProfile), "New profile: pick an app (and Chrome tab) with the crosshair  ⌘N")
        case .deleteProfile:
            return button("minus", "Delete", #selector(deleteSelected), "Delete the selected profile; Undo brings it back  ⌘⌫")
        case .searchProfiles:
            return searchItem
        case .editJSON:
            let item = NSToolbarItem(itemIdentifier: id)
            item.title = "Edit as JSON…"
            item.label = "Edit as JSON"
            item.isBordered = true
            item.target = self
            item.action = #selector(editJSON)
            item.toolTip = "Edit profiles.json as text"
            return item
        default:
            return nil
        }
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { undo }

    func windowDidBecomeKey(_ notification: Notification) { reloadIfChanged() }

    // closing keeps any unsaved edits: they're still there when the window opens again, and only quitting asks
    func windowWillClose(_ notification: Notification) {
        form?.closeSlotEditor()
        form?.stopRecording()
    }

    /// The window's own shortcuts. ⌘Z isn't here: it goes through the window's undo manager, so it undoes typing in a
    /// field and the profile actions everywhere else.
    private func handleShortcut(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .shift, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let tableFocused = window?.firstResponder === table
        switch (mods, key) {
        case (.command, "n"): addProfile()
        case (.command, "s"): saveClicked()
        case (.command, "."): discard()
        case ([.command, .option], "r"): revertToPrevious()
        case (.command, "d"): selectedName.map(duplicate)
        // the toolbar's: expands the field first if the toolbar collapsed it
        case (.command, "f"): if Theme.isPixel { window?.makeFirstResponder(pixelSearch) } else { searchItem.beginSearchInteraction() }
        // ⌘⌫ only deletes the profile from the list: in a text field it's the usual delete-to-start-of-line
        case (.command, _) where event.keyCode == 51 && tableFocused: deleteSelected()
        default: return false
        }
        return true
    }

    // MARK: messages

    /// Says what just happened, in the bar under the editor. undoable: show an Undo button for it.
    private func say(_ text: String, undoable: Bool = false, problem: Bool = false) {
        message.stringValue = text
        messageIsProblem = problem
        message.textColor = problem ? Theme.problem : Theme.secondaryText
        undoButton.isHidden = !undoable
        if undoable { undoButton.title = "Undo \(undo.undoActionName)" }
    }

    @objc private func undoClicked() {
        undo.undo()
    }

    // MARK: list

    private func reloadFromFile() {
        do {
            try file.load()
        } catch {
            showDetailMessage("Couldn't read \(file.url.lastPathComponent): \(error.localizedDescription). Use Edit as JSON… to fix it.")
            return
        }
        loadedAt = file.modified
        let drafts = entries.filter(\.draft)
        let picked = Dictionary(entries.compactMap { e in e.picked.map { (e.name, $0) } }, uniquingKeysWith: { a, _ in a })
        entries = file.profiles.map { Entry(name: $0.key, profile: $0.value, draft: false, picked: picked[$0.key]) } + drafts
        // editors without unsaved edits are rebuilt from the file; ones with edits keep them
        forms = forms.filter { name, form in form.isDirty && entries.contains { $0.name == name } }
        refreshList()
        select(selectedName.flatMap { name in entries.contains { $0.name == name } ? name : nil }, force: true)
    }

    private func reloadIfChanged() {
        guard window != nil, file.modified != loadedAt, !hasUnsavedChanges else { return }
        reloadFromFile()
    }

    private func isRunning(_ entry: Entry) -> Bool { runningApp(for: entry.profile) != nil }

    /// Resolves the focused app as the host does: a site beats its browser's app profile.
    private func liveName() -> String? {
        let saved = entries.filter { !$0.draft }
        if let domain = lastFront.domain,
           let e = saved.first(where: { domainMatches($0.profile).contains(domain) }) { return e.name }
        return saved.first(where: { e in
            appMatches(e.profile).contains { ($0["bundleId"] != nil && $0["bundleId"] == lastFront.bundleId) || ($0["name"] != nil && $0["name"] == lastFront.name) }
        })?.name
    }

    private func refreshList() {
        guard window != nil else { return }
        let query = activeSearch.stringValue.lowercased()
        let visible = entries.indices.filter { i in
            query.isEmpty || entries[i].name.lowercased().contains(query)
                || ((entries[i].profile["label"] as? String)?.lowercased().contains(query) ?? false)
                || (entries[i].profile["match"] as? [[String: String]] ?? []).contains { $0.values.contains { $0.lowercased().contains(query) } }
        }
        func sorted(_ ids: [Int]) -> [Int] {
            ids.sorted { a, b in
                let ra = isRunning(entries[a]), rb = isRunning(entries[b])
                if ra != rb { return ra } // running first, the rest at the bottom
                return entries[a].name.localizedCaseInsensitiveCompare(entries[b].name) == .orderedAscending
            }
        }
        let apps = sorted(visible.filter { !appMatches(entries[$0].profile).isEmpty || domainMatches(entries[$0].profile).isEmpty })
        let sites = sorted(visible.filter { appMatches(entries[$0].profile).isEmpty && !domainMatches(entries[$0].profile).isEmpty })
        rows = []
        if !apps.isEmpty { rows.append(.header("Apps")); rows += apps.map { .entry($0) } }
        if !sites.isEmpty { rows.append(.header("Sites")); rows += sites.map { .entry($0) } }
        table.reloadData()
        if let name = selectedName, let row = rowIndex(for: name) {
            table.selectRowIndexes([row], byExtendingSelection: false)
        }
    }

    /// Redraws one row, e.g. when its unsaved-changes dot comes or goes.
    private func refreshRow(_ name: String) {
        guard let row = rowIndex(for: name) else { return }
        table.reloadData(forRowIndexes: [row], columnIndexes: [0])
    }

    private func rowIndex(for name: String) -> Int? {
        rows.firstIndex { if case .entry(let i) = $0 { return entries[i].name == name } else { return false } }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    // in an 8-bit look the Apps / Sites rows are plain rows, without the system's group row background
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .header = rows[row] { return !Theme.isPixel }
        return false
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { ProfileRowView() }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .header = rows[row] { return Theme.listHeaderHeight }
        return Theme.listRowHeight
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .header = rows[row] { return false }
        return true
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let title):
            let field = NSTextField(labelWithString: title)
            field.font = Theme.sectionHeading
            field.textColor = Theme.secondaryText
            return field
        case .entry(let i):
            let entry = entries[i]
            let cell = (tableView.makeView(withIdentifier: .init("cell"), owner: nil) as? ProfileCell) ?? {
                let c = ProfileCell()
                c.identifier = .init("cell")
                return c
            }()
            let running = isRunning(entry)
            let edited = forms[entry.name]?.isDirty == true
            cell.icon.image = icon(for: entry)
            cell.icon.alphaValue = running ? 1 : 0.35
            cell.title.stringValue = entry.name + (entry.draft ? " (new)" : "") + (edited ? "  •" : "")
            cell.title.toolTip = edited ? "Unsaved changes" : nil
            let label = entry.profile["label"] as? String
            let detail = running ? (label ?? "") : "not running" + (label.map { " · \($0)" } ?? "")
            cell.subtitle.stringValue = detail
            cell.running = running
            cell.swatchColour = Theme.qmkColour(entry.profile["colour"] as? String)
            cell.applyTheme()
            cell.isLive = !entry.draft && entry.name == liveName()
            return cell
        }
    }

    private func icon(for entry: Entry) -> NSImage? {
        if let id = appMatches(entry.profile).first?["bundleId"],
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        if let app = runningApp(for: entry.profile), !appMatches(entry.profile).isEmpty { return app.icon }
        let symbol = appMatches(entry.profile).isEmpty && !domainMatches(entry.profile).isEmpty ? "globe" : "app.dashed"
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    func controlTextDidChange(_ obj: Notification) { refreshList() }

    /// ↓ (or Return) in the search field moves into the list.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === activeSearch, selector == #selector(NSResponder.moveDown(_:)) || selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        window?.makeFirstResponder(table)
        if let first = rows.firstIndex(where: { if case .entry = $0 { return true } else { return false } }) {
            table.selectRowIndexes([first], byExtendingSelection: false)
        }
        return true
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        guard row >= 0, case .entry(let i) = rows[row] else { return }
        if entries[i].name != selectedName { select(entries[i].name) }
    }

    // MARK: detail

    private func select(_ name: String?, force: Bool = false) {
        if !force, name == selectedName, form != nil { return }
        form?.closeSlotEditor()
        form?.stopRecording()
        selectedName = name
        refreshList()
        detail.subviews.forEach { $0.removeFromSuperview() }
        guard let name, let entry = entries.first(where: { $0.name == name }) else {
            showDetailMessage(entries.isEmpty ? "No profiles yet. Use + (⌘N) to pick an app." : "Select a profile, or use + (⌘N) to pick an app.")
            return
        }
        let form = forms[name] ?? makeForm(entry)
        forms[name] = form
        place(form.view)
        updateButtons()
    }

    private func makeForm(_ entry: Entry) -> ProfileForm {
        let form = ProfileForm(name: entry.name, profile: entry.profile, draft: entry.draft, file: file)
        let name = entry.name
        form.onChange = { [weak self] in
            self?.updateButtons()
            self?.refreshRow(name)
        }
        form.onChangeMatch = { [weak self] in self?.changeMatch() }
        form.onLaunch = { [weak self] _ in self?.refreshList() }
        return form
    }

    private func place(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        detail.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: detail.topAnchor),
            view.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: detail.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: detail.bottomAnchor),
        ])
    }

    private func showDetailMessage(_ text: String) {
        detail.subviews.forEach { $0.removeFromSuperview() }
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = Theme.secondaryText
        let stack = NSStackView(views: [label])
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        place(stack)
        updateButtons()
    }

    private func updateButtons() {
        let dirty = form?.isDirty == true
        saveButton.isEnabled = dirty
        discardButton.isEnabled = dirty
        window?.isDocumentEdited = hasUnsavedChanges
        let previous = selectedName.map { file.history.count(for: $0) } ?? 0
        revertButton.isEnabled = form != nil && form?.draft == false && previous > 0
        revertButton.toolTip = (previous > 0
            ? "Put back the version saved before this one (\(previous) earlier version\(previous == 1 ? "" : "s") kept); Undo brings this one back"
            : "No earlier saved version of this profile") + "  ⌘⌥R"
    }

    // MARK: actions

    @objc private func saveClicked() { save(refocus: true) }

    @discardableResult
    private func save(refocus: Bool) -> Bool {
        guard let form, form.isDirty, let index = entries.firstIndex(where: { $0.name == form.originalName }) else { return false }
        let others = Set(entries.map(\.name)).subtracting([form.originalName])
        if let problem = form.problem(existingNames: others) {
            say(problem, problem: true)
            return false
        }
        let entry = entries[index]
        do {
            try file.save(name: form.name, replacing: entry.draft ? nil : entry.name, profile: form.profile())
        } catch {
            say("Not saved: \(error.localizedDescription)", problem: true)
            return false
        }
        entries.remove(at: index)
        forms.removeValue(forKey: form.originalName)
        selectedName = form.name
        reloadFromFile()
        if let i = entries.firstIndex(where: { $0.name == form.name }) { entries[i].picked = entry.picked }
        // a profile picked with the crosshair: bring its app back, which makes the host reload and push the profile
        if refocus, let pid = entry.picked?.pid, let app = NSRunningApplication(processIdentifier: pid) {
            app.activate()
        } else {
            say("Saved \(form.name). It takes effect the next time its app comes to the front.")
        }
        backupBar.saved()
        return true
    }

    @objc private func discard() {
        guard let name = selectedName, let form, form.isDirty else { return }
        let entry = entries.first { $0.name == name }
        forms.removeValue(forKey: name)
        if form.draft { entries.removeAll { $0.name == name && $0.draft } }
        undo.registerUndo(withTarget: self) { target in
            // the editor comes back with its unsaved edits, and a new profile comes back to the list
            if let entry, !target.entries.contains(where: { $0.name == name }) { target.entries.append(entry) }
            target.forms[name] = form
            target.select(name, force: true)
            target.say("Brought back the unsaved changes to \(name).")
        }
        undo.setActionName("Discard Changes")
        select(form.draft ? nil : name, force: true)
        say("Discarded the changes to \(name).", undoable: true)
    }

    @objc private func revertToPrevious() {
        guard let name = selectedName, form?.draft == false, file.history.count(for: name) > 0 else { return }
        let before = file.profiles[name]
        let pending = forms[name]
        do {
            guard try file.revert(name: name) else { return }
        } catch {
            say("Couldn't revert: \(error.localizedDescription)", problem: true)
            return
        }
        let reverted = file.profiles[name]
        undo.registerUndo(withTarget: self) { target in
            do {
                try target.file.restore(name: name, profile: before, popHistory: false, pushHistory: reverted)
            } catch {
                target.say("Couldn't undo: \(error.localizedDescription)", problem: true)
                return
            }
            target.forms.removeValue(forKey: name)
            target.reloadFromFile()
            if let pending, pending.isDirty { target.forms[name] = pending }
            target.select(name, force: true)
            target.say("Put \(name) back as it was before the revert.")
        }
        undo.setActionName("Revert")
        forms.removeValue(forKey: name)
        reloadFromFile()
        say("Reverted \(name) to its previously saved version. It takes effect the next time its app comes to the front.", undoable: true)
    }

    @objc private func addProfile() {
        window?.orderOut(nil)
        picker.start { [weak self] target in
            guard let self else { return }
            if let target { self.open(target) } else { self.show() }
        }
    }

    private func changeMatch() {
        guard let form else { return }
        window?.orderOut(nil)
        picker.start { [weak self] target in
            self?.show()
            guard let self, let target else { return }
            form.setMatch(self.matchFor(target))
            if let i = self.entries.firstIndex(where: { $0.name == form.originalName }) { self.entries[i].picked = target }
        }
    }

    @objc private func deleteSelected() { deleteProfile(named: selectedName) }

    private func deleteProfile(named name: String?) {
        guard let name, let entry = entries.first(where: { $0.name == name }) else { return }
        let pending = forms[name]
        if !entry.draft {
            do {
                try file.save(name: name, replacing: nil, profile: nil)
            } catch {
                say("Not deleted: \(error.localizedDescription)", problem: true)
                return
            }
        }
        entries.removeAll { $0.name == name }
        forms.removeValue(forKey: name)
        undo.registerUndo(withTarget: self) { target in
            if !entry.draft {
                do {
                    try target.file.restore(name: name, profile: entry.profile, popHistory: true)
                } catch {
                    target.say("Couldn't undo: \(error.localizedDescription)", problem: true)
                    return
                }
                target.reloadFromFile()
            } else {
                target.entries.append(entry)
            }
            if let pending { target.forms[name] = pending }
            target.select(name, force: true)
            target.say("Brought back \(name).")
        }
        undo.setActionName("Delete")
        if selectedName == name { selectedName = nil }
        if entry.draft { select(nil, force: true) } else { reloadFromFile() }
        say("Deleted \(name).", undoable: true)
    }

    private func duplicate(named name: String) {
        guard let entry = entries.first(where: { $0.name == name }), !entry.draft else { return }
        let copyName = uniqueName("\(name) copy")
        var profile = forms[name]?.profile() ?? entry.profile
        profile["match"] = [[String: String]]() // a copy needs its own app: Change… picks one
        entries.append(Entry(name: copyName, profile: profile, draft: true, picked: nil))
        select(copyName)
        say("Duplicated \(name). Use Change… to pick the app this copy is for.")
    }

    @objc private func editJSON() {
        guard !hasUnsavedChanges else {
            say("Save or discard the unsaved changes (\(dirtyNames.joined(separator: ", "))) before editing the JSON.", problem: true)
            return
        }
        jsonWindow.show()
    }

    // MARK: context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard row >= 0, case .entry(let i) = rows[row] else { return }
        let name = entries[i].name
        let items: [(String, Selector)] = [("Duplicate", #selector(contextDuplicate(_:))), ("Delete", #selector(contextDelete(_:)))]
        for (title, action) in items {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = name
            item.isEnabled = !entries[i].draft || title == "Delete"
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let finder = NSMenuItem(title: "Show profiles.json in Finder", action: #selector(showInFinder), keyEquivalent: "")
        finder.target = self
        menu.addItem(finder)
    }

    @objc private func contextDuplicate(_ sender: NSMenuItem) { (sender.representedObject as? String).map(duplicate) }
    @objc private func contextDelete(_ sender: NSMenuItem) { deleteProfile(named: sender.representedObject as? String) }
    @objc private func showInFinder() { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
}

/// For the JSON editor: the same checks as the host makes before it uses the file. Nil when it's fine.
func profilesProblem(_ text: String) -> String? {
    guard let data = text.data(using: .utf8) else { return "Not text." }
    let object: Any
    do {
        object = try JSONSerialization.jsonObject(with: data)
    } catch {
        return (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription
    }
    guard let root = object as? [String: Any] else { return "The file must be a JSON object." }
    guard (root["version"] as? Int) == 1 else { return "\"version\" must be 1." }
    guard let profiles = root["profiles"] as? [String: Any] else { return "\"profiles\" must be an object." }
    for (name, value) in profiles {
        guard let profile = value as? [String: Any] else { return "\(name) must be an object." }
        guard profile["match"] is [[String: String]] else { return "\(name): \"match\" must be a list of objects." }
    }
    return nil
}

/// A view whose origin is at the top-left, for a scroll view's document.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
