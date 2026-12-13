import AppKit

/// The menu-bar icon: the QMK logo (qmk_firmware `docs/public/qmk-logo-light.svg`) with 3 wider pins per side instead of 5, so the
/// pins stay apart at 18 pt, plus a tinted badge for states that need attention. The logo is a template image, so the menu bar
/// colours it like its other icons; the badge is a separate image in its own view over the button, so it keeps its colour. While a
/// badge shows, the logo has a ring cut out under it. A missing device is a slash through the logo, in the logo's colour.
enum StatusIcon {
    enum Badge {
        case none, conflict, hostDown, deviceMissing, firmwareMismatch // the halves run different builds
    }

    static let size: CGFloat = 18

    // Geometry in the logo's 512-unit space. The body, corner radius, pin length and Ψ are the original's.
    private static let edge: CGFloat = 52.41945, bodyRadius: CGFloat = 61.07342
    private static let pinWidth: CGFloat = 44, pinCentres: [CGFloat] = [156, 256, 356], pinEndRadius: CGFloat = 7.06
    private static let badgeCentre = CGPoint(x: 410, y: 410), badgeRadius: CGFloat = 102, badgeGap: CGFloat = 26

    static let logo = makeLogo(.none), logoWithCut = makeLogo(.conflict), logoSlashed = makeLogo(.deviceMissing)
    private static let conflictBadge = makeBadge(.conflict), hostDownBadge = makeBadge(.hostDown), firmwareBadge = makeBadge(.firmwareMismatch)

    static func logo(for badge: Badge) -> NSImage {
        switch badge {
        case .none: return logo
        case .conflict, .hostDown, .firmwareMismatch: return logoWithCut
        case .deviceMissing: return logoSlashed
        }
    }

    /// The tinted badge for the view over the button, if this state has one.
    static func image(for badge: Badge) -> NSImage? {
        switch badge {
        case .none, .deviceMissing: return nil
        case .conflict: return conflictBadge
        case .hostDown: return hostDownBadge
        case .firmwareMismatch: return firmwareBadge
        }
    }

