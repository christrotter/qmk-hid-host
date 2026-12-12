import AppKit

/// The foot pedals of a profile (the keyboard itself is LayerBoardView's), drawn as 8-bit pixel art in the Theme's colours. Each control shows whether the profile sets it and
/// its LED colour; clicking one, or pressing it through accessibility, asks `onSelect` to open its editor, which
/// ProfileForm shows in a popover. Pointing at one shows what it does.
final class BoardView: NSView, NSViewToolTipOwner {
    /// What a control shows: set by the profile, its LED colour, and a line per action for its tooltip.
    struct ControlState {
        var set: Bool
        var led: NSColor?
        var summary: String
        var label = "" // short, for the keyboard's board: what it does, or without a profile what it does then
        var named = false // the label is a name the profile gave it (a ring's), so not faint even when nothing's set
    }

    private enum Shape {
        case arrow(up: Bool, right: Bool, down: Bool) // one of them true; none is left
        case press
        case knob
        case pad(String)
    }

    private struct Control {
        let slot: String // editorSlots' name; an encoder is one control for both turns
        let help: String
        let shape: Shape
        let frame: NSRect
        let caption: String? // drawn to the control's right (the encoders' upper / lower / ring)
    }

    var state: ((String) -> ControlState)?
    var onSelect: ((String, NSRect) -> Void)?
    /// The control whose editor is open, outlined until it closes.
    var openSlot: String? { didSet { needsDisplay = true } }
    private var hoverSlot: String? { didSet { if hoverSlot != oldValue { needsDisplay = true } } }
    /// The control the keyboard moves between (BoardFocus.swift), outlined while the board has the focus.
    private var focused: Int? { didSet { if focused != oldValue { needsDisplay = true } } }
    private var controls: [Control] = []
    private var captions: [(String, NSPoint)] = []
    private var size = NSSize.zero
    private var elements: [NSAccessibilityElement] = []

    // in points: a control is 14 art pixels square, with 2 between
    private let p = Theme.boardPixel
    private var cell: CGFloat { 14 * p }
    private var step: CGFloat { cell + 2 * p }
    private let captionHeight: CGFloat = 24

    override init(frame: NSRect) {
        super.init(frame: frame)
        layOut()
        setAccessibilityRole(.group)
        setAccessibilityLabel("Pedals: the pedal controls this profile can set")
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { size }

    // MARK: layout

    /// The two pedals side by side. (Until 2026-12-12 the keyboard's left dpad and six encoders were drawn above them;
    /// now the whole keyboard is LayerBoardView.)
    private func layOut() {
        let dpadSide = 3 * cell + 4 * p
        let footGap = 8 * p
        for (i, (side, prefix)) in [("LEFT FOOT", "PEDAL_L"), ("RIGHT FOOT", "PEDAL_R")].enumerated() {
            let x = CGFloat(i) * (dpadSide + footGap)
            captions.append((side, NSPoint(x: x, y: 0)))
            for (name, label, col, row) in [("TOE", "TOE", 1, 0), ("LEFT", "L", 0, 1), ("RIGHT", "R", 2, 1), ("BALL", "BALL", 1, 2)] as [(String, String, CGFloat, CGFloat)] {
                let slot = "\(prefix)_\(name)"
                controls.append(Control(slot: slot, help: title(slot), shape: .pad(label),
                                        frame: NSRect(x: x + col * step, y: captionHeight + row * step, width: cell, height: cell),
                                        caption: nil))
            }
        }
        size = NSSize(width: 2 * dpadSide + footGap, height: captionHeight + dpadSide)

        elements = controls.map { control in
            let element = ControlElement()
            element.setAccessibilityRole(.button)
            element.setAccessibilityLabel(control.help)
            element.setAccessibilityParent(self)
            element.setAccessibilityFrameInParentSpace(control.frame)
            element.press = { [weak self] in self?.onSelect?(control.slot, control.frame) }
            return element
        }
    }

    /// A control for VoiceOver: pressing it opens it, as a click does.
    private final class ControlElement: NSAccessibilityElement {
        var press: (() -> Void)?
        override func accessibilityPerformPress() -> Bool {
            press?()
            return true
        }
    }

    private func title(_ slot: String) -> String { editorSlots.first { $0.name == slot }?.title ?? slot }

    // MARK: drawing

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.current?.shouldAntialias = false
        let captionAttributes: [NSAttributedString.Key: Any] = [.font: Theme.boardLabel, .foregroundColor: Theme.secondaryText]
        let labelAttributes: [NSAttributedString.Key: Any] = [.font: Theme.boardLabel, .foregroundColor: Theme.text]
        for (text, point) in captions { (text as NSString).draw(at: point, withAttributes: captionAttributes) }
        for control in controls {
            let s = state?(control.slot) ?? ControlState(set: false, led: nil, summary: "")
            let fill = s.led ?? (s.set ? Theme.overridden : Theme.panelBackground)
            let ink = s.led != nil || s.set ? Theme.readable(on: fill) : Theme.text
            let active = control.slot == openSlot || control.slot == hoverSlot
            let outline = active ? Theme.highlight : Theme.line
            switch control.shape {
            case .knob: drawKnob(control.frame, fill: fill, outline: outline, ink: ink, thick: active)
            default: drawKey(control, fill: fill, outline: outline, ink: ink, thick: active, marked: s.set && s.led != nil)
            }
            if let caption = control.caption {
                let y = control.frame.midY - Theme.boardLabel.pointSize / 2 - 2
                (caption as NSString).draw(at: NSPoint(x: control.frame.maxX + 2 * p, y: y), withAttributes: labelAttributes)
            }
        }
        if let focused, focused < controls.count, window?.firstResponder === self, window?.isKeyWindow == true {
            Theme.accent.setFill()
            controls[focused].frame.insetBy(dx: -2 * p, dy: -2 * p).frame(withWidth: p)
        }
        NSGraphicsContext.current?.shouldAntialias = true
    }

