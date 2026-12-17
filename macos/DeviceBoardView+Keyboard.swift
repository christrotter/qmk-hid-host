import AppKit

/// The mk22's case, from its definition's `case` (devices/arcboard_mk22.json): measured off a top-down render of the right
/// half (docs/board/mk22-right-top-view.png, in its pixels, about 6 to the mm), the left half its mirror.
struct KeyboardCase {
    typealias Ring = (centre: NSPoint, outer: CGFloat, inner: CGFloat, from: CGFloat, to: CGFloat)

    let dpadCentre: NSPoint
    // the dpad's round cap sitting on the trackball: the four directions are its quarters, the press its centre
    let dpadCap: CGFloat, dpadPress: CGFloat // radii
    let trackball: (centre: NSPoint, radius: CGFloat)
    /// The ring encoder's arc (both halves have the same, mirrored): the first ring part's.
    let ring: Ring
    // the screen's glass, blacked out (the board doesn't show what's on it)
    let display: NSRect
    // the keywell's frame: the well the keys sit in
    let frame: [NSPoint]
    // the shell, as three bodies drawn as one: the neck holding the fins, the screen and the top encoders; the keywell's
    // surround; and the housing round the ring. The render has no shell, so these follow the photos round its parts.
    let neck: [NSPoint], surround: [NSPoint]
    let housing: (centre: NSPoint, radius: CGFloat)
    // under the shell, cut off by the board's edges: the palm rest over the thumbs' outer side, the wing along the outer edge
    let palmRest: [NSPoint], wing: [NSPoint]
    // the indicator fins, back to front (the front one, nearest the screen, is the layer fin), on their tray
    let fins: [BoardElement]
    let finTray: [NSPoint]

    init(_ device: DeviceDefinition) {
        let shell = device.case
        dpadCentre = shell.dpad?.centre ?? .zero
        dpadCap = shell.dpad?.radius ?? 0
        dpadPress = shell.dpad?.press ?? 0
        trackball = (shell.trackball?.centre ?? .zero, shell.trackball?.radius ?? 0)
        if let r = device.parts.first(where: { $0.kind == "ring" }), let radii = r.radii, let arc = r.arc {
            ring = (r.centre, radii[1], radii[0], arc[0], arc[1])
        } else {
            ring = (.zero, 0, 0, 0, 0)
        }
        display = DeviceDefinition.rect(shell.display)
        frame = DeviceDefinition.points(shell.frame)
        neck = DeviceDefinition.points(shell.neck)
        surround = DeviceDefinition.points(shell.surround)
        housing = (shell.housing?.centre ?? .zero, shell.housing?.radius ?? 0)
        palmRest = DeviceDefinition.points(shell.palmRest)
        wing = DeviceDefinition.points(shell.wing)
        fins = (shell.fins ?? []).map {
            BoardElement(centre: NSPoint(x: $0.at[0], y: $0.at[1]), size: NSSize(width: $0.size[0], height: $0.size[1]), rotation: $0.rot)
        }
        finTray = DeviceDefinition.points(shell.finTray)
    }
}

/// The keyboard's drawing: the case (palm rest and wing, shell, keywell, fins, screen, trackball, dpad cap), the keys as
/// dark caps, the encoders lit, the dpads' directions as arrows.
extension DeviceBoardView {
    private var geometry: KeyboardCase { keyboardCase! }

    /// A dpad direction's quarter of the cap (on screen: the left half's right is still to the right), or the press's centre.
    func dpadPath(direction: Int, left: Bool) -> NSBezierPath {
        let c = place(geometry.dpadCentre, left: left)
        let outer = geometry.dpadCap * scale, inner = geometry.dpadPress * scale
        guard direction < 4 else { return NSBezierPath(ovalIn: NSRect(x: c.x - inner, y: c.y - inner, width: 2 * inner, height: 2 * inner)) }
        // flipped view: 0 points right, 90 down; up, right, down, left, a hair apart
        let middle: CGFloat = [270, 0, 90, 180][direction], half: CGFloat = 43
        let p = NSBezierPath()
        p.appendArc(withCenter: c, radius: outer, startAngle: middle - half, endAngle: middle + half, clockwise: false)
        p.appendArc(withCenter: c, radius: inner + 2, startAngle: middle + half, endAngle: middle - half, clockwise: true)
        p.close()
        return p
    }

