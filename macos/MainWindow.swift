import AppKit

/// One tab of the main window. A page builds its view once and keeps it; the window shows one page's view at a time, so
/// a hidden page's buttons don't answer key equivalents. Unsaved edits stay in their page while another is shown, and
/// when the window closes; only quitting asks.
protocol TabPage: AnyObject {
    var view: NSView { get }
    /// The window's undo manager while this page is showing, so ⌘Z never reaches into another tab.
    var undoManager: UndoManager { get }
    var isDirty: Bool { get }
    /// True while the page takes every key itself (recording a shortcut): the window's shortcuts stand aside.
    var capturesKeys: Bool { get }
    /// What gets the keyboard focus when the page is shown.
    var firstResponder: NSView? { get }
    /// Before the page's view is put in the window.
    func willShow()
    /// After it's in the window and laid out.
    func didShow()
    /// After another tab replaced it, or the window closed.
    func didHide()
    func windowDidBecomeKey()
    /// The page's own shortcuts, while it's showing. True if it used the event.
    func handleShortcut(_ event: NSEvent) -> Bool
}

extension TabPage {
    var isDirty: Bool { false }
    var capturesKeys: Bool { false }
    var firstResponder: NSView? { nil }
    func willShow() {}
    func didShow() {}
    func didHide() {}
    func windowDidBecomeKey() {}
    func handleShortcut(_ event: NSEvent) -> Bool { false }
}

/// The app's one window: tabs across the top (⌘1 to ⌘5), the chosen tab's page below. In the System look the tabs are a
/// segmented control in a native toolbar; in an 8-bit look the window has no toolbar (macOS 26 puts toolbar items on
/// glass that can't be turned off) and the content, a bar of its own first, runs up under the transparent title bar.
final class MainWindow: NSObject, NSWindowDelegate, NSToolbarDelegate {
    enum Tab: Int, CaseIterable {
        case profiles, keycodes, flash, logs, settings

        var title: String {
            switch self {
            case .profiles: return "Keyboard"
            case .keycodes: return "Keycodes"
            case .flash: return "Build & Flash"
            case .logs: return "Logs"
            case .settings: return "Settings"
            }
        }
    }

    private static let tabsItem = NSToolbarItem.Identifier("tabs")
    private static let tabDefault = "mainWindowTab"

