import AppKit

/// Where everything is on the board, true to life: measured off a top-down render of the right half
/// (docs/board/mk22-right-top-view.png, in its pixels, about 6 to the mm), the left half its mirror. Indexes are
/// LAYOUT's (keymap order), LEDMAP's and the encoders' (left top lower, left top upper, left ring, then the right's).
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
    // trackball; every thumb cap is 1.5U (the readme's FKcaps XDA), the keys' width by one and a half of their length. On
    // the board thumb 1 stands in front of thumb 2, so it's drawn over it
    static let thumbSize = NSSize(width: 98, height: 153)
    static let thumbs: [Element] = [((700, 768), -12), ((618, 835), -12), ((535, 935), -18), ((424, 966), -15), ((326, 848), -15)]
        .map { Element(centre: NSPoint(x: $0.0.0, y: $0.0.1), size: thumbSize, rotation: $0.1) }
    // under the keywell's bottom edge, inner to outer
    static let paddles: [Element] = [800, 900, 1000].map {
        Element(centre: NSPoint(x: $0, y: 706), size: NSSize(width: 90, height: 38), rotation: 0)
    }
    static let dpadCentre = NSPoint(x: 460, y: 716)
    static let dpadReach: CGFloat = 50 // centre to each direction's
    static let dpadButton: CGFloat = 46
    // the dpad's round cap sitting on the trackball: the four directions are its quarters, the press its centre
    static let dpadCap: CGFloat = 76, dpadPress: CGFloat = 24 // radii
    static let trackball = (centre: NSPoint(x: 470, y: 772), radius: CGFloat(88))
    // the top encoders are wheels standing on their edge, seen from above. On the board they stand about 25 px further out,
    // over the inner key column; here they keep clear of it, and overlap the screen's edge instead
    static let topUpper = Element(centre: NSPoint(x: 502, y: 262), size: NSSize(width: 58, height: 160), rotation: 0)
    static let topLower = Element(centre: NSPoint(x: 496, y: 444), size: NSSize(width: 54, height: 150), rotation: 0)
    static let ring = (centre: NSPoint(x: 445, y: 815), outer: CGFloat(325), inner: CGFloat(267), from: CGFloat(36), to: CGFloat(228))
    // the screen's glass, blacked out (the board doesn't show what's on it)
    static let display = NSRect(x: 303, y: 350, width: 182, height: 230)
    // the keywell's frame: the well the keys sit in
    static let frame: [NSPoint] = [(560, 150), (1240, 196), (1280, 232), (1276, 748), (1240, 762), (1000, 762), (560, 706)]
        .map { NSPoint(x: $0.0, y: $0.1) }
    // the shell, as three bodies drawn as one: the neck holding the fins, the screen and the top encoders; the keywell's
    // surround; and the housing round the ring. The render has no shell, so these follow the photos round its parts.
    static let neck: [NSPoint] = [(165, 70), (260, 38), (420, 40), (560, 110), (610, 150), (610, 560), (520, 640), (260, 640),
                                  (215, 470), (170, 260)].map { NSPoint(x: $0.0, y: $0.1) }
    static let surround: [NSPoint] = [(560, 118), (1300, 150), (1330, 180), (1345, 770), (1300, 800), (1000, 800), (760, 760),
                                      (560, 730)].map { NSPoint(x: $0.0, y: $0.1) }
    static let housing = (centre: NSPoint(x: 445, y: 815), radius: CGFloat(345))
    // under the shell, cut off by the board's edges: the palm rest over the thumbs' outer side, the wing along the outer edge
    static let palmRest: [NSPoint] = [(736, 690), (1012, 690), (1020, 800), (1267, 814), (1336, 830), (1336, 1600), (605, 1600),
                                      (694, 1200)].map { NSPoint(x: $0.0, y: $0.1) }
    static let wing: [NSPoint] = [(1300, 112), (1545, 124), (1650, 650), (1650, 900), (1430, 920), (1330, 795)]
        .map { NSPoint(x: $0.0, y: $0.1) }
    // the indicator fins, back to front (the front one, nearest the screen, is the layer fin), on their tray
    static let fins: [Element] = [((300, 88), 240), ((325, 150), 225), ((348, 210), 210), ((370, 270), 195)]
        .map { Element(centre: NSPoint(x: $0.0.0, y: $0.0.1), size: NSSize(width: $0.1, height: 46), rotation: 9) }
    static let finTray: [NSPoint] = [(180, 52), (420, 70), (480, 120), (460, 320), (270, 310), (200, 200)]
        .map { NSPoint(x: $0.0, y: $0.1) }
    /// The half's extent in render pixels, what the board shows of it: its inner edge is the housing's.
    static let innerEdge: CGFloat = 92, outerEdge: CGFloat = 1380, top: CGFloat = 32, bottom: CGFloat = 1172
}

