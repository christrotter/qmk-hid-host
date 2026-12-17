import AppKit

/// Where everything is on the board, true to life: measured off a top-down render of the right half
/// (docs/board/mk22-right-top-view.png, in its pixels, about 6 to the mm), the left half its mirror. Indexes are
/// LAYOUT's (keymap order), LEDMAP's and the encoders' (left top lower, left top upper, left ring, then the right's).
/// Two departures from the render, for readability: the screen is drawn larger (into where the indicator fins are,
/// which aren't drawn), and every thumb key is the size of thumb keys 1, 2 and 5.
enum BoardGeometry {
    /// A key, thumb key, paddle or dpad direction, in the right half's render pixels.
    struct Element {
        let centre: NSPoint
        let size: NSSize
        let rotation: CGFloat // degrees, clockwise on screen
    }

    static let keySize = NSSize(width: 98, height: 98)
    // the keywell, columns inner (LAYOUT 6, the Y column) to outer, rows top (the number row) to bottom: it curves, the
    // outer columns lower
    static let columns: [[(CGFloat, CGFloat)]] = [
        [(577, 262), (577, 376), (577, 494), (577, 614)],
        [(693, 260), (693, 376), (693, 498), (693, 617)],
        [(809, 267), (809, 380), (809, 501), (809, 621)],
        [(924, 271), (924, 384), (924, 504), (921, 623)],
        [(1055, 291), (1046, 405), (1037, 523), (1034, 641)],
        [(1171, 310), (1164, 426), (1156, 544), (1149, 662)],
    ]
    // thumb key 1 (LAYOUT's first of the half's thumb row: Space on the right, Backspace on the left), then round the
    // trackball; all one size
    static let thumbSize = NSSize(width: 82, height: 128)
    static let thumbs: [Element] = [((700, 768), -12), ((618, 835), -12), ((535, 935), -18), ((424, 966), -15), ((326, 848), -15)]
        .map { Element(centre: NSPoint(x: $0.0.0, y: $0.0.1), size: thumbSize, rotation: $0.1) }
    // under the keywell's bottom edge, inner to outer
    static let paddles: [Element] = [800, 900, 1000].map {
        Element(centre: NSPoint(x: $0, y: 706), size: NSSize(width: 90, height: 38), rotation: 0)
    }
    static let dpadCentre = NSPoint(x: 460, y: 716)
    static let dpadReach: CGFloat = 50 // centre to each direction's
    static let dpadButton: CGFloat = 46
    static let trackball = (centre: NSPoint(x: 470, y: 772), radius: CGFloat(88))
    // the top encoders are wheels standing on their edge, seen from above
    static let topUpper = Element(centre: NSPoint(x: 502, y: 262), size: NSSize(width: 58, height: 160), rotation: 0)
    static let topLower = Element(centre: NSPoint(x: 496, y: 444), size: NSSize(width: 54, height: 150), rotation: 0)
    static let ring = (centre: NSPoint(x: 445, y: 815), outer: CGFloat(325), inner: CGFloat(267), from: CGFloat(36), to: CGFloat(228))
    // the screen, 240 x 280 portrait; on the board it's 182 x 230 at (303, 350)
    static let display = NSRect(x: 185, y: 110, width: 276, height: 322)
    // the keywell's frame
    static let frame: [NSPoint] = [(560, 150), (1240, 196), (1280, 232), (1276, 748), (1240, 762), (1000, 762), (560, 706)]
        .map { NSPoint(x: $0.0, y: $0.1) }
    /// The half's extent in render pixels: its inner edge is the ring's.
    static let innerEdge: CGFloat = 112, outerEdge: CGFloat = 1290, top: CGFloat = 100, bottom: CGFloat = 1150
}

