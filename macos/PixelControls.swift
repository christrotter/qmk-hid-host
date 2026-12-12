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
    private var observer: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        observer = followLook(self)
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { observer.map(NotificationCenter.default.removeObserver) }

    private var shownTitle: String { pixelTitle ?? title }

    override var title: String {
        didSet { invalidateIntrinsicContentSize() }
    }

    override var intrinsicContentSize: NSSize {
        guard Theme.isPixel else { return super.intrinsicContentSize }
        return NSSize(width: max(28, pixelTextWidth(shownTitle) + 24), height: 24)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard Theme.isPixel else { return super.draw(dirtyRect) }
        let ink = isEnabled ? Theme.text : Theme.faintText
        let primary = (isPrimary || keyEquivalent == "\r") && isEnabled
        let pressed = isHighlighted
        let fill = pressed ? ink : primary ? Theme.accent : Theme.panelBackground
        let box = drawPixelBox(in: self, fill: fill, ink: ink, shadow: !pressed)
        drawCentred(shownTitle, in: box, colour: pressed ? Theme.panelBackground : primary ? Theme.onAccent : ink)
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

/// A bar of blocks, like the keyboard's fins: fraction filled, or a block sweeping across while it's nil and running.
final class PixelProgressBar: NSView {
    var fraction: Double? {
        didSet {
            needsDisplay = true
            updateSweep()
        }
    }
    /// Shown at all; a hidden bar keeps its space, so the section doesn't jump.
    var showsBar = true { didSet { needsDisplay = true } }
    private var sweep = 0
    private var timer: Timer?
    private static let block: CGFloat = 6, gap: CGFloat = 2

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 18) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateSweep()
    }

    private func updateSweep() {
        let running = fraction == nil && showsBar && window != nil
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
        guard showsBar else { return }
        let box = bounds.insetBy(dx: 1, dy: 1)
        Theme.text.setFill()
        box.frame(withWidth: 2)
        let inner = box.insetBy(dx: 4, dy: 3)
        let count = max(1, Int((inner.width + Self.gap) / (Self.block + Self.gap)))
        let lit: Range<Int>
        if let fraction {
            lit = 0..<Int((Double(count) * min(1, max(0, fraction))).rounded())
        } else {
            let start = sweep % (count + 4) - 4
            lit = max(0, start)..<min(count, start + 4)
        }
        Theme.accent.setFill()
        for i in lit {
            NSRect(x: inner.minX + CGFloat(i) * (Self.block + Self.gap), y: inner.minY, width: Self.block, height: inner.height).fill()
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
        dirtyRect.fill()
    }
}
