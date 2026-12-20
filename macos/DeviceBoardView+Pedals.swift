import AppKit

/// The mk2 pedals' case, from their definition's `case` (devices/arcpedals_mk2.json): measured off the right foot's photo
/// (its annotated top view, ui-change-proposal.md phase 2), in that photo's pixels; the left foot is its mirror. Only the
/// toe end is shown: the plate and rails go on down to the heel, cut off at the extent's bottom.
struct PedalCase {
    let plate: NSRect
    /// The rails either side of the plate, the indicator posts on them.
    let rails: [NSRect]
    let posts: [NSRect]

    init(_ device: DeviceDefinition) {
        plate = DeviceDefinition.rect(device.case.plate)
        rails = (device.case.rails ?? []).map { DeviceDefinition.rect($0) }
        posts = (device.case.indicators?.posts ?? []).map { DeviceDefinition.rect($0) }
    }
}

/// The pedals' drawing, like the keyboard's (dark caps with their led as a bar, the pixel grid in 8-bit): the toe and ball
/// buttons on the plate, the side buttons on the rails' inner faces with their legends on the rail beside them, and the
/// four indicator posts lit in the layer's colour (the profile's in an app profile).
extension DeviceBoardView {
    /// The fixture's leds (`_QWERTY`'s `pedalLeds` as first built), per cell, and its indicators' colour (the layer's,
    /// `LAYER_QWERTY_COLOUR`: BACKGROUND_SILVER, 25, 25).
    private static let fixtureLeds = ["ORANGE", "RED", "CYAN", "PINK", "PINK", "GREEN", "WHITE", "SPRINGGREEN"]
    private static let fixtureIndicators = NSColor(hue: 25 / 255, saturation: 25 / 255, brightness: 1, alpha: 1)

    /// The base layer's own colour (layers.json's `colour`, else the keymap's `LAYER_<name>_COLOUR`), which the
    /// indicators show.
    private var shownColour: NSColor? {
        if let colour = shown?.nsColour { return colour }
        guard let shown, case .hsv(let colour)? = colours.colour("LAYER_\(shown.title)_COLOUR") else { return nil }
        return colour
    }

    func fixtureBase(_ part: Part) -> String { editorSlots.first { $0.name == part.slot }?.base ?? "" }

    func fixtureLook(_ part: Part, cell: Int) -> Look {
        Look(label: fixtureBase(part), led: cell < Self.fixtureLeds.count ? Theme.qmkColour(Self.fixtureLeds[cell]) : nil)
    }

    /// Each foot: the rails, the plate and the indicator posts, cut off at the shown part's edges.
    func drawFeet() {
        // the indicators run the layer's (or profile's) own animation when it's on the fin, as the pedals do (R6)
        let lit = appMode ? (layerColour?() ?? .white) : shownColour ?? Self.fixtureIndicators
        let indicators = appMode || shown != nil ? animatedFin(lit) : lit
        for left in [true, false] { drawFoot(left: left, indicators: indicators) }
    }

