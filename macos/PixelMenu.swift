import AppKit

/// A popup button that, in an 8-bit look, draws itself in the palette and opens its menu as a PixelMenu instead of the
/// system's menu (which can't be restyled). Its items stay an ordinary NSMenu, so the code that builds them, submenus
/// filled by a delegate, items with their own action, and the System look are all unchanged.
final class ThemedPopUpButton: NSPopUpButton {
    /// Posted with the button as the object when its PixelMenu opens and closes, so a transient popover holding it can
    /// stay open while the menu (another window) is used.
    static let menuWillOpen = Notification.Name("ThemedPopUpMenuWillOpen")
    static let menuDidClose = Notification.Name("ThemedPopUpMenuDidClose")

    private var themeObserver: NSObjectProtocol?
    fileprivate var isOpen = false { didSet { needsDisplay = true } }

    override init(frame: NSRect, pullsDown: Bool) {
        super.init(frame: frame, pullsDown: pullsDown)
        themeObserver = NotificationCenter.default.addObserver(forName: Theme.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.invalidateIntrinsicContentSize()
            self?.needsDisplay = true
        }
    }

    convenience init() { self.init(frame: .zero, pullsDown: false) }
    required init?(coder: NSCoder) { fatalError() }
    deinit { themeObserver.map(NotificationCenter.default.removeObserver) }