    private static func makeLogo(_ badge: Badge) -> NSImage {
        let image = draw { ctx in
            ctx.setFillColor(NSColor.black.cgColor)
            let side = 512 - 2 * edge
            ctx.addPath(CGPath(roundedRect: CGRect(x: edge, y: edge, width: side, height: side),
                               cornerWidth: bodyRadius, cornerHeight: bodyRadius, transform: nil))
            let length = edge + 12 // into the body, so only the outer ends show rounded
            for centre in pinCentres {
                let a = centre - pinWidth / 2
                for rect in [CGRect(x: a, y: 0, width: pinWidth, height: length),
                             CGRect(x: a, y: 512 - length, width: pinWidth, height: length),
                             CGRect(x: 0, y: a, width: length, height: pinWidth),
                             CGRect(x: 512 - length, y: a, width: length, height: pinWidth)] {
                    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: pinEndRadius, cornerHeight: pinEndRadius, transform: nil))
                }
            }
            ctx.fillPath()
            ctx.setBlendMode(.clear)
            ctx.addPath(psi)
            if StatusIcon.image(for: badge) != nil { ctx.addPath(circle(badgeCentre, badgeRadius + badgeGap)) }
            ctx.fillPath()
            if badge == .deviceMissing { // a gap either side of the slash, then the slash
                ctx.setLineCap(.round)
                for (blend, width) in [(CGBlendMode.clear, CGFloat(120)), (.normal, 44)] {
                    ctx.setBlendMode(blend)
                    ctx.setLineWidth(width)
                    ctx.setStrokeColor(NSColor.black.cgColor)
                    ctx.strokeLineSegments(between: [CGPoint(x: 40, y: 40), CGPoint(x: 472, y: 472)])
                }
            }
        }
        image.isTemplate = true
        image.accessibilityDescription = "QMK HID Host"
        return image
    }

    private static func makeBadge(_ badge: Badge) -> NSImage {
        draw { ctx in
            let (x, y) = (badgeCentre.x, badgeCentre.y)
            let tint = badge == .conflict ? NSColor(srgbRed: 0.961, green: 0.651, blue: 0.137, alpha: 1) // #f5a623
                                          : NSColor(srgbRed: 0.898, green: 0.282, blue: 0.302, alpha: 1) // #e5484d
            let bang = badge == .conflict || badge == .firmwareMismatch // !, amber for a conflict, red for firmware
            ctx.setFillColor(tint.cgColor)
            ctx.addPath(circle(badgeCentre, badgeRadius))
            ctx.fillPath()
            ctx.setBlendMode(.clear)
            if bang {
                ctx.addPath(CGPath(roundedRect: CGRect(x: x - 18, y: y - 70, width: 36, height: 90),
                                   cornerWidth: 18, cornerHeight: 18, transform: nil))
                ctx.addPath(circle(CGPoint(x: x, y: y + 48), 20))
            } else { // ×
                for angle in [CGFloat.pi / 4, -CGFloat.pi / 4] {
                    var turn = CGAffineTransform(translationX: x, y: y).rotated(by: angle).translatedBy(x: -x, y: -y)
                    ctx.addPath(CGPath(roundedRect: CGRect(x: x - 17, y: y - 60, width: 34, height: 120), cornerWidth: 17, cornerHeight: 17,
                                       transform: &turn))
                }
            }
            ctx.fillPath()
        }
    }

    /// An 18 pt image drawn in the logo's 512-unit space, y down like the SVG.
    private static func draw(_ body: @escaping (CGContext) -> Void) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.scaleBy(x: rect.width / 512, y: rect.height / 512)
            body(ctx)
            return true
        }
    }

    private static func circle(_ centre: CGPoint, _ radius: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: centre.x - radius, y: centre.y - radius, width: 2 * radius, height: 2 * radius), transform: nil)
    }

    /// The logo's Ψ, from the second subpath of the SVG's path (its relative start made absolute).
    private static let psi = path("""
        M 372.20967,232.85179 c 0,14.8598 -2.32965,28.17745 -6.99111,39.95297 -4.6593,11.77551 -11.30163,21.81804 -19.92924,30.12978
        -8.62543,8.31174 -19.07817,14.73475 -31.35823,19.26903 -12.27786,4.53427 -26.16367,6.98896 -41.65303,7.36847 v 45.14753 c
        0,1.00687 -0.25229,1.88871 -0.7568,2.64552 -0.50235,0.75464 -1.38419,1.35351 -2.64335,1.79443 -1.25915,0.44088 -2.92852,0.78531
        -5.00591,1.03759 -2.07739,0.25247 -4.69222,0.37946 -7.84011,0.37946 -3.14789,0 -5.76052,-0.12737 -7.8401,-0.37946
        -2.07739,-0.25209 -3.71385,-0.59671 -4.91159,-1.03759 -1.19553,-0.44092 -2.07738,-1.03979 -2.64334,-1.79443 -0.56818,-0.75678
        -0.85114,-1.63865 -0.85114,-2.64552 v -45.14753 c -15.74164,-0.37948 -29.78319,-2.64554 -42.12467,-6.80251 -12.34367,-4.15478
        -22.79641,-10.16757 -31.35823,-18.04058 -8.56401,-7.87082 -15.11425,-17.53604 -19.64633,-28.99568 -4.53428,-11.45963
        -6.80251,-24.62153 -6.80251,-39.48131 v -96.53159 c 0,-0.88184 0.2852,-1.70008 0.85113,-2.4547 0.56594,-0.75679 1.44781,-1.38638
        2.64554,-1.88873 1.19554,-0.5045 2.83201,-0.88184 4.91159,-1.13411 2.07738,-0.25228 4.69003,-0.37731 7.83791,-0.37731 3.15008,0
        5.76272,0.12503 7.84011,0.37731 2.07738,0.25228 3.74675,0.62962 5.00591,1.13411 1.25916,0.50235 2.141,1.13193 2.64554,1.88873
        0.50235,0.75465 0.75464,1.57286 0.75464,2.4547 v 93.69739 c 0,10.45274 1.38639,19.86789 4.15697,28.24106 2.77058,8.37535
        6.92535,15.49155 12.46651,21.3464 5.54116,5.85706 12.56304,10.39132 21.06344,13.60283 8.50039,3.20932 18.41788,4.9423
        29.75247,5.19457 V 139.72017 c 0,-0.88184 0.28298,-1.70008 0.85114,-2.4547 0.56595,-0.75679 1.51142,-1.38638 2.83201,-1.88873
        1.32276,-0.5045 3.02284,-0.88184 5.10242,-1.13411 2.07739,-0.25228 4.56499,-0.37731 7.46061,-0.37731 3.14788,0 5.76272,0.12503
        7.8401,0.37731 2.0774,0.25228 3.74676,0.62962 5.00591,1.13411 1.25916,0.50235 2.14101,1.13193 2.64335,1.88873 0.50451,0.75465
        0.7568,1.57286 0.7568,2.4547 v 162.08225 c 11.3346,-0.12726 21.21918,-1.85802 29.65816,-5.19457 8.43678,-3.33874
        15.45865,-7.93444 21.06343,-13.79148 5.60258,-5.85485 9.82316,-12.90743 12.65516,-21.15775 2.8342,-8.24814 4.2513,-17.41101
        4.2513,-27.48425 v -94.4542 c 0,-0.88184 0.25228,-1.70008 0.75464,-2.4547 0.50451,-0.75679 1.38639,-1.38638 2.64555,-1.88873
        1.25915,-0.5045 2.89781,-0.88184 4.91158,-1.13411 2.01594,-0.25228 4.65928,-0.37731 7.93438,-0.37731 3.02285,0 5.57186,0.12503
        7.65143,0.37731 2.07736,0.25228 3.71381,0.62962 4.91154,1.13411 1.19554,0.50235 2.07736,1.13193 2.64335,1.88873 0.56595,0.75465
        0.85111,1.57286 0.85111,2.4547 z
        """)

    /// Enough of SVG path syntax for the Ψ: M, L, H, V, C and Z, absolute or relative.
    private static func path(_ d: String) -> CGPath {
        let regex = try! NSRegularExpression(pattern: "[A-Za-z]|[-+]?(?:\\d+\\.?\\d*|\\.\\d+)(?:[eE][-+]?\\d+)?")
        let tokens = regex.matches(in: d, range: NSRange(d.startIndex..., in: d)).map { String(d[Range($0.range, in: d)!]) }
        let path = CGMutablePath()
        var i = 0, command: Character = "M", p = CGPoint.zero, start = CGPoint.zero
        func number() -> CGFloat {
            defer { i += 1 }
            return CGFloat(Double(tokens[i])!)
        }
        while i < tokens.count {
            if let c = tokens[i].first, c.isLetter {
                command = c
                i += 1
                if c == "z" || c == "Z" {
                    path.closeSubpath()
                    p = start
                    continue
                }
            }
            let o = command.isLowercase ? p : .zero
            func point() -> CGPoint {
                let x = number()
                return CGPoint(x: o.x + x, y: o.y + number())
            }
            switch command {
            case "M", "m":
                p = point()
                start = p
                path.move(to: p)
                command = command == "m" ? "l" : "L" // further pairs are lines
            case "L", "l":
                p = point()
                path.addLine(to: p)
            case "H", "h":
                p.x = o.x + number()
                path.addLine(to: p)
            case "V", "v":
                p.y = o.y + number()
                path.addLine(to: p)
            case "C", "c":
                let (c1, c2, end) = (point(), point(), point())
                path.addCurve(to: end, control1: c1, control2: c2)
                p = end
            default:
                fatalError("unsupported path command \(command)")
            }
        }
        return path
    }
}
