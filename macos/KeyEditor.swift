import AppKit

// The popover a board part opens, one design for a base layer's part and an app profile's slot (issue 44, option B of
// the mockups): the part as a keycap with its name and what it does, the cell being edited when it has more than one
// (an encoder's two turns), a search box with the list of what it can do under it, narrowed as you type, Record and
// Transparent beside it, and its led as a row of colour blocks (no names: the named colours are the default blocks, and
// + adds one of your own, kept for every led after; improvements.md, 2026-12-18). The base layer (LayerEditController) and the app profile
// (ProfileForm) each say what's there and take the changes, through KeyEditorSource; the editor holds no data of its own.

/// A led colour as a swatch shows it.
enum SwatchLook {
    case transparent // the layer below's, or the keyboard's own
    case off
    case base // the keyboard's base effect (___b___)
    case colour(NSColor)
}

/// A colour a led can be set to.
struct LedSwatch {
    let id: String // what KeyEditorSource.editorSetLed gets back
    let title: String // shown when it's chosen: Transparent, Off ... or the colour's hex code
    let tip: String
    let look: SwatchLook
    var palette: [Int]? = nil // the custom palette's [h, s] it came from, which a right-click removes
}

/// One keycode cell: a key's, or one of an encoder's turns.
struct KeyEditorCell {
    let title: String // the cell's own segment, "⟲ Turn"; unused with one cell
    let shown: String // what it does, in words
    let keycode: String? // nil: transparent
    let transparentTip: String // what Transparent gives it: "the layer below's key"
}

/// One led cell: a key's, or one of an encoder's three.
struct KeyEditorLed {
    let title: String // its segment, "Still"; unused with one
    let selected: String // the chosen swatch's id
    let shown: String // the chosen colour's name
}

struct KeycapLook {
    let label: String
    let transparent: Bool
    let led: NSColor?
}

struct KeyEditorHeader {
    var title: String
    var lines: [String] = [] // under what it does: where it is, what it does without a profile
    var warnings: [String] = []
    var keycap: KeycapLook? // a part with one cell
    var factory: String? // what the template has, when the part differs from it (a base layer's)
    var canReset = false // Reset has something to undo: the part differs from the template, or a profile's slot sets something
    var accessory: NSView? // a ring's name on the board
}

protocol KeyEditorSource: AnyObject {
    func editorHeader() -> KeyEditorHeader
    func editorCells() -> [KeyEditorCell]
    func editorLeds() -> [KeyEditorLed]
    /// The colours a led can take, each look once: the defaults, then the custom palette (CustomLedColours) and the
    /// led's own colour if it's neither.
    func editorSwatches(led: Int) -> [LedSwatch]
    func editorCandidates(cell: Int) -> [KeycodeCandidate]
    func editorCheck(_ text: String, cell: Int) -> String?
    func editorSet(_ keycode: String?, cell: Int)
    func editorRecorded(_ keystroke: Keystroke, cell: Int)
    func editorSetLed(_ id: String, led: Int)
    func editorLedStart(led: Int) -> (hue: Int, sat: Int)
    func editorSetLedCustom(hue: Int, sat: Int, led: Int)
    /// Reset: the part as if it had never been changed, the template's on a base layer, empty on a profile's slot.
    func editorReset()
    /// A led's animation (KeyEditorAnimation.swift): nil where the led can't animate, which hides the section; the
    /// default, for an app profile's slot until R3.
    func editorAnim(led: Int) -> KeyEditorAnim?
    func editorSetAnim(preset: String?, tuning: [String: Any], led: Int)
    /// An encoder's turn style (KeyEditorAnim.turn).
    func editorSetTurn(_ turn: String)
    /// A cell's haptic (Haptics.swift): nil where it has none, which hides the section; the default, for an app
    /// profile's slot until T3.
    func editorHaptic(cell: Int) -> KeyEditorHaptic?
    func editorSetHaptic(_ haptic: HapticCell, cell: Int)
}

final class KeyEditor: NSObject, NSPopoverDelegate {
    weak var source: KeyEditorSource?
    var onClose: () -> Void = {}
    private(set) var isRecording = false

