import AppKit

// Controls that draw themselves in an 8-bit look and are the system's own in the System look, like ThemedPopUpButton
// (PixelMenu.swift): a 2 pt border in the text colour, a hard 2 pt shadow in the line colour, the pixel font, and the
// colours inverted while pressed or selected.

/// Rectangles measured from the top of a view, whichever way it's flipped.
private func fromTop(_ view: NSView, _ x: CGFloat, _ top: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
    NSRect(x: x, y: view.isFlipped ? top : view.bounds.height - top - h, width: w, height: h)
}

/// The pixel look's box: shadow, fill and border, in a height of at most 24 centred in the view. Returns the box.
@discardableResult
private func drawPixelBox(in view: NSView, fill: NSColor, ink: NSColor, shadow: Bool) -> NSRect {
    let height = min(view.bounds.height, 24) - 2, top = (view.bounds.height - height - 2) / 2
    if shadow {
        Theme.line.setFill()
        fromTop(view, 2, top + 2, view.bounds.width - 2, height).fill()
    }
    let box = fromTop(view, 0, top, view.bounds.width - 2, height)
    fill.setFill()
    box.fill()
    ink.setFill()
    box.frame(withWidth: 2)
    return box
}

private func drawCentred(_ text: String, in rect: NSRect, colour: NSColor) {
    let font = Theme.control
    let size = (text as NSString).size(withAttributes: [.font: font])
    let point = NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2)
    (text as NSString).draw(at: point, withAttributes: [.font: font, .foregroundColor: colour])
}

private func pixelTextWidth(_ text: String) -> CGFloat {
    ceil((text as NSString).size(withAttributes: [.font: Theme.control]).width)
}

/// Re-measures and redraws a control when the look changes.
private func followLook(_ view: NSView) -> NSObjectProtocol {
    NotificationCenter.default.addObserver(forName: Theme.didChange, object: nil, queue: .main) { [weak view] _ in
        view?.invalidateIntrinsicContentSize()
        view?.needsDisplay = true
    }
}

/// A push button. One whose key equivalent is Return is filled with the accent colour, as the default button.
final class ThemedButton: NSButton {
    /// Shown instead of the title (or image) in an 8-bit look, e.g. "+" for a toolbar button that shows a symbol.
    var pixelTitle: String? { didSet { invalidateIntrinsicContentSize() } }
    /// Filled with the accent colour, as the window's main button (Save); a Return key equivalent does this too.
    var isPrimary = false { didSet { needsDisplay = true } }
    /// Asking to be pressed (Save with unsaved changes): a glow in the accent colour pulses around it and its title is
    /// bold, white with a black outline, in every look. With Reduce Motion on the glow holds still.
    var wantsAttention = false {
        didSet {
            guard wantsAttention != oldValue else { return }
            updateAttention()
        }
    }
    /// An on/off button's colour while it's on (the Logs tab's levels): filled with it in every look, a plain button
    /// while off. Set its type to `.pushOnPushOff`.
    var onColour: NSColor? { didSet { followState() } }
    /// A button that throws edits away (the key editor's Reset): red, outlined or filled, in every look.
    enum Danger { case outline, fill }
    var danger: Danger? { didSet { needsDisplay = true } }
    private var observer: NSObjectProtocol?
    private var themeObserver: NSObjectProtocol?
    private var plainFont: NSFont?

    override var state: NSControl.StateValue {
        didSet { followState() }
    }

    /// A click changes the state through the cell, not `state`'s setter.
    override func sendAction(_ action: Selector?, to target: Any?) -> Bool {
        followState()
        return super.sendAction(action, to: target)
    }

    /// On: an on/off button (`.pushOnPushOff`, which shows its state) that's on. A push button's cell flips `state` on
    /// every click too, without showing it, so its `state` alone would leave it drawn pressed after every other click.
    private var isOn: Bool { state == .on && (cell as? NSButtonCell)?.showsStateBy.isEmpty == false }

