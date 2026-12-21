import AppKit

/// The mk22's case, from its definition's `case` (devices/arcboard_mk22.json), in the pixels of a top-down render of the
/// right half (docs/board/mk22-right-top-view.png, about 6 to the mm), the left half its mirror. The parts were measured
/// off the render; the case and the ring were traced from a top-down photo of the finished board, warped onto the render
/// by the fins, the screen and the dpad, and fitted round the render's parts (the photo's keywell is tented, so its keys
/// don't line up).
struct KeyboardCase {
    typealias Ring = (centre: NSPoint, outer: CGFloat, inner: CGFloat, from: CGFloat, to: CGFloat)
    typealias Circle = (centre: NSPoint, radius: CGFloat)

    let dpadCentre: NSPoint
    // the dpad's round cap sitting on the trackball: the four directions are its quarters, the press its centre
    let dpadCap: CGFloat, dpadPress: CGFloat // radii
    let trackball: Circle
    /// The ring encoder's arc (both halves have the same, mirrored): the first ring part's. Only its bottom shows, set in
    /// the housing's rim; the shell covers the rest.
    let ring: Ring
    // the screen's glass, blacked out (the board doesn't show what's on it)
    let display: NSRect
    // the grey shell: the neck holding the fins and the screen, the band along the top, the keywell's surround, and the rim
    // down the housing's inner side to the ring
    let shell: [NSPoint]
    // the black faceplate inside the shell: the fins' recess, the column with the screen and the top encoders, and the
    // keywell's tray, down to the thumbs
    let face: [NSPoint]
    // the round housing's black base, its rim showing under the ring; and the bowl inside it the thumbs sit in
    let housing: Circle, bowl: Circle
    // the wing along the outer edge, under the shell, shown whole: it stands out past the shell at the top and the side (the palm rest isn't drawn)
    let wing: [NSPoint]
    // the indicator fins, back to front (the front one, nearest the screen, is the layer fin)
    let fins: [BoardElement]