    private var popover: NSPopover?
    private let stack = NSStackView()
    private let keycap = KeycapView()
    private let titleField = NSTextField(labelWithString: "")
    private let shownField = NSTextField(wrappingLabelWithString: "")
    private let linesField = NSTextField(wrappingLabelWithString: "")
    private let warningsField = NSTextField(wrappingLabelWithString: "")
    private let factoryField = NSTextField(wrappingLabelWithString: "")
    private lazy var resetButton = ThemedButton(title: "Reset", target: self, action: #selector(resetPressed))
    private let cellControl = ThemedSegmentedControl()
    private let search = KeycodeEntry()
    private lazy var recordButton = iconButton(KeyEditor.recordImage, "R", #selector(recordPressed))
    private lazy var transparentButton = iconButton(KeyEditor.transparentImage, "T", #selector(transparentPressed))
    private let ledTitle = NSTextField(labelWithString: "")
    private let ledControl = ThemedSegmentedControl()
    private let swatches = SwatchGrid()
    private let accessoryHolder = NSStackView()
    private let animation = AnimationControls()
    private let haptic = HapticControls()
    private var built = false
    private var cell = 0, led = 0
    private var keyMonitor: Any?
    private var heldModifier: Int?
    private var colourPopover: NSPopover?
    private var themeObserver: NSObjectProtocol?

    private var width: CGFloat { Theme.isPixel ? 500 : 440 }

    deinit {
        stopRecording()
        themeObserver.map(NotificationCenter.default.removeObserver)
    }

    /// Opens the editor by a part, in a popover of its own: one closing after this was asked for (the last part's) is
    /// then no longer the editor's, and its close doesn't count.
    func show(relativeTo rect: NSRect, of view: NSView) {
        build()
        stopRecording()
        colourPopover?.close()
        cell = 0
        led = 0
        search.clear()
        reload()
        let controller = NSViewController()
        controller.view = ThemedBackground(stack)
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = controller
        p.delegate = self
        popover = p
        p.show(relativeTo: rect, of: view, preferredEdge: .maxY)
        // a part with only leds (the wing panel) has no search
        if !search.view.isHidden { controller.view.window?.makeFirstResponder(search.field) }
    }

    func close() { popover?.close() }

    func popoverDidClose(_ notification: Notification) {
        guard let p = notification.object as? NSPopover, p === popover else { return }
        popover = nil
        stopRecording()
        colourPopover?.close()
        onClose()
    }

    // MARK: building

    private func build() {
        guard !built else { return }
        built = true
        titleField.font = Theme.heading
        for f in [shownField, linesField, warningsField, factoryField] { f.font = Theme.label }
        shownField.textColor = Theme.text
        linesField.textColor = Theme.secondaryText
        factoryField.textColor = Theme.secondaryText
        warningsField.textColor = Theme.problem
        let words = NSStackView(views: [titleField, shownField, linesField, factoryField])
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 3
        resetButton.danger = .fill
        resetButton.toolTip = "Everything here as it was before you changed it: its keycode, leds, animation and haptic"
        let header = NSStackView(views: [keycap, words, NSView(), resetButton])
        header.alignment = .top
        header.spacing = 12
        header.setHuggingPriority(.defaultLow, for: .horizontal)
        headerRow = header
        cellControl.target = self
        cellControl.action = #selector(cellChosen)
        cellControl.segmentDistribution = .fillEqually
        recordButton.toolTip = "Record: press a shortcut on any keyboard; Esc cancels"
        search.accessories = [recordButton, transparentButton]
        search.done = { [weak self] text in
            guard let self else { return }
            self.source?.editorSet(text, cell: self.cell)
            self.search.clear()
            self.reload()
        }
        ledTitle.font = Theme.label
        ledControl.target = self
        ledControl.action = #selector(ledChosen)
        ledControl.segmentDistribution = .fillEqually
        swatches.onPick = { [weak self] id in
            guard let self else { return }
            self.source?.editorSetLed(id, led: self.led)
            self.reload()
        }
        swatches.onCustom = { [weak self] anchor in self?.customColour(anchor) }
        animation.onChange = { [weak self] preset, tuning in
            guard let self else { return }
            self.source?.editorSetAnim(preset: preset, tuning: tuning, led: self.led)
            self.reload()
        }
        haptic.onChange = { [weak self] value in
            guard let self else { return }
            self.source?.editorSetHaptic(value, cell: self.cell)
            self.reload()
        }
        animation.onTurn = { [weak self] turn in
            self?.source?.editorSetTurn(turn)
            self?.reload()
        }
        swatches.onRemove = { [weak self] swatch in
            guard let self, let source = self.source, let hs = swatch.palette else { return }
            // a led of this part that has it goes back to transparent, so the block goes now, not at the next pick; which
            // ones is asked before the removal, while the block is still the one they ring (a profile's own colour has
            // another id once the palette's block is gone)
            let using = source.editorLeds().enumerated().filter { $0.element.selected == swatch.id }.map(\.offset)
            CustomLedColours.remove(hs)
            for i in using {
                if let transparent = source.editorSwatches(led: i).first(where: { if case .transparent = $0.look { true } else { false } }) {
                    source.editorSetLed(transparent.id, led: i)
                }
            }
            self.reload()
        }
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        for v in [header, warningsField, cellControl, search.view, haptic.view, ledTitle, ledControl, swatches, animation.view, accessoryHolder] as [NSView] {
            stack.addArrangedSubview(v)
        }
        stack.setCustomSpacing(14, after: search.view)
        stack.setCustomSpacing(6, after: ledTitle)
        widthConstraints()
        themeObserver = NotificationCenter.default.addObserver(forName: Theme.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.restyle()
        }
    }

    private var widths: [NSLayoutConstraint] = []
    private var headerRow = NSView()

    /// The content's width, which the look decides (the pixel font is wider).
    private func widthConstraints() {
        NSLayoutConstraint.deactivate(widths)
        let w = width
        // the stack's own width, and the wide rows across it inside its margins
        widths = [stack.widthAnchor.constraint(equalToConstant: w + 32)]
            + [headerRow, cellControl, search.view, ledControl, swatches].map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32) }
        for f in [shownField, linesField, warningsField] { f.preferredMaxLayoutWidth = w - 150 }
        warningsField.preferredMaxLayoutWidth = w
        factoryField.preferredMaxLayoutWidth = w - 150
        swatches.width = w
        NSLayoutConstraint.activate(widths)
    }

    private func restyle() {
        titleField.font = Theme.heading
        for f in [shownField, linesField, warningsField, factoryField, ledTitle] { f.font = Theme.label }
        animation.restyle()
        haptic.restyle()
        shownField.textColor = Theme.text
        linesField.textColor = Theme.secondaryText
        factoryField.textColor = Theme.secondaryText
        widthConstraints()
        reload()
    }

    private func iconButton(_ image: NSImage, _ pixel: String, _ action: Selector) -> ThemedButton {
        let b = ThemedButton(title: "", target: self, action: action)
        b.image = image
        b.imagePosition = .imageOnly
        b.setButtonType(.pushOnPushOff)
        b.widthAnchor.constraint(greaterThanOrEqualToConstant: 30).isActive = true
        return b
    }

    // MARK: showing the source

    /// Shows what the source has now, keeping the search's text and the cell and led being edited.
    func reload() {
        guard built, let source else { return }
        let header = source.editorHeader()
        let cells = source.editorCells()
        let leds = source.editorLeds()
        cell = min(cell, max(0, cells.count - 1))
        led = min(led, max(0, leds.count - 1))

        titleField.stringValue = header.title
        resetButton.isEnabled = header.canReset
        keycap.look = header.keycap
        keycap.isHidden = header.keycap == nil
        shownField.stringValue = cells.count == 1 ? cells[0].shown : ""
        shownField.isHidden = cells.count != 1
        linesField.stringValue = header.lines.joined(separator: "\n")
        linesField.isHidden = header.lines.isEmpty
        factoryField.stringValue = header.factory.map { "Default: \($0)" } ?? ""
        factoryField.isHidden = header.factory == nil
        warningsField.stringValue = header.warnings.joined(separator: "\n")
        warningsField.isHidden = header.warnings.isEmpty
        accessoryHolder.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if let accessory = header.accessory { accessoryHolder.addArrangedSubview(accessory) }
        accessoryHolder.isHidden = header.accessory == nil

        cellControl.isHidden = cells.count < 2
        if cells.count > 1 {
            cellControl.segmentCount = cells.count
            for (i, c) in cells.enumerated() {
                cellControl.setLabel(Self.short("\(c.title): \(c.keycode == nil ? "Transparent" : c.shown)", 30), forSegment: i)
                cellControl.setToolTip("\(c.title): \(c.shown)", forSegment: i)
            }
            cellControl.selectedSegment = cell
        }
        if let c = cells.indices.contains(cell) ? cells[cell] : nil {
            search.candidates = source.editorCandidates(cell: cell)
            search.current = c.keycode
            let index = cell
            search.check = { [weak source] text in source?.editorCheck(text, cell: index) }
            transparentButton.isEnabled = c.keycode != nil
            transparentButton.toolTip = "Transparent: \(c.transparentTip)"
            search.placeholder = isRecording ? "Press the keys on any keyboard; Esc cancels"
                : cells.count > 1 ? "Search what \(c.title.lowercased()) does" : "Search keycodes, keys, menu items"
        }
        recordButton.state = isRecording ? .on : .off
        search.view.isHidden = cells.isEmpty
        search.refresh()
        haptic.show(cells.isEmpty ? nil : source.editorHaptic(cell: cell))

        let hasLeds = !leds.isEmpty
        ledTitle.isHidden = !hasLeds
        ledControl.isHidden = leds.count < 2
        swatches.isHidden = !hasLeds
        animation.show(hasLeds ? source.editorAnim(led: min(led, leds.count - 1)) : nil)
        guard hasLeds else { return }
        let l = leds[led]
        ledTitle.stringValue = leds.count == 1 ? "LED · \(l.shown)" : "LEDs · \(l.title): \(l.shown)"
        if leds.count > 1 {
            ledControl.segmentCount = leds.count
            for (i, x) in leds.enumerated() { ledControl.setLabel(x.title, forSegment: i) }
            ledControl.selectedSegment = led
        }
        swatches.set(source.editorSwatches(led: led), selected: l.selected)
    }

    static func short(_ text: String, _ n: Int) -> String { text.count > n ? text.prefix(n - 1) + "…" : text }

    @objc private func cellChosen() {
        cell = cellControl.selectedSegment
        stopRecording()
        search.clear()
        reload()
        popover?.contentViewController?.view.window?.makeFirstResponder(search.field)
    }

    @objc private func ledChosen() {
        led = ledControl.selectedSegment
        reload()
    }

    @objc private func resetPressed() {
        stopRecording()
        source?.editorReset()
        reload()
    }

    /// The editor's content as the popover shows it, for render-board.
    func content() -> NSView {
        build()
        cell = 0
        led = 0
        search.clear()
        reload()
        return ThemedBackground(stack)
    }

    @objc private func transparentPressed() {
        source?.editorSet(nil, cell: cell)
        search.clear()
        reload()
    }

    private func customColour(_ anchor: NSView) {
        guard let source else { return }
        let start = source.editorLedStart(led: led)
        colourPopover?.close()
        let picker = ColourPicker(hue: start.hue, sat: start.sat)
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = picker
        picker.popover = p
        let index = led
        picker.done = { [weak self] h, s in
            CustomLedColours.add(hue: h, sat: s)
            self?.source?.editorSetLedCustom(hue: h, sat: s, led: index)
            self?.reload()
        }
        colourPopover = p
        p.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    // MARK: record

    @objc private func recordPressed() {
        if isRecording {
            stopRecording()
            return reload()
        }
        isRecording = true
        reload()
        let index = cell
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, self.isRecording else { return event }
            if event.type == .flagsChanged {
                // a modifier let go with nothing pressed while it was down is recorded on its own (Hold ⌘)
                let code = Int(event.keyCode)
                if modifierIsDown(virtualKey: code, flags: event.modifierFlags) {
                    self.heldModifier = code
                } else if self.heldModifier == code, let k = modifierKeystroke(virtualKey: code) {
                    self.finishRecording(k, cell: index)
                }
                return nil
            }
            self.heldModifier = nil
            let mods = Modifiers(event.modifierFlags)
            if event.keyCode == 53 && mods.isEmpty { // Esc
                self.stopRecording()
                self.reload()
                return nil
            }
            if let k = keystroke(virtualKey: Int(event.keyCode), modifiers: mods) { self.finishRecording(k, cell: index) }
            return nil
        }
    }

    private func finishRecording(_ k: Keystroke, cell index: Int) {
        stopRecording()
        source?.editorRecorded(k, cell: index)
        reload()
    }

    func stopRecording() {
        if let monitor = keyMonitor { NSEvent.removeMonitor(monitor) }
        keyMonitor = nil
        heldModifier = nil
        isRecording = false
    }

    // MARK: icons

    /// Record: a ring with a red dot.
    static let recordImage = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { r in
        NSColor.labelColor.setStroke()
        let ring = NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1))
        ring.lineWidth = 1.2
        ring.stroke()
        NSColor.systemRed.setFill()
        NSBezierPath(ovalIn: r.insetBy(dx: 3.8, dy: 3.8)).fill()
        return true
    }

    /// Transparent: a keycap's outline, dotted.
    static let transparentImage: NSImage = {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { r in
            let cap = NSBezierPath(roundedRect: r.insetBy(dx: 1.5, dy: 1.5), xRadius: 3, yRadius: 3)
            cap.lineWidth = 1.2
            cap.setLineDash([2.4, 1.8], count: 2, phase: 0)
            NSColor.black.setStroke()
            cap.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }()
}

