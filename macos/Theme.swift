import AppKit

/// The menu-bar app's look in one place: the colours, fonts and sizes every window reads, and the light / dark choice.
/// The values are still the system's own; a themed look (the 8-bit one planned in the firmware's improvements.md)
/// replaces them here rather than in each window.
///
/// Colours resolve per appearance. A view that copies one into a CALayer has to copy it again when its appearance
/// changes: `cgColor(_:in:)`, called from `viewDidChangeEffectiveAppearance`.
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
            applyAppearance()
        }
    }

    /// Sets every window's appearance from the saved choice; called at launch.
    static func applyAppearance() { NSApp.appearance = appearance.nsAppearance }

    // MARK: colours

    static let text = NSColor.labelColor
    static let secondaryText = NSColor.secondaryLabelColor
    static let faintText = NSColor.tertiaryLabelColor
    static let editorText = NSColor.textColor // JSON and log text views
    static let accent = NSColor.controlAccentColor
    static let onAccent = NSColor.white // text on an accent fill, e.g. the IN USE pill
    static let problem = NSColor.systemRed
    static let warning = NSColor.systemOrange

    /// A colour as a CGColor for a layer, resolved for the view's light or dark appearance.
    static func cgColor(_ color: NSColor, in view: NSView) -> CGColor {
        var cg = color.cgColor
        view.effectiveAppearance.performAsCurrentDrawingAppearance { cg = color.cgColor }
        return cg
    }

    /// QMK's colour names (quantum/color.h) as AppKit colours, from their hue and saturation at full brightness.
    static func qmkColour(_ name: String?) -> NSColor? {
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

    static let body = NSFont.systemFont(ofSize: NSFont.systemFontSize)
    static let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
    static let smallItalic = NSFontManager.shared.convert(small, toHaveTrait: .italicFontMask)
    static let heading = NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)
    static let sectionHeading = NSFont.boldSystemFont(ofSize: NSFont.smallSystemFontSize) // the list's Apps / Sites
    static let pill = NSFont.systemFont(ofSize: 9, weight: .heavy)
    static let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    // MARK: sizes, in points

    static let listRowHeight: CGFloat = 56 // a profile in the App Profiles list
    static let listHeaderHeight: CGFloat = 24 // the list's Apps / Sites rows
    static let listIconSize: CGFloat = 40 // the app's icon in a profile's row
    static let swatchSize: CGFloat = 12 // a profile's layer colour in its row
    static let searchWidth: CGFloat = 300 // the App Profiles toolbar's search field
    static let windowInset: CGFloat = 12 // from a window's edge to its content
    static let paneInset: CGFloat = 16 // from the App Profiles editor pane's edge to its content
}
