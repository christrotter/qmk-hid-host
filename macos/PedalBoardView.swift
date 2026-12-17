import AppKit

/// The arcpedals mk2, measured off the right foot's photo (its annotated top view, ui-change-proposal.md phase 2), in
/// that photo's pixels; the left foot is its mirror. Only the toe end is shown: the plate and rails go on down to the
/// heel, cut off at `bottom`.
enum PedalGeometry {
    /// The part of the photo shown, per foot.
    static let left: CGFloat = 130, right: CGFloat = 1040, top: CGFloat = 95, bottom: CGFloat = 905
    static let plate = NSRect(x: 335, y: 215, width: 480, height: 1230)
    /// The rails either side of the plate, the indicator posts on them.
    static let rails = [NSRect(x: 160, y: 120, width: 195, height: 1320), NSRect(x: 815, y: 120, width: 195, height: 1320)]
    static let posts = [NSRect(x: 205, y: 252, width: 100, height: 70), NSRect(x: 195, y: 715, width: 112, height: 78),
                        NSRect(x: 845, y: 252, width: 100, height: 66), NSRect(x: 855, y: 712, width: 112, height: 80)]
    /// The main button (TOE) and the secondary (BALL), on the plate.
    static let toe = NSRect(x: 400, y: 375, width: 172, height: 122)
    static let ball = NSRect(x: 400, y: 565, width: 205, height: 172)
    /// The side buttons, on the rails' inner faces, the photo's left one and its right.
    static let sides = [NSRect(x: 336, y: 528, width: 30, height: 200), NSRect(x: 800, y: 524, width: 30, height: 200)]
}

/// What a board control shows: set by the profile, its LED colour, and a line per action for its tooltip.
struct BoardSlotState {
    var set: Bool
    var led: NSColor?
    var summary: String
    var label = "" // short, for the board: what it does, or without a profile what it does then
    var named = false // the label is a name the profile gave it (a ring's), so not faint even when nothing's set
}

/// The foot pedals (arcpedals mk2), true to life and drawn like the keyboard's LayerBoardView (dark caps with their led
/// as a bar, the pixel grid in 8-bit): the toe and ball buttons on the plate, the side buttons on the rails' inner faces
/// with their legends on the rail beside them, and the four indicator posts lit in the layer's colour.
///
/// - an app profile (`state` set): its slots, clickable, with the profile's leds and the indicators in its colour;
///   pointing at one shows what it does, a click (or Return) asks `onSelect` to open its popover.
/// - a base layer (`shown` set): that layer's pedal cells in layers.json (the pedals' layers are the keyboard's,
///   layers-on-pedals.md), a transparent one showing the bottom layer's (`below`) faint, changed ones marked with a dot
///   (`changed`), the indicators in the layer's colour; a click (or Return) asks `onEdit` to open the cell's editor
///   (LayerEditController), as the keyboard's board does.
/// - neither: `_QWERTY`'s pedal cells as the firmware was first built with them, read only, `inspect` saying what one
///   does (the render tool's fixture).
final class PedalBoardView: PixelBoardView, NSViewToolTipOwner, NSPopoverDelegate {
    var state: ((String) -> BoardSlotState)? { didSet { rebuild() } }
    var onSelect: ((String, NSRect) -> Void)?
    /// App mode: the profile's colour, for the indicators; nil for none (white, as the pedals show it).
    var layerColour: (() -> NSColor?)? { didSet { needsDisplay = true } }
    /// App mode: the profile's label for the title bar, or APP without one.
    var screenTitle: (() -> String)?
    /// The control whose editor is open, outlined until it closes.
    var openSlot: String? { didSet { needsDisplay = true } }
    /// Base layer mode: the layer shown, as edited so far, and the bottom layer, which a transparent pedal shows.
    var shown: BaseLayer? { didSet { rebuild() } }
    var below: BaseLayer? { didSet { rebuild() } }
    var colours = LedColours(defines: [:]) { didSet { needsDisplay = true } }
    /// Base layer mode: whether a pedal differs from the factory layer, for its dot.
    var changed: ((BoardTarget) -> Bool)? { didSet { needsDisplay = true } }
    /// Base layer mode: a pedal clicked, with its name and where it is, to open its editor.
    var onEdit: ((BoardTarget, String, NSRect) -> Void)?
    private var hover: String? { didSet { if hover != oldValue { needsDisplay = true } } }
    /// The control the keyboard moves between (BoardFocus.swift), outlined while the board has the focus.
    private var focused: Int? { didSet { if focused != oldValue { needsDisplay = true } } }

