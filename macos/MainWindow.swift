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

/// The app's one window: tabs across the top (⌘1 to ⌘6), the chosen tab's page below. In the System look the tabs are a
/// segmented control in a native toolbar; in an 8-bit look the window has no toolbar (macOS 26 puts toolbar items on
/// glass that can't be turned off) and the content, a bar of its own first, runs up under the transparent title bar.
final class MainWindow: NSObject, NSWindowDelegate, NSToolbarDelegate {
    enum Tab: Int, CaseIterable {
        case profiles, backup, host, logs, config, settings

        var title: String {
            switch self {
            case .profiles: return "Keyboard"
            case .backup: return "Backup History"
            case .host: return "Host"
            case .logs: return "Logs"
            case .config: return "Configuration"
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

        let root = NSView()
        for v in [bar, container] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
            v.leadingAnchor.constraint(equalTo: root.leadingAnchor).isActive = true
            v.trailingAnchor.constraint(equalTo: root.trailingAnchor).isActive = true
        }
        bar.topAnchor.constraint(equalTo: root.topAnchor).isActive = true
        container.bottomAnchor.constraint(equalTo: root.bottomAnchor).isActive = true
        // the page starts under the bar in an 8-bit look, at the top otherwise; applyTheme picks
        containerUnderBar = container.topAnchor.constraint(equalTo: bar.bottomAnchor)
        containerAtTop = container.topAnchor.constraint(equalTo: root.topAnchor)
        window.contentView = root
        window.center()
        window.setFrameAutosaveName("main")
        self.window = window

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isOurs(event.window), self.pages[self.current]?.capturesKeys != true else { return event }
            return self.handleShortcut(event) ? nil : event
        }
        applyTheme()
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
    }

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

    /// ⌘1 to ⌘6 pick a tab; anything else goes to the page showing.
    private func handleShortcut(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .shift, .control])
        if mods == .command, let digit = Int(event.charactersIgnoringModifiers ?? ""), let tab = Tab(rawValue: digit - 1) {
            if tab != current { select(tab) }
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