    init(_ device: DeviceDefinition) {
        let c = device.case
        dpadCentre = c.dpad?.centre ?? .zero
        dpadCap = c.dpad?.radius ?? 0
        dpadPress = c.dpad?.press ?? 0
        trackball = (c.trackball?.centre ?? .zero, c.trackball?.radius ?? 0)
        if let r = device.parts.first(where: { $0.kind == "ring" }), let radii = r.radii, let arc = r.arc {
            ring = (r.centre, radii[1], radii[0], arc[0], arc[1])
        } else {
            ring = (.zero, 0, 0, 0, 0)
        }
        display = DeviceDefinition.rect(c.display)
        shell = DeviceDefinition.points(c.shell)
        face = DeviceDefinition.points(c.face)
        housing = (c.housing?.centre ?? .zero, c.housing?.radius ?? 0)
        bowl = (c.bowl?.centre ?? .zero, c.bowl?.radius ?? 0)
        wing = DeviceDefinition.points(c.wing)
        fins = (c.fins ?? []).map {
            BoardElement(centre: NSPoint(x: $0.at[0], y: $0.at[1]), size: NSSize(width: $0.size[0], height: $0.size[1]), rotation: $0.rot)
        }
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

    /// The parts that aren't controls: the wing, the housing, the shell and its faceplate, the bowl, the fins,
    /// the screen and the trackball, in that order.
    func drawKeyboardCase() {
        let g = geometry
        let colours = self.shell
        let shell = colours.body, shellEdge = colours.edge, well = colours.well, under = colours.under
        // a polygon with its corners rounded (each at most half its shorter side), as the printed case's are
        func polygon(_ points: [NSPoint], left: Bool, radius: CGFloat) -> NSBezierPath {
            let q = points.map { place($0, left: left) }, n = q.count, r = radius * scale
            let p = NSBezierPath()
            guard n > 2 else { return p }
            func mid(_ a: NSPoint, _ b: NSPoint) -> NSPoint { NSPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
            p.move(to: mid(q[n - 1], q[0]))
            for i in 0..<n {
                let corner = q[i], next = q[(i + 1) % n], prev = q[(i + n - 1) % n]
                let shorter = min(hypot(corner.x - prev.x, corner.y - prev.y), hypot(next.x - corner.x, next.y - corner.y))
                p.appendArc(from: corner, to: mid(corner, next), radius: min(r, shorter / 2))
            }
            p.close()
            return p
        }
        func disc(_ circle: KeyboardCase.Circle, left: Bool) -> NSBezierPath {
            let c = place(circle.centre, left: left), r = circle.radius * scale
            return NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        }
        func fill(_ path: NSBezierPath, _ colour: NSColor, edge: NSColor, width: CGFloat = 1) {
            colour.setFill()
            path.fill()
            edge.setStroke()
            path.lineWidth = width
            path.stroke()
        }
        let underEdge = under.blended(withFraction: 0.3, of: shellEdge) ?? shellEdge
        let extent = device.extent
        for left in [true, false] {
            // each half shows only its own part: the housing is cut off at its edges
            NSGraphicsContext.saveGraphicsState()
            let inner = place(NSPoint(x: extent[0], y: extent[1]), left: left)
            let outer = place(NSPoint(x: extent[2], y: extent[3]), left: left)
            NSBezierPath(rect: NSRect(x: min(inner.x, outer.x), y: inner.y, width: abs(outer.x - inner.x), height: outer.y - inner.y)).addClip()

            // under the shell: the wing, and the housing's black base, whose rim shows round the ring
            fill(polygon(g.wing, left: left, radius: 40), under, edge: underEdge)
            fill(disc(g.housing, left: left), under, edge: underEdge)
            // the grey shell, then the black faceplate inside it and the bowl the thumbs sit in
            fill(polygon(g.shell, left: left, radius: 60), shell, edge: shellEdge, width: 3)
            let face = polygon(g.face, left: left, radius: 24)
            // black on the real board, against the grey shell: halfway from the well to the palm rest's near-black, the bowl too
            (well.blended(withFraction: 0.5, of: under) ?? well).setFill()
            face.fill()
            disc(g.bowl, left: left).fill()

            // the fins: the front one in the layer's colour, as the firmware's layer fin; the others light only for a held
            // shift, cmd or the automouse, so they're unlit here
            let unlit = shell.blended(withFraction: 0.35, of: .white) ?? shell
            for (i, fin) in g.fins.enumerated() {
                let colour = i == g.fins.count - 1 ? animatedFin(finColour) : unlit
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
            // lit round its edge while pointed at, as a part is
            let hovered = hoverBall == left
            (hovered ? cap.hover : shellEdge).setStroke()
            trackball.lineWidth = hovered ? 2.5 : 1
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
        if let led = look.led, barred { drawLedBar(led, width: w / 2, top: -h / 2 + 15, inherited: look.inherited) }
        let marked = appMode && look.marks
        if marked { drawNotch(w: w, h: h, colour: cap.accent) }
        let ink = look.faint || (appMode && !marked) ? cap.faint : cap.legend
        let top: CGFloat = barred || h > 60 ? 30 : 3
        drawText(look.label, in: NSRect(x: -w / 2 + 5, y: -h / 2 + top, width: w - 10, height: h - top - 6), colour: ink, size: 11 / scale)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A top encoder or the ring, lit in its still colour: the ring a glowing arc, a top encoder a wheel with its knurling.
    func drawEncoder(_ part: Part, encoder: Int, look: Look, outline: NSBezierPath, hovered: Bool) {
        // an inherited colour (a layer below's, or the keymap's default) dimmed and hatched
        let lit = look.led.map { look.inherited ? dimmed($0) : $0 }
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
        if lit != nil, look.inherited { hatch(outline, spacing: 10 * scale, width: 3 * scale) }
        // an app profile's encoder that it sets is outlined in the accent colour
        let marked = appMode && look.marks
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
        let marked = appMode && look.marks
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
            (look.led.map { look.inherited ? dimmed($0) : $0 } ?? (faint ? cap.faint : cap.legend).withAlphaComponent(0.35)).setFill()
            arrow.fill()
            if look.led != nil, look.inherited { hatch(arrow, spacing: 10 * scale, width: 3 * scale) }
        }
        guard hovered || marked || direction == 4 else { return }
        (hovered ? cap.hover : marked ? cap.accent : cap.edge).setStroke()
        outline.lineWidth = hovered || marked ? 2 : 1
        outline.stroke()
    }

    /// A bar of the wing's led panel, lit in its colour (dimmed and hatched when it isn't the layer's own), or dark when
    /// it shows the base effect.
    func drawPanel(_ part: Part, look: Look, outline: NSBezierPath, hovered: Bool) {
        let lit = look.led.map { look.inherited ? dimmed($0) : $0 }
        (lit ?? cap.body).setFill()
        outline.fill()
        if lit != nil, look.inherited { hatch(outline, spacing: 10 * scale, width: 3 * scale) }
        (hovered ? cap.hover : (lit?.blended(withFraction: 0.5, of: .black) ?? cap.edge)).setStroke()
        outline.lineWidth = hovered ? 2.5 : 1
        outline.stroke()
    }

    /// A diamond in a keyboard part's other top corner: an upgrade of the template brought it in (BoardMarks).
    func drawMark(_ part: Part) {
        NSGraphicsContext.saveGraphicsState()
        (transform(part.element, left: part.left) as NSAffineTransform).concat()
        let e = part.element, r = 4 / scale
        drawDiamond(centre: NSPoint(x: -e.size.width / 2 + 2.2 * r, y: -e.size.height / 2 + 2.2 * r), radius: 1.4 * r, line: 1 / scale)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A squiggle along a keyboard part's bottom, a tilde with more waves: the part has a haptic of its own (T2).
    func drawHapticMark(_ part: Part) {
        let onCap: Bool
        switch part.kind {
        case .wheel, .ring, .panel: onCap = false
        default: onCap = true
        }
        NSGraphicsContext.saveGraphicsState()
        (transform(part.element, left: part.left) as NSAffineTransform).concat()
        let e = part.element, r = 4 / scale
        // along the bottom edge, under a two-line legend; three waves, two where the part is narrow (a wheel side on)
        let width = min(5.5 * r, e.size.width * 0.6), amplitude = 0.5 * r, waves: CGFloat = width < 4 * r ? 2 : 3
        let y = e.size.height / 2 - 1.1 * r, x0 = -width / 2
        let p = NSBezierPath()
        let steps = 36
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let point = NSPoint(x: x0 + t * width, y: y + amplitude * sin(t * waves * 2 * .pi))
            if i == 0 { p.move(to: point) } else { p.line(to: point) }
        }
        p.lineCapStyle = .round
        p.lineJoinStyle = .round
        Theme.line.setStroke() // an outline under it, so it reads on a lit cap and on the case
        p.lineWidth = 3.2 / scale
        p.stroke()
        (onCap ? cap.accent : Theme.accent).setStroke()
        p.lineWidth = 1.6 / scale
        p.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    /// The upgrade mark: an orange diamond, outlined (a hollow orange square in the 8-bit looks).
    func drawDiamond(centre c: NSPoint, radius r: CGFloat, line: CGFloat) {
        let p: NSBezierPath
        if Theme.isPixel {
            // hollow, as the dot is a filled square in these looks and an amber palette's accent is orange too
            let ring = NSBezierPath(rect: NSRect(x: c.x - r * 0.75, y: c.y - r * 0.75, width: r * 1.5, height: r * 1.5))
            Theme.line.setFill()
            ring.fill()
            Theme.warning.setStroke()
            ring.lineWidth = r * 0.55
            ring.stroke()
            return
        } else {
            p = NSBezierPath()
            p.move(to: NSPoint(x: c.x, y: c.y - r))
            p.line(to: NSPoint(x: c.x + r, y: c.y))
            p.line(to: NSPoint(x: c.x, y: c.y + r))
            p.line(to: NSPoint(x: c.x - r, y: c.y))
            p.close()
        }
        Theme.warning.setFill()
        p.fill()
        Theme.line.setStroke()
        p.lineWidth = line
        p.stroke()
    }

    /// A dot in a keyboard part's top corner: changed from the factory layer.
    func drawChangedDot(_ part: Part) {
        let onCap: Bool // a key or the dpad: a dark cap
        switch part.kind {
        case .wheel, .ring, .panel: onCap = false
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
