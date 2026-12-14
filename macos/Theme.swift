import AppKit
import CoreText

/// The menu-bar app's look in one place: the colours, fonts and sizes every window reads, the light / dark choice, the
/// look (System or 8-bit), and whether 8-bit takes the keyboard's palette. All three are set in the Settings window.
///
/// In the System look every token is the system's own colour or font, as before the 8-bit looks existed. In an 8-bit
/// look the colours come from a palette and follow light / dark by themselves. Fonts and the look itself don't, so a
/// view that sets them re-applies them on `didChange`; a view that copies a colour into a CALayer also re-applies it on
/// `viewDidChangeEffectiveAppearance` (`cgColor(_:in:)`).
enum Theme {
    // MARK: light and dark

    enum Appearance: String, CaseIterable {
        case system, light, dark

        var title: String {
            switch self {
            case .system: return "System"
            case .light: return "Light"
            case .dark: return "Dark"
            }
        }

        fileprivate var nsAppearance: NSAppearance? {
            switch self {
            case .system: return nil
            case .light: return NSAppearance(named: .aqua)
            case .dark: return NSAppearance(named: .darkAqua)
            }
        }
    }

    private static let appearanceKey = "appearance"

    /// Light, dark, or following the system; kept between launches.
    static var appearance: Appearance {
        get { UserDefaults.standard.string(forKey: appearanceKey).flatMap(Appearance.init) ?? .system }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: appearanceKey)
            NSApp.appearance = newValue.nsAppearance
        }
    }

    // MARK: look

    enum Look: String, CaseIterable {
        case system, eightBit

        var title: String {
            switch self {
            case .system: return "System"
            case .eightBit: return "8-bit"
            }
        }
    }

    /// Posted on the main thread when the look, matching the keyboard, or the keyboard's palette changes.
    static let didChange = Notification.Name("ThemeDidChange")

    private static let lookKey = "look"
    private static let matchKeyboardKey = "matchKeyboardPalette"

    /// The look; kept between launches.
    static var look: Look {
        get { UserDefaults.standard.string(forKey: lookKey).flatMap(Look.init) ?? .system }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: lookKey)
            changed()
        }
    }

    /// 8-bit in the keyboard's sparkle palette instead of Game Boy / amber; kept between launches.
    static var matchesKeyboard: Bool {
        get { UserDefaults.standard.bool(forKey: matchKeyboardKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: matchKeyboardKey)
            changed()
        }
    }

    /// An 8-bit look: pixel font for names and headings, palette colours, square pixel shapes.
    static var isPixel: Bool { look != .system }

    /// At launch: the saved appearance, the pixel font, and following the keyboard's palette file next to the config.
    static func start(configPath: String) {
        // before matching the keyboard was its own setting it was a third look
        if UserDefaults.standard.string(forKey: lookKey) == "keyboard" {
            UserDefaults.standard.set(Look.eightBit.rawValue, forKey: lookKey)
            UserDefaults.standard.set(true, forKey: matchKeyboardKey)
        }
        NSApp.appearance = appearance.nsAppearance
        if let url = Bundle.main.url(forResource: "VT323-Regular", withExtension: "ttf") {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
        paletteURL = URL(fileURLWithPath: configPath).deletingLastPathComponent().appendingPathComponent("keyboard-palette.json")
        loadKeyboardPalette()
        paletteTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in loadKeyboardPalette() }
    }

    /// Tells every window to restyle what it set itself, then redraws everything so the palette colours resolve again.
    private static func changed() {
        NotificationCenter.default.post(name: didChange, object: nil)
        func redraw(_ view: NSView) {
            view.needsDisplay = true
            view.subviews.forEach(redraw)
        }
        for window in NSApp.windows {
            (window.contentView?.superview ?? window.contentView).map(redraw)
        }
    }

    // MARK: palettes

    private struct Palette {
        var window, sidebar, panel, text, secondaryText, faintText, line, selection, onSelection, accent, onAccent,
            overridden, highlight: NSColor
    }

    private static func hex(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(value >> 16 & 0xFF) / 255, green: CGFloat(value >> 8 & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    /// The original Game Boy's four greens, for light.
    private static let gameBoy = Palette(
        window: hex(0xE0F8D0), sidebar: hex(0xD0EEBE), panel: hex(0xE8FBDC), text: hex(0x081820), secondaryText: hex(0x346856),
        faintText: hex(0x5A8A6E), line: hex(0x346856), selection: hex(0x346856), onSelection: hex(0xE0F8D0),
        accent: hex(0x081820), onAccent: hex(0xE0F8D0), overridden: hex(0x88C070), highlight: hex(0x081820))

    /// Amber phosphor on black, for dark.
    private static let amber = Palette(
        window: hex(0x0A0804), sidebar: hex(0x110D06), panel: hex(0x16110A), text: hex(0xFFB000), secondaryText: hex(0xC98E1A),
        faintText: hex(0x8A6414), line: hex(0x8A6414), selection: hex(0xFFB000), onSelection: hex(0x0A0804),
        accent: hex(0xFFB000), onAccent: hex(0x0A0804), overridden: hex(0x5A4210), highlight: hex(0xFFE08A))

    /// The keyboard's sparkle palette (three colours) on near-white or near-black, tinted with its first colour.
    private static func keyboardPalette(_ c: [NSColor], dark: Bool) -> Palette {
        let base: NSColor = dark ? .black : .white
        let selection = dark ? c[0] : mix(c[0], .black, 0.35)
        let accent = dark ? c[1] : mix(c[1], .black, 0.3)
        return Palette(
            window: mix(base, c[0], 0.10), sidebar: mix(base, c[0], dark ? 0.14 : 0.16), panel: mix(base, c[0], 0.05),
            text: dark ? hex(0xF2F2F2) : hex(0x141414), secondaryText: dark ? hex(0xB4B4B4) : hex(0x4A4A4A),
            faintText: dark ? hex(0x7E7E7E) : hex(0x7A7A7A), line: mix(c[0], .black, dark ? 0.25 : 0.45),
            selection: selection, onSelection: readable(on: selection), accent: accent, onAccent: readable(on: accent),
            overridden: c[1], highlight: dark ? c[2] : mix(c[2], .black, 0.25))
    }

    /// a, moved `amount` of the way towards b.
    static func mix(_ a: NSColor, _ b: NSColor, _ amount: CGFloat) -> NSColor {
        guard let a = a.usingColorSpace(.sRGB), let b = b.usingColorSpace(.sRGB) else { return a }
        let t = max(0, min(1, amount))
        return NSColor(srgbRed: a.redComponent + (b.redComponent - a.redComponent) * t,
                       green: a.greenComponent + (b.greenComponent - a.greenComponent) * t,
                       blue: a.blueComponent + (b.blueComponent - a.blueComponent) * t, alpha: 1)
    }

    /// Black or white, whichever reads better on the colour.
    static func readable(on colour: NSColor) -> NSColor {
        guard let c = colour.usingColorSpace(.sRGB) else { return .black }
        func linear(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        let luminance = 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
        return luminance > 0.18 ? .black : .white
    }

    // MARK: the keyboard's palette

    private static var paletteURL: URL?
    private static var paletteModified: Date?
    private static var paletteTimer: Timer?
    private static var keyboardPalettes: (light: Palette, dark: Palette)?

    /// The keyboard's sparkle palette's name (rainbow, blues, …) and colours once the host has saved one, for Settings.
    private(set) static var keyboardPaletteName: String?
    private(set) static var keyboardColours: [NSColor] = []

    /// Reads keyboard-palette.json, which the host writes when the keyboard sends its palette (firmware 5.6.0).
    private static func loadKeyboardPalette() {
        guard let url = paletteURL else { return }
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        guard modified != paletteModified else { return }
        paletteModified = modified
        guard let data = try? Data(contentsOf: url),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let colours = (json["colours"] as? [String])?.compactMap(colour(hex:)), colours.count == 3 else { return }
        keyboardPalettes = (keyboardPalette(colours, dark: false), keyboardPalette(colours, dark: true))
        keyboardPaletteName = json["name"] as? String
        keyboardColours = colours
        changed() // Settings shows the palette even when it isn't in use
    }

    private static func colour(hex text: String) -> NSColor? {
        guard text.hasPrefix("#"), text.count == 7, let value = UInt32(text.dropFirst(), radix: 16) else { return nil }
        return hex(value)
    }

    /// The palette in use for light or dark; nil in the System look. Matching the keyboard before it has sent a palette
    /// uses the 8-bit one.
    private static func palette(dark: Bool) -> Palette? {
        switch look {
        case .system: return nil
        case .eightBit:
            if matchesKeyboard, let k = keyboardPalettes { return dark ? k.dark : k.light }
            return dark ? amber : gameBoy
        }
    }

    /// The system colour in the System look; otherwise a colour that picks the palette's for light or dark when drawn.
    private static func token(_ system: NSColor, _ pick: @escaping (Palette) -> NSColor) -> NSColor {
        guard isPixel else { return system }
        return NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return palette(dark: dark).map(pick) ?? system
        }
    }

    // MARK: colours

    static var text: NSColor { token(.labelColor) { $0.text } }
    static var secondaryText: NSColor { token(.secondaryLabelColor) { $0.secondaryText } }
    static var faintText: NSColor { token(.tertiaryLabelColor) { $0.faintText } }
    static var editorText: NSColor { token(.textColor) { $0.text } } // JSON and log text views
    static var editorBackground: NSColor { token(.textBackgroundColor) { $0.panel } }
    static var windowBackground: NSColor { token(.windowBackgroundColor) { $0.window } }
    static var sidebarBackground: NSColor { token(.controlBackgroundColor) { $0.sidebar } }
    static var panelBackground: NSColor { token(.controlBackgroundColor) { $0.panel } } // the board's unset controls
    static var line: NSColor { token(.separatorColor) { $0.line } } // the board's outlines
    static var selection: NSColor { token(.selectedContentBackgroundColor) { $0.selection } }
    static var onSelection: NSColor { token(.alternateSelectedControlTextColor) { $0.onSelection } }
    static var accent: NSColor { token(.controlAccentColor) { $0.accent } }
    static var onAccent: NSColor { token(.white) { $0.onAccent } } // text on an accent fill, e.g. the IN USE pill
    static var overridden: NSColor { token(.controlAccentColor) { $0.overridden } } // a board control the profile sets
    static var highlight: NSColor { token(.keyboardFocusIndicatorColor) { $0.highlight } } // the board's open or hovered control
    static let problem = NSColor.systemRed
    static let warning = NSColor.systemOrange

    /// A colour as a CGColor for a layer, resolved for the view's light or dark appearance.
    static func cgColor(_ color: NSColor, in view: NSView) -> CGColor {
        var cg = color.cgColor
        view.effectiveAppearance.performAsCurrentDrawingAppearance { cg = color.cgColor }
        return cg
    }

    /// QMK's colour names (quantum/color.h) as AppKit colours, from their hue and saturation at full brightness; a
    /// custom colour's title, its hex code ("#FF8000", ColourPicker.swift), as itself.
    static func qmkColour(_ name: String?) -> NSColor? {
        if let name, name.hasPrefix("#"), name.count == 7, let v = Int(name.dropFirst(), radix: 16) {
            return NSColor(srgbRed: CGFloat(v >> 16 & 0xFF) / 255, green: CGFloat(v >> 8 & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        }
        let hs: [String: (CGFloat, CGFloat)] = [
            "RED": (0, 255), "CORAL": (11, 176), "ORANGE": (21, 255), "GOLDENROD": (30, 218), "GOLD": (36, 255),
            "YELLOW": (43, 255), "CHARTREUSE": (64, 255), "GREEN": (85, 255), "SPRINGGREEN": (106, 255),
            "TURQUOISE": (123, 90), "TEAL": (128, 255), "CYAN": (128, 255), "AZURE": (132, 102), "BLUE": (170, 255),
            "PURPLE": (191, 255), "MAGENTA": (213, 255), "PINK": (234, 128), "WHITE": (0, 0),
        ]
        guard let name, let (h, s) = hs[name.uppercased()] else { return nil }
        return NSColor(hue: h / 255, saturation: s / 255, brightness: 1, alpha: 1)
    }

    // MARK: fonts

    /// VT323 at a size; it runs small, so the 8-bit sizes are about half again the system ones. Falls back to the
    /// system's monospaced font if it isn't installed (a build without the app bundle's Resources).
    private static func pixel(_ size: CGFloat) -> NSFont {
        NSFont(name: "VT323", size: size) ?? .monospacedSystemFont(ofSize: size * 0.7, weight: .regular)
    }

    // the JSON and log views, alerts and the menu-bar menu keep the system fonts in every look, to stay readable
    static var body: NSFont { isPixel ? pixel(21) : .systemFont(ofSize: NSFont.systemFontSize) } // a profile's name in the list
    static var small: NSFont { isPixel ? pixel(17) : .systemFont(ofSize: NSFont.smallSystemFontSize) }
    static var smallItalic: NSFont { isPixel ? pixel(17) : NSFontManager.shared.convert(small, toHaveTrait: .italicFontMask) }
    static var heading: NSFont { isPixel ? pixel(21) : .boldSystemFont(ofSize: NSFont.systemFontSize) }
    static var sectionHeading: NSFont { isPixel ? pixel(17) : .boldSystemFont(ofSize: NSFont.smallSystemFontSize) } // the list's note when there are no base layers; a form's section titles
    static var label: NSFont { isPixel ? pixel(19) : .systemFont(ofSize: NSFont.systemFontSize) } // form labels, messages
    static var field: NSFont { isPixel ? pixel(19) : .systemFont(ofSize: NSFont.systemFontSize) } // text and search fields
    static var control: NSFont { isPixel ? pixel(19) : .systemFont(ofSize: NSFont.systemFontSize) } // popups and their menus
    static var alarm: NSFont { isPixel ? pixel(40) : .systemFont(ofSize: 26, weight: .heavy) } // Build & Flash's DO NOT UNPLUG
    static var pill: NSFont { isPixel ? pixel(28) : .systemFont(ofSize: 18, weight: .heavy) } // IN USE
    static var tag: NSFont { isPixel ? pixel(14) : .systemFont(ofSize: 9, weight: .heavy) } // a list row's BASE LAYER / APP PROFILE / SITE
    static var boardLabel: NSFont { pixel(18) } // the board view's captions; the board is pixel art in every look
    static let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    // MARK: sizes, in points

    static let listRowHeight: CGFloat = 56 // a profile in the App Profiles list
    static let listHeaderHeight: CGFloat = 24 // the list's note when there are no base layers
    static let listIconSize: CGFloat = 40 // the app's icon in a profile's row
    static let swatchSize: CGFloat = 24 // a profile's layer colour in its row
    static let searchWidth: CGFloat = 300 // the App Profiles toolbar's search field
    static let windowInset: CGFloat = 12 // from a window's edge to its content
    static let paneInset: CGFloat = 16 // from the App Profiles editor pane's edge to its content
    static let boardPixel: CGFloat = 3 // one pixel of the board view's art
}