/// The whole board, both halves true to life (BoardGeometry), two ways:
/// - a base layer (`shown`): each key with its keycode as a short label and its led colour as the fill, the dpads with
///   their leds, the encoders' two turns. A transparent key shows the bottom layer's (`below`), faint. With `onEdit`
///   set, a click (or Return on the focused part) opens a part for editing (LayerEditor.swift).
/// - an app profile (`slotState` set): every key, dpad and encoder as the profile has it, faint with what it does
///   without one (the bottom layer's key) when the profile doesn't set it; a click opens one (`onSelect`).
/// Each half's screen is drawn as the keyboard draws it, with the layer's name (or the profile's label) in its top row.
/// Pointing at anything shows what it does.
/// A part of a base layer, as layers.json has it: a key (LAYOUT index, and its LEDMAP index if it has a led), a dpad
/// button (its DPADMAP index for the led), or an encoder (0-5, ENCODER_CCW_CW's order).
enum BoardTarget: Equatable {
    case key(index: Int, led: Int?)
    case dpad(index: Int, led: Int?)
    case encoder(Int)
}

final class LayerBoardView: NSView {
    var shown: BaseLayer? { didSet { rebuild() } }
    var below: BaseLayer? { didSet { rebuild() } } // what a transparent key shows
    var colours = LedColours(defines: [:]) { didSet { needsDisplay = true } }
    /// App mode: a profile slot's state (label, led, whether it's set).
    var slotState: ((String) -> BoardView.ControlState)? { didSet { rebuild() } }
    var onSelect: ((String, NSRect) -> Void)?
    /// App mode: what the screens' top row shows (the profile's label, or APP).
    var screenTitle: (() -> String)?
    /// The control whose editor is open, outlined until it closes.
    var openSlot: String? { didSet { needsDisplay = true } }
    /// A base layer being edited (step 4c): a part was clicked, or opened from the keyboard; with its name and where it is.
    var onEdit: ((BoardTarget, String, NSRect) -> Void)? { didSet { needsDisplay = true } }
    /// A base layer's parts that differ from the firmware's compiled layer (the layers overlay), marked with a dot.
    var changed: ((BoardTarget) -> Bool)? { didSet { needsDisplay = true } }
    /// The base layer part whose editor is open (its name), outlined until it closes.
    var openPart: String? { didSet { needsDisplay = true } }
    /// The time the slave's screen shows; tools/render-board fixes it so its renders compare.
    static var now: () -> Date = Date.init
    /// App mode: the part the keyboard moves between (BoardFocus.swift), outlined while the board has the focus.
    private var focused: Int? { didSet { if focused != oldValue { needsDisplay = true } } }

    /// Something drawn, in the right half's render pixels and which half; laid out on screen in draw.
    private struct Part {
        enum Kind {
            case key(index: Int, led: Int?) // LAYOUT index, LEDMAP index
            case dpad(index: Int, led: Int?, direction: Int) // 0 up, 1 right, 2 down, 3 left, 4 press
            case wheel(encoder: Int)
            case ring(encoder: Int)
        }

        let kind: Kind
        let left: Bool
        let element: BoardGeometry.Element
        let name: String
        let slot: String? // the profile slot it is, if a profile can set it
    }

    private var parts: [Part] = []
    // the tooltip follows the part pointed at: the parts overlap (the ring round the thumbs), so one rect each won't do
    private var hover: Int? { didSet { if hover != oldValue { rebuild() } } }
    private var appMode: Bool { slotState != nil }
    /// Whether parts can be clicked: an app profile's slots, or a base layer's parts while it's being edited.
    private var interactive: Bool { appMode || (onEdit != nil && shown.map { !$0.host } == true) }

    /// What a part is in layers.json, for the base layer editor.
    private func target(_ part: Part) -> BoardTarget {
        switch part.kind {
        case .key(let index, let led): return .key(index: index, led: led)
        case .dpad(let index, let led, _): return .dpad(index: index, led: led)
        case .wheel(let encoder), .ring(let encoder): return .encoder(encoder)
        }
    }