    private struct Control {
        let slot: String
        let foot: Int // 0 the left, 1 the right
        let button: NSRect // in the photo's pixels
        let hit: NSRect // the button, and for a side button the rail beside it, where its legend is
        let side: Bool
    }

    /// Per foot left, toe, ball, right, in editorSlots' order (Tab's).
    private let controls: [Control] = (0..<2).flatMap { foot -> [Control] in
        let prefix = foot == 0 ? "PEDAL_L" : "PEDAL_R"
        let g = PedalGeometry.self
        // the photo's left side button is the foot's left on the right foot; mirrored, the left foot's right
        let (photoLeft, photoRight) = (g.sides[0], g.sides[1])
        func side(_ button: NSRect, rail: NSRect) -> NSRect {
            button.midX < g.plate.midX ? NSRect(x: rail.minX, y: button.minY, width: button.maxX - rail.minX, height: button.height)
                : NSRect(x: button.minX, y: button.minY, width: rail.maxX - button.minX, height: button.height)
        }
        let leftButton = foot == 1 ? photoLeft : photoRight, rightButton = foot == 1 ? photoRight : photoLeft
        func rail(_ button: NSRect) -> NSRect { button.midX < g.plate.midX ? g.rails[0] : g.rails[1] }
        return [
            Control(slot: "\(prefix)_LEFT", foot: foot, button: leftButton, hit: side(leftButton, rail: rail(leftButton)), side: true),
            Control(slot: "\(prefix)_TOE", foot: foot, button: g.toe, hit: g.toe, side: false),
            Control(slot: "\(prefix)_BALL", foot: foot, button: g.ball, hit: g.ball, side: false),
            Control(slot: "\(prefix)_RIGHT", foot: foot, button: rightButton, hit: side(rightButton, rail: rail(rightButton)), side: true),
        ]
    }