// MARK: - the keycap

/// The part as a keycap: its label, its led as a bar along the top, dotted and faint when it's transparent.
final class KeycapView: NSView {
    var look: KeycapLook? { didSet { needsDisplay = true } }
    override var intrinsicContentSize: NSSize { NSSize(width: 56, height: 56) }

    override func draw(_ dirtyRect: NSRect) {
        guard let look else { return }
        let pixel = Theme.isPixel
        let box = bounds.insetBy(dx: 1, dy: 1)
        let cap = NSBezierPath(roundedRect: box, xRadius: pixel ? 0 : 8, yRadius: pixel ? 0 : 8)
        let fill = pixel ? Theme.panelBackground : NSColor(white: look.transparent ? 0.28 : 0.17, alpha: 1)
        fill.setFill()
        cap.fill()
        if look.transparent || pixel {
            cap.lineWidth = pixel ? 2 : 1.5
            if look.transparent { cap.setLineDash([3, 2.5], count: 2, phase: 0) }
            (pixel ? Theme.text : NSColor(white: 0.62, alpha: 1)).setStroke()
            cap.stroke()
        }
        if let led = look.led {
            led.setFill()
            let bar = NSRect(x: box.minX + 7, y: box.maxY - 10, width: box.width - 14, height: 4)
            NSBezierPath(roundedRect: bar, xRadius: pixel ? 0 : 2, yRadius: pixel ? 0 : 2).fill()
        }
        let ink: NSColor = pixel ? (look.transparent ? Theme.faintText : Theme.text) : look.transparent ? NSColor(white: 0.75, alpha: 1) : .white
        let font = Theme.isPixel ? Theme.label : NSFont.systemFont(ofSize: 12, weight: .medium)
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        let text = NSAttributedString(string: look.label, attributes: [.font: font, .foregroundColor: ink, .paragraphStyle: style])
        let h = text.size().height
        text.draw(in: NSRect(x: box.minX + 3, y: box.midY - h / 2 - 2, width: box.width - 6, height: h))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

// MARK: - the swatches

/// The colours picked with +, as QMK's hue and saturation, newest first: blocks after the defaults in every key editor,
/// a base layer's and an app profile's, kept in the app's defaults until removed (a block's right-click).
enum CustomLedColours {
    private static let key = "customLedColours"

    static var all: [[Int]] {
        (UserDefaults.standard.array(forKey: key) as? [[Int]] ?? []).filter { $0.count == 2 && $0.allSatisfy((0...255).contains) }
    }

    static func add(hue: Int, sat: Int) {
        let list = [[hue, sat]] + all.filter { $0 != [hue, sat] }
        UserDefaults.standard.set(list, forKey: key)
    }

    static func remove(_ hs: [Int]) {
        UserDefaults.standard.set(all.filter { $0 != hs }, forKey: key)
    }
}

/// A led's colours as rows of swatches (wrapping), the chosen one ringed, then + for a colour of its own, then empty
/// blocks (each also a +) to fill four rows at least.
final class SwatchGrid: NSView {
    var onPick: (String) -> Void = { _ in }
    var onCustom: (NSView) -> Void = { _ in }
    var onRemove: (LedSwatch) -> Void = { _ in }
    private static let minRows = 4
    private var swatchCount = 0
    var width: CGFloat = 440 { didSet { layoutSwatches() } }
    private var buttons: [SwatchButton] = []
    private static let size: CGFloat = 24, gap: CGFloat = 6
    override var isFlipped: Bool { true }

    func set(_ swatches: [LedSwatch], selected: String) {
        buttons.forEach { $0.removeFromSuperview() }
        buttons = swatches.map { s in
            let b = SwatchButton(look: s.look)
            b.toolTip = s.title == s.tip ? s.title : "\(s.title): \(s.tip)"
            b.setAccessibilityLabel(s.title)
            b.isChosen = s.id == selected
            b.onPress = { [weak self] in self?.onPick(s.id) }
            if s.palette != nil {
                let menu = NSMenu()
                let item = NSMenuItem(title: "Remove from Palette", action: #selector(SwatchButton.removePressed), keyEquivalent: "")
                item.target = b
                menu.addItem(item)
                b.menu = menu
                b.onRemove = { [weak self] in self?.onRemove(s) }
                b.toolTip = (b.toolTip ?? "") + " (right-click to remove)"
            }
            return b
        }
        swatchCount = buttons.count
        buttons.append(customButton(empty: false))
        buttons.forEach(addSubview)
        layoutSwatches()
    }

    private func customButton(empty: Bool) -> SwatchButton {
        let b = SwatchButton(look: nil, empty: empty)
        b.toolTip = "Custom…: any colour, on a wheel or as a hex code"
        b.setAccessibilityLabel("Custom colour")
        b.onPress = { [weak self, weak b] in
            guard let self, let b else { return }
            self.onCustom(b)
        }
        return b
    }

    private var perRow: Int { max(1, Int((width + Self.gap) / (Self.size + Self.gap))) }

    private func layoutSwatches() {
        // the swatches and + first, then empty blocks to the end of the last row, four rows at least
        let filled = swatchCount + 1
        let rows = max(Self.minRows, (filled + perRow - 1) / perRow)
        let empties = buttons.dropFirst(filled)
        if empties.count != rows * perRow - filled {
            empties.forEach { $0.removeFromSuperview() }
            buttons.removeLast(empties.count)
            for _ in 0..<(rows * perRow - filled) {
                let b = customButton(empty: true)
                buttons.append(b)
                addSubview(b)
            }
        }
        let step = Self.size + Self.gap
        for (i, b) in buttons.enumerated() {
            b.frame = NSRect(x: CGFloat(i % perRow) * step + 3, y: CGFloat(i / perRow) * step + 3, width: Self.size, height: Self.size)
        }
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: NSSize {
        let rows = max(1, (buttons.count + perRow - 1) / perRow)
        return NSSize(width: width, height: CGFloat(rows) * (Self.size + Self.gap) + 2)
    }

}

final class SwatchButton: NSButton {
    let look: SwatchLook? // nil: the + for a custom colour
    let empty: Bool // with no look: an empty block, a + without its cross
    var isChosen = false { didSet { needsDisplay = true } }
    var onPress: () -> Void = {}
    var onRemove: () -> Void = {}

    init(look: SwatchLook?, empty: Bool = false) {
        self.look = look
        self.empty = empty
        super.init(frame: .zero)
        isBordered = false
        title = ""
        target = self
        action = #selector(pressed)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func pressed() { onPress() }

    @objc func removePressed() { onRemove() }

    static func paint(_ look: SwatchLook, in r: NSRect, pixel: Bool) {
        let shape = NSBezierPath(roundedRect: r, xRadius: pixel ? 0 : 4, yRadius: pixel ? 0 : 4)
        switch look {
        case .transparent:
            Theme.panelBackground.setFill()
            shape.fill()
            shape.lineWidth = 1.5
            shape.setLineDash([2.5, 2], count: 2, phase: 0)
            Theme.secondaryText.setStroke()
            shape.stroke()
            return
        case .off:
            NSColor.black.setFill()
            shape.fill()
        case .base:
            // the base effect: three stripes of the keyboard's rainbow
            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            for (i, c) in [NSColor.systemRed, .systemGreen, .systemBlue].enumerated() {
                c.setFill()
                NSRect(x: r.minX + CGFloat(i) * r.width / 3, y: r.minY, width: r.width / 3 + 0.5, height: r.height).fill()
            }
            NSGraphicsContext.restoreGraphicsState()
        case .colour(let c):
            c.setFill()
            shape.fill()
        }
        shape.lineWidth = 1
        NSColor.black.withAlphaComponent(0.35).setStroke()
        shape.stroke()
    }

    override func draw(_ dirtyRect: NSRect) {
        let pixel = Theme.isPixel
        let r = bounds.insetBy(dx: 3, dy: 3)
        if let look {
            Self.paint(look, in: r, pixel: pixel)
        } else {
            let shape = NSBezierPath(roundedRect: r, xRadius: pixel ? 0 : 4, yRadius: pixel ? 0 : 4)
            Theme.panelBackground.setFill()
            shape.fill()
            (empty ? Theme.line.withAlphaComponent(0.5) : Theme.line).setStroke()
            shape.stroke()
            if empty {
                if isHighlighted { drawRing(pixel) }
                return
            }
            let plus = NSBezierPath()
            plus.move(to: NSPoint(x: r.midX, y: r.minY + 5))
            plus.line(to: NSPoint(x: r.midX, y: r.maxY - 5))
            plus.move(to: NSPoint(x: r.minX + 5, y: r.midY))
            plus.line(to: NSPoint(x: r.maxX - 5, y: r.midY))
            plus.lineWidth = 1.5
            Theme.text.setStroke()
            plus.stroke()
        }
        if isChosen || isHighlighted { drawRing(pixel) }
    }

    private func drawRing(_ pixel: Bool) {
        let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: pixel ? 0 : 6, yRadius: pixel ? 0 : 6)
        ring.lineWidth = 2
        (isChosen ? Theme.accent : Theme.line).setStroke()
        ring.stroke()
    }
}

// MARK: - the keycode search

/// Something a part can do, as the search lists it: an app's menu shortcut, one of the keyboard's own keycodes, a
/// pedal's, a layer key or a QMK keycode, under its group's heading. A function (MO(layer)) fills the field instead, to
/// type its arguments.
struct KeycodeCandidate {
    let keycode: String
    let title: String // what's shown first: the menu item, or the keycode
    let detail: String // after it: the keystroke and menu, or the keycode's description
    var group: String = "" // its heading in the list

    /// A keycode function with arguments still to fill in, QMK's placeholders in lower case (`LT(layer, kc)`), not a
    /// whole keycode that has brackets (`LGUI(KC_T)`, `MO(_NAV)`).
    var needsArguments: Bool {
        guard let open = keycode.firstIndex(of: "(") else { return false }
        return keycode[open...].contains { $0.isLowercase }
    }

    /// How well it matches a search, lower first; nil when it doesn't. The keycode counts with or without its KC_.
    func rank(_ query: String) -> Int? {
        let k = keycode.lowercased(), bare = k.hasPrefix("kc_") ? String(k.dropFirst(3)) : k
        let t = title.lowercased(), d = detail.lowercased()
        func wordStarts(_ text: String) -> Bool {
            text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { $0.hasPrefix(query) }
        }
        if k == query || bare == query { return 0 }
        if k.hasPrefix(query) || bare.hasPrefix(query) { return 1 }
        if t != k && t.hasPrefix(query) { return 2 } // a menu item: "new t" finds New Tab
        if t != k && wordStarts(t) { return 2 } // "copy" finds Edit > Copy
        if k.contains(query) { return 3 }
        if wordStarts(d) { return 4 }
        if t.contains(query) || d.contains(query) { return 5 }
        return nil
    }
}

/// The search box and the list under it, always shown in the part's popover: typing narrows the list, best first,
/// under each group's heading; ↑ and ↓ move through it and Return picks; text that isn't in the list is checked as the
/// host would read it.
final class KeycodeEntry: NSViewController, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let field = NSTextField()
    let message = NSTextField(wrappingLabelWithString: "")
    var candidates: [KeycodeCandidate] = []
    var current: String? // the cell's keycode, marked in the list
    var check: ((String) -> String?)? // a problem with the text, or nil
    var done: ((String) -> Void)?
    var accessories: [NSView] = [] // after the field: Record, Transparent
    var placeholder = "" { didSet { field.placeholderString = placeholder } }
    var docs = ("QMK's keycode list", "https://docs.qmk.fm/keycodes") // the link under the list
    var onHighlight: ((String) -> Void)? // ↑ or ↓ moved onto a candidate (the haptic list plays it)
    private let table = NSTableView()
    private enum Line {
        case heading(String)
        case item(KeycodeCandidate)
    }
    private var lines: [Line] = []
    private static let rowHeight: CGFloat = 24, maxShown = 60, perGroup = 12

    override func loadView() {
        message.textColor = Theme.problem
        message.font = Theme.label
        field.font = Theme.field
        field.delegate = self
        field.target = self
        field.action = #selector(ok)
        let column = NSTableColumn(identifier: .init("keycode"))
        table.addTableColumn(column)
        table.headerView = nil
        table.floatsGroupRows = false // a heading floating at the top would cover the row under it
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = .zero
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.refusesFirstResponder = true // the field keeps the keys; ↑ and ↓ move the list from there
        table.backgroundColor = Theme.isPixel ? Theme.panelBackground : .controlBackgroundColor
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .lineBorder
        scroll.heightAnchor.constraint(equalToConstant: Self.rowHeight * 8 + 2).isActive = true
        let row = NSStackView(views: [field] + accessories)
        row.spacing = 6
        field.setContentHuggingPriority(.init(1), for: .horizontal)
        let link = ThemedButton(title: docs.0, target: self, action: #selector(openDocs))
        link.bezelStyle = .inline
        let foot = NSStackView(views: [message, link])
        foot.alignment = .firstBaseline
        message.setContentHuggingPriority(.init(1), for: .horizontal)
        message.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let stack = NSStackView(views: [row, scroll, foot])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        for v in [row, scroll, foot] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        view = stack
    }

    func clear() {
        _ = view
        field.stringValue = ""
        message.stringValue = ""
    }

    /// Lists again for the field's text (the candidates or the current keycode changed).
    func refresh() {
        _ = view
        table.backgroundColor = Theme.isPixel ? Theme.panelBackground : .controlBackgroundColor
        field.font = Theme.field
        message.font = Theme.label
        search()
    }

    /// Puts text in the field and lists what matches it; a function's placeholder arguments (MO(layer)) are selected,
    /// ready to type over.
    func fill(_ text: String) {
        field.stringValue = text
        search()
        guard let open = text.firstIndex(of: "("), text.hasSuffix(")") else { return }
        let start = text.distance(from: text.startIndex, to: open) + 1
        field.currentEditor()?.selectedRange = NSRange(location: start, length: text.count - start - 1)
    }

    /// Lists the candidates matching the field under their groups' headings: the groups in the order of their best
    /// match, best first in each, and the best selected, so Return takes it; with nothing typed, each group's first few
    /// in their own order and none selected.
    private func search() {
        let query = field.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        let found: [KeycodeCandidate]
        if query.isEmpty {
            var taken: [String: Int] = [:]
            found = candidates.filter { c in
                taken[c.group, default: 0] += 1
                return taken[c.group]! <= Self.perGroup
            }
        } else {
            found = candidates.enumerated()
                .compactMap { i, c in c.rank(query).map { (rank: $0, length: c.keycode.count, order: i, c: c) } }
                .sorted { ($0.rank, $0.length, $0.order) < ($1.rank, $1.length, $1.order) }
                .prefix(Self.maxShown).map(\.c)
        }
        var groups: [String] = []
        for c in found where !groups.contains(c.group) { groups.append(c.group) }
        lines = groups.flatMap { g -> [Line] in
            (g.isEmpty ? [] : [.heading(g)]) + found.filter { $0.group == g }.map { .item($0) }
        }
        table.reloadData()
        // typed text that's a keycode function of its own (MO(3)) is taken as typed
        let typedFunction = query.contains("(") && check?(field.stringValue) == nil
        if query.isEmpty || typedFunction {
            table.deselectAll(nil)
            table.scrollRowToVisible(0)
        } else if let first = lines.firstIndex(where: { if case .item = $0 { true } else { false } }) {
            table.selectRowIndexes([first], byExtendingSelection: false)
            table.scrollRowToVisible(max(0, first - 1))
        } else {
            table.deselectAll(nil)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        message.stringValue = ""
        search()
    }

    private func isItem(_ row: Int) -> Bool {
        guard row >= 0, row < lines.count, case .item = lines[row] else { return false }
        return true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let step: Int
        switch selector {
        case #selector(NSResponder.moveDown(_:)): step = 1
        case #selector(NSResponder.moveUp(_:)): step = -1
        default: return false
        }
        var row = table.selectedRow < 0 ? (step > 0 ? -1 : lines.count) : table.selectedRow
        repeat { row += step } while row >= 0 && row < lines.count && !isItem(row)
        guard isItem(row) else { return true }
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
        if case .item(let c) = lines[row] { onHighlight?(c.keycode) }
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { lines.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { !isItem(row) }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { isItem(row) }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { isItem(row) ? Self.rowHeight : 20 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let text: NSMutableAttributedString
        var tip: String?
        switch lines[row] {
        case .heading(let g):
            text = NSMutableAttributedString(string: g.uppercased(), attributes: [.font: Theme.sectionHeading, .foregroundColor: Theme.secondaryText])
        case .item(let c):
            let selected = tableView.selectedRow == row
            text = NSMutableAttributedString(string: c.title + (c.needsArguments ? "…" : ""), attributes: [
                .font: Theme.field, .foregroundColor: selected ? Theme.onSelection : Theme.text])
            let detail = (c.keycode == current ? "✓ now · " : "") + c.detail
            if !detail.isEmpty {
                text.append(NSAttributedString(string: "    " + detail, attributes: [
                    .font: Theme.label, .foregroundColor: selected ? Theme.onSelection : Theme.secondaryText]))
            }
            tip = c.title == c.keycode ? c.detail : "\(c.keycode)    \(c.detail)"
        }
        let label = NSTextField(labelWithAttributedString: text)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.cell?.usesSingleLineMode = true
        label.cell?.truncatesLastVisibleLine = true
        label.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        label.toolTip = tip
        let cell = NSTableCellView()
        cell.addSubview(label)
        label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { KeycodeRowView() }

    func tableViewSelectionDidChange(_ notification: Notification) {
        // the rows' text colours follow the selection
        table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<lines.count), columnIndexes: [0])
    }

    /// A click picks the row it's on, as Return would.
    @objc private func clicked() {
        guard isItem(table.clickedRow) else { return }
        pick(table.clickedRow)
    }

    @objc private func ok() {
        if isItem(table.selectedRow) { return pick(table.selectedRow) }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        if let problem = check?(text) {
            message.stringValue = problem
            return
        }
        done?(text)
    }

    private func pick(_ row: Int) {
        guard case .item(let c) = lines[row] else { return }
        if c.needsArguments && field.stringValue != c.keycode {
            fill(c.keycode) // its arguments are still to be typed
            return
        }
        if let problem = check?(c.keycode) {
            message.stringValue = problem
            return
        }
        done?(c.keycode)
    }

    @objc private func openDocs() {
        if let url = URL(string: docs.1) { NSWorkspace.shared.open(url) }
    }
}

/// The search's row: in an 8-bit look the selection is a block of the palette's selection colour.
final class KeycodeRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard Theme.isPixel else { return super.drawSelection(in: dirtyRect) }
        Theme.selection.setFill()
        bounds.fill()
    }

    override var isEmphasized: Bool {
        get { true } // the field has the focus, not the table, but the selection is what Return takes
        set {}
    }
}