    private func followState() {
        guard let onColour else { return }
        bezelColor = isOn && !Theme.isPixel ? onColour : nil
        needsDisplay = true
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        observer = followLook(self)
        themeObserver = NotificationCenter.default.addObserver(forName: Theme.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.updateAttention()
            self?.followState()
        }
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { [observer, themeObserver].compactMap { $0 }.forEach(NotificationCenter.default.removeObserver) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if wantsAttention { updateAttention() }
    }

    private static let pulse = "attention"

    private func updateAttention() {
        // the System look's title: bold, white with a black outline while asking, else plain in the font it had; the
        // 8-bit look draws its own
        if plainFont == nil { plainFont = font }
        if let plain = plainFont {
            font = plain
            if wantsAttention && isEnabled && !Theme.isPixel {
                // the button's own title, bold but clear, keeps its size; draw(_:) puts the outlined one over it, as
                // the button doesn't draw a stroke
                let centred = NSMutableParagraphStyle()
                centred.alignment = .center
                attributedTitle = NSAttributedString(string: title, attributes: [
                    .font: NSFontManager.shared.convert(plain, toHaveTrait: .boldFontMask), .paragraphStyle: centred,
                    .foregroundColor: NSColor.clear])
            } else {
                let plainTitle = title
                title = plainTitle // a plain title again, in the button's own colour
            }
        }
        needsDisplay = true
        guard wantsAttention || layer != nil else { return }
        wantsLayer = true
        guard let layer else { return }
        layer.removeAnimation(forKey: Self.pulse)
        guard wantsAttention, isEnabled else {
            layer.shadowOpacity = 0
            return
        }
        layer.shadowColor = Theme.cgColor(Theme.accent, in: self)
        layer.shadowOffset = .zero
        layer.shadowRadius = 6
        layer.shadowOpacity = 0.8
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let pulse = CABasicAnimation(keyPath: "shadowOpacity")
        pulse.fromValue = 0.2
        pulse.toValue = 0.9
        pulse.duration = 0.9
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(pulse, forKey: Self.pulse)
    }

    override var isEnabled: Bool {
        didSet { if wantsAttention, isEnabled != oldValue { updateAttention() } }
    }

    private var shownTitle: String { pixelTitle ?? title }

    override var title: String {
        didSet { invalidateIntrinsicContentSize() }
    }

    override var intrinsicContentSize: NSSize {
        guard Theme.isPixel else { return super.intrinsicContentSize }
        return NSSize(width: max(28, pixelTextWidth(shownTitle) + 24), height: 24)
    }

    /// Red: filled with white words, or outlined with red ones; pressed, a filled one darkens and an outlined one fills.
    private func drawDanger(_ danger: Danger) {
        // dimmed: the same button faded, so it still reads as Reset
        let alpha: CGFloat = isEnabled ? 1 : 0.35
        let red = NSColor.systemRed.withAlphaComponent(alpha)
        let filled = danger == .fill || isHighlighted
        let fill = filled ? (isHighlighted ? NSColor.systemRed.blended(withFraction: 0.25, of: .black) ?? red : red) : Theme.panelBackground
        let words = filled ? NSColor.white.withAlphaComponent(isEnabled ? 1 : 0.8) : red
        if Theme.isPixel {
            let box = drawPixelBox(in: self, fill: fill, ink: red, shadow: !isHighlighted)
            return drawCentred(shownTitle, in: box, colour: words)
        }
        let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 2.5), xRadius: 5, yRadius: 5)
        fill.setFill()
        box.fill()
        red.setStroke()
        box.lineWidth = 1.5
        box.stroke()
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let size = (title as NSString).size(withAttributes: [.font: font])
        (title as NSString).draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2),
                                 withAttributes: [.font: font, .foregroundColor: words])
    }

    override func draw(_ dirtyRect: NSRect) {
        if let danger { return drawDanger(danger) }
        guard Theme.isPixel else {
            super.draw(dirtyRect)
            if wantsAttention, isEnabled, let cell, let bold = attributedTitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont {
                // white with a black outline: the outline stroked first, then the white over its inner half
                let rect = cell.titleRect(forBounds: bounds)
                let size = (title as NSString).size(withAttributes: [.font: bold])
                let point = NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2)
                (title as NSString).draw(at: point, withAttributes: [.font: bold, .strokeColor: NSColor.black, .strokeWidth: 8])
                (title as NSString).draw(at: point, withAttributes: [.font: bold, .foregroundColor: NSColor.white])
            }
            return
        }
        let ink = isEnabled ? Theme.text : Theme.faintText
        let primary = (isPrimary || keyEquivalent == "\r") && isEnabled
        let pressed = isHighlighted || isOn // an on/off button (Record) shows on as pressed
        let lit = isOn ? onColour : nil
        let fill = lit ?? (pressed ? ink : primary ? Theme.accent : Theme.panelBackground)
        let box = drawPixelBox(in: self, fill: fill, ink: ink, shadow: !pressed)
        let colour = lit.map { Theme.readable(on: $0) } ?? (pressed ? Theme.panelBackground : primary ? Theme.onAccent : ink)
        // an icon with no title (the key editor's Record and Transparent): the icon in the text's colour
        if pixelTitle == nil, title.isEmpty, let image {
            let tinted = NSImage(size: image.size, flipped: false) { r in
                image.draw(in: r)
                colour.set()
                r.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: NSRect(x: (box.midX - image.size.width / 2).rounded(), y: (box.midY - image.size.height / 2).rounded(),
                                   width: image.size.width, height: image.size.height))
            return
        }
        guard wantsAttention, isEnabled else { return drawCentred(shownTitle, in: box, colour: colour) }
        // asking: white with a black outline, a point wide all round, and bold by drawing it twice a point apart, as
        // the pixel font has no bold
        for dx in -1...2 {
            for dy in -1...1 { drawCentred(shownTitle, in: box.offsetBy(dx: CGFloat(dx), dy: CGFloat(dy)), colour: .black) }
        }
        for dx in 0...1 { drawCentred(shownTitle, in: box.offsetBy(dx: CGFloat(dx), dy: 0), colour: .white) }
    }
}