    func ringPath(left: Bool) -> NSBezierPath {
        let ring = geometry.ring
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

    /// The parts that aren't controls: the palm rest and wing, the shell, the keywell's frame, the screen and the trackball.
    func drawKeyboardCase() {
        let g = geometry
        let colours = self.shell
        let shell = colours.body, shellEdge = colours.edge, well = colours.well, under = colours.under
        func polygon(_ points: [NSPoint], left: Bool) -> NSBezierPath {
            let p = NSBezierPath()
            for (i, point) in points.enumerated() {
                let q = place(point, left: left)
                if i == 0 { p.move(to: q) } else { p.line(to: q) }
            }
            p.close()
            return p
        }
        let extent = device.extent
        for left in [true, false] {
            // each half shows only its own part: the palm rest, wing and housing are cut off at its edges
            NSGraphicsContext.saveGraphicsState()
            let inner = place(NSPoint(x: extent[0], y: extent[1]), left: left)
            let outer = place(NSPoint(x: extent[2], y: extent[3]), left: left)
            NSBezierPath(rect: NSRect(x: min(inner.x, outer.x), y: inner.y, width: abs(outer.x - inner.x), height: outer.y - inner.y)).addClip()

            for points in [g.palmRest, g.wing] {
                let p = polygon(points, left: left)
                under.setFill()
                p.fill()
                under.blended(withFraction: 0.3, of: shellEdge)?.setStroke()
                p.lineWidth = 1
                p.stroke()
            }
            let h = g.housing
            let hc = place(h.centre, left: left)
            let bodies = [polygon(g.neck, left: left), polygon(g.surround, left: left),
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
            polygon(g.frame, left: left).fill()
            let ring = g.ring, rc = place(ring.centre, left: left), bowl = ring.inner * scale
            NSBezierPath(ovalIn: NSRect(x: rc.x - bowl, y: rc.y - bowl, width: 2 * bowl, height: 2 * bowl)).fill()

            // the fins: the front one in the layer's colour, as the firmware's layer fin; the others light only for a held
            // shift, cmd or the automouse, so they're unlit here
            polygon(g.finTray, left: left).fill()
            let unlit = shell.blended(withFraction: 0.35, of: .white) ?? shell
            for (i, fin) in g.fins.enumerated() {
                let colour = i == g.fins.count - 1 ? finColour : unlit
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

            let d = g.display
            let a = place(d.origin, left: left), b = place(NSPoint(x: d.maxX, y: d.maxY), left: left)
            let screen = NSRect(x: min(a.x, b.x), y: a.y, width: abs(b.x - a.x), height: b.y - a.y)
            let glass = NSBezierPath(roundedRect: screen, xRadius: 0.18 * screen.width, yRadius: 0.18 * screen.width)
            NSColor.black.setFill() // the glass is black whatever the look
            glass.fill()
            Theme.line.setStroke()
            glass.lineWidth = 1
            glass.stroke()

            let ball = g.trackball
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
            let dc = place(g.dpadCentre, left: left), dr = g.dpadCap * scale
            let dpad = NSBezierPath(ovalIn: NSRect(x: dc.x - dr, y: dc.y - dr, width: 2 * dr, height: 2 * dr))
            cap.body.setFill()
            dpad.fill()
            cap.edge.setStroke()
            dpad.lineWidth = 1
            dpad.stroke()
        }
    }

    /// The layer fin's colour: the layer's own (layers.json's `colour`; before firmware 5.20.0 the keymap's
    /// `LAYER_<name>_COLOUR`), or in app mode the profile's (white without one).
    private var finColour: NSColor {
        if appMode { return layerColour?() ?? .white }
        if let colour = shown?.nsColour { return colour }
        if let layer = shown, case .hsv(let colour)? = colours.colour("LAYER_\(layer.title)_COLOUR") { return colour }
        return .white
    }

    func drawCap(_ part: Part, look: Look, outline: NSBezierPath, hovered: Bool) {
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
        if let led = look.led, barred { drawLedBar(led, width: w / 2, top: -h / 2 + 15) }
        let marked = appMode && (look.set || look.led != nil)
        if marked { drawNotch(w: w, h: h, colour: cap.accent) }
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
            guard encoder < Self.encoderDefaults.count, case .hsv(let colour)? = colours.colour(Self.encoderDefaults[encoder]) else { return nil }
            return colour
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
    func drawEncoder(_ part: Part, encoder: Int, look: Look, outline: NSBezierPath, hovered: Bool) {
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
    func drawDpad(_ part: Part, direction: Int, look: Look, outline: NSBezierPath, hovered: Bool) {
        let cap = self.cap
        let marked = appMode && (look.set || look.led != nil)
        if direction == 4 {
            cap.face.setFill()
            outline.fill()
        } else {
            let c = place(geometry.dpadCentre, left: part.left)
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

    /// A dot in a keyboard part's top corner: changed from the factory layer.
    func drawChangedDot(_ part: Part) {
        let onCap: Bool // a key or the dpad: a dark cap
        switch part.kind {
        case .wheel, .ring: onCap = false
        default: onCap = true
        }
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