    private let pages: [Tab: TabPage]
    private(set) var current: Tab
    private var window: NSWindow?
    private let toolbarTabs = NSSegmentedControl(labels: Tab.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private let barTabs = ThemedSegmentedControl(labels: Tab.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private let bar = NSStackView()
    private let barTitle = NSTextField(labelWithString: "QMK HID Host")
    private let container = NSView()
    /// FIRMWARE MISMATCH across the top of every tab while the halves run different builds (build-and-flash.md): annoying on
    /// purpose, like the keyboard's own band.
    private let band = NSStackView()
    private let bandText = NSTextField(labelWithString: "")
    private let bandButton = ThemedButton(title: "Build & Flash…", target: nil, action: nil)
    /// The flash of the other half over the split link, in the same band, ahead of the mismatch (which it causes).
    private let bandProgress = PixelProgressBar()
    private var bandBlink: Timer?
    private var bandBlinkOn = true
    private var bandHeight: NSLayoutConstraint?
    /// Under it, while a board template is being edited (board-templates.md): what the tabs show, and that the
    /// keyboard isn't changed.
    private let templateBand = NSStackView()
    private let templateText = NSTextField(labelWithString: "")
    private var templateHeight: NSLayoutConstraint?
    /// Reads usb-devices.json every 2 s, for the orange band when two boards of a kind are plugged in and none is in use.
    private var boardsWatch: Timer?
    private var boardsWaiting: String?
    private var toolbar: NSToolbar?
    private var containerUnderBar: NSLayoutConstraint?
    private var containerAtTop: NSLayoutConstraint?
    private var keyMonitor: Any?

    init(pages: [Tab: TabPage]) {
        self.pages = pages
        current = Tab(rawValue: UserDefaults.standard.integer(forKey: Self.tabDefault)) ?? .profiles
        super.init()
        NotificationCenter.default.addObserver(forName: Theme.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.applyTheme()
        }
    }

    var isVisible: Bool { window?.isVisible == true }

    /// Brings the window to the front, on `tab` if given, else the one last shown.
    func show(_ tab: Tab? = nil) {
        buildIfNeeded()
        let tab = tab ?? current
        if tab != current || container.subviews.isEmpty {
            select(tab)
        } else if let page = pages[tab] {
            page.willShow()
            page.didShow()
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func orderOut() { window?.orderOut(nil) }

    /// Build & Flash is for the home base: away, its tab is dimmed (still reachable, and the page says why).
    func followHomeBase() {
        let on = HomeBase.isOn
        for tabs in [toolbarTabs, barTabs] as [NSSegmentedControl] {
            tabs.setEnabled(on || current == .flash, forSegment: Tab.flash.rawValue)
            tabs.setToolTip(on ? "\(Tab.flash.title)  ⌘\(Tab.flash.rawValue + 1)" : "Build & Flash is for the home base: this Mac is away (Settings)",
                            forSegment: Tab.flash.rawValue)
        }
    }

    /// Marks the window edited while any page has unsaved changes.
    func updateEdited() {
        window?.isDocumentEdited = pages.values.contains { $0.isDirty }
    }

    private func select(_ tab: Tab) {
        guard let page = pages[tab] else { return }
        if tab != current, !container.subviews.isEmpty { pages[current]?.didHide() }
        current = tab
        UserDefaults.standard.set(tab.rawValue, forKey: Self.tabDefault)
        toolbarTabs.selectedSegment = tab.rawValue
        barTabs.selectedSegment = tab.rawValue
        window?.title = tab.title
        followHomeBase()
        page.willShow()
        container.subviews.forEach { $0.removeFromSuperview() }
        let view = page.view
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        window?.layoutIfNeeded()
        page.didShow()
        if let first = page.firstResponder { window?.makeFirstResponder(first) }
        window?.recalculateKeyViewLoop()
    }

    @objc private func tabClicked(_ sender: NSSegmentedControl) {
        guard let tab = Tab(rawValue: sender.selectedSegment), tab != current else { return }
        select(tab)
    }

    // MARK: building

    private func buildIfNeeded() {
        guard window == nil else { return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 860, height: 520)
        window.autorecalculatesKeyViewLoop = true

        for tabs in [toolbarTabs, barTabs] as [NSSegmentedControl] {
            tabs.target = self
            tabs.action = #selector(tabClicked(_:))
            for tab in Tab.allCases { tabs.setToolTip("\(tab.title)  ⌘\(tab.rawValue + 1)", forSegment: tab.rawValue) }
        }
        let toolbar = NSToolbar(identifier: "main")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.centeredItemIdentifiers = [Self.tabsItem]
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        self.toolbar = toolbar

        bar.orientation = .horizontal
        bar.spacing = 8
        // the traffic lights sit over the bar's left end
        bar.edgeInsets = NSEdgeInsets(top: 4, left: 84, bottom: 4, right: Theme.windowInset)
        bar.addView(barTitle, in: .leading)
        bar.addView(barTabs, in: .center)
        bar.heightAnchor.constraint(equalToConstant: 36).isActive = true

        band.orientation = .horizontal
        band.spacing = 12
        band.edgeInsets = NSEdgeInsets(top: 4, left: Theme.windowInset, bottom: 4, right: Theme.windowInset)
        band.wantsLayer = true
        bandText.lineBreakMode = .byTruncatingTail
        bandText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bandButton.target = self
        bandButton.action = #selector(openFlash)
        band.addView(bandText, in: .leading)
        band.addView(bandProgress, in: .trailing)
        band.addView(bandButton, in: .trailing)
        bandProgress.widthAnchor.constraint(equalToConstant: 200).isActive = true
        bandProgress.isHidden = true
        band.isHidden = true
        bandHeight = band.heightAnchor.constraint(equalToConstant: 0)
        bandHeight?.isActive = true

        templateBand.orientation = .horizontal
        templateBand.edgeInsets = NSEdgeInsets(top: 4, left: Theme.windowInset, bottom: 4, right: Theme.windowInset)
        templateBand.wantsLayer = true
        templateText.lineBreakMode = .byTruncatingTail
        templateText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        templateBand.addView(templateText, in: .leading)
        templateHeight = templateBand.heightAnchor.constraint(equalToConstant: 0)
        templateHeight?.isActive = true

        let root = NSView()
        for v in [bar, band, templateBand, container] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
            v.leadingAnchor.constraint(equalTo: root.leadingAnchor).isActive = true
            v.trailingAnchor.constraint(equalTo: root.trailingAnchor).isActive = true
        }
        bar.topAnchor.constraint(equalTo: root.topAnchor).isActive = true
        container.bottomAnchor.constraint(equalTo: root.bottomAnchor).isActive = true
        // the band, then the page, start under the bar in an 8-bit look, at the top otherwise; applyTheme picks
        containerUnderBar = band.topAnchor.constraint(equalTo: bar.bottomAnchor)
        containerAtTop = band.topAnchor.constraint(equalTo: root.topAnchor)
        templateBand.topAnchor.constraint(equalTo: band.bottomAnchor).isActive = true
        container.topAnchor.constraint(equalTo: templateBand.bottomAnchor).isActive = true
        window.contentView = root
        window.center()
        window.setFrameAutosaveName("main")
        self.window = window

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isOurs(event.window), self.pages[self.current]?.capturesKeys != true else { return event }
            return self.handleShortcut(event) ? nil : event
        }
        applyTheme()
        setFirmwareMismatch(pendingMismatch, flashing: pendingFlash)
        followTemplate()
        NotificationCenter.default.addObserver(forName: Devices.didChange, object: nil, queue: .main) { [weak self] _ in self?.followTemplate() }
        boardsWatch = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.followBoards() }
    }

    /// The template band, shown while Settings has a board template picked as the keyboard.
    private func followTemplate() {
        let template = BoardTemplates.editing
        // the template's band, else the boards' (multiple-boards.md): both orange, both "look at Settings"
        let text = template.map { "Editing the template \($0.name) \($0.version). The keyboard isn't changed." } ?? boardsWaiting
        templateText.stringValue = text ?? ""
        templateText.toolTip = template.map { "The Keyboard and Keycodes tabs show and save \($0.repoPath). Pick the keyboard again in Settings to edit the board." }
            ?? boardsWaiting.map { _ in "Settings › Host settings › Devices: pick the board in each row's Board popup, then Save & Restart Host. The board's config screen shows its serial on its GENERAL tab." }
        templateBand.isHidden = text == nil
        templateHeight?.constant = text == nil ? 0 : 32
    }

    /// Two or more boards of a kind plugged in and none in use: the host opens none until one is picked.
    private func followBoards() {
        let waiting = UsbDevices.read(HomeBase.configDir.appendingPathComponent("usb-devices.json"))?.waiting ?? []
        let text = waiting.first.map { "\($0.devices.count) \($0.name) boards are plugged in and none is in use: pick one in Settings › Host settings." }
        guard text != boardsWaiting else { return }
        boardsWaiting = text
        followTemplate()
    }

    private func applyTheme() {
        guard let window else { return }
        window.backgroundColor = Theme.windowBackground
        let pixel = Theme.isPixel
        if pixel, window.toolbar != nil {
            window.toolbar = nil
            window.styleMask.insert(.fullSizeContentView)
        } else if !pixel, window.toolbar == nil {
            window.styleMask.remove(.fullSizeContentView)
            window.toolbar = toolbar
        }
        window.titlebarAppearsTransparent = pixel
        window.titleVisibility = pixel ? .hidden : .visible
        bar.isHidden = !pixel
        containerAtTop?.isActive = false
        containerUnderBar?.isActive = false
        (pixel ? containerUnderBar : containerAtTop)?.isActive = true
        barTitle.font = Theme.heading
        barTitle.textColor = Theme.text
        band.layer?.backgroundColor = Theme.cgColor(.systemRed, in: band)
        bandText.font = Theme.heading
        bandText.textColor = .white
        templateBand.layer?.backgroundColor = Theme.cgColor(.systemOrange, in: templateBand)
        templateText.font = Theme.heading
        templateText.textColor = .black
    }

    /// Shows the band: the flash of the other half while it runs (or has just failed), with its progress, blinking
    /// like the keyboard's; else FIRMWARE MISMATCH with `text` (which half to flash); hidden with neither.
    func setFirmwareMismatch(_ text: String?, flashing: FlashOtherStatus? = nil) {
        if window == nil { pendingMismatch = text; pendingFlash = flashing; return }
        let message = flashing?.text ?? text.map { "FIRMWARE MISMATCH: \($0)" }
        bandText.stringValue = message ?? ""
        bandText.toolTip = bandText.stringValue
        band.isHidden = message == nil
        bandHeight?.constant = message == nil ? 0 : 36
        bandButton.isHidden = flashing != nil
        bandProgress.isHidden = flashing?.state != .running
        if flashing?.state == .running { bandProgress.fraction = flashing?.fraction }
        if flashing == nil {
            bandBlink?.invalidate()
            bandBlink = nil
            bandBlinkOn = true
            bandText.textColor = .white
        } else if bandBlink == nil {
            bandBlink = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.bandBlinkOn.toggle()
                self.bandText.textColor = self.bandBlinkOn ? .white : .black
            }
        }
    }