    // a menu replaced while its PixelMenu is open (shortcuts found, a row rebuilt) would make a pick land on stale items
    override var menu: NSMenu? {
        didSet {
            if isOpen { PixelMenu.close() }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    override func selectItem(at index: Int) {
        super.selectItem(at: index)
        needsDisplay = true
    }

    override func select(_ item: NSMenuItem?) {
        super.select(item)
        needsDisplay = true
    }

    override func selectItem(withTitle title: String) {
        super.selectItem(withTitle: title)
        needsDisplay = true
    }

    private var hasColours: Bool { itemArray.contains { Theme.qmkColour($0.title) != nil } }

    override var intrinsicContentSize: NSSize {
        guard Theme.isPixel else { return super.intrinsicContentSize }
        let font = Theme.control
        let widest = itemArray.filter { !$0.isSeparatorItem && !$0.isHidden }
            .map { ($0.title as NSString).size(withAttributes: [.font: font]).width }.max() ?? 40
        return NSSize(width: ceil(widest) + (hasColours ? PixelMenu.swatchSpace : 0) + 36, height: 24)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard Theme.isPixel else { return super.draw(dirtyRect) }
        // rectangles measured from the top, whichever way the view is flipped
        func r(_ x: CGFloat, _ top: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
            NSRect(x: x, y: isFlipped ? top : bounds.height - top - h, width: w, height: h)
        }
        let height = min(bounds.height, 24) - 2, top = (bounds.height - height - 2) / 2
        let box = r(0, top, bounds.width - 2, height)
        let ink = isEnabled ? Theme.text : Theme.faintText
        if !isOpen {
            Theme.line.setFill()
            r(2, top + 2, bounds.width - 2, height).fill()
        }
        (isOpen ? ink : Theme.panelBackground).setFill()
        box.fill()
        ink.setFill()
        box.frame(withWidth: 2)
        let textColour = isOpen ? Theme.panelBackground : ink

        var x: CGFloat = 7
        if let colour = Theme.qmkColour(titleOfSelectedItem) {
            colour.setFill()
            let swatch = r(x, top + (height - 10) / 2, 10, 10)
            swatch.fill()
            textColour.setFill()
            swatch.frame(withWidth: 1)
        }
        if hasColours { x += PixelMenu.swatchSpace }
        let font = Theme.control
        let lineHeight = ceil(font.ascender - font.descender)
        PixelMenu.drawTitle(titleOfSelectedItem ?? "", in: r(x, top + (height - lineHeight) / 2, bounds.width - x - 22, lineHeight),
                            colour: textColour)
        // a pixel arrow: rows of 5, 3 and 1 pixels, 2 pt each, pointing down (up while the menu is open)
        textColour.setFill()
        let ax = bounds.width - 18, ay = top + (height - 6) / 2
        for (i, w) in [5, 3, 1].enumerated() {
            let row = isOpen ? 2 - i : i
            r(ax + CGFloat(i) * 2, ay + CGFloat(row) * 2, CGFloat(w) * 2, 2).fill()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard Theme.isPixel, isEnabled else { return super.mouseDown(with: event) }
        openMenu()
    }

    override func performClick(_ sender: Any?) {
        guard Theme.isPixel, isEnabled else { return super.performClick(sender) }
        openMenu()
    }

    private func openMenu() {
        guard let menu, let window, !isOpen else { return }
        let opened = menu
        let rect = window.convertToScreen(convert(bounds, to: nil))
        isOpen = true
        NotificationCenter.default.post(name: Self.menuWillOpen, object: self)
        PixelMenu.open(menu, under: rect, minWidth: bounds.width, marked: selectedItem, appearance: effectiveAppearance) { [weak self] item in
            guard let self else { return }
            self.isOpen = false
            NotificationCenter.default.post(name: Self.menuDidClose, object: self)
            guard let item else { return }
            // a popup's own items have no action of their own (or the cell's): choosing one selects it and sends the
            // popup's action, as the system menu does; any other item (a submenu's, Type a keycode…) sends its own
            if item.menu === opened, item.action == nil || item.target == nil || item.target === self.cell {
                guard self.menu === opened else { return }
                self.select(item)
                self.sendAction(self.action, to: self.target)
            } else if let action = item.action {
                NSApp.sendAction(action, to: item.target, from: item)
            }
        }
    }
}

/// An NSMenu shown in the 8-bit look: a borderless panel per level, a submenu opening beside its item. The panels never
/// become key, so the window holding the popup keeps the keyboard; the keys reach the menu through a local monitor. The
/// arrow keys move, → and ← open and close a submenu, Return or Space chooses, Esc closes, and typing jumps to an item.
/// A click anywhere else closes it, as does switching apps.
final class PixelMenu {
    static let swatchSpace: CGFloat = 16
    fileprivate static let rowHeight: CGFloat = 20, separatorHeight: CGFloat = 10, padding: CGFloat = 4
    fileprivate static let maxHeight: CGFloat = 520, maxWidth: CGFloat = 640

    private static var current: PixelMenu?

    private var levels: [MenuPanel] = []
    private let done: (NSMenuItem?) -> Void
    private let appearance: NSAppearance
    private var monitors: [Any] = []
    private var resignObserver: NSObjectProtocol?
    private var typed = "", typedAt = Date.distantPast

    static func open(_ menu: NSMenu, under rect: NSRect, minWidth: CGFloat, marked: NSMenuItem?, appearance: NSAppearance,
                     done: @escaping (NSMenuItem?) -> Void) {
        close()
        let pixelMenu = PixelMenu(done: done, appearance: appearance)
        current = pixelMenu
        pixelMenu.start(menu, under: rect, minWidth: minWidth, marked: marked)
    }

    /// Closes the open menu, if any, choosing nothing.
    static func close() { current?.finish(nil) }

    private init(done: @escaping (NSMenuItem?) -> Void, appearance: NSAppearance) {
        self.done = done
        self.appearance = appearance
    }

    private func start(_ menu: NSMenu, under rect: NSRect, minWidth: CGFloat, marked: NSMenuItem?) {
        let panel = makePanel(menu, minWidth: minWidth, marked: marked)
        let screen = NSScreen.screens.first { $0.frame.intersects(rect) }?.visibleFrame ?? NSScreen.main?.visibleFrame ?? rect
        let below = rect.minY - 2 - screen.minY, above = screen.maxY - rect.maxY - 2
        let fitsBelow = panel.frame.height <= below || below >= above
        panel.limit(height: fitsBelow ? below : above)
        var origin = NSPoint(x: rect.minX, y: fitsBelow ? rect.minY - 2 - panel.frame.height : rect.maxY + 2)
        origin.x = min(max(origin.x, screen.minX), screen.maxX - panel.frame.width)
        panel.setFrameOrigin(origin)
        show(panel)
        panel.list.highlight(panel.list.index(of: marked) ?? panel.list.firstSelectable(from: 0, step: 1))

        monitors.append(NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self else { return event }
            if self.levels.contains(where: { $0 === event.window }) { return event }
            self.finish(nil)
            return nil // the click that closes a menu does nothing else, as with the system's
        } as Any)
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            self?.finish(nil)
        } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.key(event) ? nil : event
        } as Any)
        resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                                                queue: .main) { [weak self] _ in self?.finish(nil) }
    }

    private func makePanel(_ menu: NSMenu, minWidth: CGFloat, marked: NSMenuItem?) -> MenuPanel {
        menu.delegate?.menuNeedsUpdate?(menu) // the QMK sections fill themselves when first opened
        let list = MenuList(items: menu.items.filter { !$0.isHidden }, marked: marked)
        list.owner = self
        list.level = levels.count
        return MenuPanel(list: list, minWidth: minWidth, appearance: appearance)
    }

    private func show(_ panel: MenuPanel) {
        levels.append(panel)
        panel.orderFront(nil)
    }

    fileprivate func finish(_ item: NSMenuItem?) {
        guard PixelMenu.current === self else { return }
        PixelMenu.current = nil
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        resignObserver.map(NotificationCenter.default.removeObserver)
        levels.forEach { $0.orderOut(nil) }
        levels = []
        done(item)
    }

    /// Closes the submenus below a level.
    fileprivate func closeLevels(after level: Int) {
        while levels.count > level + 1 { levels.removeLast().orderOut(nil) }
    }

    /// Opens the highlighted item's submenu beside it, unless it's open already.
    fileprivate func openSubmenu(level: Int, row: Int, highlightFirst: Bool) {
        guard level < levels.count else { return }
        let parent = levels[level]
        guard let submenu = parent.list.items[row].submenu else { return }
        if levels.count > level + 1, levels[level + 1].list.menuItem === parent.list.items[row] {
            if highlightFirst { levels[level + 1].list.highlight(levels[level + 1].list.firstSelectable(from: 0, step: 1)) }
            return
        }
        closeLevels(after: level)
        let panel = makePanel(submenu, minWidth: 0, marked: nil)
        panel.list.menuItem = parent.list.items[row]
        let rowRect = parent.list.window.map { $0.convertToScreen(parent.list.convert(parent.list.rect(of: row), to: nil)) } ?? .zero
        let screen = parent.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? rowRect
        panel.limit(height: screen.height)
        var x = parent.frame.maxX - 4
        if x + panel.frame.width > screen.maxX { x = parent.frame.minX - panel.frame.width + 4 }
        var y = rowRect.maxY + 2 + PixelMenu.padding - panel.frame.height
        y = min(max(y, screen.minY), screen.maxY - panel.frame.height)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        show(panel)
        if highlightFirst { panel.list.highlight(panel.list.firstSelectable(from: 0, step: 1)) }
    }

    /// An item clicked or chosen with the keyboard: a submenu opens, anything else is the choice.
    fileprivate func choose(level: Int, row: Int) {
        guard level < levels.count else { return }
        let item = levels[level].list.items[row]
        guard item.isEnabled, !item.isSeparatorItem else { return }
        if item.submenu != nil {
            openSubmenu(level: level, row: row, highlightFirst: true)
        } else {
            finish(item)
        }
    }

    private func key(_ event: NSEvent) -> Bool {
        if !event.modifierFlags.intersection([.command, .control]).isEmpty {
            finish(nil) // a shortcut closes the menu and goes on to the window
            return false
        }
        guard let panel = levels.last else { return false }
        let list = panel.list, level = levels.count - 1
        switch event.keyCode {
        case 126: list.highlight(list.firstSelectable(from: (list.highlighted ?? list.items.count) - 1, step: -1) ?? list.highlighted)
        case 125: list.highlight(list.firstSelectable(from: (list.highlighted ?? -1) + 1, step: 1) ?? list.highlighted)
        case 124: if let row = list.highlighted, list.items[row].submenu != nil { openSubmenu(level: level, row: row, highlightFirst: true) }
        case 123: if level > 0 { closeLevels(after: level - 1) }
        case 36, 76, 49: if let row = list.highlighted { choose(level: level, row: row) }
        case 53: if level > 0 { closeLevels(after: level - 1) } else { finish(nil) }
        default:
            guard let chars = event.charactersIgnoringModifiers, !chars.isEmpty, chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else { return true }
            typed = Date().timeIntervalSince(typedAt) < 1 ? typed + chars : chars
            typedAt = Date()
            if let row = list.items.indices.first(where: { list.isSelectable($0) && list.items[$0].title.lowercased().hasPrefix(typed.lowercased()) }) {
                list.highlight(row)
            }
        }
        return true
    }

    /// A title in the control font, cut short with … if it doesn't fit.
    static func drawTitle(_ title: String, in rect: NSRect, colour: NSColor) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        (title as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                 attributes: [.font: Theme.control, .foregroundColor: colour, .paragraphStyle: style])
    }
}