    /// Opens a part: an app profile's slot, or a base layer's part.
    private func open(_ i: Int) {
        if appMode {
            if let slot = parts[i].slot { onSelect?(slot, anchor(parts[i])) }
        } else if interactive {
            onEdit?(target(parts[i]), parts[i].name, anchor(parts[i]))
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        buildParts()
        setAccessibilityRole(.group)
        setAccessibilityLabel("Board: the keyboard's keys, encoders and dpads")
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// The board's width over its height, for a constraint.
    static var aspect: CGFloat {
        (2 * (BoardGeometry.outerEdge - BoardGeometry.innerEdge) + gap) / (BoardGeometry.bottom - BoardGeometry.top)
    }

    private func buildParts() {
        typealias E = BoardGeometry.Element
        for left in [true, false] {
            let side = left ? "Left" : "Right"
            let prefix = left ? "L" : "R"
            for row in 0..<4 {
                for column in 0..<6 {
                    // the left half's LAYOUT columns run outer to inner, the right's inner to outer
                    let index = row * 12 + (left ? column : 6 + column)
                    let inner = left ? 5 - column : column
                    let (x, y) = BoardGeometry.columns[inner][row]
                    parts.append(Part(kind: .key(index: index, led: index), left: left,
                                      element: E(centre: NSPoint(x: x, y: y), size: BoardGeometry.keySize, rotation: 0),
                                      name: "\(side) row \(row + 1), column \(column + 1)", slot: slotForLayoutIndex[index]))
                }
            }
            for (i, thumb) in BoardGeometry.thumbs.enumerated() {
                let index = 48 + (left ? 0 : 5) + i
                parts.append(Part(kind: .key(index: index, led: index), left: left, element: thumb, name: "\(side) thumb \(i + 1)",
                                  slot: slotForLayoutIndex[index]))
            }
            // the right half's LAYOUT paddles run inner to outer, the left's outer to inner
            for i in 0..<3 {
                let paddle = BoardGeometry.paddles[left ? 2 - i : i]
                parts.append(Part(kind: .key(index: 58 + (left ? 0 : 3) + i, led: nil), left: left, element: paddle,
                                  name: "\(side) paddle \(i + 1)", slot: slotForLayoutIndex[58 + (left ? 0 : 3) + i]))
            }
            // LAYOUT's dpad order is up, right, down, left, press; DPADMAP's leds go counter-clockwise from 12 o'clock
            let c = BoardGeometry.dpadCentre, r = BoardGeometry.dpadReach, b = BoardGeometry.dpadButton
            let names = ["up", "right", "down", "left", "press"]
            let leds = [0, 3, 2, 1, nil] as [Int?]
            for direction in 0..<5 {
                // the offsets are on screen, not mirrored: the left half's right is still to the right
                let (dx, dy): (CGFloat, CGFloat) = [(0, -r), (r, 0), (0, r), (-r, 0), (0, 0)][direction]
                parts.append(Part(kind: .dpad(index: 64 + (left ? 0 : 5) + direction, led: leds[direction].map { $0 + (left ? 0 : 4) },
                                              direction: direction),
                                  left: left, element: E(centre: NSPoint(x: c.x + dx, y: c.y + dy), size: NSSize(width: b, height: b), rotation: 0),
                                  name: "\(side) dpad \(names[direction])", slot: slotForLayoutIndex[64 + (left ? 0 : 5) + direction]))
            }
            let base = left ? 0 : 3
            parts.append(Part(kind: .wheel(encoder: base), left: left, element: BoardGeometry.topLower, name: "\(side) top encoder, lower",
                              slot: "\(prefix)_TOP_LOWER"))
            parts.append(Part(kind: .wheel(encoder: base + 1), left: left, element: BoardGeometry.topUpper, name: "\(side) top encoder, upper",
                              slot: "\(prefix)_TOP_UPPER"))
            let ring = BoardGeometry.ring
            parts.append(Part(kind: .ring(encoder: base + 2), left: left,
                              element: E(centre: ring.centre, size: NSSize(width: 2 * ring.outer, height: 2 * ring.outer), rotation: 0),
                              name: "\(side) ring encoder", slot: "\(prefix)_RING"))
        }
        // the rings first, so the keys and the dpads they surround are drawn over them and found first
        parts = parts.filter(isRing) + parts.filter { !isRing($0) }
    }

    private func isRing(_ part: Part) -> Bool {
        if case .ring = part.kind { return true }
        return false
    }

    // MARK: layout: render pixels to the view

    private static let gap: CGFloat = 70 // between the halves, in render pixels
    private var gap: CGFloat { Self.gap }
    private var halfWidth: CGFloat { BoardGeometry.outerEdge - BoardGeometry.innerEdge }
    private var scale: CGFloat {
        let w = 2 * halfWidth + gap, h = BoardGeometry.bottom - BoardGeometry.top
        return max(0.1, min(bounds.width / w, bounds.height / h))
    }
    private var origin: NSPoint {
        let w = (2 * halfWidth + gap) * scale, h = (BoardGeometry.bottom - BoardGeometry.top) * scale
        return NSPoint(x: ((bounds.width - w) / 2).rounded(), y: ((bounds.height - h) / 2).rounded())
    }

    /// A render point of a half, in the view.
    private func place(_ p: NSPoint, left: Bool) -> NSPoint {
        let u = p.x - BoardGeometry.innerEdge
        let x = left ? halfWidth - u : halfWidth + gap + u
        return NSPoint(x: origin.x + x * scale, y: origin.y + (p.y - BoardGeometry.top) * scale)
    }

    private func transform(_ element: BoardGeometry.Element, left: Bool) -> AffineTransform {
        let c = place(element.centre, left: left)
        var t = AffineTransform(translationByX: c.x, byY: c.y)
        t.rotate(byDegrees: left ? -element.rotation : element.rotation)
        t.scale(scale)
        return t
    }

    /// A part's outline in the view.
    private func path(_ part: Part) -> NSBezierPath {
        if case .ring = part.kind { return ringPath(left: part.left) }
        let e = part.element
        let rect = NSRect(x: -e.size.width / 2, y: -e.size.height / 2, width: e.size.width, height: e.size.height)
        let radius: CGFloat
        switch part.kind {
        case .dpad, .wheel: radius = e.size.width / 2
        default: radius = 10
        }
        let p = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        p.transform(using: transform(e, left: part.left))
        return p
    }

    private func ringPath(left: Bool) -> NSBezierPath {
        let ring = BoardGeometry.ring
        let c = place(ring.centre, left: left)
        // angles clockwise on screen from 3 o'clock; mirrored, they run from 180 - to to 180 - from
        let (from, to) = left ? (180 - ring.to, 180 - ring.from) : (ring.from, ring.to)
        let p = NSBezierPath()
        // flipped view: NSBezierPath's angles go clockwise on screen when clockwise is false
        p.appendArc(withCenter: c, radius: ring.outer * scale, startAngle: from, endAngle: to, clockwise: false)
        p.appendArc(withCenter: c, radius: ring.inner * scale, startAngle: to, endAngle: from, clockwise: true)
        p.close()
        return p
    }

    // MARK: drawing

    override func draw(_ dirtyRect: NSRect) {
        guard shown != nil || appMode else { return }
        drawCase()
        for (i, part) in parts.enumerated() { draw(part, hovered: i == hover || (part.slot != nil && part.slot == openSlot && interactive)
                                                       || (part.name == openPart && !appMode)) }
        // the rings' labels last, over the keys round them
        for part in parts where isRing(part) { drawRingLabel(part) }
        if let focused, hasFocus {
            let outline = isRing(parts[focused]) ? NSBezierPath(rect: anchor(parts[focused]).insetBy(dx: -3, dy: -3)) : path(parts[focused])
            Theme.accent.setStroke()
            outline.lineWidth = 3
            outline.stroke()
        }
    }

    /// The parts that aren't controls: the keywell's frame, the screen and the trackball.
    private func drawCase() {
        for left in [true, false] {
            let frame = NSBezierPath()
            for (i, p) in BoardGeometry.frame.enumerated() {
                let q = place(p, left: left)
                if i == 0 { frame.move(to: q) } else { frame.line(to: q) }
            }
            frame.close()
            Theme.sidebarBackground.setFill()
            frame.fill()
            Theme.line.setStroke()
            frame.lineWidth = 1
            frame.stroke()

            let d = BoardGeometry.display
            let a = place(d.origin, left: left), b = place(NSPoint(x: d.maxX, y: d.maxY), left: left)
            let screen = NSRect(x: min(a.x, b.x), y: a.y, width: abs(b.x - a.x), height: b.y - a.y)
            // either half can be the master; the right is drawn as it (its trackball tracks faster on the usb side)
            drawScreen(in: screen, master: !left)

            let ball = BoardGeometry.trackball
            let c = place(ball.centre, left: left)
            let r = ball.radius * scale
            let trackball = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            Theme.panelBackground.setFill()
            trackball.fill()
            Theme.line.setStroke()
            trackball.setLineDash([3, 3], count: 2, phase: 0)
            trackball.stroke()
        }
    }

    private var title: String {
        if appMode { return screenTitle?() ?? "APP" }
        return shown?.title ?? ""
    }

    /// The keyboard's screen (ui.c's main screen, 240 x 280): the layer's name in VT323 54 along the top, MOUSE LOCK |
    /// DRAGSCROLL, the sparkle panel (on the slave with the clock over it), and the scan rate | APPSENSE on the master.
    /// In the keyboard's colours, white on black, whatever the look.
    private func drawScreen(in rect: NSRect, master: Bool) {
        let k = rect.width / 240
        func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
            NSRect(x: rect.minX + x * k, y: rect.minY + y * k, width: w * k, height: h * k)
        }
        func vt323(_ size: CGFloat) -> NSFont { NSFont(name: "VT323", size: size * k) ?? .monospacedSystemFont(ofSize: size * k * 0.7, weight: .regular) }
        func centred(_ text: String, _ box: NSRect, _ font: NSFont, _ colour: NSColor = .white) {
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: colour]
            let size = (text as NSString).size(withAttributes: attributes)
            (text as NSString).draw(at: NSPoint(x: box.midX - size.width / 2, y: box.midY - size.height / 2), withAttributes: attributes)
        }
        NSGraphicsContext.saveGraphicsState()
        // the bezel rounds the corners off, about 43 px
        let glass = NSBezierPath(roundedRect: rect, xRadius: 43 * k, yRadius: 43 * k)
        glass.addClip()
        NSColor.black.setFill()
        rect.fill()
        NSColor.white.setFill()
        for b in [r(0, 55, 240, 4), r(0, 95, 240, 4), r(0, 230, 240, 4), r(118, 59, 4, 36)] { b.fill() }
        if master { r(86, 234, 4, 36).fill() }

        // the panel: a sparkle of 8 px cells in the keyboard's palette (or the rainbow), the same pattern every time
        let colours = Theme.keyboardColours.isEmpty
            ? (0..<6).map { NSColor(hue: CGFloat($0) / 6, saturation: 0.9, brightness: 1, alpha: 1) } : Theme.keyboardColours
        var seed: UInt32 = master ? 7 : 11
        for row in 0..<16 {
            for column in 0..<30 {
                seed = seed &* 1_103_515_245 &+ 12345
                guard (seed >> 16) % 9 == 0 else { continue }
                colours[Int((seed >> 8) % UInt32(colours.count))].withAlphaComponent(0.85).setFill()
                r(CGFloat(column) * 8, 99 + CGFloat(row) * 8, 8, 8).intersection(r(0, 99, 240, 131)).fill()
            }
        }
        // the layer's name, as the keyboard draws it: one line, centred, cut off by the screen's edges if it's too long
        centred(title, r(0, 0, 240, 55), vt323(54))
        centred("MOUSE LOCK", r(0, 59, 118, 36), vt323(24))
        centred("DRAGSCROLL", r(122, 59, 118, 36), vt323(24))
        if master {
            centred("SCANS", r(0, 234, 86, 36), vt323(24))
            NSColor(hue: 85 / 255, saturation: 1, brightness: 0.6, alpha: 1).setFill()
            r(90, 234, 150, 36).fill()
            centred("APPSENSE", r(90, 234, 150, 36), vt323(24))
        } else {
            // the clock: Avenir Next Bold, white with a black outline
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm"
            let font = NSFont(name: "AvenirNext-Bold", size: 70 * k) ?? .boldSystemFont(ofSize: 60 * k)
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white, .strokeColor: NSColor.black,
                                                             .strokeWidth: -4]
            let text = formatter.string(from: Self.now()) as NSString
            let size = text.size(withAttributes: attributes)
            let panel = r(0, 99, 240, 131)
            text.draw(at: NSPoint(x: panel.midX - size.width / 2, y: panel.midY - size.height / 2), withAttributes: attributes)
        }
        NSGraphicsContext.restoreGraphicsState()
        Theme.line.setStroke()
        glass.lineWidth = 1
        glass.stroke()
    }

    private func draw(_ part: Part, hovered: Bool) {
        let outline = path(part)
        let look = appearance(of: part)
        let fill = look.led ?? (look.set ? Theme.overridden : Theme.panelBackground)
        fill.setFill()
        outline.fill()
        (hovered ? Theme.highlight : Theme.line).setStroke()
        outline.lineWidth = hovered ? 2.5 : 1
        outline.stroke()
        if !appMode, changed?(target(part)) == true {
            // a dot in the part's top corner: changed from the factory layer
            NSGraphicsContext.saveGraphicsState()
            (transform(part.element, left: part.left) as NSAffineTransform).concat()
            let e = part.element, r = 4 / scale
            let dot = NSRect(x: e.size.width / 2 - 3 * r, y: -e.size.height / 2 + r, width: 2 * r, height: 2 * r)
            Theme.accent.setFill()
            (Theme.isPixel ? NSBezierPath(rect: dot) : NSBezierPath(ovalIn: dot)).fill()
            Theme.line.setStroke()
            let ring = Theme.isPixel ? NSBezierPath(rect: dot) : NSBezierPath(ovalIn: dot)
            ring.lineWidth = 1 / scale
            ring.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }

        let ink = look.led != nil || look.set ? Theme.readable(on: fill) : look.faint ? Theme.faintText : Theme.text
        switch part.kind {
        case .ring:
            break // drawRingLabel, after everything
        case .wheel:
            // along the wheel, read bottom to top
            NSGraphicsContext.saveGraphicsState()
            var t = transform(part.element, left: part.left)
            t.rotate(byDegrees: -90)
            (t as NSAffineTransform).concat()
            let e = part.element
            drawText(look.label, in: NSRect(x: -e.size.height / 2, y: -e.size.width / 2, width: e.size.height, height: e.size.width),
                     colour: ink, size: 11 / scale)
            NSGraphicsContext.restoreGraphicsState()
        default:
            NSGraphicsContext.saveGraphicsState()
            (transform(part.element, left: part.left) as NSAffineTransform).concat()
            let e = part.element
            drawText(look.label, in: NSRect(x: -e.size.width / 2 + 3, y: -e.size.height / 2 + 3, width: e.size.width - 6, height: e.size.height - 6),
                     colour: ink, size: 11 / scale)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// A ring's two turns, in a box over the bottom of the ring.
    private func drawRingLabel(_ part: Part) {
        let look = appearance(of: part)
        let ring = BoardGeometry.ring
        let c = place(ring.centre, left: part.left)
        let mid = (ring.outer + ring.inner) / 2 * scale
        let font = Theme.isPixel ? (NSFont(name: "VT323", size: 15) ?? .monospacedSystemFont(ofSize: 11, weight: .regular))
            : NSFont.systemFont(ofSize: 11, weight: .medium)
        let ink = look.led != nil || look.set ? Theme.readable(on: look.led ?? Theme.overridden) : look.faint ? Theme.faintText : Theme.text
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
        let text = look.label as NSString
        let size = text.size(withAttributes: attributes)
        let box = NSRect(x: c.x - size.width / 2 - 6, y: c.y + mid - size.height / 2 - 3, width: size.width + 12, height: size.height + 6)
        let path = NSBezierPath(roundedRect: box, xRadius: Theme.isPixel ? 0 : 5, yRadius: Theme.isPixel ? 0 : 5)
        (look.led ?? (look.set ? Theme.overridden : Theme.panelBackground)).setFill()
        path.fill()
        let open = appMode && part.slot == openSlot
        (open ? Theme.highlight : Theme.line).setStroke()
        path.lineWidth = open ? 2.5 : 1
        path.stroke()
        text.draw(at: NSPoint(x: box.minX + 6, y: box.minY + 3), withAttributes: attributes)
    }

    /// Centred, wrapping, shrunk to fit; size in the current coordinates.
    private func drawText(_ text: String, in rect: NSRect, colour: NSColor, size: CGFloat) {
        guard !text.isEmpty else { return }
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byWordWrapping
        var pointSize = Theme.isPixel ? size * 1.4 : size
        let minimum = pointSize * 0.5
        var attributes: [NSAttributedString.Key: Any] = [:]
        var bounds = NSRect.zero
        repeat {
            let font = Theme.isPixel ? (NSFont(name: "VT323", size: pointSize) ?? .monospacedSystemFont(ofSize: pointSize * 0.7, weight: .regular))
                : NSFont.systemFont(ofSize: pointSize, weight: .medium)
            attributes = [.font: font, .foregroundColor: colour, .paragraphStyle: style]
            bounds = (text as NSString).boundingRect(with: NSSize(width: rect.width, height: .greatestFiniteMagnitude),
                                                     options: [.usesLineFragmentOrigin], attributes: attributes)
            if bounds.height <= rect.height && bounds.width <= rect.width + 0.5 { break }
            pointSize *= 0.9
        } while pointSize > minimum
        let y = rect.minY + max(0, (rect.height - bounds.height) / 2)
        (text as NSString).draw(with: NSRect(x: rect.minX, y: y, width: rect.width, height: min(bounds.height, rect.height)),
                                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }

    // MARK: what a part shows

    /// What a part looks like: its label, led, whether a profile sets it, and whether its label is faint (a transparent
    /// key showing the bottom layer's, or a profile slot showing what it does without one).
    private struct Look {
        var label: String
        var led: NSColor?
        var set = false
        var faint = false
    }

    private func appearance(of part: Part) -> Look {
        if appMode {
            if let slot = part.slot, let state = slotState?(slot) {
                if state.set || state.led != nil { return Look(label: state.label, led: state.led, set: state.set) }
                return Look(label: state.label, faint: !state.named)
            }
            return Look(label: belowLabel(part) ?? "", faint: true)
        }
        guard let layer = shown else { return Look(label: "") }
        let led = ledName(part).flatMap { name -> NSColor? in
            if case .hsv(let colour)? = colours.colour(name) { return colour }
            return nil
        }
        switch part.kind {
        case .key(let index, _), .dpad(let index, _, _):
            let own = keyLabel(layer.keys[index])
            if own.isEmpty, below?.name != layer.name, let under = belowLabel(part) { return Look(label: under, led: led, faint: true) }
            return Look(label: own, led: led)
        case .ring:
            return Look(label: "ring encoder", led: led) // its turns are in the tooltip
        case .wheel(let encoder):
            let turns = layer.encoders[encoder].map(keyLabel)
            if turns.allSatisfy(\.isEmpty), below?.name != layer.name, let under = belowLabel(part) { return Look(label: under, led: led, faint: true) }
            return Look(label: "⟲ \(turns[0].isEmpty ? "–" : turns[0])  ⟳ \(turns[1].isEmpty ? "–" : turns[1])", led: led)
        }
    }

    /// The bottom layer's label for a part.
    private func belowLabel(_ part: Part) -> String? {
        guard let below else { return nil }
        switch part.kind {
        case .key(let index, _), .dpad(let index, _, _): return keyLabel(below.keys[index])
        case .wheel(let encoder), .ring(let encoder):
            return "⟲ \(keyLabel(below.encoders[encoder][0]))  ⟳ \(keyLabel(below.encoders[encoder][1]))"
        }
    }

    private func ledName(_ part: Part) -> String? {
        guard let layer = shown else { return nil }
        switch part.kind {
        case .key(_, let led?): return led < layer.leds.count ? layer.leds[led] : nil
        case .dpad(_, let led?, _): return led < layer.dpad.count ? layer.dpad[led] : nil
        case .wheel(let encoder), .ring(let encoder): return encoder < layer.encoderLeds.count ? layer.encoderLeds[encoder][0] : nil // its own
        default: return nil
        }
    }

    private func help(_ part: Part) -> String {
        var lines = [part.name]
        if appMode {
            if let slot = part.slot, let state = slotState?(slot), !state.summary.isEmpty { lines.append(state.summary) }
            return lines.joined(separator: "\n")
        }
        guard let layer = shown else { return part.name }
        switch part.kind {
        case .key(let index, _), .dpad(let index, _, _):
            let own = layer.keys[index]
            lines.append(own == "_______" && below != nil && below?.name != layer.name
                ? "\(own) (transparent: \(below!.keys[index]) from \(below!.title))" : own)
        case .wheel(let encoder), .ring(let encoder):
            lines.append("counter-clockwise: \(layer.encoders[encoder][0])")
            lines.append("clockwise: \(layer.encoders[encoder][1])")
            if encoder < layer.encoderLeds.count {
                let leds = layer.encoderLeds[encoder]
                lines.append("leds: \(leds[0]), turning ⟲ \(leds[1]), ⟳ \(leds[2])")
            }
        }
        if case .key = part.kind, let led = ledName(part) { lines.append("led: \(led)") }
        if case .dpad = part.kind, let led = ledName(part) { lines.append("led: \(led)") }
        if changed?(target(part)) == true { lines.append("changed from the factory layout") }
        return lines.joined(separator: "\n")
    }

    // MARK: pointing

    private func rebuild() {
        needsDisplay = true
        toolTip = hover.map { help(parts[$0]) }
    }

    private func part(at point: NSPoint) -> Int? {
        // the last drawn is on top
        parts.indices.reversed().first { path(parts[$0]).contains(point) }
    }

    /// Where a part is in the view, for its popover.
    private func anchor(_ part: Part) -> NSRect {
        guard isRing(part) else { return path(part).bounds }
        let ring = BoardGeometry.ring
        let c = place(ring.centre, left: part.left)
        let mid = (ring.outer + ring.inner) / 2 * scale
        return NSRect(x: c.x - 20, y: c.y + mid - 10, width: 40, height: 20)
    }

    override func mouseDown(with event: NSEvent) {
        guard interactive, let i = part(at: convert(event.locationInWindow, from: nil)), parts[i].slot != nil else { return }
        focused = i
        window?.makeFirstResponder(self)
        open(i)
    }

    // MARK: keyboard

    /// The parts a profile can set, in Tab's order: editorSlots' (the left half's keys row by row, then the right's,
    /// the thumbs, the paddles, the dpads, the encoders), not the order they're drawn in.
    private var slotParts: [Int] {
        let order = Dictionary(editorSlots.enumerated().map { ($1.name, $0) }, uniquingKeysWith: { a, _ in a })
        return parts.indices.filter { parts[$0].slot != nil }.sorted { (order[parts[$0].slot!] ?? .max, $0) < (order[parts[$1].slot!] ?? .max, $1) }
    }
    private var hasFocus: Bool { window?.firstResponder === self && window?.isKeyWindow == true }

    override var acceptsFirstResponder: Bool { interactive }
    override var canBecomeKeyView: Bool { interactive && !isHiddenOrHasHiddenAncestor }

    override func becomeFirstResponder() -> Bool {
        // from the window's Tab, the first control; ⇧Tab, the last
        if focused == nil || parts[focused!].slot == nil {
            let back = NSApp.currentEvent?.type == .keyDown && NSApp.currentEvent?.modifierFlags.contains(.shift) == true
            focused = back ? slotParts.last : slotParts.first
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
        let slots = slotParts
        guard interactive, !slots.isEmpty else { return super.keyDown(with: event) }
        let at = focused.flatMap { slots.firstIndex(of: $0) }
        switch BoardMove(event) {
        case .next:
            guard let at, at + 1 < slots.count else { return window?.selectNextKeyView(self) ?? () }
            focused = slots[at + 1]
        case .previous:
            guard let at, at > 0 else { return window?.selectPreviousKeyView(self) ?? () }
            focused = slots[at - 1]
        case .open:
            guard let f = focused, parts[f].slot != nil else { return }
            open(f)
        case .none:
            super.keyDown(with: event)
        case let move:
            guard let at else { focused = slots.first; return }
            let centres = slots.map { NSPoint(x: anchor(parts[$0]).midX, y: anchor(parts[$0]).midY) }
            if let i = nearestControl(from: at, move, centres: centres) { focused = slots[i] }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        hover = part(at: convert(event.locationInWindow, from: nil))
        let clickable = interactive && hover.map { parts[$0].slot != nil } == true
        (clickable ? NSCursor.pointingHand : NSCursor.arrow).set()
    }

    override func mouseExited(with event: NSEvent) {
        hover = nil
        NSCursor.arrow.set()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    // MARK: accessibility

    override func accessibilityChildren() -> [Any]? {
        guard interactive else { return nil }
        return parts.filter { $0.slot != nil }.map { part in
            let element = PressElement()
            element.setAccessibilityRole(.button)
            element.setAccessibilityLabel(help(part))
            element.setAccessibilityParent(self)
            element.setAccessibilityFrameInParentSpace(anchor(part))
            element.press = { [weak self] in
                guard let self, let i = self.parts.firstIndex(where: { $0.name == part.name }) else { return }
                self.open(i)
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
