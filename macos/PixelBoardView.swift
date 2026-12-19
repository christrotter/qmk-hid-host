import AppKit

/// What the board view (DeviceBoardView, the keyboard and the pedals alike) draws with: the pixel grid in an 8-bit
/// look, text drawn sharp over it, the dark key caps, the legends and the title bar. It draws in `drawBoard`, with `scale`
/// view points to a render pixel of its device's geometry.
class PixelBoardView: NSView {
    /// Render pixels to view points.
    var scale: CGFloat { 1 }
    /// Whether there's anything to draw yet.
    var hasContent: Bool { true }
    /// Draws the board, in the view's terms (flipped). Called once per draw, onto the pixel grid in an 8-bit look.
    func drawBoard() {}

    override var isFlipped: Bool { true }

    // MARK: the pixel grid

    /// In an 8-bit look the board is drawn on a pixel grid: everything but the text into a bitmap of one pixel per
    /// `artPixel` render pixels (about 1 mm on the keyboard), without antialiasing, then scaled up without smoothing; the
    /// text, recorded as it's drawn (`text`), goes over it at full resolution so it stays readable. The System look draws
    /// it smooth.
    static let artPixel: CGFloat = 6
    /// This view's grid, in its own render pixels: `artPixel` unless its render pixels are a different size on screen.
    var artPixel: CGFloat { Self.artPixel }
    /// While the pixel grid is drawn: the bitmap's base transform, and the text waiting to go over it.
    private var recording: CGAffineTransform?
    private var recorded: [(CGAffineTransform, () -> Void)] = []

    /// Draws text now, or on the pixel grid, records it with where it is (the current transform, in the view's terms)
    /// for after the bitmap.
    func text(_ draw: @escaping () -> Void) {
        guard let base = recording, let context = NSGraphicsContext.current?.cgContext else { return draw() }
        recorded.append((context.ctm.concatenating(base.inverted()), draw))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard hasContent else { return }
        guard Theme.isPixel, let view = NSGraphicsContext.current else { return drawBoard() }
        // view points per art pixel, a whole number of the screen's pixels so every block is the same size
        let backing = window?.backingScaleFactor ?? 2
        let px = max(1, (artPixel * scale * backing).rounded()) / backing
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

    // MARK: shared parts

    /// The bar across the top: the device, then what's shown (a layer, a profile), in `bar` (view points).
    func drawTitleBar(_ bar: NSRect, device: String, title: String) {
        Theme.sidebarBackground.setFill()
        bar.fill()
        Theme.line.setFill()
        NSRect(x: bar.minX, y: bar.maxY - 1, width: bar.width, height: 1).fill()
        let size = 44 * scale
        let font = NSFont(name: "VT323", size: size) ?? .monospacedSystemFont(ofSize: size * 0.7, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Theme.text]
        let text = (title.isEmpty ? device : "\(device)  ·  \(title.uppercased())") as NSString
        let height = text.size(withAttributes: attributes).height
        self.text { text.draw(at: NSPoint(x: bar.minX + 16 * self.scale, y: bar.midY - height / 2), withAttributes: attributes) }
    }

    /// A key's cap, as on the board: dark, its led showing through as a bar along the top edge, the legend under it.
    /// An app profile's slot that it sets has a notch in the accent colour in the top corner and a bright legend.
    struct Cap {
        let body, edge, face, legend, faint: NSColor
        /// The notch and the hover outline: a light look's accent and highlight are near-black, lost on a dark cap.
        let accent, hover: NSColor
    }

    var cap: Cap {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let black = Theme.windowBackground.blended(withFraction: 0.85, of: .black) ?? .black
        let body = black.blended(withFraction: 0.08, of: Theme.text) ?? black
        let legend = dark ? Theme.text : (Theme.windowBackground.blended(withFraction: 0.6, of: .white) ?? .white)
        return Cap(body: body, edge: black.blended(withFraction: 0.5, of: Theme.text) ?? Theme.line,
                   face: body.blended(withFraction: 0.06, of: legend) ?? body, legend: legend,
                   faint: legend.blended(withFraction: 0.55, of: body) ?? Theme.faintText,
                   accent: dark ? Theme.accent : Theme.overridden, hover: dark ? Theme.highlight : Theme.overridden)
    }

    /// The case's colours, from the window's: the shell, its edge, the darker wells keys sit in, and the near-black of
    /// what's under or behind it (the keyboard's palm rest and wing, the pedals' rails).
    struct Shell {
        let body, edge, well, under: NSColor
    }

    var shell: Shell {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let background = Theme.windowBackground, ink = Theme.text
        let body = background.blended(withFraction: dark ? 0.28 : 0.35, of: ink) ?? Theme.sidebarBackground
        return Shell(body: body, edge: body.blended(withFraction: 0.45, of: ink) ?? Theme.line,
                     well: body.blended(withFraction: 0.45, of: .black) ?? Theme.panelBackground,
                     under: background.blended(withFraction: dark ? 0.5 : 0.85, of: .black) ?? .black)
    }

    /// A cap's led bar along the top of its face, in the cap's own terms (centred on 0, 0), `width` wide.
    /// An inherited one (from a layer below, or a default) is dimmed and hatched, without the glow.
    func drawLedBar(_ led: NSColor, width: CGFloat, top: CGFloat, inherited: Bool = false) {
        let bar = NSRect(x: -width / 2, y: top, width: width, height: 12)
        let path = NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3)
        if inherited {
            dimmed(led).setFill()
            path.fill()
            hatch(path, spacing: 10, width: 3)
            return
        }
        led.withAlphaComponent(0.35).setFill()
        NSBezierPath(roundedRect: bar.insetBy(dx: -6, dy: -5), xRadius: 6, yRadius: 6).fill()
        led.setFill()
        path.fill()
    }

    /// An inherited led's colour: halfway to grey.
    func dimmed(_ colour: NSColor) -> NSColor {
        colour.blended(withFraction: 0.5, of: NSColor(white: 0.3, alpha: 1)) ?? colour
    }

    /// Grey diagonal stripes over `path`, `spacing` apart and `width` wide, in the current coordinates: an inherited led.
    func hatch(_ path: NSBezierPath, spacing: CGFloat, width: CGFloat) {
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        let b = path.bounds, lines = NSBezierPath()
        var x = b.minX - b.height
        while x < b.maxX {
            lines.move(to: NSPoint(x: x, y: b.minY))
            lines.line(to: NSPoint(x: x + b.height, y: b.maxY))
            x += spacing
        }
        lines.lineWidth = width
        NSColor(white: 0.45, alpha: 0.85).setStroke()
        lines.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A set slot's notch, in the accent colour, in the top-left corner of a cap `w` by `h` centred on 0, 0.
    func drawNotch(w: CGFloat, h: CGFloat, colour: NSColor) {
        let notch = NSBezierPath()
        notch.move(to: NSPoint(x: -w / 2 + 4, y: -h / 2 + 4))
        notch.line(to: NSPoint(x: -w / 2 + 34, y: -h / 2 + 4))
        notch.line(to: NSPoint(x: -w / 2 + 4, y: -h / 2 + 34))
        notch.close()
        colour.setFill()
        notch.fill()
    }

    /// A legend, centred in `rect`, wrapped, shrunk to fit (down to half its size), in VT323 in an 8-bit look.
    func drawText(_ text: String, in rect: NSRect, colour: NSColor, size: CGFloat) {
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
}
