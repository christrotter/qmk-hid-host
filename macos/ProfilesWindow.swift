import AppKit

// The Keyboard tab: one list on the left, Layers & Profiles: the base layers from the firmware repo's layers.json at
// the top, then every profile in profiles.json, apps and sites together (running ones first, ones that aren't running
// dimmed at the bottom; the profile the keyboard is using now marked), each tagged with its kind; the selected one's
// editor on the right (a base layer's is its board). `+` (⌘N) picks an app with the crosshair. Saving writes the file; the host reloads it on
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
    case header(String) // only to say why there are no base layers
    case layer(String) // a base layer, by name
    case entry(Int)
}

/// What a row in the list is, for its tag.
private enum RowKind: String {
    case baseLayer = "BASE LAYER"
    case app = "APP PROFILE"
    case site = "SITE"
}

private final class ProfileCell: NSTableCellView {
    let icon = NSImageView()
    let title = NSTextField(labelWithString: "")
    let subtitle = NSTextField(labelWithString: "")
    let kind = NSTextField(labelWithString: "") // BASE LAYER, APP PROFILE or SITE
    let swatch = NSView()
    let live = NSTextField(labelWithString: "IN USE")
    private let stripe = NSView()

    /// The profile the keyboard is using now: an accent stripe down the row's edge and an "IN USE" pill, on the second
    /// line in place of the kind and subtitle, so the narrow list still has room for the name.
    var isLive = false {
        didSet {
            live.isHidden = !isLive
            kind.isHidden = isLive
            subtitle.isHidden = isLive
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
        kind.textColor = selected ? Theme.onSelection : Theme.secondaryText
    }

    /// Fonts and colours from the current look; the list sets them on every reload.
    func applyTheme() {
        title.font = Theme.body
        subtitle.font = running ? Theme.small : Theme.smallItalic
        kind.font = Theme.tag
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
        live.layer?.cornerRadius = 14
        live.toolTip = "The keyboard is using this profile now"
        stripe.wantsLayer = true
        stripe.layer?.cornerRadius = 1.5
        stripe.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stripe)
        kind.setContentHuggingPriority(.required, for: .horizontal)
        kind.setContentCompressionResistancePriority(.required, for: .horizontal)
        let line = NSStackView(views: [kind, subtitle, live])
        line.spacing = 6
        line.alignment = .firstBaseline
        let text = NSStackView(views: [title, line])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        // the text takes the room between the icon and the swatch, which keeps to the right edge
        text.setContentHuggingPriority(.init(1), for: .horizontal)
        let stack = NSStackView(views: [icon, text, swatch])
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
            live.widthAnchor.constraint(equalToConstant: 92),
            live.heightAnchor.constraint(equalToConstant: 28),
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

final class ProfilesWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSMenuDelegate, TabPage {
    private let file: ProfilesFile
    private let picker: Picker
    /// Brings the main window to the front on this tab; set by the main window.
    var present: () -> Void = {}
    var dirtyChanged: () -> Void = {}
    /// Gets the window out of the way of the crosshair; set by the main window.
    var hide: () -> Void = {}
    private var root: NSView?
    private var window: NSWindow? { root?.window }
    private let table = NSTableView()
    private let search = NSSearchField()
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
    private let undo = UndoManager()
    private let saveButton = ThemedButton(title: "Save", target: nil, action: nil)
    private let discardButton = ThemedButton(title: "Discard Changes", target: nil, action: nil)
    private let revertButton = ThemedButton(title: "Revert to Previous", target: nil, action: nil)
    private let message = NSTextField(labelWithString: "")
    private let undoButton = ThemedButton(title: "Undo", target: nil, action: nil)
    // search, add and delete centred along the top of the tab, Edit as JSON… at the right. Not in the window's toolbar,
    // which holds the tabs (and in 8-bit isn't there: macOS 26 puts toolbar buttons on glass capsules that can't be
    // turned off)
    private let topBar = NSStackView()
    // the base layers, at the top of the list: selecting one shows its whole board from the firmware repo's layers.json
    // (step 4b) with layers-overlay.json's changes over it in the editor pane, edited there (LayerEditor.swift) and saved
    // to the overlay, which the host puts on the keyboard. shownLayer is _APP while a profile is selected

    private let layers = BaseLayers()
    private static let layerKey = "keyboardLayer"
    private static let appLayer = "_APP"
    private var shownLayer = UserDefaults.standard.string(forKey: layerKey) ?? appLayer
    private let layerPage = NSView()
    private let layerBoard = LayerBoardView()
    private let layerNote = NSTextField(wrappingLabelWithString: "")
    // editing base layers: each edited layer's draft until Save Layers writes layers-overlay.json
    private var layerDrafts: [String: BaseLayer] = [:]
    private var layersStale = false // layers.json or the overlay changed on disk under the drafts: Save refuses until Discard
    private var layerGuardShown = false // Save's warning about QK_BOOT or _MGMT was shown; a second Save goes ahead
    private let layerEditor = LayerEditController()
    private let layerMessage = NSTextField(labelWithString: "")
    private let layerSave = ThemedButton(title: "Save Layers", target: nil, action: nil)
    private let layerDiscard = ThemedButton(title: "Discard Changes", target: nil, action: nil)
    private let layerReset = ThemedButton(title: "Reset Layer", target: nil, action: nil)
    // the host's layers-status.json: what the keyboard did with the overlay; read every 2 s while a base layer shows
    private var layerStatus: [String: Any] = [:]
    private var layerStatusTimer: Timer?
    private var profileViews: [NSView] = [] // the editor, and the save section's message and buttons
    private let layerBar = NSStackView() // the layer's message and buttons, in the save section in place of the profile's
    private var split: NSSplitView?
    private var dividerPlaced = false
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

    func show() { present() }

    /// Shows the tab on the profile of the app that was in front (the one marked IN USE), if it has one.
    func showInUse() {
        show()
        showLayer(Self.appLayer)
        // Chrome's tab is only asked for while the window is open, so ask now for a site's profile
        if lastFront.bundleId == chromeBundleId, lastFront.domain == nil { lastFront.domain = activeChromeDomain() }
        if let name = liveName() { select(name) }
    }

    // MARK: tab

    var view: NSView {
        buildIfNeeded()
        return root!
    }

    var undoManager: UndoManager { undo }
    var isDirty: Bool { hasUnsavedChanges || !layerDrafts.isEmpty }
    var capturesKeys: Bool { form?.isRecording == true || layerEditor.isRecording }

    func willShow() {
        buildIfNeeded()
        if loadedAt == nil || (file.modified != loadedAt && !hasUnsavedChanges) { reloadFromFile() }
        reloadLayers()
        followLayerStatus(!layerPage.isHidden)
    }

    func didShow() {
        // once it has a size in the window
        if !dividerPlaced, let split {
            split.layoutSubtreeIfNeeded()
            split.setPosition(195, ofDividerAt: 0)
            dividerPlaced = true
        }
    }

    func windowDidBecomeKey() {
        reloadIfChanged()
        reloadLayers()
    }

    // another tab, or the window closing: unsaved edits stay, and only quitting asks
    func didHide() {
        form?.closeSlotEditor()
        form?.stopRecording()
        layerEditor.close()
        followLayerStatus(false)
    }

    var firstResponder: NSView? { table }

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
        let layerNames = layerDrafts.keys.sorted().map { $0.hasPrefix("_") ? String($0.dropFirst()) : $0 }
        guard !dirty.isEmpty || !layerNames.isEmpty else { return true }
        show()
        let alert = NSAlert()
        let all = dirty + layerNames.map { "the \($0) layer" }
        alert.messageText = all.count == 1 ? "\(all[0]) has unsaved changes." : "\(all.count) profiles and layers have unsaved changes."
        alert.informativeText = all.joined(separator: ", ")
        alert.addButton(withTitle: "Save All")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            for name in dirty {
                select(name)
                guard save(refocus: false) else { return false }
            }
            if !layerNames.isEmpty {
                layerGuardShown = true // asked already, by Save All
                guard saveLayers() else { return false }
            }
            return true
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }

    // MARK: building

    private func buildIfNeeded() {
        guard root == nil else { return }
        search.placeholderString = "Search  ⌘F"
        search.delegate = self
        search.widthAnchor.constraint(equalToConstant: Theme.searchWidth).isActive = true
        buildTopBar()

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
        sidebar.edgeInsets = NSEdgeInsets(top: 10, left: 6, bottom: 10, right: 6)
        // as narrow as a row fits: icon, the IN USE pill under the name, swatch; the divider drags it wider
        sidebar.widthAnchor.constraint(greaterThanOrEqualToConstant: 195).isActive = true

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
        let buttons = NSStackView(views: [revertButton, NSView(), discardButton, saveButton])
        // the save section, across the whole bottom of the tab under the list and the editor: messages, the keyboard
        // backup, and the selected profile's Revert / Discard / Save
        let bottom = NSStackView(views: [messageBar, layerBar, backupBar, buttons])
        bottom.orientation = .vertical
        bottom.alignment = .width
        bottom.spacing = 8
        // its own height, row by row; the split takes the rest
        for v in [bottom, messageBar, layerBar, backupBar, buttons] { v.setHuggingPriority(.required, for: .vertical) }
        bottom.edgeInsets = NSEdgeInsets(top: 10, left: Theme.windowInset, bottom: 12, right: Theme.windowInset)
        for v in [messageBar, layerBar, backupBar, buttons] as [NSView] {
            v.leadingAnchor.constraint(equalTo: bottom.leadingAnchor, constant: Theme.windowInset).isActive = true
            v.trailingAnchor.constraint(equalTo: bottom.trailingAnchor, constant: -Theme.windowInset).isActive = true
        }
        let rule = NSBox()
        rule.boxType = .separator
        rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
        let detailScroll = NSScrollView()
        detailScroll.documentView = detail
        detailScroll.hasVerticalScroller = true
        detailScroll.drawsBackground = false
        detail.translatesAutoresizingMaskIntoConstraints = false
        let right = NSStackView(views: [detailScroll, layerPage])
        right.orientation = .vertical
        right.alignment = .width
        right.spacing = 0
        // the editor the pane's full width: without this it sat centred, or right, in the pane
        for v in [detailScroll, layerPage] {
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
        for v in [topBar, split, rule, bottom] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
            v.leadingAnchor.constraint(equalTo: root.leadingAnchor).isActive = true
            v.trailingAnchor.constraint(equalTo: root.trailingAnchor).isActive = true
        }
        topBar.topAnchor.constraint(equalTo: root.topAnchor).isActive = true
        split.topAnchor.constraint(equalTo: topBar.bottomAnchor).isActive = true
        rule.topAnchor.constraint(equalTo: split.bottomAnchor).isActive = true
        bottom.topAnchor.constraint(equalTo: rule.bottomAnchor).isActive = true
        bottom.bottomAnchor.constraint(equalTo: root.bottomAnchor).isActive = true
        profileViews = [detailScroll, messageBar, buttons]
        buildLayerPage()
        self.root = root
        detail.topAnchor.constraint(equalTo: detailScroll.contentView.topAnchor).isActive = true
        detail.leadingAnchor.constraint(equalTo: detailScroll.contentView.leadingAnchor).isActive = true
        detail.widthAnchor.constraint(equalTo: detailScroll.contentView.widthAnchor).isActive = true
        detail.heightAnchor.constraint(greaterThanOrEqualTo: detailScroll.contentView.heightAnchor).isActive = true
        let fit = detail.heightAnchor.constraint(equalTo: detailScroll.contentView.heightAnchor)
        fit.priority = .init(500) // taller only when the editor needs it, then it scrolls
        fit.isActive = true
        self.split = split
        updateButtons()
        applyTheme()
    }

    /// The bar along the top of the tab: search, add and delete centred, Edit as JSON… at the right.
    private func buildTopBar() {
        let add = ThemedButton(title: "+", target: self, action: #selector(addProfile))
        add.toolTip = "New profile: pick an app (and Chrome tab) with the crosshair  ⌘N"
        add.setAccessibilityLabel("Add")
        let delete = ThemedButton(title: "−", target: self, action: #selector(deleteSelected))
        delete.toolTip = "Delete the selected profile; Undo brings it back  ⌘⌫"
        delete.setAccessibilityLabel("Delete")
        let json = ThemedButton(title: "Edit as JSON…", target: self, action: #selector(editJSON))
        json.toolTip = "Edit profiles.json as text"
        topBar.orientation = .horizontal
        topBar.spacing = 8
        topBar.edgeInsets = NSEdgeInsets(top: 6, left: Theme.windowInset, bottom: 4, right: Theme.windowInset)
        for v in [search, add, delete] as [NSView] { topBar.addView(v, in: .center) }
        topBar.addView(json, in: .trailing)
        topBar.heightAnchor.constraint(equalToConstant: 38).isActive = true
    }

    // MARK: layers

    /// What the editor pane shows for a base layer: a line on where it comes from, and the board; its bar goes in the
    /// save section.
    private func buildLayerPage() {
        layerNote.textColor = Theme.secondaryText
        layerBoard.translatesAutoresizingMaskIntoConstraints = false
        layerNote.translatesAutoresizingMaskIntoConstraints = false
        layerPage.translatesAutoresizingMaskIntoConstraints = false
        layerPage.addSubview(layerNote)
        layerPage.addSubview(layerBoard)
        // editing: a click (or Return on the focused part) opens its editor; the bar along the bottom saves
        layerBoard.onEdit = { [weak self] target, name, rect in
            guard let self, let layer = self.shownBaseLayer else { return }
            self.layerBoard.openPart = name
            self.layerEditor.open(layer: layer.name, target: target, name: name, at: rect, of: self.layerBoard)
        }
        layerEditor.layer = { [weak self] name in self?.layerDrafts[name] ?? self?.layers.layers.first { $0.name == name } }
        layerEditor.change = { [weak self] name, action, edit in self?.editLayer(name, action, edit) }
        layerEditor.layerNames = { [weak self] in self?.layers.layers.map(\.name) ?? [] }
        layerEditor.factory = { [weak self] name in self?.layers.factory.first { $0.name == name } }
        layerEditor.onClose = { [weak self] in self?.layerBoard.openPart = nil }
        layerSave.target = self
        layerSave.action = #selector(saveLayersClicked)
        layerSave.isPrimary = true
        layerSave.toolTip = "Save your layer changes to layers-overlay.json; the host puts them on the keyboard, no flashing  ⌘S"
        layerDiscard.target = self
        layerDiscard.action = #selector(discardLayers)
        layerDiscard.toolTip = "Throw away the unsaved layer changes  ⌘."
        layerReset.target = self
        layerReset.action = #selector(resetLayer)
        layerReset.toolTip = "Put this layer back to the firmware's compiled layout (layers.json); Save Layers to put that on the keyboard"
        layerMessage.textColor = Theme.secondaryText
        layerMessage.lineBreakMode = .byTruncatingTail
        layerMessage.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        for v in [layerMessage, layerReset, layerDiscard, layerSave] { layerBar.addArrangedSubview(v) }
        layerBar.alignment = .centerY
        layerBar.spacing = 10
        layerMessage.setContentHuggingPriority(.init(1), for: .horizontal)
        NSLayoutConstraint.activate([
            layerNote.topAnchor.constraint(equalTo: layerPage.topAnchor, constant: 8),
            layerNote.leadingAnchor.constraint(equalTo: layerPage.leadingAnchor, constant: Theme.windowInset),
            layerNote.trailingAnchor.constraint(equalTo: layerPage.trailingAnchor, constant: -Theme.windowInset),
            layerBoard.topAnchor.constraint(equalTo: layerNote.bottomAnchor, constant: 8),
            layerBoard.leadingAnchor.constraint(equalTo: layerPage.leadingAnchor, constant: 10),
            layerBoard.trailingAnchor.constraint(equalTo: layerPage.trailingAnchor, constant: -10),
            layerBoard.bottomAnchor.constraint(equalTo: layerPage.bottomAnchor, constant: -10),
        ])
        layerPage.isHidden = true
        layerBar.isHidden = true
        updateLayerBar()
    }

    /// The base layer showing, as edited so far; nil on APP.
    private var shownBaseLayer: BaseLayer? {
        guard let layer = layers.layers.first(where: { $0.name == shownLayer }), !layer.host else { return nil }
        return layerDrafts[layer.name] ?? layer
    }

    /// Changes a layer's draft, undoably. A draft that's back to the file's layer is dropped, so it isn't unsaved.
    private func editLayer(_ name: String, _ action: String, _ edit: (inout BaseLayer) -> Void) {
        guard let original = layers.layers.first(where: { $0.name == name }) else { return }
        var layer = layerDrafts[name] ?? original
        edit(&layer)
        setLayerDraft(name, layer, action: action)
    }

    private func setLayerDraft(_ name: String, _ layer: BaseLayer?, action: String) {
        let before = layerDrafts[name]
        let original = layers.layers.first { $0.name == name }
        layerDrafts[name] = layer == original ? nil : layer
        layerGuardShown = false
        layerMessageIsProblem = false
        undo.registerUndo(withTarget: self) { target in target.setLayerDraft(name, before, action: action) }
        undo.setActionName(action)
        if name == shownLayer, let shown = shownBaseLayer {
            layerBoard.shown = shown
            layerBoard.changed = layers.isChanged(shown, from: layers.factory.first { $0.name == name })
        }
        updateLayerBar()
    }

    /// The bar's message and buttons, and the list's marks on the layers with unsaved changes.
    private func updateLayerBar() {
        let dirty = !layerDrafts.isEmpty
        layerSave.isEnabled = dirty
        layerSave.wantsAttention = dirty
        layerDiscard.isEnabled = dirty
        layerReset.isEnabled = shownBaseLayer.map { shown in shown != layers.factory.first { $0.name == shown.name } } ?? false
        layers.layers.filter { !$0.host }.forEach { refreshLayerRow($0.name) }
        if layerMessageIsProblem { return } // a save's result or problem stays until the next change
        let edited = layerDrafts.keys.sorted().map { $0.hasPrefix("_") ? String($0.dropFirst()) : $0 }
        if layersStale {
            sayLayers("layers.json or layers-overlay.json changed on disk under your changes. Discard them to load it.", problem: true)
        } else if dirty {
            sayLayers("Unsaved changes on \(edited.joined(separator: ", ")).", problem: false)
        } else {
            let (text, problem) = keyboardLayerStatus()
            sayLayers(text, problem: problem, notice: !problem)
        }
    }

    /// What the keyboard is doing with the saved changes, from the host's layers-status.json.
    private func keyboardLayerStatus() -> (String, Bool) {
        let saved = layers.layers.reduce(0) { $0 + layers.changeCount($1.name) }
        let overlay = file.url.deletingLastPathComponent().appendingPathComponent(BaseLayers.overlayName)
        let savedAt = ((try? FileManager.default.attributesOfItem(atPath: overlay.path))?[.modificationDate] as? Date)
            .map { Int($0.timeIntervalSince1970) } ?? 0
        let builtFrom = layerStatus["source_mtime"] as? Int ?? 0
        let applied = layerStatus["applied"] as? Int ?? 0
        let errors = layerStatus["errors"] as? [String] ?? []
        let changes = { (n: Int) in n == 1 ? "1 change" : "\(n) changes" }
        if saved == 0, savedAt == 0 { return ("No changes from the factory layout.", false) }
        if savedAt > builtFrom { return ("Saved. Waiting for the host to put it on the keyboard (is it running?).", false) }
        var text: String
        var problem = false
        switch layerStatus["keyboard"] as? String {
        case "applied": text = saved == 0 ? "The factory layout, on the keyboard." : "On the keyboard: \(changes(applied)) from the factory layout."
        case "pending": text = "On the keyboard once every key is up."
        case "none": text = saved == 0 ? "The factory layout, on the keyboard." : "Not on the keyboard yet."
        case "other-firmware": text = "The keyboard's firmware changed; the host is building your changes for it again."
        case "damaged": text = "The keyboard couldn't read your changes, so it's using the factory layout; the host sends them once more."; problem = true
        case "refused":
            text = "The keyboard refused your changes: no key would be QK_BOOT or reach _MGMT. It's using the factory layout."; problem = true
        case "safe-start": text = "Safe start: the keyboard is ignoring your changes until it's plugged in again."; problem = true
        case "unsupported": text = "Saved, but the keyboard's firmware is older than 5.11.0, so it can't use them yet."; problem = true
        case "offline": text = "Saved. On the keyboard when one connects."
        default: text = "Saved."
        }
        if let first = errors.first {
            text += " \(errors.count == 1 ? "1 change" : "\(errors.count) changes") left out: \(first)"
            problem = true
        }
        return (text, problem)
    }

    /// Rereads the host's layers-status.json; the bar follows it.
    private func readLayerStatus() {
        let url = file.url.deletingLastPathComponent().appendingPathComponent("layers-status.json")
        let status = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        guard !NSDictionary(dictionary: status).isEqual(to: layerStatus) else { return }
        layerStatus = status
        if !layerMessageIsProblem { updateLayerBar() }
    }

    private func followLayerStatus(_ on: Bool) {
        layerStatusTimer?.invalidate()
        layerStatusTimer = nil
        guard on else { return }
        readLayerStatus()
        layerStatusTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.readLayerStatus() }
    }

    /// The shown layer back to the firmware's compiled one, as an unsaved change.
    @objc private func resetLayer() {
        guard let shown = shownBaseLayer, let factory = layers.factory.first(where: { $0.name == shown.name }) else { return }
        layerEditor.close()
        setLayerDraft(shown.name, factory, action: "Reset \(shown.title)")
    }

    private var layerMessageIsProblem = false

    private func sayLayers(_ text: String, problem: Bool, notice: Bool = false) {
        layerMessage.stringValue = text
        layerMessage.toolTip = text.isEmpty ? nil : text
        layerMessage.font = Theme.label
        layerMessage.textColor = problem ? Theme.problem : notice ? Theme.text : Theme.secondaryText
    }

    @objc private func saveLayersClicked() { saveLayers() }

    /// Writes the drafts to layers-overlay.json. Warns once first if no key would be QK_BOOT or reach _MGMT any more (the
    /// keyboard refuses such a file too).
    @discardableResult
    private func saveLayers() -> Bool {
        guard !layerDrafts.isEmpty else { return false }
        layerMessageIsProblem = false
        if layersStale {
            updateLayerBar()
            return false
        }
        let all = layers.layers.map { layerDrafts[$0.name] ?? $0 }.filter { !$0.host }
        let cells = all.flatMap { $0.keys + $0.encoders.flatMap { $0 } }
        var missing: [String] = []
        if !cells.contains(where: { $0.contains("QK_BOOT") }) { missing.append("no key is QK_BOOT") }
        if !cells.contains(where: { $0.contains("_MGMT") }) { missing.append("no key reaches _MGMT") }
        if !missing.isEmpty, !layerGuardShown {
            layerGuardShown = true
            sayLayers("After this change \(missing.joined(separator: " and ")). Save again to save anyway.", problem: true)
            layerMessageIsProblem = true
            return false
        }
        do {
            try layers.save(layerDrafts, keymap: layerEditor.keymap)
        } catch {
            sayLayers("Not saved: \(error.localizedDescription)", problem: true)
            layerMessageIsProblem = true
            return false
        }
        layerDrafts = [:]
        layerGuardShown = false
        // Undo after a save brings the change back as an unsaved one, against the file as it is now
        showLayer(shownLayer)
        updateLayerBar() // the keyboard's status follows from layers-status.json
        return true
    }

    @objc private func discardLayers() {
        guard !layerDrafts.isEmpty else { return }
        let drafts = layerDrafts
        layerDrafts = [:]
        layersStale = false
        layerMessageIsProblem = false
        layerEditor.close()
        undo.registerUndo(withTarget: self) { target in
            target.layerDrafts = drafts
            target.showLayer(target.shownLayer)
        }
        undo.setActionName("Discard Layer Changes")
        layers.reloadIfChanged()
        showLayer(shownLayer)
    }

    /// Rereads layers.json if it (or the repo setting) changed, and refreshes the list's base layers and the page.
    private func reloadLayers() {
        guard root != nil else { return }
        layers.overlayFile = file.url.deletingLastPathComponent().appendingPathComponent(BaseLayers.overlayName)
        let changed = layers.reloadIfChanged()
        let names = layers.layers.isEmpty ? [Self.appLayer] : layers.layers.map(\.name)

        if changed { forms.values.forEach { $0.bottomLayer = layers.layers.first { !$0.host } } }
        if changed, !layerDrafts.isEmpty { layersStale = true }
        if changed, let repo = FirmwareRepo.url {
            layerEditor.keymap = KeymapNames(repo: repo)
            layerEditor.colours = layers.colours
        }
        if changed || !names.contains(shownLayer) { showLayer(names.contains(shownLayer) ? shownLayer : Self.appLayer) }
        if changed { refreshList() }
    }

    /// Shows a layer: APP, the selected profile's editor; another, its board, selected in the list.
    private func showLayer(_ name: String) {
        shownLayer = name
        UserDefaults.standard.set(name, forKey: Self.layerKey)
        let layer = layers.layers.first { $0.name == name }
        let isApp = layer == nil || layer!.host
        if !isApp {
            form?.closeSlotEditor()
            form?.stopRecording()
        }
        layerEditor.close()
        profileViews.forEach { $0.isHidden = !isApp }
        layerPage.isHidden = isApp
        layerBar.isHidden = isApp
        followLayerStatus(!isApp)
        if !isApp { selectShownRow() } // a profile's row is selected by select(), which follows
        guard let layer, !isApp else { return }
        layerBoard.colours = layers.colours
        layerBoard.below = layers.layers.first { !$0.host }
        layerBoard.below = layerDrafts[layerBoard.below?.name ?? ""] ?? layerBoard.below
        layerBoard.shown = layerDrafts[layer.name] ?? layer
        layerBoard.changed = layers.isChanged(layerBoard.shown!, from: layers.factory.first { $0.name == layer.name })
        let below = layerBoard.below.flatMap { $0.name == layer.name ? nil : $0.title }
        layerNote.stringValue = "\(layer.title): the firmware's layout with your changes, marked with a dot. Click a key, dpad or encoder to change it."
            + (below.map { " Faint labels are transparent keys, showing \($0)'s." } ?? "")
        updateLayerBar()
    }

    /// The look's list colours and fonts; the rows and editors restyle themselves on the reload and their own notice.
    private func applyTheme() {
        guard root != nil else { return }
        search.font = Theme.field
        message.font = Theme.label
        layerNote.font = Theme.label
        layerNote.textColor = Theme.secondaryText
        layerMessage.font = Theme.label
        layerBoard.needsDisplay = true
        table.style = Theme.isPixel ? .plain : .sourceList
        table.backgroundColor = Theme.isPixel ? Theme.sidebarBackground : sourceListBackground ?? table.backgroundColor
        message.textColor = messageIsProblem ? Theme.problem : Theme.secondaryText
        refreshList()
    }

    /// The tab's own shortcuts, while it's showing. ⌘Z isn't here: it goes through the window's undo manager (this tab's
    /// while it's showing), so it undoes typing in a field and the profile actions everywhere else.
    func handleShortcut(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .shift, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let tableFocused = window?.firstResponder === table
        switch (mods, key) {
        case (.command, "n"): addProfile()
        case (.command, "s"): if layerPage.isHidden { saveClicked() } else { saveLayers() }
        case (.command, "."): if layerPage.isHidden { discard() } else { discardLayers() }
        case ([.command, .option], "r"): revertToPrevious()
        case (.command, "d"): if shownBaseLayer == nil { selectedName.map(duplicate) }
        case (.command, "f"): window?.makeFirstResponder(search)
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
        select(selectedName.flatMap { name in entries.contains { $0.name == name } ? name : nil }, force: true, reveal: false)
    }

    private func reloadIfChanged() {
        guard root != nil, file.modified != loadedAt, !hasUnsavedChanges else { return }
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
        guard root != nil else { return }
        let query = search.stringValue.lowercased()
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
        // the base layers first, in layers.json's order, then the profiles, apps and sites together
        rows = []
        if let problem = layers.problem, query.isEmpty { rows.append(.header("No base layers: \(problem)")) }
        rows += layers.layers.filter { !$0.host && (query.isEmpty || $0.title.lowercased().contains(query)) }.map { .layer($0.name) }
        rows += sorted(visible).map { .entry($0) }
        table.reloadData()
        selectShownRow()
    }

    /// Selects the row of what the editor pane shows: the base layer, or the selected profile.
    /// The selection is set here, not picked, so tableViewSelectionDidChange leaves it alone: it would call select(),
    /// which refreshes the list and comes back here, over and over.
    private func selectShownRow() {
        let row = shownBaseLayer != nil ? layerRowIndex(for: shownLayer) : selectedName.flatMap(rowIndex)
        settingSelection = true
        defer { settingSelection = false }
        if let row { table.selectRowIndexes([row], byExtendingSelection: false) } else { table.deselectAll(nil) }
    }

    private var settingSelection = false

    private func layerRowIndex(for name: String) -> Int? {
        rows.firstIndex { if case .layer(let n) = $0 { return n == name } else { return false } }
    }

    /// Redraws a base layer's row, e.g. when its unsaved-changes dot comes or goes.
    private func refreshLayerRow(_ name: String) {
        guard let row = layerRowIndex(for: name) else { return }
        table.reloadData(forRowIndexes: [row], columnIndexes: [0])
    }

    private func kind(of entry: Entry) -> RowKind {
        appMatches(entry.profile).isEmpty && !domainMatches(entry.profile).isEmpty ? .site : .app
    }

    /// A base layer's colour, as the firmware defines it for the layer fin and WLED (`LAYER_<name>_COLOUR`).
    private func layerColour(_ layer: BaseLayer) -> NSColor? {
        if case .hsv(let colour)? = layers.colours.colour("LAYER_\(layer.title)_COLOUR") { return colour }
        return nil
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

    // in an 8-bit look the note row is a plain row, without the system's group row background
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
            field.lineBreakMode = .byTruncatingTail
            field.toolTip = title
            return field
        case .layer(let name):
            let cell = makeCell(tableView)
            let layer = layerDrafts[name] ?? layers.layers.first { $0.name == name }
            let edited = layerDrafts[name] != nil
            let saved = layers.changeCount(name)
            cell.icon.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: nil)
            cell.icon.alphaValue = 1
            cell.title.stringValue = (layer?.title ?? name) + (edited ? "  •" : "")
            cell.title.toolTip = edited ? "Unsaved changes" : nil
            cell.subtitle.stringValue = saved == 0 ? "factory layout" : saved == 1 ? "1 change" : "\(saved) changes"
            cell.kind.stringValue = RowKind.baseLayer.rawValue
            cell.running = true
            cell.swatchColour = layer.flatMap(layerColour)
            cell.applyTheme()
            cell.isLive = false
            return cell
        case .entry(let i):
            let entry = entries[i]
            let cell = makeCell(tableView)
            let running = isRunning(entry)
            let edited = forms[entry.name]?.isDirty == true
            cell.icon.image = icon(for: entry)
            cell.icon.alphaValue = running ? 1 : 0.35
            cell.title.stringValue = entry.name + (entry.draft ? " (new)" : "") + (edited ? "  •" : "")
            cell.title.toolTip = edited ? "Unsaved changes" : nil
            let label = entry.profile["label"] as? String
            let detail = running ? (label ?? "") : "not running" + (label.map { " · \($0)" } ?? "")
            cell.subtitle.stringValue = detail
            cell.kind.stringValue = kind(of: entry).rawValue
            cell.running = running
            cell.swatchColour = profileColour(entry.profile["colour"])
            cell.applyTheme()
            cell.isLive = !entry.draft && entry.name == liveName()
            return cell
        }
    }

    private func makeCell(_ tableView: NSTableView) -> ProfileCell {
        (tableView.makeView(withIdentifier: .init("cell"), owner: nil) as? ProfileCell) ?? {
            let c = ProfileCell()
            c.identifier = .init("cell")
            return c
        }()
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
        guard control === search, selector == #selector(NSResponder.moveDown(_:)) || selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        window?.makeFirstResponder(table)
        if let first = rows.firstIndex(where: { if case .header = $0 { return false } else { return true } }) {
            table.selectRowIndexes([first], byExtendingSelection: false)
        }
        return true
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        guard !settingSelection, row >= 0 else { return }
        switch rows[row] {
        case .layer(let name): if name != shownLayer { showLayer(name) }
        case .entry(let i): select(entries[i].name)
        case .header: break
        }
    }

    // MARK: detail

    /// Shows a profile's editor. reveal: switch the editor pane to it from a base layer; a reload from the file doesn't.
    private func select(_ name: String?, force: Bool = false, reveal: Bool = true) {
        if reveal, name != nil, shownBaseLayer != nil { showLayer(Self.appLayer) }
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
        form.bottomLayer = layers.layers.first { !$0.host }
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
        saveButton.wantsAttention = dirty
        discardButton.isEnabled = dirty
        dirtyChanged()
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
        hide()
        picker.start { [weak self] target in
            guard let self else { return }
            if let target { self.open(target) } else { self.show() }
        }
    }

    private func changeMatch() {
        guard let form else { return }
        hide()
        picker.start { [weak self] target in
            self?.show()
            guard let self, let target else { return }
            form.setMatch(self.matchFor(target))
            if let i = self.entries.firstIndex(where: { $0.name == form.originalName }) { self.entries[i].picked = target }
        }
    }

    @objc private func deleteSelected() {
        guard shownBaseLayer == nil else { return } // a base layer can't be deleted
        deleteProfile(named: selectedName)
    }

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