/// The whole board, both halves true to life (BoardGeometry), two ways:
/// - a base layer (`shown`): each key a dark cap with its keycode as a short label and its led as a bar along the top,
///   the dpads with their leds as arrows, the encoders lit in their colour with their two turns. A transparent key shows the bottom layer's (`below`), faint. With `onEdit`
///   set, a click (or Return on the focused part) opens a part for editing (LayerEditor.swift).
/// - an app profile (`slotState` set): every key, dpad and encoder as the profile has it, faint with what it does
///   without one (the bottom layer's key) when the profile doesn't set it; a click opens one (`onSelect`).
/// Each half's screen is blacked out; the layer's name (or the profile's label) is in the title bar across the top.
/// Pointing at anything shows what it does. In an 8-bit look it's drawn on a pixel grid (`draw`), its text sharp over it.
///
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
    /// App mode: the profile's colour, for the layer fin; nil for none (the firmware's `LAYER_APP_COLOUR`, white).
    var layerColour: (() -> NSColor?)? { didSet { needsDisplay = true } }
    /// App mode: the profile's label for the title bar, or APP without one.
    var screenTitle: (() -> String)?
    /// The control whose editor is open, outlined until it closes.
    var openSlot: String? { didSet { needsDisplay = true } }
    /// A base layer being edited (step 4c): a part was clicked, or opened from the keyboard; with its name and where it is.
    var onEdit: ((BoardTarget, String, NSRect) -> Void)? { didSet { needsDisplay = true } }
    /// A base layer's parts that differ from the firmware's compiled layer (the layers overlay), marked with a dot.
    var changed: ((BoardTarget) -> Bool)? { didSet { needsDisplay = true } }
    /// The base layer part whose editor is open (its name), outlined until it closes.
    var openPart: String? { didSet { needsDisplay = true } }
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
        (2 * (BoardGeometry.outerEdge - BoardGeometry.innerEdge) + gap) / (BoardGeometry.bottom - BoardGeometry.top + titleBar)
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
            // thumb 1 last, so it's drawn over thumb 2 and found first, as it stands in front of it
            for (i, thumb) in BoardGeometry.thumbs.enumerated().reversed() {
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
    private static let titleBar: CGFloat = 64 // the title bar along the top, in render pixels
    private var gap: CGFloat { Self.gap }
    private var halfWidth: CGFloat { BoardGeometry.outerEdge - BoardGeometry.innerEdge }
    private var scale: CGFloat {
        let w = 2 * halfWidth + gap, h = BoardGeometry.bottom - BoardGeometry.top + Self.titleBar
        return max(0.1, min(bounds.width / w, bounds.height / h))
    }
    private var origin: NSPoint {
        let w = (2 * halfWidth + gap) * scale, h = (BoardGeometry.bottom - BoardGeometry.top + Self.titleBar) * scale
        return NSPoint(x: ((bounds.width - w) / 2).rounded(), y: ((bounds.height - h) / 2).rounded())
    }

    /// A render point of a half, in the view.
    private func place(_ p: NSPoint, left: Bool) -> NSPoint {
        let u = p.x - BoardGeometry.innerEdge
        let x = left ? halfWidth - u : halfWidth + gap + u
        return NSPoint(x: origin.x + x * scale, y: origin.y + (Self.titleBar + p.y - BoardGeometry.top) * scale)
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
        if case .dpad(_, _, let direction) = part.kind { return dpadPath(direction: direction, left: part.left) }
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

    /// A dpad direction's quarter of the cap (on screen: the left half's right is still to the right), or the press's centre.
    private func dpadPath(direction: Int, left: Bool) -> NSBezierPath {
        let c = place(BoardGeometry.dpadCentre, left: left)
        let outer = BoardGeometry.dpadCap * scale, inner = BoardGeometry.dpadPress * scale
        guard direction < 4 else { return NSBezierPath(ovalIn: NSRect(x: c.x - inner, y: c.y - inner, width: 2 * inner, height: 2 * inner)) }
        // flipped view: 0 points right, 90 down; up, right, down, left, a hair apart
        let middle: CGFloat = [270, 0, 90, 180][direction], half: CGFloat = 43
        let p = NSBezierPath()
        p.appendArc(withCenter: c, radius: outer, startAngle: middle - half, endAngle: middle + half, clockwise: false)
        p.appendArc(withCenter: c, radius: inner + 2, startAngle: middle + half, endAngle: middle - half, clockwise: true)
        p.close()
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

    /// In an 8-bit look the board is drawn on a pixel grid: everything but the text into a bitmap of one pixel per
    /// `artPixel` render pixels (about 1 mm), without antialiasing, then scaled up without smoothing; the text, recorded
    /// as it's drawn (`text`), goes over it at full resolution so it stays readable. The System look draws it smooth.
    private static let artPixel: CGFloat = 6
    /// While the pixel grid is drawn: the bitmap's base transform, and the text waiting to go over it.
    private var recording: CGAffineTransform?
    private var recorded: [(CGAffineTransform, () -> Void)] = []

    /// Draws text now, or on the pixel grid, records it with where it is (the current transform, in the view's terms)
    /// for after the bitmap.
    private func text(_ draw: @escaping () -> Void) {
        guard let base = recording, let context = NSGraphicsContext.current?.cgContext else { return draw() }
        recorded.append((context.ctm.concatenating(base.inverted()), draw))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard shown != nil || appMode else { return }
        guard Theme.isPixel, let view = NSGraphicsContext.current else { return drawBoard() }
        // view points per art pixel, a whole number of the screen's pixels so every block is the same size
        let backing = window?.backingScaleFactor ?? 2
        let px = max(1, (Self.artPixel * scale * backing).rounded()) / backing
        let w = Int((bounds.width / px).rounded(.up)), h = Int((bounds.height / px).rounded(.up))
        guard w > 0, h > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return drawBoard() }
        // the bitmap in the view's terms: flipped, one art pixel to px points
        bitmap.translateBy(x: 0, y: CGFloat(h))
        bitmap.scaleBy(x: 1 / px, y: -1 / px)
        let art = NSGraphicsContext(cgContext: bitmap, flipped: true)
        art.shouldAntialias = false
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = art
        recording = bitmap.ctm
        recorded = []
        drawBoard()
        recording = nil
        NSGraphicsContext.restoreGraphicsState()
        guard let image = bitmap.makeImage() else { return }
        let context = view.cgContext
        context.saveGState()
        context.interpolationQuality = .none
        // the view is flipped and the image isn't
        context.translateBy(x: 0, y: CGFloat(h) * px)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(w) * px, height: CGFloat(h) * px))
        context.restoreGState()
        for (transform, draw) in recorded {
            context.saveGState()
            context.concatenate(transform)
            draw()
            context.restoreGState()
        }
        recorded = []
    }

    private func drawBoard() {
        drawTitleBar()
        drawCase()
        for (i, part) in parts.enumerated() { draw(part, hovered: i == hover || (part.slot != nil && part.slot == openSlot && interactive)
                                                       || (part.name == openPart && !appMode)) }
        if let focused, hasFocus {
            let outline = path(parts[focused])
            Theme.accent.setStroke()
            outline.lineWidth = 3
            outline.stroke()
        }
    }

    /// The parts that aren't controls: the palm rest and wing, the shell, the keywell's frame, the screen and the trackball.
    private func drawCase() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let background = Theme.windowBackground, ink = Theme.text
        let shell = background.blended(withFraction: dark ? 0.28 : 0.35, of: ink) ?? Theme.sidebarBackground
        let shellEdge = shell.blended(withFraction: 0.45, of: ink) ?? Theme.line
        let well = shell.blended(withFraction: 0.45, of: .black) ?? Theme.panelBackground
        let under = background.blended(withFraction: dark ? 0.5 : 0.85, of: .black) ?? .black // the palm rest and wing: black
        func polygon(_ points: [NSPoint], left: Bool) -> NSBezierPath {
            let p = NSBezierPath()
            for (i, point) in points.enumerated() {
                let q = place(point, left: left)
                if i == 0 { p.move(to: q) } else { p.line(to: q) }
            }
            p.close()
            return p
        }
        for left in [true, false] {
            // each half shows only its own part: the palm rest, wing and housing are cut off at its edges
            NSGraphicsContext.saveGraphicsState()
            let inner = place(NSPoint(x: BoardGeometry.innerEdge, y: BoardGeometry.top), left: left)
            let outer = place(NSPoint(x: BoardGeometry.outerEdge, y: BoardGeometry.bottom), left: left)
            NSBezierPath(rect: NSRect(x: min(inner.x, outer.x), y: inner.y, width: abs(outer.x - inner.x), height: outer.y - inner.y)).addClip()

            for points in [BoardGeometry.palmRest, BoardGeometry.wing] {
                let p = polygon(points, left: left)
                under.setFill()
                p.fill()
                under.blended(withFraction: 0.3, of: shellEdge)?.setStroke()
                p.lineWidth = 1
                p.stroke()
            }
            let h = BoardGeometry.housing
            let hc = place(h.centre, left: left)
            let bodies = [polygon(BoardGeometry.neck, left: left), polygon(BoardGeometry.surround, left: left),
                          NSBezierPath(ovalIn: NSRect(x: hc.x - h.radius * scale, y: hc.y - h.radius * scale, width: 2 * h.radius * scale,
                                                      height: 2 * h.radius * scale))]
            // every body's outline first, then every fill over them, so only the outline of the whole shows
            shellEdge.setStroke()
            for body in bodies {
                body.lineWidth = 3
                body.stroke()
            }
            shell.setFill()
            bodies.forEach { $0.fill() }
            // the keywell and the bowl inside the ring, darker
            well.setFill()
            polygon(BoardGeometry.frame, left: left).fill()
            let ring = BoardGeometry.ring, rc = place(ring.centre, left: left), bowl = ring.inner * scale
            NSBezierPath(ovalIn: NSRect(x: rc.x - bowl, y: rc.y - bowl, width: 2 * bowl, height: 2 * bowl)).fill()

            // the fins: the front one in the layer's colour, as the firmware's layer fin; the others light only for a held
            // shift, cmd or the automouse, so they're unlit here
            polygon(BoardGeometry.finTray, left: left).fill()
            let unlit = shell.blended(withFraction: 0.35, of: .white) ?? shell
            for (i, fin) in BoardGeometry.fins.enumerated() {
                let colour = i == BoardGeometry.fins.count - 1 ? finColour : unlit
                let p = NSBezierPath(roundedRect: NSRect(x: -fin.size.width / 2, y: -fin.size.height / 2, width: fin.size.width,
                                                         height: fin.size.height), xRadius: 22, yRadius: 22)
                p.transform(using: transform(fin, left: left))
                colour.setFill()
                p.fill()
                (colour.blended(withFraction: 0.5, of: .black) ?? shellEdge).setStroke()
                p.lineWidth = 1
                p.stroke()
            }
            NSGraphicsContext.restoreGraphicsState()

            let d = BoardGeometry.display
            let a = place(d.origin, left: left), b = place(NSPoint(x: d.maxX, y: d.maxY), left: left)
            let screen = NSRect(x: min(a.x, b.x), y: a.y, width: abs(b.x - a.x), height: b.y - a.y)
            let glass = NSBezierPath(roundedRect: screen, xRadius: 0.18 * screen.width, yRadius: 0.18 * screen.width)
            NSColor.black.setFill() // the glass is black whatever the look
            glass.fill()
            Theme.line.setStroke()
            glass.lineWidth = 1
            glass.stroke()

            let ball = BoardGeometry.trackball
            let c = place(ball.centre, left: left)
            let r = ball.radius * scale
            let trackball = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            // the ball, silver, with a highlight low on its outer side (the dpad's cap covers its top)
            let silver = shell.blended(withFraction: 0.35, of: .white) ?? shell
            silver.setFill()
            trackball.fill()
            let shine = NSPoint(x: c.x + (left ? 1 : -1) * 0.3 * r, y: c.y + 0.45 * r), sr = 0.28 * r
            (silver.blended(withFraction: 0.4, of: .white) ?? silver).setFill()
            NSBezierPath(ovalIn: NSRect(x: shine.x - sr, y: shine.y - sr, width: 2 * sr, height: 2 * sr)).fill()
            shellEdge.setStroke()
            trackball.lineWidth = 1
            trackball.stroke()

            // the dpad's cap on the ball; its directions and press are parts, drawn over it
            let dc = place(BoardGeometry.dpadCentre, left: left), dr = BoardGeometry.dpadCap * scale
            let dpad = NSBezierPath(ovalIn: NSRect(x: dc.x - dr, y: dc.y - dr, width: 2 * dr, height: 2 * dr))
            cap.body.setFill()
            dpad.fill()
            cap.edge.setStroke()
            dpad.lineWidth = 1
            dpad.stroke()
        }
    }

    /// The layer fin's colour: the layer's `LAYER_<name>_COLOUR`, or in app mode the profile's (white without one).
    private var finColour: NSColor {
        if appMode { return layerColour?() ?? .white }
        if let layer = shown, case .hsv(let colour)? = colours.colour("LAYER_\(layer.title)_COLOUR") { return colour }
        return .white
    }

    private var title: String {
        if appMode {
            let label = screenTitle?() ?? "APP"
            return label == "APP" ? "APP" : "APP: \(label)"
        }
        return shown?.title ?? ""
    }

    /// The bar across the top: the board, then the layer (or the profile) shown.
    private func drawTitleBar() {
        let bar = NSRect(x: origin.x, y: origin.y, width: (2 * halfWidth + gap) * scale, height: Self.titleBar * scale)
        Theme.sidebarBackground.setFill()
        bar.fill()
        Theme.line.setFill()
        NSRect(x: bar.minX, y: bar.maxY - 1, width: bar.width, height: 1).fill()
        let size = 44 * scale
        let font = NSFont(name: "VT323", size: size) ?? .monospacedSystemFont(ofSize: size * 0.7, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Theme.text]
        let text = "ARCBOARD MK22  ·  \(title.uppercased())" as NSString
        let height = text.size(withAttributes: attributes).height
        self.text { text.draw(at: NSPoint(x: bar.minX + 16 * self.scale, y: bar.midY - height / 2), withAttributes: attributes) }
    }

    /// A key's cap, as on the board: dark, its led showing through as a bar along the top edge, the legend under it.
    /// An app profile's slot that it sets has a notch in the accent colour in the top corner and a bright legend.
    private struct Cap {
        let body, edge, face, legend, faint: NSColor
        /// The notch and the hover outline: a light look's accent and highlight are near-black, lost on a dark cap.
        let accent, hover: NSColor
    }

    private var cap: Cap {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let black = Theme.windowBackground.blended(withFraction: 0.85, of: .black) ?? .black
        let body = black.blended(withFraction: 0.08, of: Theme.text) ?? black
        let legend = dark ? Theme.text : (Theme.windowBackground.blended(withFraction: 0.6, of: .white) ?? .white)
        return Cap(body: body, edge: black.blended(withFraction: 0.5, of: Theme.text) ?? Theme.line,
                   face: body.blended(withFraction: 0.06, of: legend) ?? body, legend: legend,
                   faint: legend.blended(withFraction: 0.55, of: body) ?? Theme.faintText,
                   accent: dark ? Theme.accent : Theme.overridden, hover: dark ? Theme.highlight : Theme.overridden)
    }

    private func drawCap(_ part: Part, look: Look, outline: NSBezierPath, hovered: Bool) {
        let cap = self.cap, e = part.element
        cap.body.setFill()
        outline.fill()
        (hovered ? cap.hover : cap.edge).setStroke()
        outline.lineWidth = hovered ? 2.5 : 1
        outline.stroke()
        NSGraphicsContext.saveGraphicsState()
        (transform(e, left: part.left) as NSAffineTransform).concat()
        let w = e.size.width, h = e.size.height
        // the top face, inset from the cap's sides
        cap.face.setFill()
        NSBezierPath(roundedRect: NSRect(x: -w / 2 + 11, y: -h / 2 + 11, width: w - 22, height: h - 24), xRadius: 8, yRadius: 8).fill()
        let barred = look.led != nil && h > 60 // the paddles have no led
        if let led = look.led, barred {
            let bar = NSRect(x: -w / 4, y: -h / 2 + 15, width: w / 2, height: 12)
            led.withAlphaComponent(0.35).setFill()
            NSBezierPath(roundedRect: bar.insetBy(dx: -6, dy: -5), xRadius: 6, yRadius: 6).fill()
            led.setFill()
            NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3).fill()
        }
        let marked = appMode && (look.set || look.led != nil)
        if marked {
            let notch = NSBezierPath()
            notch.move(to: NSPoint(x: -w / 2 + 4, y: -h / 2 + 4))
            notch.line(to: NSPoint(x: -w / 2 + 34, y: -h / 2 + 4))
            notch.line(to: NSPoint(x: -w / 2 + 4, y: -h / 2 + 34))
            notch.close()
            cap.accent.setFill()
            notch.fill()
        }
        let ink = look.faint || (appMode && !marked) ? cap.faint : cap.legend
        let top: CGFloat = barred || h > 60 ? 30 : 3
        drawText(look.label, in: NSRect(x: -w / 2 + 5, y: -h / 2 + top, width: w - 10, height: h - top - 6), colour: ink, size: 11 / scale)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// The keymap config.h's colour for each encoder below the bottom layer, in the encoders' order.
    private static let encoderDefaults = ["LEFT_ENC1_COLOUR", "LEFT_ENC2_COLOUR", "LEFT_RING_COLOUR",
                                          "RIGHT_ENC1_COLOUR", "RIGHT_ENC2_COLOUR", "RIGHT_RING_COLOUR"]

    /// An encoder's still colour as the firmware finds it (`encoder_leds.c`): the top layer's own, `___t___` on down the
    /// stack, `___b___` or nothing set on any layer config.h's; nil when it's off (`___o___`).
    private func encoderColour(_ encoder: Int, stack: [BaseLayer]) -> NSColor? {
        func fallback() -> NSColor? {
            if case .hsv(let colour)? = colours.colour(Self.encoderDefaults[encoder]) { return colour }
            return nil
        }
        for layer in stack where encoder < layer.encoderLeds.count {
            switch colours.colour(layer.encoderLeds[encoder][0]) {
            case .transparent?: continue
            case .off?: return nil
            case .hsv(let colour)?: return colour
            case .base?, nil: return fallback()
            }
        }
        return fallback()
    }

    /// A top encoder or the ring, lit in its still colour: the ring a glowing arc, a top encoder a wheel with its knurling.
    private func drawEncoder(_ part: Part, encoder: Int, look: Look, outline: NSBezierPath, hovered: Bool) {
        let stack = appMode ? [below].compactMap { $0 } : [shown, below].compactMap { $0 }
        let lit = appMode ? (look.led ?? encoderColour(encoder, stack: stack)) : encoderColour(encoder, stack: stack)
        let cap = self.cap
        let colour = lit.map { isRing(part) ? ($0.blended(withFraction: 0.15, of: .white) ?? $0) : $0 } ?? cap.body
        colour.setFill()
        outline.fill()
        if !isRing(part) {
            // the knurling: darker bands across the wheel
            NSGraphicsContext.saveGraphicsState()
            outline.addClip()
            (transform(part.element, left: part.left) as NSAffineTransform).concat()
            (colour.blended(withFraction: 0.18, of: .black) ?? colour).setFill()
            let e = part.element
            for y in stride(from: -e.size.height / 2 + 12, to: e.size.height / 2, by: 24) {
                NSRect(x: -e.size.width / 2, y: y, width: e.size.width, height: 5).fill()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        // an app profile's encoder that it sets is outlined in the accent colour
        let marked = appMode && (look.set || look.led != nil)
        (hovered ? cap.hover : marked ? cap.accent : (colour.blended(withFraction: 0.5, of: .black) ?? Theme.line)).setStroke()
        outline.lineWidth = hovered || marked ? 2.5 : 1
        outline.stroke()
        guard case .wheel = part.kind else { return } // the ring has no label: what it does is in its tooltip
        // along the wheel, read bottom to top
        let ink = Theme.readable(on: colour)
        NSGraphicsContext.saveGraphicsState()
        var t = transform(part.element, left: part.left)
        t.rotate(byDegrees: -90)
        (t as NSAffineTransform).concat()
        let e = part.element
        drawText(look.label, in: NSRect(x: -e.size.height / 2, y: -e.size.width / 2, width: e.size.height, height: e.size.width),
                 colour: look.faint || (appMode && !marked) ? (ink.blended(withFraction: 0.45, of: colour) ?? ink) : ink, size: 11 / scale)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A dpad direction: its led as an arrow on the cap, pointing its way; the press a raised button in the middle. What
    /// each does is in the tooltip: there's no room for a label. An app profile's set direction is outlined in the accent.
    private func drawDpad(_ part: Part, direction: Int, look: Look, outline: NSBezierPath, hovered: Bool) {
        let cap = self.cap
        let marked = appMode && (look.set || look.led != nil)
        if direction == 4 {
            cap.face.setFill()
            outline.fill()
        } else {
            let c = place(BoardGeometry.dpadCentre, left: part.left)
            let (dx, dy): (CGFloat, CGFloat) = [(0, -1), (1, 0), (0, 1), (-1, 0)][direction]
            let tip = 64 * scale, base = 40 * scale, side = 18 * scale
            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: c.x + dx * tip, y: c.y + dy * tip))
            arrow.line(to: NSPoint(x: c.x + dx * base - dy * side, y: c.y + dy * base + dx * side))
            arrow.line(to: NSPoint(x: c.x + dx * base + dy * side, y: c.y + dy * base - dx * side))
            arrow.close()
            let faint = look.faint || (appMode && !marked)
            (look.led ?? (faint ? cap.faint : cap.legend).withAlphaComponent(look.led == nil ? 0.35 : 1)).setFill()
            arrow.fill()
        }
        guard hovered || marked || direction == 4 else { return }
        (hovered ? cap.hover : marked ? cap.accent : cap.edge).setStroke()
        outline.lineWidth = hovered || marked ? 2 : 1
        outline.stroke()
    }

    private func draw(_ part: Part, hovered: Bool) {
        let outline = path(part)
        let look = appearance(of: part)
        let onCap: Bool // a key or the dpad: a dark cap
        switch part.kind {
        case .key:
            onCap = true
            drawCap(part, look: look, outline: outline, hovered: hovered)
        case .wheel(let encoder), .ring(let encoder):
            onCap = false
            drawEncoder(part, encoder: encoder, look: look, outline: outline, hovered: hovered)
        case .dpad(_, _, let direction):
            onCap = true
            drawDpad(part, direction: direction, look: look, outline: outline, hovered: hovered)
        }
        if !appMode, changed?(target(part)) == true {
            // a dot in the part's top corner: changed from the factory layer
            NSGraphicsContext.saveGraphicsState()
            (transform(part.element, left: part.left) as NSAffineTransform).concat()
            let e = part.element, r = 4 / scale
            let dot = NSRect(x: e.size.width / 2 - 3 * r, y: -e.size.height / 2 + r, width: 2 * r, height: 2 * r)
            (onCap ? cap.accent : Theme.accent).setFill() // a light look's accent is lost on a dark cap
            (Theme.isPixel ? NSBezierPath(rect: dot) : NSBezierPath(ovalIn: dot)).fill()
            Theme.line.setStroke()
            let ring = Theme.isPixel ? NSBezierPath(rect: dot) : NSBezierPath(ovalIn: dot)
            ring.lineWidth = 1 / scale
            ring.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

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
        let box = NSRect(x: rect.minX, y: y, width: rect.width, height: min(bounds.height, rect.height))
        self.text { (text as NSString).draw(with: box, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes) }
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
            return Look(label: "", led: led) // unlabelled: its turns are in the tooltip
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
            if let slot = part.slot, let state = slotState?(slot) {
                // a ring's name, which a profile can give it ("volume"), is shown only here
                if isRing(part), state.named { lines[0] += ": \(state.label)" }
                if !state.summary.isEmpty { lines.append(state.summary) }
            }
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
        // a ring's popover opens from the middle of its bottom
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