    /// A rect of art pixels, from (x, y) in pixels inside `origin`.
    private func pixels(_ origin: NSPoint, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat = 1, _ h: CGFloat = 1) -> NSRect {
        NSRect(x: origin.x + x * p, y: origin.y + y * p, width: w * p, height: h * p)
    }

    /// A key or pedal: a square with its corner pixels cut, a 1-pixel outline (2 while open or hovered), and its glyph.
    private func drawKey(_ control: Control, fill: NSColor, outline: NSColor, ink: NSColor, thick: Bool, marked: Bool) {
        let o = control.frame.origin
        let n: CGFloat = 14, w: CGFloat = thick ? 2 : 1
        outline.setFill()
        for r in [pixels(o, 1, 0, n - 2, w), pixels(o, 1, n - w, n - 2, w), pixels(o, 0, 1, w, n - 2), pixels(o, n - w, 1, w, n - 2)] { r.fill() }
        fill.setFill()
        pixels(o, w, w, n - 2 * w, n - 2 * w).fill()
        ink.setFill()
        if marked { pixels(o, n - w - 3, w + 1, 2, 2).fill() } // set by the profile, with its LED colour as the fill
        switch control.shape {
        case .arrow(let up, let right, let down):
            // a 7 x 4 triangle, turned to point its way
            for i in 0..<4 {
                let i = CGFloat(i), half = 3 - i // row i is 2i+1 wide, centred
                if up { pixels(o, 3.5 + half, 5 + i, 2 * i + 1, 1).fill() }
                if down { pixels(o, 3.5 + half, 8 - i, 2 * i + 1, 1).fill() }
                if right { pixels(o, 8 - i, 3.5 + half, 1, 2 * i + 1).fill() }
                if !up && !down && !right { pixels(o, 5 + i, 3.5 + half, 1, 2 * i + 1).fill() }
            }
        case .press:
            for r in [pixels(o, 6, 5, 2, 4), pixels(o, 5, 6, 4, 2)] { r.fill() }
        case .pad(let label):
            let attributes: [NSAttributedString.Key: Any] = [.font: Theme.boardLabel, .foregroundColor: ink]
            let text = label as NSString
            let size = text.size(withAttributes: attributes)
            text.draw(at: NSPoint(x: control.frame.midX - size.width / 2, y: control.frame.midY - size.height / 2), withAttributes: attributes)
        case .knob:
            break
        }
    }

    /// An encoder: a pixel circle with a notch at the top.
    private func drawKnob(_ frame: NSRect, fill: NSColor, outline: NSColor, ink: NSColor, thick: Bool) {
        let o = frame.origin
        let ring: CGFloat = thick ? 5.0 : 5.9
        for y in 0..<14 {
            for x in 0..<14 {
                let d = hypot(CGFloat(x) - 6.5, CGFloat(y) - 6.5)
                guard d <= 7 else { continue }
                (d > ring ? outline : fill).setFill()
                pixels(o, CGFloat(x), CGFloat(y)).fill()
            }
        }
        ink.setFill()
        pixels(o, 6, 2, 2, 3).fill()
    }

    // MARK: mouse

    private func control(at point: NSPoint) -> Control? { controls.first { $0.frame.contains(point) } }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let i = controls.firstIndex(where: { $0.frame.contains(point) }) else { return }
        focused = i
        window?.makeFirstResponder(self)
        onSelect?(controls[i].slot, controls[i].frame)
    }

    // MARK: keyboard

    override var acceptsFirstResponder: Bool { !controls.isEmpty }
    override var canBecomeKeyView: Bool { !controls.isEmpty && !isHiddenOrHasHiddenAncestor }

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

    override func keyDown(with event: NSEvent) {
        guard !controls.isEmpty else { return super.keyDown(with: event) }
        let at = focused ?? 0
        switch BoardMove(event) {
        case .next:
            guard at + 1 < controls.count else { return window?.selectNextKeyView(self) ?? () }
            focused = at + 1
        case .previous:
            guard at > 0 else { return window?.selectPreviousKeyView(self) ?? () }
            focused = at - 1
        case .open:
            onSelect?(controls[at].slot, controls[at].frame)
        case .none:
            super.keyDown(with: event)
        case let move:
            let centres = controls.map { NSPoint(x: $0.frame.midX, y: $0.frame.midY) }
            if let i = nearestControl(from: at, move, centres: centres) { focused = i }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
        removeAllToolTips()
        for c in controls { addToolTip(c.frame, owner: self, userData: nil) }
    }

    override func mouseMoved(with event: NSEvent) { hoverSlot = control(at: convert(event.locationInWindow, from: nil))?.slot }
    override func mouseExited(with event: NSEvent) { hoverSlot = nil }

    override func resetCursorRects() {
        for c in controls { addCursorRect(c.frame, cursor: .pointingHand) }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let c = control(at: point) else { return "" }
        let summary = state?(c.slot).summary ?? ""
        return summary.isEmpty ? c.help : "\(c.help)\n\(summary)"
    }

    // MARK: accessibility

    override func accessibilityChildren() -> [Any]? { elements }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard let window else { return self }
        let local = convert(window.convertPoint(fromScreen: point), from: nil)
        return controls.firstIndex { $0.frame.contains(local) }.map { elements[$0] } ?? self
    }
}