/// One level of a PixelMenu: the list in a scroll view, in a 2 pt border with a hard 4 pt shadow.
private final class MenuPanel: NSPanel {
    let list: MenuList
    private let scroll = NSScrollView()

    init(list: MenuList, minWidth: CGFloat, appearance: NSAppearance) {
        self.list = list
        let width = max(list.frame.width, minWidth - 4)
        list.setFrameSize(NSSize(width: width, height: list.frame.height))
        super.init(contentRect: NSRect(x: 0, y: 0, width: width + 8, height: list.frame.height + 8),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.appearance = appearance
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        let frameView = MenuFrame()
        scroll.documentView = list
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        frameView.addSubview(scroll)
        contentView = frameView
        layoutScroll()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Shortens the panel to fit a height on screen; the list scrolls.
    func limit(height: CGFloat) {
        let h = min(list.frame.height, max(PixelMenu.rowHeight * 3, min(height, PixelMenu.maxHeight) - 8))
        setContentSize(NSSize(width: frame.width, height: h + 8))
        layoutScroll()
    }

    private func layoutScroll() {
        guard let content = contentView else { return }
        // flipped: the border's inside, less the shadow along the right and bottom
        scroll.frame = NSRect(x: 2, y: 2, width: content.bounds.width - 8, height: content.bounds.height - 8)
        list.scroll(.zero)
    }
}

private final class MenuFrame: NSView {
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let box = NSRect(x: 0, y: 0, width: bounds.width - 4, height: bounds.height - 4)
        Theme.line.setFill()
        box.offsetBy(dx: 4, dy: 4).fill()
        Theme.panelBackground.setFill()
        box.fill()
        Theme.text.setFill()
        box.frame(withWidth: 2)
    }
}

/// A level's items, drawn as rows: separators as lines, disabled items (the menu's headings) dimmed, a colour name with
/// its swatch, the popup's current choice marked ◀ and a submenu ▶.
private final class MenuList: NSView, NSViewToolTipOwner {
    let items: [NSMenuItem]
    let marked: NSMenuItem?
    weak var owner: PixelMenu?
    var level = 0
    weak var menuItem: NSMenuItem? // the item this level is the submenu of
    private(set) var highlighted: Int?
    private var tops: [CGFloat] = []
    private let hasColours: Bool