/// A segmented control (Board | List, the Settings choices): the selected segment is filled.
final class ThemedSegmentedControl: NSSegmentedControl {
    private var observer: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        observer = followLook(self)
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { observer.map(NotificationCenter.default.removeObserver) }

    override var selectedSegment: Int {
        didSet { needsDisplay = true }
    }

    private var labels: [String] { (0..<segmentCount).map { label(forSegment: $0) ?? "" } }

    override var intrinsicContentSize: NSSize {
        guard Theme.isPixel else { return super.intrinsicContentSize }
        let widest = labels.map(pixelTextWidth).max() ?? 40
        return NSSize(width: CGFloat(segmentCount) * (widest + 24) + 2, height: 24)
    }

    private var segmentWidth: CGFloat { (bounds.width - 2) / CGFloat(max(1, segmentCount)) }

    override func draw(_ dirtyRect: NSRect) {
        guard Theme.isPixel else { return super.draw(dirtyRect) }
        let ink = isEnabled ? Theme.text : Theme.faintText
        let box = drawPixelBox(in: self, fill: Theme.panelBackground, ink: ink, shadow: true)
        for (i, text) in labels.enumerated() {
            let segment = NSRect(x: box.minX + CGFloat(i) * segmentWidth, y: box.minY, width: segmentWidth, height: box.height)
            let selected = i == selectedSegment
            if selected {
                ink.setFill()
                segment.fill()
            } else if i > 0 {
                ink.setFill()
                NSRect(x: segment.minX - 1, y: segment.minY, width: 2, height: segment.height).fill()
            }
            drawCentred(text, in: segment, colour: selected ? Theme.panelBackground : ink)
        }
    }

    // the system's segments may not be where these are drawn, so in an 8-bit look the click is placed here
    override func mouseDown(with event: NSEvent) {
        guard Theme.isPixel, isEnabled else { return super.mouseDown(with: event) }
        let x = convert(event.locationInWindow, from: nil).x
        let i = min(segmentCount - 1, max(0, Int(x / segmentWidth)))
        guard i != selectedSegment else { return }
        selectedSegment = i
        sendAction(action, to: target)
    }
}

/// A bar of blocks, like the keyboard's fins: fraction filled (0 for an empty bar), or blocks sweeping across while
/// it's nil. The blocks share the bar's width evenly, at most 16 of them.
final class PixelProgressBar: NSView {
    var fraction: Double? {
        didSet {
            needsDisplay = true
            updateSweep()
        }
    }
    private var sweep = 0
    private var timer: Timer?
    private static let maxBlocks = 16, minBlock: CGFloat = 6, gap: CGFloat = 2

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 18) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateSweep()
    }

    private func updateSweep() {
        let running = fraction == nil && window != nil
        if running, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                self?.sweep += 1
                self?.needsDisplay = true
            }
        } else if !running {
            timer?.invalidate()
            timer = nil
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let box = bounds.insetBy(dx: 1, dy: 1)
        Theme.text.setFill()
        box.frame(withWidth: 2)
        let inner = box.insetBy(dx: 4, dy: 3)
        let count = min(Self.maxBlocks, max(1, Int((inner.width + Self.gap) / (Self.minBlock + Self.gap))))
        let lit: Range<Int>
        if let fraction {
            lit = 0..<Int((Double(count) * min(1, max(0, fraction))).rounded())
        } else {
            let run = max(1, count / 4), start = sweep % (count + run) - run
            lit = max(0, start)..<min(count, start + run)
        }
        // each block's edges on whole points, so the blocks differ by a point at most and the last ends at the edge
        let pitch = (inner.width + Self.gap) / CGFloat(count)
        Theme.accent.setFill()
        for i in lit {
            let left = (CGFloat(i) * pitch).rounded(), right = (CGFloat(i + 1) * pitch).rounded() - Self.gap
            NSRect(x: inner.minX + left, y: inner.minY, width: right - left, height: inner.height).fill()
        }
    }
}

/// A popover's (or panel's) content on the window's colour: in an 8-bit look the popover's own material would show
/// around the palette's controls.
final class ThemedBackground: NSView {
    init(_ content: NSView) {
        super.init(frame: .zero)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        guard Theme.isPixel else { return }
        Theme.windowBackground.setFill()
        dirtyRect.intersection(bounds).fill() // only its own: since macOS 14 a view doesn't clip, and the rect can reach past it (over the tab bar)
    }
}