    private var pendingMismatch: String?
    private var pendingFlash: FlashOtherStatus?

    @objc private func openFlash() { show(.flash) }

    /// The window, or one of its popovers (a popover is a child window, and one over another a child of that), so ⌘S
    /// and the rest work while a control's popover has the focus.
    private func isOurs(_ other: NSWindow?) -> Bool {
        var w = other
        while let current = w {
            if current === window { return true }
            w = current.parent
        }
        return false
    }

    /// ⌘1 to ⌘5 pick a tab, ⌘⌥← / ⌘⌥→ the one before or after (wrapping, as the keyboard's KC_TAB_L / R);
    /// anything else goes to the page showing.
    private func handleShortcut(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .shift, .control])
        if mods == .command, let digit = Int(event.charactersIgnoringModifiers ?? ""), let tab = Tab(rawValue: digit - 1) {
            if tab != current { select(tab) }
            return true
        }
        if mods == [.command, .option], event.keyCode == 123 || event.keyCode == 124 {
            let count = Tab.allCases.count
            let step = event.keyCode == 123 ? count - 1 : 1
            if let tab = Tab(rawValue: (current.rawValue + step) % count) { select(tab) }
            return true
        }
        return pages[current]?.handleShortcut(event) ?? false
    }

    // MARK: toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.tabsItem, .flexibleSpace]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard id == Self.tabsItem else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.view = toolbarTabs
        item.label = "Tabs"
        return item
    }

    // MARK: window

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { pages[current]?.undoManager }

    func windowDidBecomeKey(_ notification: Notification) { pages[current]?.windowDidBecomeKey() }

    func windowWillClose(_ notification: Notification) { pages[current]?.didHide() }
}