    init(items: [NSMenuItem], marked: NSMenuItem?) {
        self.items = items
        self.marked = marked
        hasColours = items.contains { Theme.qmkColour($0.title) != nil }
        var y = PixelMenu.padding
        for item in items {
            tops.append(y)
            y += item.isSeparatorItem ? PixelMenu.separatorHeight : PixelMenu.rowHeight
        }
        let font = Theme.control
        let widest = items.map { item -> CGFloat in
            item.isSeparatorItem ? 0 : (item.title as NSString).size(withAttributes: [.font: font]).width + CGFloat(item.indentationLevel) * 12
        }.max() ?? 80
        let width = min(PixelMenu.maxWidth, max(80, ceil(widest) + 8 + (hasColours ? PixelMenu.swatchSpace : 0) + 28))
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: y + PixelMenu.padding))
        for (i, item) in items.enumerated() where item.toolTip != nil {
            addToolTip(rect(of: i), owner: self, userData: nil)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func rect(of row: Int) -> NSRect {
        NSRect(x: 0, y: tops[row], width: bounds.width, height: items[row].isSeparatorItem ? PixelMenu.separatorHeight : PixelMenu.rowHeight)
    }

    func index(of item: NSMenuItem?) -> Int? { item.flatMap { item in items.firstIndex { $0 === item } } }

    func isSelectable(_ row: Int) -> Bool { items.indices.contains(row) && items[row].isEnabled && !items[row].isSeparatorItem }

    func firstSelectable(from row: Int, step: Int) -> Int? {
        var i = row
        while items.indices.contains(i) {
            if isSelectable(i) { return i }
            i += step
        }
        return nil
    }

    func highlight(_ row: Int?) {
        guard row != highlighted else { return }
        highlighted = row
        needsDisplay = true
        if let row { scrollToVisible(rect(of: row)) }
    }

    private func row(at point: NSPoint) -> Int? {
        items.indices.first { rect(of: $0).contains(point) }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        row(at: point).flatMap { items[$0].toolTip } ?? ""
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let row = row(at: point), isSelectable(row) else { return }
        highlight(row)
        if items[row].submenu != nil {
            owner?.openSubmenu(level: level, row: row, highlightFirst: false)
        } else {
            owner?.closeLevels(after: level)
        }
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard let row = row(at: convert(event.locationInWindow, from: nil)) else { return }
        owner?.choose(level: level, row: row)
    }

    override func draw(_ dirtyRect: NSRect) {
        for (i, item) in items.enumerated() {
            let r = rect(of: i)
            guard r.intersects(dirtyRect) else { continue }
            if item.isSeparatorItem {
                Theme.line.setFill()
                NSRect(x: 6, y: r.midY - 1, width: r.width - 12, height: 2).fill()
                continue
            }
            let lit = i == highlighted && isSelectable(i)
            if lit {
                Theme.selection.setFill()
                r.fill()
            }
            let colour = lit ? Theme.onSelection : item.isEnabled ? Theme.text : Theme.secondaryText
            var x = 8 + CGFloat(item.indentationLevel) * 12
            if let swatch = Theme.qmkColour(item.title) {
                let s = NSRect(x: x, y: r.midY - 5, width: 10, height: 10)
                swatch.setFill()
                s.fill()
                colour.setFill()
                s.frame(withWidth: 1)
            }
            if hasColours { x += PixelMenu.swatchSpace }
            let font = Theme.control
            let lineHeight = ceil(font.ascender - font.descender)
            PixelMenu.drawTitle(item.title, in: NSRect(x: x, y: r.midY - lineHeight / 2, width: r.width - x - 24, height: lineHeight),
                                colour: colour)
            let mark = item.submenu != nil ? "▶" : item === marked ? "◀" : nil
            if let mark {
                PixelMenu.drawTitle(mark, in: NSRect(x: r.width - 20, y: r.midY - lineHeight / 2, width: 16, height: lineHeight), colour: colour)
            }
        }
    }
}
