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
    private let stripe = NSView()

    /// The profile the keyboard is using now: the row tinted in the accent colour, an accent stripe down its left edge
    /// and its name in bold, keeping the kind and subtitle (issue 43: the IN USE pill that hid them was too big).
    var isLive = false {
        didSet {
            stripe.isHidden = !isLive
            toolTip = isLive ? "The keyboard is using this profile now" : nil
            title.font = isLive ? Theme.heading : Theme.body
            applyLayerColours()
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
    override var backgroundStyle: NSView.BackgroundStyle { didSet { applyTextColours(); applyLayerColours() } }

    func applyTextColours() {
        let selected = Theme.isPixel && backgroundStyle == .emphasized
        title.textColor = selected ? Theme.onSelection : running ? Theme.text : Theme.faintText
        subtitle.textColor = selected ? Theme.onSelection : Theme.secondaryText
        kind.textColor = selected ? Theme.onSelection : Theme.secondaryText
    }

    /// Fonts and colours from the current look; the list sets them on every reload.
    func applyTheme() {
        title.font = isLive ? Theme.heading : Theme.body
        subtitle.font = running ? Theme.small : Theme.smallItalic
        kind.font = Theme.tag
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
        wantsLayer = true // the live row's tint
        stripe.wantsLayer = true
        stripe.layer?.cornerRadius = 2
        stripe.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stripe)
        kind.setContentHuggingPriority(.required, for: .horizontal)
        kind.setContentCompressionResistancePriority(.required, for: .horizontal)
        let line = NSStackView(views: [kind, subtitle])
        line.spacing = 6
        line.alignment = .firstBaseline
        let text = NSStackView(views: [title, line])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        // the text takes the room between the icon and the swatch; the swatch is pinned to the right edge on its own,
        // since in the stack it followed the text's width (a ragged column down the list)
        text.setContentHuggingPriority(.init(1), for: .horizontal)
        let stack = NSStackView(views: [icon, text])
        stack.translatesAutoresizingMaskIntoConstraints = false
        swatch.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        addSubview(swatch)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: swatch.leadingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            swatch.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            swatch.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: Theme.listIconSize),
            icon.heightAnchor.constraint(equalToConstant: Theme.listIconSize),
            swatch.widthAnchor.constraint(equalToConstant: Theme.swatchSize),
            swatch.heightAnchor.constraint(equalToConstant: Theme.swatchSize),
            stripe.leadingAnchor.constraint(equalTo: leadingAnchor),
            stripe.widthAnchor.constraint(equalToConstant: 4),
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
        // on a selected row the selection already marks it: no tint, and the stripe in the colour that reads on it
        let selected = backgroundStyle == .emphasized
        layer?.backgroundColor = isLive && !selected ? Theme.cgColor(Theme.accent.withAlphaComponent(0.18), in: self) : nil
        stripe.layer?.backgroundColor = Theme.cgColor(selected ? Theme.onSelection : Theme.accent, in: self)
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
    private let saveButton = ThemedButton(title: "Save Profile", target: nil, action: nil)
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
    private let layerBoard = DeviceBoardView(device: Devices.keyboard)
    private let layerPedals = DeviceBoardView(device: Devices.pedals) // under the keyboard: the layer's pedal cells (layers-on-pedals.md, phase 5)
    private let layerNote = NSTextField(wrappingLabelWithString: "")
    // editing base layers: each edited layer's draft until Save Layers writes layers-overlay.json
    private var layerDrafts: [String: BaseLayer] = [:]
    private var layersStale = false // layers.json or the overlay changed on disk under the drafts: Save refuses until Discard
    private var layerGuardShown = false // Save's warning about QK_BOOT or _MGMT was shown; a second Save goes ahead
    private let layerEditor = LayerEditController()
    private let layerMessage = NSTextField(labelWithString: "")
    // a base layer's own fields, as an app profile's top fields (firmware 5.20.0): the label on the keyboard's screens,
    // the layer's name (its identifier, which keys and profiles use: shown, not changed) and its colour
    private let layerFields = NSStackView()
    private let layerLabelField = NSTextField()
    private let layerNameValue = NSTextField(labelWithString: "")
    private let layerColour = ColourPopup(none: "None (white)")
    /// The layer's own animation (R2): its preset and tuning, and what it runs on.
    private let layerAnimation = AnimationControls()
    private let layerAnimTargets = [("leds", "Keys", "The keys whose colour falls through this layer to a lower one: construction runs as moving stripes"),
                                    ("fin", "Fin", "The layer fin, in front"),
                                    ("wled", "WLED", "WLED's layer segment, as WLED's nearest effect")].map { name, title, tip -> NSButton in
        let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        box.identifier = NSUserInterfaceItemIdentifier(name)
        box.toolTip = tip
        return box
    }
    private let layerAnimRow = NSStackView()
    // the layer's trackball settings (the firmware's trackball-and-haptics.md, T1): what it sets, and the popover that
    // edits them, which a click on a trackball on the board opens too
    private let layerTrackballRow = NSStackView()
    private let layerTrackballSummary = NSTextField(labelWithString: "")
    private let layerTrackballEdit = ThemedButton(title: "Edit…", target: nil, action: nil)
    private let trackballEditor = TrackballEditor()
    private var trackballPopover: NSPopover?
    private var layerFieldLabels: [NSTextField] = []
    private let layerSave = ThemedButton(title: "Save Layers", target: nil, action: nil)
    private let layerDiscard = ThemedButton(title: "Discard Changes", target: nil, action: nil)
    private let layerReset = ThemedButton(title: "Reset Layer", target: nil, action: nil)
    // a board template's Release (board-templates.md, phase 3): the next version and a changelog line, shown only while
    // a template is being edited
    private let releaseBump = ThemedSegmentedControl(labels: BoardTemplates.Bump.allCases.map(\.title), trackingMode: .selectOne,
                                                     target: nil, action: nil)
    private let releaseNote = NSTextField()
    private let releaseButton = ThemedButton(title: "Release", target: nil, action: nil)
    private var releaseBumpTouched = false // the person picked one: the suggestion doesn't move it
    // the host's layers-status.json: what the keyboard did with the layers; read every 2 s while the tab shows, with
    // sync-status.json for the band, and the layer files reread if they changed
    private var layerStatus: [String: Any] = [:]
    private var syncStatus: [String: Any] = [:]
    private var layerStatusTimer: Timer?
    // across the top of the tab, under the search: the home base question, the keyboard's changes waiting to come into
    // the repo, another Mac named as the home base, or this Mac handed over (layers-on-keyboard.md, "Home base and away")
    private let band = NoticeBand()
    private var bandShowing: Band = .none
    private var laterIncoming: String? // the incoming changes Later was clicked for; shown again when they change
    private var profileViews: [NSView] = [] // the editor, and the save section's message and buttons
    /// The save section's message row: the window's message and the profile's (recording, the shortcuts page), shown
    /// only on a profile and only while there is one, so the section is as tall as a base layer's.
    private let messageBar = NSStackView()
    private let formStatus = NSTextField(labelWithString: "")
    /// Where the selected profile's info bar (For:, its shortcuts page and lookup) goes, on the status line.
    private let infoSlot = NSStackView()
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
        observers.append(NotificationCenter.default.addObserver(forName: Devices.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.devicesChanged()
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
        followLayerStatus(true)
    }

    func didShow() {
        // once it has a size in the window
        if !dividerPlaced, let split {
            split.layoutSubtreeIfNeeded()
            split.setPosition(390, ofDividerAt: 0) // twice the narrowest (the sidebar's minimum, below), 2026-12-18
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
        // as narrow as a row fits: icon, the name, swatch; the divider drags it wider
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
        messageBar.setViews([message, undoButton, formStatus, NSView()], in: .leading)
        messageBar.alignment = .firstBaseline
        messageBar.spacing = 8
        messageBar.setCustomSpacing(20, after: undoButton)
        // the selected profile's status line, as a base layer's (layerBar): its For:, shortcuts page and lookup on the left,
        // Revert / Discard / Save on the right
        let buttons = NSStackView(views: [infoSlot, NSView(), revertButton, discardButton, saveButton])
        buttons.alignment = .centerY
        buttons.spacing = 10
        infoSlot.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        // the save section, across the whole bottom of the tab under the list and the editor: messages (a profile's,
        // shown only when there's one), the status line and its buttons, then the keyboard backup
        let bottom = NSStackView(views: [messageBar, layerBar, buttons, backupBar])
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
        // no scroll view: the profile's page fits the pane as a base layer's does, its board narrowing to fit
        detail.translatesAutoresizingMaskIntoConstraints = false
        let right = NSStackView(views: [detail, layerPage])
        right.orientation = .vertical
        right.alignment = .width
        right.spacing = 0
        // the editor the pane's full width: without this it sat centred, or right, in the pane
        for v in [detail, layerPage] {
            v.leadingAnchor.constraint(equalTo: right.leadingAnchor).isActive = true
            v.trailingAnchor.constraint(equalTo: right.trailingAnchor).isActive = true
        }

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(sidebar)
        split.addArrangedSubview(right)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        band.onButton = { [weak self] index in self?.bandClicked(index) }
        let header = NSStackView(views: [topBar, band])
        header.orientation = .vertical
        header.alignment = .width
        header.spacing = 0
        let root = NSView()
        for v in [header, split, rule, bottom] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
            v.leadingAnchor.constraint(equalTo: root.leadingAnchor).isActive = true
            v.trailingAnchor.constraint(equalTo: root.trailingAnchor).isActive = true
        }
        header.topAnchor.constraint(equalTo: root.topAnchor).isActive = true
        split.topAnchor.constraint(equalTo: header.bottomAnchor).isActive = true
        rule.topAnchor.constraint(equalTo: split.bottomAnchor).isActive = true
        bottom.topAnchor.constraint(equalTo: rule.bottomAnchor).isActive = true
        bottom.bottomAnchor.constraint(equalTo: root.bottomAnchor).isActive = true
        profileViews = [detail, buttons]
        buildLayerPage()
        self.root = root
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
        buildLayerFields()
        layerPedals.translatesAutoresizingMaskIntoConstraints = false
        layerPage.addSubview(layerPedals)
        // editing: a click (or Return on the focused part) opens its editor; the bar along the bottom saves
        layerBoard.onEdit = { [weak self] target, name, rect in
            guard let self, let layer = self.shownBaseLayer else { return }
            if let why = self.cantEditLayers {
                self.sayLayers(why, problem: true)
                return
            }
            self.layerBoard.openPart = name
            self.layerEditor.open(layer: layer.name, target: target, name: name, at: rect, of: self.layerBoard)
        }
        layerBoard.onTrackball = { [weak self] rect in
            guard let self else { return }
            self.openTrackball(at: rect, of: self.layerBoard)
        }
        layerPedals.onEdit = { [weak self] target, name, rect in
            guard let self, let layer = self.shownBaseLayer else { return }
            if let why = self.cantEditLayers ?? self.cantEditPedals {
                self.sayLayers(why, problem: true)
                return
            }
            self.layerPedals.openPart = name
            self.layerEditor.open(layer: layer.name, target: target, name: name, at: rect, of: self.layerPedals)
        }
        layerEditor.layer = { [weak self] name in self?.layerDrafts[name] ?? self?.layers.layers.first { $0.name == name } }
        layerEditor.change = { [weak self] name, action, edit in self?.editLayer(name, action, edit) }
        layerEditor.layerNames = { [weak self] in self?.layers.layers.map(\.name) ?? [] }
        layerEditor.factory = { [weak self] name in self?.layers.factory.first { $0.name == name } }
        layerEditor.onClose = { [weak self] in
            self?.layerBoard.openPart = nil
            self?.layerPedals.openPart = nil
        }
        layerSave.target = self
        layerSave.action = #selector(saveLayersClicked)
        layerSave.isPrimary = true
        layerSave.toolTip = "Save your layer changes; the host puts them on the keyboard, no flashing  ⌘S"
        layerDiscard.target = self
        layerDiscard.action = #selector(discardLayers)
        layerDiscard.toolTip = "Throw away the unsaved layer changes  ⌘."
        layerReset.target = self
        layerReset.action = #selector(resetLayer)
        layerReset.toolTip = "Put this layer back to the template the keyboard's firmware was built with; Save Layers to put that on the keyboard"
        layerMessage.textColor = Theme.secondaryText
        layerMessage.lineBreakMode = .byTruncatingTail
        layerMessage.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        releaseBump.target = self
        releaseBump.action = #selector(releaseBumpPicked)
        releaseBump.toolTip = "The next version: major when layers are added, removed or reordered, minor when keys or keycodes change, patch for leds, colours and labels"
        releaseNote.placeholderString = "What changed, for the changelog"
        releaseNote.target = self
        releaseNote.action = #selector(releaseTemplate)
        releaseNote.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        releaseButton.target = self
        releaseButton.action = #selector(releaseTemplate)
        releaseButton.toolTip = "Write the next version into the template and its line into CHANGELOG.md; commit them yourself"
        for v in [layerMessage, releaseBump, releaseNote, releaseButton, layerReset, layerDiscard, layerSave] { layerBar.addArrangedSubview(v) }
        layerBar.alignment = .centerY
        layerBar.spacing = 10
        layerMessage.setContentHuggingPriority(.init(1), for: .horizontal)
        NSLayoutConstraint.activate([
            layerFields.topAnchor.constraint(equalTo: layerPage.topAnchor, constant: 8),
            layerFields.leadingAnchor.constraint(equalTo: layerPage.leadingAnchor, constant: Theme.windowInset),
            layerFields.trailingAnchor.constraint(lessThanOrEqualTo: layerPage.trailingAnchor, constant: -Theme.windowInset),
            layerAnimRow.topAnchor.constraint(equalTo: layerFields.bottomAnchor, constant: 8),
            layerAnimRow.leadingAnchor.constraint(equalTo: layerPage.leadingAnchor, constant: Theme.windowInset),
            layerAnimRow.trailingAnchor.constraint(lessThanOrEqualTo: layerPage.trailingAnchor, constant: -Theme.windowInset),
            layerTrackballRow.topAnchor.constraint(equalTo: layerAnimRow.bottomAnchor, constant: 8),
            layerTrackballRow.leadingAnchor.constraint(equalTo: layerPage.leadingAnchor, constant: Theme.windowInset),
            layerTrackballRow.trailingAnchor.constraint(lessThanOrEqualTo: layerPage.trailingAnchor, constant: -Theme.windowInset),
            layerNote.topAnchor.constraint(equalTo: layerTrackballRow.bottomAnchor, constant: 8),
            layerNote.leadingAnchor.constraint(equalTo: layerPage.leadingAnchor, constant: Theme.windowInset),
            layerNote.trailingAnchor.constraint(equalTo: layerPage.trailingAnchor, constant: -Theme.windowInset),
            // the keyboard, its own shape, as wide as the page when the page is tall enough for it and the pedals
            layerBoard.topAnchor.constraint(equalTo: layerNote.bottomAnchor, constant: 8),
            layerBoard.centerXAnchor.constraint(equalTo: layerPage.centerXAnchor),
            layerBoard.widthAnchor.constraint(lessThanOrEqualTo: layerPage.widthAnchor, constant: -2 * Theme.windowInset),
            layerBoardShape,
            // the pedals under it, at their share of its width
            layerPedals.topAnchor.constraint(equalTo: layerBoard.bottomAnchor, constant: 12),
            layerPedals.centerXAnchor.constraint(equalTo: layerPage.centerXAnchor),
            layerPedals.widthAnchor.constraint(equalTo: layerBoard.widthAnchor, multiplier: DeviceBoardView.pedalShare),
            layerPedalsShape,
            layerPedals.bottomAnchor.constraint(lessThanOrEqualTo: layerPage.bottomAnchor, constant: -10),
        ])
        let fill = layerBoard.widthAnchor.constraint(equalTo: layerPage.widthAnchor, constant: -2 * Theme.windowInset)
        fill.priority = .init(240) // below the split's holding priorities, as the profile editor's board
        fill.isActive = true
        layerPedals.isHidden = !Devices.hasPedals
        layerPage.isHidden = true
        layerBar.isHidden = true
        updateLayerBar()
    }

    /// The label, name and colour row along the top of a base layer's page, as an app profile's editor has them.
    private func buildLayerFields() {
        func label(_ text: String) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.font = Theme.label
            layerFieldLabels.append(field)
            return field
        }
        layerLabelField.font = Theme.field
        layerLabelField.toolTip = "What the keyboard's screens show on this layer: up to 8 characters. Empty: the layer's name"
        layerLabelField.widthAnchor.constraint(equalToConstant: 120).isActive = true
        NotificationCenter.default.addObserver(self, selector: #selector(layerLabelChanged), name: NSControl.textDidChangeNotification, object: layerLabelField)
        layerNameValue.font = Theme.field
        layerNameValue.toolTip = "The layer's name, which its keys (MO(_NAV) and the like) and app profiles use; it isn't changed here"
        layerColour.popup.toolTip = "The layer's colour: the layer fin, and WLED's layer segment"
        layerColour.onChange = { [weak self] in
            guard let self, let layer = self.shownBaseLayer else { return }
            let colour = LayerColour(json: self.layerColour.value)
            self.editLayer(layer.name, "Change Layer Colour") { $0.colour = colour }
        }
        for v in [label("Display label:"), layerLabelField, label("Layer name:"), layerNameValue, label("Layer colour:"), layerColour.popup] {
            layerFields.addArrangedSubview(v)
        }
        layerFields.setCustomSpacing(20, after: layerLabelField)
        layerFields.setCustomSpacing(20, after: layerNameValue)
        layerFields.alignment = .firstBaseline
        layerFields.spacing = 8
        layerFields.translatesAutoresizingMaskIntoConstraints = false
        layerPage.addSubview(layerFields)

        layerAnimation.animateTip = "Animate the layer itself, while it's on: the keys that fall through it, its fin, WLED, as ticked"
        layerAnimation.onChange = { [weak self] preset, tuning in self?.setLayerAnimation(preset: preset, tuning: tuning) }
        let targets = NSStackView()
        targets.spacing = 10
        let on = NSTextField(labelWithString: "On:")
        on.font = Theme.label
        layerFieldLabels.append(on)
        targets.addArrangedSubview(on)
        for box in layerAnimTargets {
            box.target = self
            box.action = #selector(layerAnimTargetToggled(_:))
            box.font = Theme.label
            targets.addArrangedSubview(box)
        }
        layerAnimRow.addArrangedSubview(layerAnimation.view)
        layerAnimRow.addArrangedSubview(targets)
        layerAnimRow.alignment = .top
        layerAnimRow.spacing = 20
        layerAnimRow.translatesAutoresizingMaskIntoConstraints = false
        layerPage.addSubview(layerAnimRow)

        let trackballLabel = NSTextField(labelWithString: "Trackball:")
        trackballLabel.font = Theme.label
        layerFieldLabels.append(trackballLabel)
        layerTrackballSummary.font = Theme.field
        layerTrackballSummary.lineBreakMode = .byTruncatingTail
        layerTrackballSummary.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        layerTrackballEdit.target = self
        layerTrackballEdit.action = #selector(layerTrackballClicked)
        layerTrackballEdit.toolTip = "Each trackball's mode, CPI, scroll divisor and axes, and the automouse, on this layer (or click a trackball on the board)"
        trackballEditor.onChange = { [weak self] value, action in
            guard let self, let layer = self.shownBaseLayer else { return }
            self.editLayer(layer.name, action) { $0.trackball = value }
        }
        for v in [trackballLabel, layerTrackballSummary, layerTrackballEdit] { layerTrackballRow.addArrangedSubview(v) }
        layerTrackballRow.alignment = .firstBaseline
        layerTrackballRow.spacing = 8
        layerTrackballRow.translatesAutoresizingMaskIntoConstraints = false
        layerPage.addSubview(layerTrackballRow)
    }

    @objc private func layerTrackballClicked() {
        openTrackball(at: layerTrackballEdit.bounds, of: layerTrackballEdit)
    }

    /// The trackball popover for the base layer showing, from the row's button or a trackball on the board.
    private func openTrackball(at rect: NSRect, of view: NSView) {
        guard let layer = shownBaseLayer else { return }
        if let why = cantEditLayers { sayLayers(why, problem: true) }
        trackballPopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = trackballEditor
        trackballPopover = popover
        showTrackballEditor(layer)
        popover.show(relativeTo: rect, of: view, preferredEdge: .maxY)
    }

    private func showTrackballEditor(_ layer: BaseLayer) {
        let factory = layers.factory.first { $0.name == layer.name }?.trackball ?? LayerTrackball()
        trackballEditor.show(layer.trackball, factory: factory, layer: layer.title,
                             editable: cantEditLayers == nil && layers.source == .layerFile)
    }

    /// Sets the layer's own animation: a preset (nil: none), its tuning, and its targets (the ticked ones without).
    private func setLayerAnimation(preset: String?, tuning: [String: Any], targets: [String]? = nil) {
        guard let layer = shownBaseLayer else { return }
        var tuning = tuning
        let targets = targets ?? LedAnims.targets(layer.animation)
        if targets != LedAnims.defaultTargets { tuning["targets"] = targets }
        let cell = preset.map { LedAnims.cell(preset: $0, tuning: tuning, presets: layers.animationPresets) } ?? LedAnims.none
        editLayer(layer.name, preset == nil ? "Stop the Layer's Animation" : "Animate the Layer") { $0.animation = cell }
    }

    @objc private func layerAnimTargetToggled(_ sender: NSButton) {
        guard let layer = shownBaseLayer, let r = LedAnims.resolve(layer.animation, presets: layers.animationPresets) else { return }
        let ticked = layerAnimTargets.filter { $0.state == .on }.compactMap { $0.identifier?.rawValue }
        guard !ticked.isEmpty else {
            sender.state = .on // at least one
            return
        }
        setLayerAnimation(preset: r.preset, tuning: r.tuning.filter { $0.key != "targets" }, targets: ticked)
    }

    @objc private func layerLabelChanged() {
        guard let layer = shownBaseLayer else { return }
        // as the keyboard's screens and gen-layers.py take it: printable ASCII but " and \, up to 8 characters
        let kept = layerLabelField.stringValue.unicodeScalars.filter { $0.isASCII && (32..<127).contains($0.value) && $0 != "\"" && $0 != "\\" }
        let text = String(String.UnicodeScalarView(kept.prefix(8)))
        if text != layerLabelField.stringValue { layerLabelField.stringValue = text }
        editLayer(layer.name, "Change Label") { $0.label = text.isEmpty ? nil : text }
    }

    /// The fields show the base layer as edited so far; they're off where its layers can't be changed now, and with
    /// firmware older than 5.20.0's layer file, whose overlay has no place for them.
    private func updateLayerFields() {
        guard let layer = shownBaseLayer else { return }
        if layerLabelField.stringValue != (layer.label ?? "") { layerLabelField.stringValue = layer.label ?? "" }
        layerLabelField.placeholderString = layer.title
        layerNameValue.stringValue = layer.name
        layerColour.value = layer.colour?.json
        let why = layers.source == .layerFile ? cantEditLayers : "The keyboard's firmware is older than 5.18.0, so its layers are an overlay, which has no label or colour"
        for control in [layerLabelField, layerColour.popup] as [NSControl] {
            control.isEnabled = why == nil
        }
        let presets = layers.animationPresets
        let r = LedAnims.resolve(layer.animation, presets: presets)
        let effect = r?.effect ?? LedAnims.effects.first
        layerAnimation.show(KeyEditorAnim(preset: r?.preset, presets: presets.keys.sorted(),
                                          effectWords: r.map { $0.effect?.words ?? "not one of the board's presets" } ?? "",
                                          period: r?.period ?? effect?.period ?? 1000, depth: r?.depth ?? effect?.depth ?? 60,
                                          stagger: r?.stagger ?? false, tuned: Set(r?.tuning.keys.filter { $0 != "targets" } ?? [])))
        let targets = LedAnims.targets(layer.animation)
        for box in layerAnimTargets {
            box.state = targets.contains(box.identifier?.rawValue ?? "") ? .on : .off
            box.isEnabled = r != nil && why == nil
        }
        layerAnimRow.isHidden = layers.source != .layerFile
        layerTrackballRow.isHidden = layers.source != .layerFile
        layerTrackballSummary.stringValue = layer.trackball.summary
        layerTrackballSummary.textColor = layer.trackball.isEmpty ? Theme.secondaryText : Theme.text
        // an undo, a Use Default or another layer: the open popover follows
        if trackballPopover?.isShown == true { showTrackballEditor(layer) }
        layerFields.toolTip = why
    }

    /// The boards' shapes, each its device's: set again when Settings picks another.
    private lazy var layerBoardShape = layerBoard.heightAnchor.constraint(equalTo: layerBoard.widthAnchor, multiplier: 1 / layerBoard.aspect)
    private lazy var layerPedalsShape = layerPedals.heightAnchor.constraint(equalTo: layerPedals.widthAnchor, multiplier: 1 / layerPedals.aspect)

    /// Another keyboard or pedals (Settings, or another device seen): the layer page's boards take them, and the
    /// profiles' editors are made again, but not one with unsaved edits, which keeps its slots until it's saved or
    /// discarded (a profile's other slots are kept either way).
    private func devicesChanged() {
        layerBoard.device = Devices.keyboard
        layerPedals.device = Devices.pedals
        layerPedals.isHidden = !Devices.hasPedals
        for (old, board) in [(layerBoardShape, layerBoard), (layerPedalsShape, layerPedals)] {
            old.isActive = false
            let shape = board.heightAnchor.constraint(equalTo: board.widthAnchor, multiplier: 1 / board.aspect)
            shape.isActive = true
            if board === layerBoard { layerBoardShape = shape } else { layerPedalsShape = shape }
        }
        for (name, form) in forms where !form.isDirty { forms[name] = nil }
        // a template started or stopped being edited: its layers, or the board's
        reloadLayers()
        if layers.template != nil, shownBaseLayer == nil, let first = layers.layers.first(where: { !$0.host }) {
            showLayer(first.name)
        } else if shownBaseLayer == nil {
            select(selectedName, force: true, reveal: false)
        }
        refreshList()
        updateBand()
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
            showMarks()
        }
        if name == shownLayer || name == layerBoard.below?.name { showPedals() }
        updateLayerBar()
    }

    /// The bar's message and buttons, and the list's marks on the layers with unsaved changes.
    private func updateLayerBar() {
        let dirty = !layerDrafts.isEmpty
        layerSave.isEnabled = dirty
        layerSave.wantsAttention = dirty
        layerDiscard.isEnabled = dirty
        layerReset.isEnabled = shownBaseLayer.map { shown in shown != layers.factory.first { $0.name == shown.name } } ?? false
        updateRelease()
        updateLayerFields()
        layers.layers.filter { !$0.host }.forEach { refreshLayerRow($0.name) }
        if layerMessageIsProblem { return } // a save's result or problem stays until the next change
        let edited = layerDrafts.keys.sorted().map { $0.hasPrefix("_") ? String($0.dropFirst()) : $0 }
        if layersStale {
            sayLayers("The layers changed on disk under your changes. Discard them to load the new ones.", problem: true)
        } else if dirty {
            sayLayers("Unsaved changes on \(edited.joined(separator: ", ")).", problem: false)
        } else {
            let (text, problem) = keyboardLayerStatus()
            sayLayers(text, problem: problem, notice: !problem)
        }
    }

    /// What the keyboard is doing with the saved layers, from the host's layers-status.json; or, editing a template, its
    /// changes since it was last committed.
    private func keyboardLayerStatus() -> (String, Bool) {
        if let template = layers.template {
            let saved = layers.layers.reduce(0) { $0 + layers.changeCount($1.name) }
            let since = saved == 0 ? "no changes since its last commit" : saved == 1 ? "1 change since its last commit" : "\(saved) changes since its last commit"
            return ("The template \(template.name) \(template.version): \(since). The keyboard isn't changed.", false)
        }
        if let why = cantEditLayers { return (why, false) }
        let saved = layers.layers.reduce(0) { $0 + layers.changeCount($1.name) }
        let applied = layerStatus["applied"] as? Int ?? 0
        let errors = layerStatus["errors"] as? [String] ?? []
        let changes = { (n: Int) in n == 1 ? "1 change" : "\(n) changes" }
        let fromTemplate = saved == 0 ? "the template, unchanged" : "\(changes(saved)) from the template"
        var text: String
        var problem = false
        if layers.source == .layerFile {
            // on the keyboard once the host has built layers.bin from the layers.json this Mac has
            let mine = layers.savedURL.flatMap { try? Data(contentsOf: $0) }.map { String(format: "%08x", LayerFile.crc32($0)) }
            // shown on the keyboard as a live edit (firmware 5.21.0) while its flash catches up
            if let mine, layerStatus["built_from"] as? String != mine, (layerStatus["live"] as? [String: Any])?["target"] as? String == mine {
                return ("Saved: \(fromTemplate). On the keyboard now; saving it to the keyboard's flash.", false)
            }
            if let mine, layerStatus["built_from"] as? String != mine, layerStatus["keyboard"] as? String != "offline" {
                return ("Saved: \(fromTemplate). Waiting for the host to put it on the keyboard (is it running?).", false)
            }
            switch layerStatus["keyboard"] as? String {
            case "applied": text = "On the keyboard: \(fromTemplate)."
            case "pending": text = "On the keyboard once every key is up."
            case "stale", "none": text = "Not on the keyboard yet: the host is building it."
            case "other-firmware": text = "The keyboard's firmware changed; the host is building the layers for it again."
            case "damaged": text = "The keyboard couldn't read its layers, so it's using the template it was built with; the host sends them once more."; problem = true
            case "refused":
                text = "The keyboard refused these layers: no key would be QK_BOOT or reach _MGMT. It's using the template it was built with."; problem = true
            case "safe-start": text = "Safe start: the keyboard is using the template it was built with until it's plugged in again."; problem = true
            case "offline": text = HomeBase.isOn ? "Saved: \(fromTemplate). On the keyboard when it connects." : "The keyboard's layers, as last seen."
            case "paused": text = "Saved: \(fromTemplate). A firmware flash is under way; the host checks the layers once it's over."
            default: text = "Saved: \(fromTemplate)."
            }
            if let (pedals, bad) = pedalsLayerStatus() {
                text += " " + pedals
                problem = problem || bad
            }
            if let notTaken = layerStatus["factory_not_taken"] as? [String], let first = notTaken.first {
                text += " \(notTaken.count == 1 ? "1 change" : "\(notTaken.count) changes") in the new firmware's template not taken, "
                    + "because you'd changed \(notTaken.count == 1 ? "that key" : "those keys") (\(first)\(notTaken.count > 1 ? ", …" : "")): Use Default takes one."
            }
        } else {
            let overlay = file.url.deletingLastPathComponent().appendingPathComponent(BaseLayers.overlayName)
            let savedAt = ((try? FileManager.default.attributesOfItem(atPath: overlay.path))?[.modificationDate] as? Date)
                .map { Int($0.timeIntervalSince1970) } ?? 0
            let builtFrom = layerStatus["source_mtime"] as? Int ?? 0
            if saved == 0, savedAt == 0 { return ("No changes from the template.", false) }
            if savedAt > builtFrom { return ("Saved. Waiting for the host to put it on the keyboard (is it running?).", false) }
            switch layerStatus["keyboard"] as? String {
            case "applied": text = saved == 0 ? "The template, unchanged, on the keyboard." : "On the keyboard: \(changes(applied)) from the template."
            case "pending": text = "On the keyboard once every key is up."
            case "none": text = saved == 0 ? "The template, unchanged, on the keyboard." : "Not on the keyboard yet."
            case "other-firmware": text = "The keyboard's firmware changed; the host is building your changes for it again."
            case "damaged": text = "The keyboard couldn't read your changes, so it's using the template it was built with; the host sends them once more."; problem = true
            case "refused":
                text = "The keyboard refused your changes: no key would be QK_BOOT or reach _MGMT. It's using the template it was built with."; problem = true
            case "safe-start": text = "Safe start: the keyboard is ignoring your changes until it's plugged in again."; problem = true
            case "unsupported": text = "Saved, but the keyboard's firmware is older than 5.11.0, so it can't use them yet."; problem = true
            case "offline": text = "Saved. On the keyboard when one connects."
            case "paused": text = "Saved. A firmware flash is under way; the host checks the layers once it's over."
            default: text = "Saved."
            }
        }
        if let first = errors.first {
            text += " \(errors.count == 1 ? "1 key" : "\(errors.count) keys") left out: \(first)"
            problem = true
        }
        return (text, problem)
    }

    /// The pedals' panel for the layer showing: its pedal cells as edited so far, the bottom layer's under them.
    private func showPedals() {
        guard let shown = shownBaseLayer else { return }
        let bottom = layers.layers.first { !$0.host }
        layerPedals.colours = layers.colours
        layerPedals.animationPresets = layers.animationPresets
        layerPedals.below = bottom.map { layerDrafts[$0.name] ?? $0 }
        layerPedals.shown = shown
        layerPedals.changed = layers.isChanged(shown, from: layers.factory.first { $0.name == shown.name })
        showMarks()
    }

    /// The upgrade's marks on the layer showing (BoardMarks), on the keyboard and the pedals.
    private func showMarks() {
        let marked = layers.isMarked(shownLayer)
        for board in [layerBoard, layerPedals] {
            board.markedWhy = layers.marks?.reason ?? ""
            board.marked = marked
        }
    }

    /// What the pedals are doing with their cells, from layers-status.json's pedals (the host's pedal_layers.rs); nil
    /// with no pedals.
    private func pedalsLayerStatus() -> (String, Bool)? {
        guard let p = layerStatus["pedals"] as? [String: Any], let status = p["status"] as? String else { return nil }
        let errors = p["errors"] as? [String] ?? []
        var text: String, bad = false
        switch status {
        case "applied": text = p["other_foot"] as? String == "different" ? "The pedals: on the foot with the cable, the other foot next." : "The pedals: on both feet."
        case "pending": text = "The pedals: once no pedal is down."
        case "stale", "none", "other-keyboard", "other-firmware": text = "The pedals: the host is sending them their layers."
        case "damaged": text = "The pedals couldn't read their layers; the host sends them once more."; bad = true
        case "safe-start": text = "The pedals are in safe start: their built-in layers until they're plugged in again."; bad = true
        case "unsupported": text = "The pedals' firmware is older than 1.5.0, so they run their built-in layers."; bad = true
        default: return nil // offline: no pedals
        }
        if let first = errors.first {
            text += " \(errors.count == 1 ? "1 pedal setting" : "\(errors.count) pedal settings") left transparent: \(first)"
            bad = true
        }
        return (text, bad)
    }

    /// Why the pedals' cells can't be changed, or nil: with keyboard firmware older than 5.18.0 the layers are an
    /// overlay, which has no pedal cells.
    private var cantEditPedals: String? {
        layers.source == .overlay ? "The pedals' layers need the keyboard's firmware 5.18.0 or later (its layers.json)." : nil
    }

    /// Why the base layers can't be changed on this Mac now, or nil: away without the keyboard, or while the keyboard's
    /// newer layers wait for an answer.
    private var cantEditLayers: String? {
        guard layers.source == .layerFile, layers.problem == nil, layers.template == nil else { return nil }
        if syncStatus["incoming"] is [String: Any] { return "Answer the keyboard's changes above first: saves wait until then." }
        if !HomeBase.isOn, ["offline", nil].contains(layerStatus["keyboard"] as? String) {
            return "Connect the keyboard to change its layers: this Mac is away, so they're saved on the keyboard."
        }
        return nil
    }

    /// Rereads the host's layers-status.json and sync-status.json, and the layer files if they changed; the bar and the
    /// band follow them.
    private func readLayerStatus() {
        let dir = file.url.deletingLastPathComponent()
        let read = { (name: String) in
            (try? Data(contentsOf: dir.appendingPathComponent(name))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        }
        reloadLayers()
        let status = read("layers-status.json"), sync = read("sync-status.json")
        let changed = !NSDictionary(dictionary: status).isEqual(to: layerStatus) || !NSDictionary(dictionary: sync).isEqual(to: syncStatus)
        layerStatus = status
        syncStatus = sync
        claimHomeBaseIfNone()
        updateBand()
        if changed, !layerMessageIsProblem { updateLayerBar() }
    }

    private func followLayerStatus(_ on: Bool) {
        layerStatusTimer?.invalidate()
        layerStatusTimer = nil
        guard on else { return }
        readLayerStatus()
        layerStatusTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.readLayerStatus() }
    }

    // MARK: the band

    private enum Band: Equatable {
        case none
        case ask // no repo found and the switch never set: will you make firmware changes here?
        case handedOver(name: String, at: String)
        case incoming(key: String)
        case rival(name: String) // the switch is on and layers.json names another Mac as the home base
        case marks(reason: String, count: Int) // an upgrade's keys, marked on the board (BoardMarks)
    }

    private static let handoverSeenKey = "homeBaseHandoverSeen"

    private var incoming: [String: Any]? { syncStatus["incoming"] as? [String: Any] }

    /// What the band should say now.
    private func currentBand() -> Band {
        // editing a template: the window's band says so, and the board's questions wait
        if layers.template != nil { return .none }
        if !HomeBase.decided, FirmwareRepo.problem != nil { return .ask }
        if let h = HomeBase.handedOver, UserDefaults.standard.string(forKey: Self.handoverSeenKey) != h.at { return .handedOver(name: h.name, at: h.at) }
        if let incoming {
            let key = "\(incoming["writer"] ?? "") \((incoming["cells"] as? [String])?.joined(separator: ",") ?? "")"
            if key != laterIncoming { return .incoming(key: key) }
        }
        if HomeBase.isOn, layers.source == .layerFile, let theirs = layers.homeBase, let me = HomeBase.me, theirs.id != me.id {
            return .rival(name: theirs.name)
        }
        if let marks = layers.marks { return .marks(reason: marks.reason, count: marks.cells.count) }
        return .none
    }

    private func updateBand() {
        let now = currentBand()
        guard now != bandShowing else { return }
        bandShowing = now
        switch now {
        case .none:
            band.isHidden = true
            return
        case .ask:
            band.show("Will you make firmware changes on this Mac? If you will, choose your qmk_firmware folder, and layer changes go into its "
                      + "layers.json. If not, this Mac uses the keyboard's own layers and saves changes to the keyboard.",
                      buttons: ["Yes, Choose the Repo…", "No, Use the Keyboard's"])
        case .handedOver(let name, let at):
            let day = at.prefix(10)
            band.show("\(name) became this keyboard's home base\(day.isEmpty ? "" : " on \(day)"); this Mac is away now, and its repo isn't changed any more.",
                      buttons: ["OK"])
        case .incoming:
            let writer = incoming?["writer"] as? String ?? "Another Mac"
            let cells = (incoming?["cells"] as? [String])?.count ?? 0
            let on = (incoming?["layers"] as? [String] ?? []).map { $0.hasPrefix("_") ? String($0.dropFirst()) : $0 }
            let where_ = on.isEmpty ? "" : " on " + (on.count == 1 ? on[0] : on.dropLast().joined(separator: ", ") + " and " + on.last!)
            let n = cells == 1 ? "1 key" : "\(cells) keys"
            let text = writer == "firmware"
                ? "The keyboard's layers were reset to the template: \(n)\(where_) differ from the repo's layers.json. Bring the reset into layers.json, or put the repo's layers back on the keyboard?"
                : "\(writer) changed \(n)\(where_) while you were away. Bring them into layers.json?"
            band.show(text, buttons: ["Bring Them In", "Keep the Repo's", "Later"])
        case .rival(let name):
            band.show("\(name) is this keyboard's home base. Two home bases each write changes into their own repo, and the repos drift apart.",
                      buttons: ["Make This Mac the Home Base", "Keep This Mac Away"])
        case .marks(let reason, let count):
            band.show("\(count == 1 ? "1 key" : "\(count) keys") came in with \(reason), marked on the board with a diamond.", buttons: ["Clear Marks"])
        }
        band.isHidden = false
    }

    private func bandClicked(_ index: Int) {
        let dir = file.url.deletingLastPathComponent()
        switch bandShowing {
        case .none: break
        case .ask:
            if index == 0 {
                chooseRepo()
                return
            }
            HomeBase.set(false)
        case .handedOver(_, let at):
            UserDefaults.standard.set(at, forKey: Self.handoverSeenKey)
        case .incoming(let key):
            if index == 2 {
                laterIncoming = key
            } else {
                let keep = index == 0 ? ["(bring in)"] : [String]()
                let decision: [String: Any] = ["file": "layers.json", "keep_keyboard": keep]
                if let data = try? JSONSerialization.data(withJSONObject: decision) {
                    try? data.write(to: dir.appendingPathComponent("sync-decision.json"), options: .atomic)
                }
                band.say(index == 0 ? "Bringing them in…" : "Putting the repo's layers back on the keyboard…")
                return
            }
        case .rival:
            if index == 0, let me = HomeBase.me {
                do { try layers.claimHomeBase(name: me.name, id: me.id) } catch { sayLayers("Not saved: \(error.localizedDescription)", problem: true) }
            } else {
                HomeBase.set(false)
            }
        case .marks:
            BoardMarks.clear()
        }
        reloadLayers()
        updateBand()
    }

    /// The first time: the qmk_firmware folder, and the switch on.
    private func chooseRepo() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose your qmk_firmware folder"
        guard let window = root?.window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            FirmwareRepo.url = url
            HomeBase.set(true)
            self?.reloadLayers()
            self?.updateBand()
        }
    }

    /// At home base, with no Mac named in layers.json yet, this one is: the first Mac to be the home base writes it.
    private func claimHomeBaseIfNone() {
        guard HomeBase.isOn, layers.source == .layerFile, layers.problem == nil, layers.template == nil, layers.homeBase == nil, layerDrafts.isEmpty,
              incoming == nil, let me = HomeBase.me else { return }
        try? layers.claimHomeBase(name: me.name, id: me.id)
    }

    /// The shown layer back to the firmware's compiled one, as an unsaved change.
    @objc private func resetLayer() {
        guard let shown = shownBaseLayer, let factory = layers.factory.first(where: { $0.name == shown.name }) else { return }
        layerEditor.close()
        setLayerDraft(shown.name, factory, action: "Reset \(shown.title)")
    }

    /// Release's controls: shown while a template is edited, the bump the change suggests until one is picked, on once
    /// there are saved changes since the last commit, none unsaved, and a changelog line.
    private func updateRelease() {
        let template = layers.template
        for v in [releaseBump, releaseNote, releaseButton] as [NSView] { v.isHidden = template == nil }
        layerSave.toolTip = template == nil ? "Save your layer changes; the host puts them on the keyboard, no flashing  ⌘S"
            : "Save into the template's template.json; the keyboard isn't changed  ⌘S"
        layerReset.toolTip = template == nil
            ? "Put this layer back to the template the keyboard's firmware was built with; Save Layers to put that on the keyboard"
            : "Put this layer back to the template as last committed"
        guard let template else { return }
        let changes = layers.layers.reduce(0) { $0 + layers.changeCount($1.name) }
        let committed = BoardTemplates.committed(template).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        // released and not yet committed: the next release waits for the commit
        let uncommitted = committed.map { $0["version"] as? String != template.version } ?? false
        if !releaseBumpTouched {
            let current = (try? Data(contentsOf: template.url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            releaseBump.selectedSegment = BoardTemplates.suggestedBump(committed: committed, current: current).rawValue
        }
        let bump = BoardTemplates.Bump(rawValue: releaseBump.selectedSegment) ?? .patch
        releaseButton.title = BoardTemplates.next(template.version, bump).map { "Release \($0)" } ?? "Release"
        releaseButton.isEnabled = changes > 0 && layerDrafts.isEmpty && !uncommitted
        releaseButton.toolTip = uncommitted ? "\(template.version) is released but not committed: commit board-templates/\(template.id) first"
            : "Write the next version into the template and its line into CHANGELOG.md; commit them yourself"
    }

    @objc private func releaseBumpPicked() {
        releaseBumpTouched = true
        updateRelease()
    }

    /// The template's next version and its changelog line; the commit is the person's.
    @objc private func releaseTemplate() {
        guard let template = layers.template, releaseButton.isEnabled else { return }
        let bump = BoardTemplates.Bump(rawValue: releaseBump.selectedSegment) ?? .patch
        do {
            let version = try BoardTemplates.release(template, bump: bump, note: releaseNote.stringValue)
            releaseNote.stringValue = ""
            releaseBumpTouched = false
            // the band and Settings name the version
            NotificationCenter.default.post(name: Devices.didChange, object: nil)
            reloadLayers()
            sayLayers("Released \(template.name) \(version). Commit board-templates/\(template.id) to make it the version a build and the dots go by.",
                      problem: false, notice: true)
        } catch {
            sayLayers("Not released: \(error.localizedDescription)", problem: true)
        }
        layerMessageIsProblem = true // the result stays until the next change
        updateRelease()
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
        if let why = cantEditLayers {
            laterIncoming = nil // Later hid the band; the question comes back with the refusal
            updateBand()
            sayLayers("Not saved. \(why)", problem: true)
            layerMessageIsProblem = true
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
            try layers.save(layerDrafts)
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
        layers.configDir = file.url.deletingLastPathComponent()
        let changed = layers.reloadIfChanged()
        let names = layers.layers.isEmpty ? [Self.appLayer] : layers.layers.map(\.name)

        if changed {
            forms.values.forEach {
                $0.ledColours = layers.colours
                $0.bottomLayer = layers.layers.first { !$0.host }
            }
        }
        if changed, !layerDrafts.isEmpty { layersStale = true }
        if changed {
            layerEditor.keymap = layers.keymap
            layerEditor.colours = layers.colours
            layerEditor.pedalKeymap = layers.pedalKeymap
            layerEditor.animationPresets = { [weak self] in self?.layers.animationPresets ?? [:] }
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
        updateMessageBar()
        layerPage.isHidden = isApp
        layerBar.isHidden = isApp
        if !isApp { selectShownRow() } // a profile's row is selected by select(), which follows
        guard let layer, !isApp else { return }
        layerBoard.colours = layers.colours
        layerBoard.animationPresets = layers.animationPresets
        layerBoard.below = layers.layers.first { !$0.host }
        layerBoard.below = layerDrafts[layerBoard.below?.name ?? ""] ?? layerBoard.below
        layerBoard.shown = layerDrafts[layer.name] ?? layer
        layerBoard.changed = layers.isChanged(layerBoard.shown!, from: layers.factory.first { $0.name == layer.name })
        showPedals()
        let below = layerBoard.below.flatMap { $0.name == layer.name ? nil : $0.title }
        layerNote.stringValue = "\(layer.title): \(layers.sourceNote), changes from the template marked with a dot. Click a key, dpad, encoder or pedal to change it."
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
        layerFieldLabels.forEach { $0.font = Theme.label }
        layerAnimation.restyle()
        layerAnimTargets.forEach { $0.font = Theme.label }
        layerLabelField.font = Theme.field
        layerNameValue.font = Theme.field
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
        updateMessageBar()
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
        // a template has no app profiles: they're the board's, and reach the keyboard
        if layers.template == nil { rows += sorted(visible).map { .entry($0) } }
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

    /// A base layer's colour, the layer fin's and WLED's: layers.json's `colour`, else (older firmware repos) the keymap's
    /// `LAYER_<name>_COLOUR`.
    private func layerColour(_ layer: BaseLayer) -> NSColor? {
        if let colour = layer.nsColour { return colour }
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
            cell.subtitle.stringValue = saved == 0 ? "template" : saved == 1 ? "1 change" : "\(saved) changes"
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
        infoSlot.setViews([form.infoBar], in: .leading)
        updateMessageBar()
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
        form.onStatus = { [weak self] in self?.updateMessageBar() }
        form.ledColours = layers.colours
        form.bottomLayer = layers.layers.first { !$0.host }
        form.animationPresets = { [weak self] in self?.layers.animationPresets ?? [:] }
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

    /// The message row shows on a profile while the window or the profile has something to say.
    private func updateMessageBar() {
        formStatus.stringValue = form?.status.stringValue ?? ""
        formStatus.font = Theme.label
        formStatus.textColor = Theme.secondaryText
        let showing = shownBaseLayer == nil
        messageBar.isHidden = !showing || (message.stringValue.isEmpty && undoButton.isHidden && formStatus.stringValue.isEmpty)
    }

    private func showDetailMessage(_ text: String) {
        detail.subviews.forEach { $0.removeFromSuperview() }
        infoSlot.setViews([], in: .leading)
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

/// A band across the top of the Keyboard tab: a line of text and its buttons, on the panel colour between two rules.
final class NoticeBand: NSView {
    var onButton: ((Int) -> Void)?
    private let text = NSTextField(wrappingLabelWithString: "")
    private let buttons = NSStackView()
    private let row = NSStackView()

    init() {
        super.init(frame: .zero)
        isHidden = true
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.edgeInsets = NSEdgeInsets(top: 8, left: Theme.windowInset, bottom: 8, right: Theme.windowInset)
        buttons.spacing = 8
        text.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        text.setContentHuggingPriority(.init(1), for: .horizontal)
        buttons.setContentCompressionResistancePriority(.required, for: .horizontal)
        row.addArrangedSubview(text)
        row.addArrangedSubview(buttons)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ message: String, buttons titles: [String]) {
        text.stringValue = message
        text.font = Theme.label
        text.textColor = Theme.text
        buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, title) in titles.enumerated() {
            let b = ThemedButton(title: title, target: self, action: #selector(clicked(_:)))
            b.tag = i
            b.isPrimary = i == 0
            buttons.addArrangedSubview(b)
        }
        needsDisplay = true
    }

    /// Replaces the buttons with a note, until the next show.
    func say(_ note: String) {
        buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let label = NSTextField(labelWithString: note)
        label.font = Theme.label
        label.textColor = Theme.secondaryText
        buttons.addArrangedSubview(label)
    }

    @objc private func clicked(_ sender: NSButton) { onButton?(sender.tag) }

    override func draw(_ dirtyRect: NSRect) {
        Theme.panelBackground.setFill()
        bounds.fill()
        Theme.line.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }
}