    /// The base layer's leds (`_QWERTY`'s `pedalLeds`), per control, and its indicators' colour (the layer's,
    /// `LAYER_QWERTY_COLOUR`: BACKGROUND_SILVER, 25, 25). Fixed here until phase 5 reads them from layers.json.
    private static let baseLeds = ["ORANGE", "RED", "CYAN", "PINK", "PINK", "GREEN", "WHITE", "SPRINGGREEN"]
    private static let baseIndicators = NSColor(hue: 25 / 255, saturation: 25 / 255, brightness: 1, alpha: 1)

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Pedals: the foot pedals' controls")
    }

    required init?(coder: NSCoder) { fatalError() }

    private var appMode: Bool { state != nil }

    // MARK: layout: the photo's pixels to the view

    private static let gap: CGFloat = 140 // between the feet
    private static let titleBar: CGFloat = 64
    private static var footWidth: CGFloat { PedalGeometry.right - PedalGeometry.left }
    private static var size: NSSize {
        NSSize(width: 2 * footWidth + gap, height: PedalGeometry.bottom - PedalGeometry.top + titleBar)
    }
    /// The panel's width as a share of the keyboard's, under it.
    static let widthShare: CGFloat = 0.6
    /// The board's width over its height, for a constraint.
    static var aspect: CGFloat { size.width / size.height }

    /// The keyboard's grid on screen: the pedals' panel is `widthShare` of its width over a photo of a different width,
    /// so a grid pixel here is as many of the photo's pixels as make the same size.
    override var artPixel: CGFloat { Self.artPixel * Self.size.width / (Self.widthShare * LayerBoardView.renderWidth) }

    override var scale: CGFloat { max(0.05, min(bounds.width / Self.size.width, bounds.height / Self.size.height)) }
    private var origin: NSPoint {
        NSPoint(x: ((bounds.width - Self.size.width * scale) / 2).rounded(), y: ((bounds.height - Self.size.height * scale) / 2).rounded())
    }

    /// A rect of a foot, in the photo's pixels, in the view.
    private func place(_ r: NSRect, foot: Int) -> NSRect {
        let u0 = r.minX - PedalGeometry.left, u1 = r.maxX - PedalGeometry.left
        let (a, b) = foot == 0 ? (Self.footWidth - u1, Self.footWidth - u0) : (Self.footWidth + Self.gap + u0, Self.footWidth + Self.gap + u1)
        return NSRect(x: origin.x + a * scale, y: origin.y + (Self.titleBar + r.minY - PedalGeometry.top) * scale,
                      width: (b - a) * scale, height: r.height * scale)
    }

    private func box(_ r: NSRect, foot: Int, radius: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: place(r, foot: foot), xRadius: radius * scale, yRadius: radius * scale)
    }

    // MARK: drawing

    override func drawBoard() {
        let title: String
        if appMode {
            let label = screenTitle?() ?? "APP"
            title = label == "APP" ? "APP" : "APP: \(label)"
        } else {
            title = shown?.title ?? "QWERTY"
        }
        drawTitleBar(NSRect(x: origin.x, y: origin.y, width: Self.size.width * scale, height: Self.titleBar * scale),
                     device: "ARCPEDALS MK2", title: title)
        let indicators = appMode ? (layerColour?() ?? .white) : shownColour ?? Self.baseIndicators
        for foot in 0..<2 { drawFoot(foot, indicators: indicators) }
        for (i, control) in controls.enumerated() {
            drawControl(control, index: i, hovered: control.slot == hover || control.slot == openSlot)
            if !appMode, shown != nil, changed?(.pedal(i)) == true { drawChangedDot(control) }
        }
        if let focused, focused < controls.count, hasFocus {
            let outline = box(controls[focused].hit.insetBy(dx: -8, dy: -8), foot: controls[focused].foot, radius: 16)
            Theme.accent.setStroke()
            outline.lineWidth = 3
            outline.stroke()
        }
    }

    /// The rails, the plate and the indicator posts, cut off at the shown part's edges.
    private func drawFoot(_ foot: Int, indicators: NSColor) {
        let g = PedalGeometry.self, colours = shell
        NSGraphicsContext.saveGraphicsState()
        place(NSRect(x: g.left, y: g.top, width: g.right - g.left, height: g.bottom - g.top), foot: foot).clip()
        for rail in g.rails {
            let p = box(rail, foot: foot, radius: 60)
            colours.under.setFill()
            p.fill()
            colours.under.blended(withFraction: 0.3, of: colours.edge)?.setStroke()
            p.lineWidth = 1
            p.stroke()
        }
        let plate = box(g.plate, foot: foot, radius: 20)
        colours.edge.setStroke()
        plate.lineWidth = 3 * scale
        plate.stroke()
        colours.body.setFill()
        plate.fill()
        // the wells the toe and ball buttons sit in
        colours.well.setFill()
        for button in [g.toe, g.ball] { box(button.insetBy(dx: -14, dy: -14), foot: foot, radius: 34).fill() }
        // the indicator posts, each with its led glowing along its top
        for post in g.posts {
            let p = box(post, foot: foot, radius: 22)
            (colours.body.blended(withFraction: 0.3, of: .white) ?? colours.body).setFill()
            p.fill()
            colours.edge.setStroke()
            p.lineWidth = 1
            p.stroke()
            let glow = NSRect(x: post.minX + 10, y: post.minY - 8, width: post.width - 20, height: 14)
            indicators.withAlphaComponent(0.35).setFill()
            box(glow.insetBy(dx: -6, dy: -5), foot: foot, radius: 8).fill()
            indicators.setFill()
            box(glow, foot: foot, radius: 5).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// What a control shows: its legend, led, and whether the profile sets it.
    private struct Look {
        var label: String
        var led: NSColor?
        var set = false
        var faint = false
    }

    /// The base layer's own colour (`LAYER_<name>_COLOUR`), which the indicators show.
    private var shownColour: NSColor? {
        guard let shown, case .hsv(let colour)? = colours.colour("LAYER_\(shown.title)_COLOUR") else { return nil }
        return colour
    }

    private func led(_ name: String) -> NSColor? {
        if case .hsv(let colour)? = colours.colour(name) { return colour }
        return nil
    }

    private func look(_ control: Control, index: Int) -> Look {
        if let state = state?(control.slot) {
            if state.set || state.led != nil { return Look(label: state.label, led: state.led, set: state.set) }
            return Look(label: state.label, faint: true)
        }
        if let layer = shown, index < layer.pedalKeys.count {
            let own = keyLabel(layer.pedalKeys[index]), colour = led(layer.pedalLeds[index])
            if own.isEmpty, let below, below.name != layer.name { return Look(label: keyLabel(below.pedalKeys[index]), led: colour, faint: true) }
            return Look(label: own, led: colour)
        }
        let base = editorSlots.first { $0.name == control.slot }?.base ?? ""
        return Look(label: base, led: Theme.qmkColour(Self.baseLeds[index]))
    }

    private func drawControl(_ control: Control, index: Int, hovered: Bool) {
        let cap = self.cap, look = look(control, index: index)
        let marked = appMode && (look.set || look.led != nil)
        let ink = look.faint || (appMode && !marked) ? cap.faint : cap.legend
        let r = place(control.button, foot: control.foot)
        if control.side {
            // a narrow cap on the rail's face, its led along it; the legend on the rail beside it
            let p = box(control.button, foot: control.foot, radius: 8)
            cap.body.setFill()
            p.fill()
            (hovered ? cap.hover : marked ? cap.accent : cap.edge).setStroke()
            p.lineWidth = hovered || marked ? 2 : 1
            p.stroke()
            if let led = look.led {
                let strip = r.insetBy(dx: r.width * 0.3, dy: 24 * scale)
                led.withAlphaComponent(0.35).setFill()
                NSBezierPath(roundedRect: strip.insetBy(dx: -5 * scale, dy: -5 * scale), xRadius: 4 * scale, yRadius: 4 * scale).fill()
                led.setFill()
                NSBezierPath(roundedRect: strip, xRadius: 2 * scale, yRadius: 2 * scale).fill()
            }
            let legend = place(control.hit, foot: control.foot)
            let rest = r.minX - legend.minX > legend.maxX - r.maxX
                ? NSRect(x: legend.minX, y: legend.minY, width: r.minX - legend.minX, height: legend.height)
                : NSRect(x: r.maxX, y: legend.minY, width: legend.maxX - r.maxX, height: legend.height)
            if hovered {
                cap.hover.setStroke()
                let outline = NSBezierPath(roundedRect: rest.insetBy(dx: 4 * scale, dy: 0), xRadius: 8 * scale, yRadius: 8 * scale)
                outline.lineWidth = 1.5
                outline.stroke()
            }
            drawText(look.label, in: rest.insetBy(dx: 10 * scale, dy: 10 * scale), colour: ink, size: 11)
            return
        }
        let p = box(control.button, foot: control.foot, radius: 26)
        cap.body.setFill()
        p.fill()
        (hovered ? cap.hover : cap.edge).setStroke()
        p.lineWidth = hovered ? 2.5 : 1
        p.stroke()
        NSGraphicsContext.saveGraphicsState()
        let t = NSAffineTransform()
        t.translateX(by: r.midX, yBy: r.midY)
        t.scale(by: scale)
        t.concat()
        let w = control.button.width, h = control.button.height
        cap.face.setFill()
        NSBezierPath(roundedRect: NSRect(x: -w / 2 + 11, y: -h / 2 + 11, width: w - 22, height: h - 24), xRadius: 14, yRadius: 14).fill()
        if let led = look.led { drawLedBar(led, width: 72, top: -h / 2 + 20) }
        if marked { drawNotch(w: w, h: h, colour: cap.accent) }
        drawText(look.label, in: NSRect(x: -w / 2 + 8, y: -h / 2 + 38, width: w - 16, height: h - 46), colour: ink, size: 11 / scale)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A dot in the pedal's top corner: changed from the factory layer, as the keyboard's board marks a key.
    private func drawChangedDot(_ control: Control) {
        let r = frame(control), d: CGFloat = 8
        let dot = NSRect(x: r.maxX - d * 1.6, y: r.minY + d * 0.6, width: d, height: d)
        (control.side ? Theme.accent : cap.accent).setFill()
        let p = Theme.isPixel ? NSBezierPath(rect: dot) : NSBezierPath(ovalIn: dot)
        p.fill()
        Theme.line.setStroke()
        p.lineWidth = 1
        p.stroke()
    }

    // MARK: pointing

    private func title(_ slot: String) -> String { editorSlots.first { $0.name == slot }?.title ?? slot }

    private func frame(_ control: Control) -> NSRect { place(control.hit, foot: control.foot) }

    private func control(at point: NSPoint) -> Int? { controls.indices.first { frame(controls[$0]).contains(point) } }

    private func rebuild() {
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
        updateTrackingAreas()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        rebuild()
    }

    override func mouseDown(with event: NSEvent) {
        guard let i = control(at: convert(event.locationInWindow, from: nil)) else { return }
        focused = i
        window?.makeFirstResponder(self)
        open(i)
    }

    /// A control's popover: its editor in an app profile (`onSelect`), what it does on the base layer.
    private func open(_ i: Int) {
        let c = controls[i]
        if appMode {
            onSelect?(c.slot, frame(c))
        } else if shown != nil, let onEdit {
            openSlot = c.slot
            onEdit(.pedal(i), title(c.slot), frame(c))
        } else {
            inspect(c, index: i)
        }
    }

    private var popover: NSPopover?

    /// The base layer's pedal, read only: what it does, its led, and why it can't be changed here yet.
    private func inspect(_ control: Control, index: Int) {
        popover?.close()
        let base = editorSlots.first { $0.name == control.slot }?.base ?? ""
        let lines = [
            (title(control.slot), Theme.text),
            ("Does: \(base)", Theme.text),
            ("LED: \(Self.baseLeds[index].lowercased())", Theme.text),
            ("The pedals' base layer: _QWERTY's pedal cells in layers.json, built into the pedals' firmware. Editing them here comes with the pedals reading their layers from the host (planned).", Theme.secondaryText),
        ]
        let content = NSStackView(views: lines.map { text, colour in
            let label = NSTextField(wrappingLabelWithString: text)
            label.textColor = colour
            label.font = Theme.isPixel ? Theme.boardLabel : .systemFont(ofSize: NSFont.systemFontSize)
            label.preferredMaxLayoutWidth = 280
            return label
        })
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        let controller = NSViewController()
        controller.view = ThemedBackground(content)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        popover.delegate = self
        self.popover = popover
        openSlot = control.slot
        popover.show(relativeTo: frame(control), of: self, preferredEdge: .maxY)
    }

    func popoverDidClose(_ notification: Notification) {
        guard notification.object as? NSPopover === popover else { return }
        popover = nil
        openSlot = nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
        removeAllToolTips()
        for c in controls { addToolTip(frame(c), owner: self, userData: nil) }
    }

    override func mouseMoved(with event: NSEvent) { hover = control(at: convert(event.locationInWindow, from: nil)).map { controls[$0].slot } }
    override func mouseExited(with event: NSEvent) { hover = nil }

    override func resetCursorRects() {
        for c in controls { addCursorRect(frame(c), cursor: .pointingHand) }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let i = control(at: point) else { return "" }
        let c = controls[i]
        if state == nil, let layer = shown, i < layer.pedalKeys.count {
            let own = layer.pedalKeys[i]
            var lines = [title(c.slot)]
            lines.append(own == "_______" && below != nil && below?.name != layer.name
                ? "\(own) (transparent: \(below!.pedalKeys[i]) from \(below!.title))" : own)
            lines.append("led: \(layer.pedalLeds[i])")
            if changed?(.pedal(i)) == true { lines.append("changed from the factory layout") }
            return lines.joined(separator: "\n")
        }
        guard let state = state?(c.slot) else {
            let base = editorSlots.first { $0.name == c.slot }?.base ?? ""
            return "\(title(c.slot)): \(base)\nThe pedals' base layer (QWERTY); click for more"
        }
        return state.summary.isEmpty ? title(c.slot) : "\(title(c.slot))\n\(state.summary)"
    }

    // MARK: keyboard

    private var hasFocus: Bool { window?.firstResponder === self && window?.isKeyWindow == true }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { !isHiddenOrHasHiddenAncestor }

    override func becomeFirstResponder() -> Bool {
        if focused == nil {
            let back = NSApp.currentEvent?.type == .keyDown && NSApp.currentEvent?.modifierFlags.contains(.shift) == true
            focused = back ? controls.count - 1 : 0
        }
        needsDisplay = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // the focus outline only while the window is key
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
            if let window { NotificationCenter.default.addObserver(self, selector: #selector(keyChanged), name: name, object: window) }
        }
    }

    @objc private func keyChanged() { needsDisplay = true }

    override func keyDown(with event: NSEvent) {
        let at = focused ?? 0
        switch BoardMove(event) {
        case .next:
            guard at + 1 < controls.count else { return window?.selectNextKeyView(self) ?? () }
            focused = at + 1
        case .previous:
            guard at > 0 else { return window?.selectPreviousKeyView(self) ?? () }
            focused = at - 1
        case .open:
            open(at)
        case .none:
            super.keyDown(with: event)
        case let move:
            let centres = controls.map { NSPoint(x: frame($0).midX, y: frame($0).midY) }
            if let i = nearestControl(from: at, move, centres: centres) { focused = i }
        }
    }

    // MARK: accessibility

    override func accessibilityChildren() -> [Any]? {
        return controls.enumerated().map { i, control in
            let element = PressElement()
            element.setAccessibilityRole(.button)
            element.setAccessibilityLabel(title(control.slot))
            element.setAccessibilityParent(self)
            element.setAccessibilityFrameInParentSpace(frame(control))
            element.press = { [weak self] in
                self?.open(i)
            }
            return element
        }
    }

    private final class PressElement: NSAccessibilityElement {
        var press: (() -> Void)?
        override func accessibilityPerformPress() -> Bool {
            press?()
            return true
        }
    }
}
