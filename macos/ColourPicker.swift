import AppKit

// A colour for a profile's layer or a led, picked on a hue and saturation wheel or typed as a hex code. The keyboard
// takes a colour as QMK's hue and saturation (0-255 each) and sets the brightness itself, so that's all that's kept:
// a dark hex code comes out at full brightness. In a colour popup a custom colour is an item titled with its hex code
// at full brightness, carrying its [hue, sat] as the item's representedObject, which is what's saved. Hue runs 0-254
// here (255 is red again, so it's taken as 0): on the wire 255, 255 means "no override" (the firmware's
// app-profiles.md), which a picked colour must never be.

/// A custom colour's popup title: its hex code at full brightness, e.g. "#FF8000".
func colourHex(hue: Int, sat: Int) -> String {
    colourHex(NSColor(hue: CGFloat(hue) / 255, saturation: CGFloat(sat) / 255, brightness: 1, alpha: 1))
}

/// A colour's hex code, as a swatch's title.
func colourHex(_ colour: NSColor) -> String {
    let c = colour.usingColorSpace(.sRGB) ?? colour
    return String(format: "#%02X%02X%02X", Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()),
                  Int((c.blueComponent * 255).rounded()))
}

/// A hex code ("#ff8000", "ff8000", "#f80") as QMK's hue and saturation; nil if it isn't one.
func hueSat(hex text: String) -> (hue: Int, sat: Int)? {
    var s = text.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("#") { s.removeFirst() }
    if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
    guard s.count == 6, let v = Int(s, radix: 16) else { return nil }
    let c = NSColor(srgbRed: CGFloat(v >> 16 & 0xFF) / 255, green: CGFloat(v >> 8 & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    return (Int((c.hueComponent * 255).rounded()) % 255, Int((c.saturationComponent * 255).rounded())) // 255 is 0 again, red
}

/// A profile's colour value as JSON has it (a QMK name, or [hue, sat]) as a popup title and the [hue, sat] it carries.
func colourChoice(_ value: Any?) -> (title: String, hueSat: [Int]?)? {
    if let name = value as? String, colourNames.contains(name.uppercased()) { return (name.uppercased(), nil) }
    if let hs = value as? [Int], hs.count == 2, hs.allSatisfy({ (0...255).contains($0) }) {
        return (colourHex(hue: hs[0], sat: hs[1]), hs)
    }
    return nil
}

/// A profile's colour value (a QMK name, or [hue, sat]) as an AppKit colour, for a swatch.
func profileColour(_ value: Any?) -> NSColor? {
    guard let choice = colourChoice(value) else { return nil }
    return Theme.qmkColour(choice.title)
}

/// Hue round the wheel (red at the top, as QMK's 0, then clockwise through green and blue) and saturation out from the
/// white centre. In an 8-bit look it's drawn in blocks.
final class HueSatWheel: NSView {
    var hue = 0 { didSet { needsDisplay = true } }
    var sat = 255 { didSet { needsDisplay = true } }
    var onChange: (() -> Void)?
    private var image: (CGImage, Bool, Int)?
    override var intrinsicContentSize: NSSize { NSSize(width: 200, height: 200) }
    override var isFlipped: Bool { false }

    private var radius: CGFloat { min(bounds.width, bounds.height) / 2 - 6 }
    private var centre: NSPoint { NSPoint(x: bounds.midX, y: bounds.midY) }

    private func wheelImage(pixel: Bool) -> CGImage? {
        let size = pixel ? 40 : Int(radius * 2 * (window?.backingScaleFactor ?? 2))
        if let (img, p, s) = image, p == pixel, s == size { return img }
        var data = [UInt8](repeating: 0, count: size * size * 4)
        let r = CGFloat(size) / 2
        for y in 0..<size {
            for x in 0..<size {
                let dx = CGFloat(x) + 0.5 - r, dy = r - (CGFloat(y) + 0.5)
                let d = (dx * dx + dy * dy).squareRoot() / r
                guard d <= 1 else { continue }
                var angle = atan2(dx, dy) / (2 * .pi) // 0 at the top, clockwise
                if angle < 0 { angle += 1 }
                let c = NSColor(hue: angle, saturation: d, brightness: 1, alpha: 1).usingColorSpace(.sRGB)!
                let i = (y * size + x) * 4
                data[i] = UInt8(c.redComponent * 255)
                data[i + 1] = UInt8(c.greenComponent * 255)
                data[i + 2] = UInt8(c.blueComponent * 255)
                data[i + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(data) as CFData),
              let img = CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: !pixel, intent: .defaultIntent) else { return nil }
        image = (img, pixel, size)
        return img
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = NSRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)
        if let img = wheelImage(pixel: Theme.isPixel) {
            ctx.saveGState()
            ctx.interpolationQuality = Theme.isPixel ? .none : .high
            ctx.draw(img, in: rect)
            ctx.restoreGState()
        }
        Theme.text.setStroke()
        let ring = NSBezierPath(ovalIn: rect)
        ring.lineWidth = Theme.isPixel ? 2 : 1
        ring.stroke()
        // the marker: a square in 8-bit, a ring otherwise
        let angle = CGFloat(hue) / 255 * 2 * .pi, d = CGFloat(sat) / 255 * radius
        let p = NSPoint(x: centre.x + sin(angle) * d, y: centre.y + cos(angle) * d)
        let mark = NSRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)
        NSColor.black.setStroke()
        let outer = Theme.isPixel ? NSBezierPath(rect: mark) : NSBezierPath(ovalIn: mark)
        outer.lineWidth = 3
        outer.stroke()
        NSColor.white.setStroke()
        outer.lineWidth = 1.5
        outer.stroke()
    }

    override func mouseDown(with event: NSEvent) { track(event) }
    override func mouseDragged(with event: NSEvent) { track(event) }

    private func track(_ event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let dx = p.x - centre.x, dy = p.y - centre.y
        var angle = atan2(dx, dy) / (2 * .pi)
        if angle < 0 { angle += 1 }
        hue = Int((angle * 255).rounded()) % 255
        sat = Int((min(1, (dx * dx + dy * dy).squareRoot() / radius) * 255).rounded())
        onChange?()
    }
}

/// The popover's content: the wheel, a hex field and a swatch of the result, with Cancel and OK.
final class ColourPicker: NSViewController, NSTextFieldDelegate {
    var done: ((Int, Int) -> Void)?
    weak var popover: NSPopover?
    private let wheel = HueSatWheel()
    private let hex = NSTextField()
    private let swatch = NSView()
    private let note = NSTextField(wrappingLabelWithString: "")

    init(hue: Int, sat: Int) {
        super.init(nibName: nil, bundle: nil)
        wheel.hue = hue
        wheel.sat = sat
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let title = NSTextField(labelWithString: "Custom colour")
        title.font = Theme.heading
        hex.font = Theme.field
        hex.placeholderString = "#FF8000"
        hex.delegate = self
        hex.target = self
        hex.action = #selector(ok)
        hex.widthAnchor.constraint(equalToConstant: 110).isActive = true
        swatch.wantsLayer = true
        swatch.widthAnchor.constraint(equalToConstant: 28).isActive = true
        swatch.heightAnchor.constraint(equalToConstant: 22).isActive = true
        let hexLabel = NSTextField(labelWithString: "Hex:")
        hexLabel.font = Theme.label
        let hexRow = NSStackView(views: [hexLabel, hex, swatch])
        hexRow.alignment = .centerY
        note.font = Theme.label
        note.textColor = Theme.secondaryText
        note.stringValue = "The keyboard sets the brightness, so only the hue and how strong it is are kept."
        note.preferredMaxLayoutWidth = 220
        wheel.translatesAutoresizingMaskIntoConstraints = false
        wheel.widthAnchor.constraint(equalToConstant: 200).isActive = true
        wheel.heightAnchor.constraint(equalToConstant: 200).isActive = true
        wheel.onChange = { [weak self] in self?.showChoice(updateField: true) }
        let okButton = ThemedButton(title: "OK", target: self, action: #selector(ok))
        okButton.keyEquivalent = "\r"
        let buttons = NSStackView(views: [NSView(), ThemedButton(title: "Cancel", target: self, action: #selector(cancel)), okButton])
        let stack = NSStackView(views: [title, wheel, hexRow, note, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        wheel.centerXAnchor.constraint(equalTo: stack.centerXAnchor).isActive = true
        for v in [note, buttons] { v.widthAnchor.constraint(equalToConstant: 220).isActive = true }
        view = ThemedBackground(stack)
        showChoice(updateField: true)
    }

    private func showChoice(updateField: Bool) {
        let code = colourHex(hue: wheel.hue, sat: wheel.sat)
        if updateField { hex.stringValue = code }
        swatch.layer?.backgroundColor = Theme.qmkColour(code)?.cgColor
        swatch.layer?.borderColor = Theme.cgColor(Theme.text, in: swatch)
        swatch.layer?.borderWidth = 1
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let (h, s) = hueSat(hex: hex.stringValue) else { return }
        wheel.hue = h
        wheel.sat = s
        showChoice(updateField: false)
    }

    @objc private func ok() {
        if let (h, s) = hueSat(hex: hex.stringValue) {
            wheel.hue = h
            wheel.sat = s
        } else if !hex.stringValue.trimmingCharacters(in: .whitespaces).isEmpty,
                  hex.stringValue.trimmingCharacters(in: .whitespaces) != colourHex(hue: wheel.hue, sat: wheel.sat) {
            note.stringValue = "That isn't a hex colour: six digits, like #FF8000."
            note.textColor = Theme.problem
            return
        }
        done?(wheel.hue, wheel.sat)
        popover?.close()
    }

    @objc private func cancel() { popover?.close() }
}

/// A colour popup as an app profile's Layer colour is (ProfileForm's fillColours and showColour): the none item, QMK's
/// colour names, any custom colours, and Custom…, which opens the wheel. `value` is what a profile and layers.json save:
/// a QMK name, [hue, sat] for a custom colour, or nil for none. Used by a base layer's page (ProfilesWindow).
final class ColourPopup: NSObject {
    let popup = ThemedPopUpButton()
    /// The person picked a colour (not called when `value` is set).
    var onChange: () -> Void = {}
    private var shown = 0 // the choice before Custom… was picked, to put back until the wheel gives one
    private var popover: NSPopover?

    init(none: String) {
        super.init()
        popup.target = self
        popup.action = #selector(chosen)
        popup.addItem(withTitle: none)
        popup.addItems(withTitles: colourNames)
        popup.menu?.addItem(.separator())
        let custom = NSMenuItem(title: "Custom…", action: #selector(customColour), keyEquivalent: "")
        custom.target = self
        popup.menu?.addItem(custom)
    }

    var value: Any? {
        get {
            guard popup.indexOfSelectedItem > 0, let item = popup.selectedItem else { return nil }
            return item.representedObject as? [Int] ?? item.title
        }
        set { show(newValue) }
    }

    /// Shows a value, adding a custom colour's item if it hasn't one; nothing, or a value it can't read, shows none.
    private func show(_ value: Any?) {
        guard let choice = colourChoice(value) else {
            popup.selectItem(at: 0)
            shown = 0
            return
        }
        if popup.item(withTitle: choice.title) == nil, let hs = choice.hueSat, let menu = popup.menu {
            let item = NSMenuItem(title: choice.title, action: nil, keyEquivalent: "")
            item.representedObject = hs
            menu.insertItem(item, at: 1 + colourNames.count) // after the names, before the separator
        }
        popup.selectItem(withTitle: choice.title)
        shown = popup.indexOfSelectedItem
    }

    @objc private func chosen() {
        shown = popup.indexOfSelectedItem
        onChange()
    }

    @objc private func customColour() {
        // the system's popup selects Custom… before sending its action; show the choice it had until one's picked
        popup.selectItem(at: shown)
        let start = (value as? [Int]).map { ($0[0], $0[1]) }
            ?? (popup.selectedItem.flatMap { Theme.qmkColour($0.title) }).map { c -> (Int, Int) in
                let rgb = c.usingColorSpace(.sRGB) ?? c
                return (Int((rgb.hueComponent * 255).rounded()) % 255, Int((rgb.saturationComponent * 255).rounded()))
            } ?? (0, 255)
        popover?.close()
        let picker = ColourPicker(hue: start.0, sat: start.1)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = picker
        picker.popover = popover
        picker.done = { [weak self] h, s in
            guard let self else { return }
            self.show([h, s])
            self.onChange()
        }
        self.popover = popover
        popover.show(relativeTo: popup.bounds, of: popup, preferredEdge: .maxY)
    }
}