    private func drawFoot(left: Bool, indicators: NSColor) {
        guard let g = pedalCase else { return }
        let colours = shell, e = device.extent
        NSGraphicsContext.saveGraphicsState()
        place(NSRect(x: e[0], y: e[1], width: e[2] - e[0], height: e[3] - e[1]), left: left).clip()
        for rail in g.rails {
            let p = box(rail, left: left, radius: 60)
            colours.under.setFill()
            p.fill()
            colours.under.blended(withFraction: 0.3, of: colours.edge)?.setStroke()
            p.lineWidth = 1
            p.stroke()
        }
        let plate = box(g.plate, left: left, radius: 20)
        colours.edge.setStroke()
        plate.lineWidth = 3 * scale
        plate.stroke()
        colours.body.setFill()
        plate.fill()
        // the wells the toe and ball buttons sit in
        colours.well.setFill()
        for part in parts where part.left == left {
            if case .pedal(_, false) = part.kind { box(part.button.insetBy(dx: -14, dy: -14), left: left, radius: 34).fill() }
        }
        // the indicator posts, each with its led glowing along its top
        for post in g.posts {
            let p = box(post, left: left, radius: 22)
            (colours.body.blended(withFraction: 0.3, of: .white) ?? colours.body).setFill()
            p.fill()
            colours.edge.setStroke()
            p.lineWidth = 1
            p.stroke()
            let glow = NSRect(x: post.minX + 10, y: post.minY - 8, width: post.width - 20, height: 14)
            indicators.withAlphaComponent(0.35).setFill()
            box(glow.insetBy(dx: -6, dy: -5), left: left, radius: 8).fill()
            indicators.setFill()
            box(glow, left: left, radius: 5).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    func drawPedal(_ part: Part, look: Look, hovered: Bool) {
        guard case .pedal(_, let side) = part.kind else { return }
        let cap = self.cap
        let marked = appMode && look.marks
        let ink = look.faint || (appMode && !marked) ? cap.faint : cap.legend
        let r = place(part.button, left: part.left)
        if side {
            // a narrow cap on the rail's face, its led along it; the legend on the rail beside it
            let p = box(part.button, left: part.left, radius: 8)
            cap.body.setFill()
            p.fill()
            (hovered ? cap.hover : marked ? cap.accent : cap.edge).setStroke()
            p.lineWidth = hovered || marked ? 2 : 1
            p.stroke()
            if let led = look.led, look.inherited {
                let strip = NSBezierPath(roundedRect: r.insetBy(dx: r.width * 0.3, dy: 24 * scale), xRadius: 2 * scale, yRadius: 2 * scale)
                dimmed(led).setFill()
                strip.fill()
                hatch(strip, spacing: 10 * scale, width: 3 * scale)
            } else if let led = look.led {
                let strip = r.insetBy(dx: r.width * 0.3, dy: 24 * scale)
                led.withAlphaComponent(0.35).setFill()
                NSBezierPath(roundedRect: strip.insetBy(dx: -5 * scale, dy: -5 * scale), xRadius: 4 * scale, yRadius: 4 * scale).fill()
                led.setFill()
                NSBezierPath(roundedRect: strip, xRadius: 2 * scale, yRadius: 2 * scale).fill()
            }
            let legend = place(part.hit, left: part.left)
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
        let p = box(part.button, left: part.left, radius: 26)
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
        let w = part.button.width, h = part.button.height
        cap.face.setFill()
        NSBezierPath(roundedRect: NSRect(x: -w / 2 + 11, y: -h / 2 + 11, width: w - 22, height: h - 24), xRadius: 14, yRadius: 14).fill()
        if let led = look.led { drawLedBar(led, width: 72, top: -h / 2 + 20, inherited: look.inherited) }
        if marked { drawNotch(w: w, h: h, colour: cap.accent) }
        drawText(look.label, in: NSRect(x: -w / 2 + 8, y: -h / 2 + 38, width: w - 16, height: h - 46), colour: ink, size: 11 / scale)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A dot in the pedal's top corner: changed from the factory layer, as the keyboard's board marks a key.
    func drawPedalChangedDot(_ part: Part) {
        guard case .pedal(_, let side) = part.kind else { return }
        let r = place(part.hit, left: part.left), d: CGFloat = 8
        let dot = NSRect(x: r.maxX - d * 1.6, y: r.minY + d * 0.6, width: d, height: d)
        (side ? Theme.accent : cap.accent).setFill()
        let p = Theme.isPixel ? NSBezierPath(rect: dot) : NSBezierPath(ovalIn: dot)
        p.fill()
        Theme.line.setStroke()
        p.lineWidth = 1
        p.stroke()
    }

    /// A diamond in the pedal's other top corner: an upgrade of the template brought it in, as the keyboard's board marks a key.
    func drawPedalMark(_ part: Part) {
        let r = place(part.hit, left: part.left), d: CGFloat = 8
        drawDiamond(centre: NSPoint(x: r.minX + d * 1.1, y: r.minY + d * 1.1), radius: d * 0.7, line: 1)
    }

    /// The fixture's pedal, read only: what it does and its led.
    func inspect(_ part: Part, cell: Int) {
        popover?.close()
        let lines = [
            (part.name, Theme.text),
            ("Does: \(fixtureBase(part))", Theme.text),
            ("LED: \(cell < Self.fixtureLeds.count ? Self.fixtureLeds[cell].lowercased() : "")", Theme.text),
            ("The pedals' base layer as first built. Pick a base layer to see and edit the pedals' cells in layers.json.", Theme.secondaryText),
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
        openSlot = part.slot
        popover.show(relativeTo: anchor(part), of: self, preferredEdge: .maxY)
    }
}
