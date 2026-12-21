import AppKit

/// A key, thumb key, paddle, dpad direction, encoder or fin, in a device's render pixels: its centre, size and turn.
struct BoardElement {
    let centre: NSPoint
    let size: NSSize
    let rotation: CGFloat // degrees, clockwise on screen
}

/// What a board control shows: set by the profile, its LED colour, and a line per action for its tooltip.
struct BoardSlotState {
    var set: Bool
    var led: NSColor?
    var summary: String
    var label = "" // short, for the board: what it does, or without a profile what it does then
    var named = false // the label is a name the profile gave it (a ring's), so not faint even when nothing's set
}

/// A part of a base layer, as layers.json has it: a key (LAYOUT index, and its LEDMAP index if it has a led), a dpad
/// button (its DPADMAP index for the led), an encoder (0-5, ENCODER_CCW_CW's order), or a pedal.
enum BoardTarget: Equatable {
    case key(index: Int, led: Int?)
    case dpad(index: Int, led: Int?)
    case encoder(Int)
    case pedal(Int) // the pedals' panel: each foot's left, toe, ball, right, left foot first
    case panel(Int) // the wing's led panel: each half's logo, then its surround, the left half first (layers.json's panelLeds)
}

/// A device, both halves true to life, drawn from its definition (`devices/*.json`, Devices.swift): the keyboard (the
/// mk22's case and parts, DeviceBoardView+Keyboard.swift) or the foot pedals (the mk2's, DeviceBoardView+Pedals.swift).
/// The same view for both, three ways:
/// - a base layer (`shown`): each part as the layer has it in layers.json: a key a dark cap with its keycode as a short
///   label and its led as a bar along the top, a transparent one showing the bottom layer's (`below`) faint, parts that
///   differ from the factory layer dotted (`changed`). With `onEdit` set, a click (or Return on the focused part) opens a
///   part for editing (LayerEditor.swift).
/// - an app profile (`slotState` set): every slot as the profile has it, faint with what it does without one when the
///   profile doesn't set it; a click opens one (`onSelect`).
/// - neither, the pedals only: `_QWERTY`'s pedal cells as the firmware was first built with them, read only, a click
///   saying what one does (the render tool's fixture).
/// The layer's name (or the profile's label) is in the title bar across the top. Pointing at anything shows what it does.
/// In an 8-bit look it's drawn on a pixel grid (PixelBoardView), its text sharp over it.
final class DeviceBoardView: PixelBoardView, NSPopoverDelegate {
    /// The device drawn; another (Settings, Devices.didChange) lays the board out again.
    var device: DeviceDefinition {
        didSet {
            keyboardCase = device.kind == "keyboard" ? KeyboardCase(device) : nil
            pedalCase = device.kind == "pedals" ? PedalCase(device) : nil
            parts = Self.parts(of: device, ring: keyboardCase?.ring)
            focused = nil
            hover = nil
            needsDisplay = true
        }
    }

    var shown: BaseLayer? { didSet { rebuild() } }
    var below: BaseLayer? { didSet { rebuild() } } // what a transparent part shows
    var colours = LedColours(defines: [:]) { didSet { needsDisplay = true } }
    /// App mode: a profile slot's state (label, led, whether it's set).
    var slotState: ((String) -> BoardSlotState)? { didSet { rebuild() } }
    var onSelect: ((String, NSRect) -> Void)?
    /// App mode: the profile's colour, for the layer fin and the pedals' indicators; nil for none (white).
    var layerColour: (() -> NSColor?)? { didSet { needsDisplay = true } }
    /// App mode: the profile's label for the title bar, or APP without one.
    var screenTitle: (() -> String)?
    /// App mode: the slot whose editor is open, outlined until it closes.
    var openSlot: String? { didSet { needsDisplay = true } }
    /// A base layer being edited: a part was clicked, or opened from the keyboard; with its name and where it is.
    var onEdit: ((BoardTarget, String, NSRect) -> Void)? { didSet { needsDisplay = true } }
    /// On a base layer or an app profile, a click on a trackball (the silver the dpad's cap leaves showing) opens the layer's trackball
    /// settings for that ball (Trackball.swift), given where the ball is in the view and whether it's the left one.
    var onTrackball: ((NSRect, Bool) -> Void)?
    /// A base layer's parts that differ from the factory layer, marked with a dot.
    var changed: ((BoardTarget) -> Bool)? { didSet { needsDisplay = true } }
    /// Parts an upgrade of the board's template brought in (BoardMarks), marked with a diamond, and why ("the upgrade to ...").
    var marked: ((BoardTarget) -> Bool)? { didSet { needsDisplay = true } }
    var markedWhy = ""
    /// The base layer part whose editor is open (its name), outlined until it closes.
    var openPart: String? { didSet { needsDisplay = true } }
    /// The part the keyboard moves between (BoardFocus.swift), outlined while the board has the focus.
    var focused: Int? { didSet { if focused != oldValue { needsDisplay = true } } }

    /// Something a person presses or turns, from the definition, laid out on screen in draw.
    struct Part {
        enum Kind {
            case key(index: Int, led: Int?) // LAYOUT index, LEDMAP index: a key, thumb key or paddle
            case dpad(index: Int, led: Int?, direction: Int) // 0 up, 1 right, 2 down, 3 left, 4 press
            case wheel(encoder: Int)
            case ring(encoder: Int)
            case pedal(cell: Int, side: Bool) // its place in layers.json's pedal parts; a side button, on a rail
            case panel(cell: Int) // the wing's led panel: its place in layers.json's panelLeds (half * 2: the logo, + 1 its surround)
        }

        let kind: Kind
        let left: Bool
        let element: BoardElement // a keyboard part's, in the device's render pixels
        let button: NSRect // a pedal's button
        let hit: NSRect // where a pedal is clicked: its button, and for a side button the rail beside it, where its legend is
        let name: String
        let slot: String? // the profile slot it is, if a profile can set it
    }

    /// Whether a part opens when clicked (or from the keyboard): a profile's slot (the wing panel's parts are slots too).
    func clickable(_ part: Part) -> Bool { part.slot != nil }

    var parts: [Part] = []
    /// The mk22's case and the mk2's, as the definition has them.
    private(set) var keyboardCase: KeyboardCase?
    private(set) var pedalCase: PedalCase?
    var isPedals: Bool { device.kind == "pedals" }
    // the tooltip follows the part pointed at: the parts overlap (the ring round the thumbs), so one rect each won't do
    private var hover: Int? { didSet { if hover != oldValue { rebuild() } } }
    /// The trackball pointed at (true the left), lit round its edge as a part is.
    private(set) var hoverBall: Bool? { didSet { if hoverBall != oldValue { rebuild() } } }
    var appMode: Bool { slotState != nil }
    /// Whether parts can be clicked: an app profile's slots, a base layer's parts while it's being edited, or the pedals'
    /// fixture, which says what a pedal does.
    var interactive: Bool { appMode || (onEdit != nil && shown.map { !$0.host } == true) || (isPedals && shown == nil) }

    init(device: DeviceDefinition) {
        self.device = device
        keyboardCase = device.kind == "keyboard" ? KeyboardCase(device) : nil
        pedalCase = device.kind == "pedals" ? PedalCase(device) : nil
        super.init(frame: .zero)
        parts = Self.parts(of: device, ring: keyboardCase?.ring)
        setAccessibilityRole(.group)
        setAccessibilityLabel(isPedals ? "Pedals: the foot pedals' controls" : "Board: the keyboard's keys, encoders and dpads")
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The definition's parts, in its order, which is the drawing order: the rings first, so the keys and the dpads they
    /// surround are drawn over them and found first, and thumb 1 after thumb 2, as it stands in front of it.
    private static func parts(of device: DeviceDefinition, ring: KeyboardCase.Ring?) -> [Part] {
        let directions = ["up", "right", "down", "left", "press"]
        // the wing panel's two bars a half, from the case, first: nothing overlaps them
        var panel: [Part] = []
        if let bars = device.case.panel {
            for (half, left) in [true, false].enumerated() {
                let side = left ? "Left" : "Right"
                for (i, (bar, name)) in [(bars.logo, "logo"), (bars.surround, "logo surround")].enumerated() {
                    let element = BoardElement(centre: NSPoint(x: bar.at[0], y: bar.at[1]), size: NSSize(width: bar.size[0], height: bar.size[1]),
                                               rotation: 0)
                    // its profile slot, as the host's PANEL_SLOTS name it
                    let slot = "\(left ? "L" : "R")_PANEL_\(i == 0 ? "LOGO" : "SURROUND")"
                    panel.append(Part(kind: .panel(cell: half * 2 + i), left: left, element: element, button: .zero, hit: .zero,
                                      name: "\(side) wing panel's \(name)", slot: slot))
                }
            }
        }
        return panel + device.parts.compactMap { p in
            let kind: Part.Kind
            switch p.kind {
            case "key", "thumb", "paddle":
                guard let index = p.layout else { return nil }
                kind = .key(index: index, led: p.led)
            case "dpad":
                guard let index = p.layout, let direction = directions.firstIndex(of: p.direction ?? "") else { return nil }
                kind = .dpad(index: index, led: p.led, direction: direction)
            case "wheel":
                guard let encoder = p.encoder else { return nil }
                kind = .wheel(encoder: encoder)
            case "ring":
                guard let encoder = p.encoder else { return nil }
                kind = .ring(encoder: encoder)
            case "main", "secondary", "side":
                guard let cell = p.cell else { return nil }
                kind = .pedal(cell: cell, side: p.kind == "side")
            default:
                return nil
            }
            let outer = ring?.outer ?? 0
            let element = p.kind == "ring"
                ? BoardElement(centre: p.centre, size: NSSize(width: 2 * outer, height: 2 * outer), rotation: 0)
                : BoardElement(centre: p.centre, size: p.extent, rotation: p.rot ?? 0)
            return Part(kind: kind, left: p.left, element: element, button: p.rectangle, hit: p.hitRect, name: p.name, slot: p.slot)
        }
    }

    func isRing(_ part: Part) -> Bool {
        if case .ring = part.kind { return true }
        return false
    }

    /// What a part is in layers.json, for the base layer editor.
    func target(_ part: Part) -> BoardTarget {
        switch part.kind {
        case .key(let index, let led): return .key(index: index, led: led)
        case .dpad(let index, let led, _): return .dpad(index: index, led: led)
        case .wheel(let encoder), .ring(let encoder): return .encoder(encoder)
        case .pedal(let cell, _): return .pedal(cell)
        case .panel(let cell): return .panel(cell)
        }
    }

    /// Opens a part: an app profile's slot, a base layer's part, or what the pedals' fixture does.
    private func open(_ i: Int) {
        let part = parts[i]
        if appMode {
            if let slot = part.slot { onSelect?(slot, anchor(part)) }
        } else if shown != nil {
            if interactive { onEdit?(target(part), part.name, anchor(part)) }
        } else if isPedals, case .pedal(let cell, _) = part.kind {
            inspect(part, cell: cell)
        }
    }

    // MARK: layout: render pixels to the view

    /// The pedals' panel's width as a share of the keyboard's, under it.
    static let pedalShare: CGFloat = 0.6

    private var extent: (minX: CGFloat, minY: CGFloat, maxX: CGFloat, maxY: CGFloat) {
        (device.extent[0], device.extent[1], device.extent[2], device.extent[3])
    }
    var gap: CGFloat { device.gap } // between the halves, in render pixels
    var titleBar: CGFloat { device.titleBar } // the title bar along the top, in render pixels
    /// A half's width in render pixels: what the board shows of it.
    var halfWidth: CGFloat { extent.maxX - extent.minX }

    /// A device's board, both halves and the title bar, in its render pixels.
    static func size(of device: DeviceDefinition) -> NSSize {
        NSSize(width: 2 * (device.extent[2] - device.extent[0]) + device.gap, height: device.extent[3] - device.extent[1] + device.titleBar)
    }

    /// The board's width over its height, for a constraint.
    var aspect: CGFloat { Self.size(of: device).width / Self.size(of: device).height }

    /// The keyboard's grid on screen: the pedals' panel is `pedalShare` of its width over a photo of a different width,
    /// so a grid pixel there is as many of the photo's pixels as make the same size.
    override var artPixel: CGFloat {
        guard isPedals else { return Self.artPixel }
        return Self.artPixel * Self.size(of: device).width / (Self.pedalShare * Self.size(of: Devices.keyboard).width)
    }

    override var scale: CGFloat {
        let size = Self.size(of: device)
        return max(0.05, min(bounds.width / size.width, bounds.height / size.height))
    }
    var origin: NSPoint {
        let size = Self.size(of: device)
        return NSPoint(x: ((bounds.width - size.width * scale) / 2).rounded(), y: ((bounds.height - size.height * scale) / 2).rounded())
    }

    /// A render point of a half, in the view; the left half is the mirror.
    func place(_ p: NSPoint, left: Bool) -> NSPoint {
        let u = p.x - extent.minX
        let x = left ? halfWidth - u : halfWidth + gap + u
        return NSPoint(x: origin.x + x * scale, y: origin.y + (titleBar + p.y - extent.minY) * scale)
    }

    /// A render rect of a half, in the view; the left half is the mirror.
    func place(_ r: NSRect, left: Bool) -> NSRect {
        let u0 = r.minX - extent.minX, u1 = r.maxX - extent.minX
        let (a, b) = left ? (halfWidth - u1, halfWidth - u0) : (halfWidth + gap + u0, halfWidth + gap + u1)
        return NSRect(x: origin.x + a * scale, y: origin.y + (titleBar + r.minY - extent.minY) * scale,
                      width: (b - a) * scale, height: r.height * scale)
    }

    /// A rounded rect of a half, in the view.
    func box(_ r: NSRect, left: Bool, radius: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: place(r, left: left), xRadius: radius * scale, yRadius: radius * scale)
    }

    func transform(_ element: BoardElement, left: Bool) -> AffineTransform {
        let c = place(element.centre, left: left)
        var t = AffineTransform(translationByX: c.x, byY: c.y)
        t.rotate(byDegrees: left ? -element.rotation : element.rotation)
        t.scale(scale)
        return t
    }

    /// A part's outline in the view: what's hit, and the focus outline of a keyboard part.
    func path(_ part: Part) -> NSBezierPath {
        switch part.kind {
        case .ring: return ringPath(left: part.left)
        case .dpad(_, _, let direction): return dpadPath(direction: direction, left: part.left)
        case .pedal: return NSBezierPath(rect: place(part.hit, left: part.left))
        default: break
        }
        let e = part.element
        let rect = NSRect(x: -e.size.width / 2, y: -e.size.height / 2, width: e.size.width, height: e.size.height)
        let radius: CGFloat
        switch part.kind {
        case .wheel, .panel: radius = e.size.width / 2
        default: radius = 10
        }
        let p = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        p.transform(using: transform(e, left: part.left))
        return p
    }

    // MARK: drawing

    override var hasContent: Bool { shown != nil || appMode || isPedals }

    var title: String {
        if appMode {
            let label = screenTitle?() ?? "APP"
            return label == "APP" ? "APP" : "APP: \(label)"
        }
        return shown?.title ?? (isPedals ? "QWERTY" : "")
    }

    override func drawBoard() {
        defer { followAnimation() }
        animating = false
        let size = Self.size(of: device)
        drawTitleBar(NSRect(x: origin.x, y: origin.y, width: size.width * scale, height: titleBar * scale), device: device.title, title: title)
        if keyboardCase != nil { drawKeyboardCase() }
        if pedalCase != nil { drawFeet() }
        for (i, part) in parts.enumerated() {
            let hovered = i == hover || (part.slot != nil && part.slot == openSlot && interactive) || (part.name == openPart && !appMode)
            draw(part, hovered: hovered)
        }
        if let focused, focused < parts.count, hasFocus {
            let part = parts[focused]
            let outline = isPedals ? box(part.hit.insetBy(dx: -8, dy: -8), left: part.left, radius: 16) : path(part)
            Theme.accent.setStroke()
            outline.lineWidth = 3
            outline.stroke()
        }
    }

    private func draw(_ part: Part, hovered: Bool) {
        let look = appearance(of: part)
        let dotted = !appMode && shown != nil && changed?(target(part)) == true
        let diamond = !appMode && shown != nil && marked?(target(part)) == true
        switch part.kind {
        case .key:
            drawCap(part, look: look, outline: path(part), hovered: hovered)
        case .wheel(let encoder), .ring(let encoder):
            drawEncoder(part, encoder: encoder, look: look, outline: path(part), hovered: hovered)
        case .dpad(_, _, let direction):
            drawDpad(part, direction: direction, look: look, outline: path(part), hovered: hovered)
        case .panel:
            drawPanel(part, look: look, outline: path(part), hovered: hovered)
        case .pedal:
            drawPedal(part, look: look, hovered: hovered)
            if dotted { drawPedalChangedDot(part) }
            if diamond { drawPedalMark(part) }
            return
        }
        if dotted { drawChangedDot(part) }
        if diamond { drawMark(part) }
        if hapticSummary(part) != nil { drawHapticMark(part) }
    }

    /// A base layer part's own haptic in words (T2): a key's cell, or an encoder's turns; nil when it has none.
    func hapticSummary(_ part: Part) -> String? {
        if appMode { return part.slot.flatMap { slotHaptic?($0) } }
        guard let layer = shown, !layer.host else { return nil }
        switch part.kind {
        case .key(let index, _), .dpad(let index, _, _):
            return index < layer.haptics.count ? layer.haptics[index].summary : nil
        case .wheel(let e), .ring(let e):
            guard e < layer.encoderHaptics.count else { return nil }
            let turns = zip(["⟲", "⟳"], layer.encoderHaptics[e]).compactMap { arrow, cell in cell.summary.map { "\(arrow) \($0.lowercased())" } }
            return turns.isEmpty ? nil : turns.joined(separator: ", ")
        default: return nil
        }
    }

    // MARK: what a part shows

    /// What a part looks like: its label, led, whether a profile sets it, and whether its label is faint (a transparent
    /// part showing the bottom layer's, or a profile slot showing what it does without one).
    struct Look {
        var label: String
        var led: NSColor?
        var set = false
        var faint = false
        /// The led isn't the shown layer's (or profile's) own: it comes from a layer below, or the keymap's default. Drawn
        /// dimmed and hatched.
        var inherited = false
        /// An app profile sets this slot: its keycode, or a led of its own.
        var marks: Bool { self.set || (led != nil && !inherited) }
    }

    func led(_ name: String) -> NSColor? {
        if case .hsv(let colour)? = colours.colour(name) { return colour }
        return nil
    }

    /// A part's led as the keyboard lights it, and where that comes from.
    struct StackLed {
        var colour: NSColor? // nil: off, or left to the base effect
        var inherited = false
        var from: String? // the layer it comes from, or the default's name, when inherited
    }

    /// The layers a led is looked for in, top first: the shown layer, then the bottom one; in app mode only the bottom
    /// one, as the profile's own colour is its slot's.
    private var ledStack: [BaseLayer] {
        var out: [BaseLayer] = []
        for layer in (appMode ? [below] : [shown, below]).compactMap({ $0 }) where !out.contains(where: { $0.name == layer.name }) {
            out.append(layer)
        }
        return out
    }

    /// A part's led as the firmware finds it (`rgb_ledmaps.c`'s `layer_stack_color`, `encoder_leds.c`'s
    /// `enc_leds_colour`): the first layer down the stack that sets it, `___t___` going on down; an encoder with nothing
    /// set, or `___b___`, gets the board template's colour (`LedColours.encoderDefault`). The wing panel with nothing
    /// set shows the firmware's fixed colours (`Self.panelDefault`). Anything not the shown layer's own is `inherited`.
    func stackLed(_ part: Part) -> StackLed {
        var led = plainStackLed(part)
        // an encoder's still colour animates by the highest layer that sets an animation on it, whichever layer the
        // colour comes from (encoder_leds.c's enc_leds_anim, R4)
        var encoder: Int?
        if case .wheel(let e) = part.kind { encoder = e }
        if case .ring(let e) = part.kind { encoder = e }
        // (app mode: the profile's slot first, as _APP is the top layer)
        let slotCell = appMode ? part.slot.flatMap { slotAnimation?($0) }.flatMap { $0 == LedAnims.none ? nil : $0 } : nil
        let layerCell = { [ledStack] (e: Int) in
            ledStack.lazy.map { e < $0.encoderAnims.count ? $0.encoderAnims[e] : LedAnims.none }.first { $0 != LedAnims.none }
        }
        if let encoder, let colour = led.colour, let cell = slotCell ?? layerCell(encoder) {
            let rect = path(part).bounds
            led.colour = animate(colour, cell: cell, at: NSPoint(x: rect.midX, y: rect.midY), wave: false)
        }
        return led
    }

    private func plainStackLed(_ part: Part) -> StackLed {
        var encoder: Int?
        if case .wheel(let e) = part.kind { encoder = e }
        if case .ring(let e) = part.kind { encoder = e }
        var panel: Int?
        if case .panel(let cell) = part.kind { panel = cell }
        func fallback() -> StackLed {
            if let panel {
                let (name, why) = Self.panelDefault[panel % 2]
                return StackLed(colour: name.flatMap(led), inherited: true, from: why)
            }
            guard let encoder, case .hsv(let colour)? = colours.encoderDefault(encoder) else { return StackLed() }
            return StackLed(colour: colour, inherited: true, from: "the template's default")
        }
        for (depth, layer) in ledStack.enumerated() {
            guard let cell = ledName(part, in: layer) else { continue }
            switch colours.colour(cell) {
            case .transparent?: continue
            case .off?: return StackLed()
            case .hsv(let colour)?:
                let inherited = appMode || depth > 0
                return StackLed(colour: animated(colour, part, in: layer, fellThrough: depth > 0), inherited: inherited,
                                from: inherited ? "\(colours.title(cell)) from \(layer.title)" : nil)
            case .base? where panel != nil: return StackLed(inherited: depth > 0 || appMode, from: "the base effect")
            case .base?, nil: return fallback()
            }
        }
        return fallback()
    }

    /// The wing panel's colours with nothing set down the stack: the firmware's (rgb_ledmaps.c's panel_colour: the logo
    /// cyan, the surround white, which shows the base effect), the logo's then the surround's.
    static let panelDefault: [(String?, String)] = [("CYAN", "the firmware's logo colour"), (nil, "the base effect, as the firmware leaves it")]

    private func appearance(of part: Part) -> Look {
        if appMode {
            let under = stackLed(part)
            if let slot = part.slot, let state = slotState?(slot) {
                if let led = state.led { return Look(label: state.label, led: appAnimated(led, part, own: true), set: state.set) }
                return Look(label: state.label, led: appAnimated(under.colour, part, own: false), set: state.set,
                            faint: !state.set && !state.named, inherited: true)
            }
            return Look(label: belowLabel(part) ?? "", led: appAnimated(under.colour, part, own: false), faint: true, inherited: true)
        }
        if case .pedal(let cell, _) = part.kind {
            guard let layer = shown, cell < layer.pedalKeys.count else { return fixtureLook(part, cell: cell) }
            let own = keyLabel(layer.pedalKeys[cell]), led = stackLed(part)
            if own.isEmpty, let below, below.name != layer.name {
                return Look(label: keyLabel(below.pedalKeys[cell]), led: led.colour, faint: true, inherited: led.inherited)
            }
            return Look(label: own, led: led.colour, inherited: led.inherited)
        }
        guard let layer = shown else { return Look(label: "") }
        let led = stackLed(part)
        switch part.kind {
        case .key(let index, _), .dpad(let index, _, _):
            let own = keyLabel(layer.keys[index])
            if own.isEmpty, below?.name != layer.name, let under = belowLabel(part) {
                return Look(label: under, led: led.colour, faint: true, inherited: led.inherited)
            }
            return Look(label: own, led: led.colour, inherited: led.inherited)
        case .ring, .panel:
            return Look(label: "", led: led.colour, inherited: led.inherited) // unlabelled: its turns are in the tooltip
        case .wheel(let encoder):
            let turns = layer.encoders[encoder].map(keyLabel)
            if turns.allSatisfy(\.isEmpty), below?.name != layer.name, let under = belowLabel(part) {
                return Look(label: under, led: led.colour, faint: true, inherited: led.inherited)
            }
            return Look(label: "⟲ \(turns[0].isEmpty ? "–" : turns[0])  ⟳ \(turns[1].isEmpty ? "–" : turns[1])", led: led.colour,
                        inherited: led.inherited)
        case .pedal:
            return Look(label: "")
        }
    }

    /// The bottom layer's label for a part.
    private func belowLabel(_ part: Part) -> String? {
        guard let below else { return nil }
        switch part.kind {
        case .key(let index, _), .dpad(let index, _, _): return keyLabel(below.keys[index])
        case .wheel(let encoder), .ring(let encoder):
            return "⟲ \(keyLabel(below.encoders[encoder][0]))  ⟳ \(keyLabel(below.encoders[encoder][1]))"
        case .pedal(let cell, _): return cell < below.pedalKeys.count ? keyLabel(below.pedalKeys[cell]) : nil
        case .panel: return nil
        }
    }

    private func ledName(_ part: Part) -> String? { shown.flatMap { ledName(part, in: $0) } }

    /// A part's led cell in a layer, as layers.json has it; nil for a part without one.
    private func ledName(_ part: Part, in layer: BaseLayer) -> String? {
        switch part.kind {
        case .key(_, let led?): return led < layer.leds.count ? layer.leds[led] : nil
        case .dpad(_, let led?, _): return led < layer.dpad.count ? layer.dpad[led] : nil
        case .wheel(let encoder), .ring(let encoder): return encoder < layer.encoderLeds.count ? layer.encoderLeds[encoder][0] : nil // its own
        case .pedal(let cell, _): return cell < layer.pedalLeds.count ? layer.pedalLeds[cell] : nil
        case .panel(let cell): return cell < layer.panelLeds.count ? layer.panelLeds[cell] : nil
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
                if state.led == nil, let from = stackLed(part).from { lines.append("led: \(from)") }
            }
            if let haptic = hapticSummary(part) { lines.append("haptic: \(haptic)") }
            return lines.joined(separator: "\n")
        }
        guard let layer = shown else {
            if case .pedal = part.kind { return "\(part.name): \(fixtureBase(part))\nThe pedals' base layer (QWERTY); click for more" }
            return part.name
        }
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
                lines.append("leds: \(colours.title(leds[0])), turning ⟲ \(colours.title(leds[1])), ⟳ \(colours.title(leds[2]))")
            }
            if let from = stackLed(part).from { lines.append("lit: \(from)") }
        case .pedal(let cell, _):
            guard cell < layer.pedalKeys.count else { break }
            let own = layer.pedalKeys[cell]
            lines.append(own == "_______" && below != nil && below?.name != layer.name && cell < below!.pedalKeys.count
                ? "\(own) (transparent: \(below!.pedalKeys[cell]) from \(below!.title))" : own)
        case .panel:
            lines.append("The keyboard shows it from firmware 5.28.0")
        }
        switch part.kind {
        case .key, .dpad, .pedal, .panel:
            if let led = ledName(part) {
                let from = stackLed(part).from.map { " (\($0))" } ?? ""
                lines.append("led: \(colours.title(led))\(from)")
            }
        default: break
        }
        if let haptic = hapticSummary(part) { lines.append("haptic: \(haptic)") }
        if changed?(target(part)) == true { lines.append("changed from the template") }
        if !appMode, marked?(target(part)) == true { lines.append("came in with \(markedWhy)") }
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
    func anchor(_ part: Part) -> NSRect {
        if case .pedal = part.kind { return place(part.hit, left: part.left) }
        // a ring's popover opens from the middle of its bottom
        guard isRing(part), let ring = keyboardCase?.ring else { return path(part).bounds }
        let c = place(ring.centre, left: part.left)
        let mid = (ring.outer + ring.inner) / 2 * scale
        return NSRect(x: c.x - 20, y: c.y + mid - 10, width: 40, height: 20)
    }

    /// The trackball under a point on a base layer that can open it, as its square in the view; nil for none.
    private func trackballSide(at point: NSPoint) -> (left: Bool, rect: NSRect)? {
        // a base layer's (not a host layer's), or an app profile's (T3)
        guard onTrackball != nil, appMode || shown.map({ !$0.host }) == true, let g = keyboardCase, g.trackball.radius > 0 else { return nil }
        for left in [true, false] {
            let c = place(g.trackball.centre, left: left), r = g.trackball.radius * scale
            if hypot(point.x - c.x, point.y - c.y) <= r { return (left, NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)) }
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if part(at: point) == nil, let ball = trackballSide(at: point) {
            onTrackball?(ball.rect, ball.left)
            return
        }
        guard interactive, let i = part(at: point), clickable(parts[i]) else { return }
        focused = i
        window?.makeFirstResponder(self)
        open(i)
    }

    // MARK: keyboard

    /// The parts that open, in Tab's order: editorSlots' (the left half's keys row by row, then the right's, the
    /// thumbs, the paddles, the dpads, the encoders; the pedals by foot), then the wing panel, not the order they're drawn in.
    private var slotParts: [Int] {
        let order = Dictionary(editorSlots.enumerated().map { ($1.name, $0) }, uniquingKeysWith: { a, _ in a })
        let rank = { (i: Int) in self.parts[i].slot.flatMap { order[$0] } ?? .max }
        return parts.indices.filter { clickable(parts[$0]) }.sorted { (rank($0), $0) < (rank($1), $1) }
    }
    var hasFocus: Bool { window?.firstResponder === self && window?.isKeyWindow == true }

    override var acceptsFirstResponder: Bool { interactive }
    override var canBecomeKeyView: Bool { interactive && !isHiddenOrHasHiddenAncestor }

    override func becomeFirstResponder() -> Bool {
        // from the window's Tab, the first control; ⇧Tab, the last
        if focused == nil || !clickable(parts[focused!]) {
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
        if window == nil { stopAnimation() }
        // the focus outline only while the window is key
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
            if let window { NotificationCenter.default.addObserver(self, selector: #selector(keyChanged), name: name, object: window) }
        }
    }

    @objc private func keyChanged() { needsDisplay = true }

    // MARK: led animations

    /// The board's animation presets (layers.json's `animations`), for its layers' `ledAnims` and `dpadAnims`.
    var animationPresets: [String: [String: Any]] = [:] { didSet { needsDisplay = true } }
    /// App mode: the profile's own animation cell (R3), and a slot's.
    var profileAnimation: (() -> String)?
    var slotAnimation: ((String) -> String?)?
    /// App mode: a slot's own haptic in words (T3), for its squiggle and tooltip; nil for none.
    var slotHaptic: ((String) -> String?)? { didSet { needsDisplay = true } }
    /// The clock the animations run on, in ms (not the keyboard's: the board runs beside it, not in step).
    var animationClock: () -> Double = { CACurrentMediaTime() * 1000 }
    private var animating = false // the last draw had an animated led
    private var animationTimer: Timer?

    /// A key's or dpad's led as its animation shows it now, as the firmware's `rgb_ledmaps.c` picks it: the animation set
    /// on the layer the colour comes from (a base layer's; app profiles don't animate yet, R3), else, for a led whose
    /// colour falls through the shown layer (`fellThrough`), the shown layer's own when it runs on its leds (R2).
    private func animated(_ colour: NSColor, _ part: Part, in layer: BaseLayer, fellThrough: Bool) -> NSColor {
        var cell = LedAnims.none
        switch part.kind {
        case .key(_, let led?) where led < layer.ledAnims.count: cell = layer.ledAnims[led]
        case .dpad(_, let led?, _) where led < layer.dpadAnims.count: cell = layer.dpadAnims[led]
        case .pedal(let i, _) where i < layer.pedalAnims.count: cell = layer.pedalAnims[i] // R6
        default: return colour
        }
        var wave = false
        if cell == LedAnims.none, fellThrough, let shown, LedAnims.targets(shown.animation).contains("leds") {
            cell = shown.animation
            wave = true
        }
        let rect = path(part).bounds
        return animate(colour, cell: cell, at: NSPoint(x: rect.midX, y: rect.midY), wave: wave)
    }

    /// The layer fin's colour as the shown layer's own animation has it, when it runs on the fin (R2).
    func animatedFin(_ colour: NSColor) -> NSColor {
        guard let cell = appMode ? profileAnimation?() : shown?.animation, LedAnims.targets(cell).contains("fin") else { return colour }
        return animate(colour, cell: cell, at: nil, wave: false)
    }

    /// App mode: a key's or dpad's led as the profile animates it (R3), as the firmware does: the slot's own animation
    /// whatever colour the key shows, unless it has none and the colour (and its animation) comes from the layer below;
    /// then the profile's own on the leds that fall through it. `own`: the profile sets the led's colour.
    private func appAnimated(_ colour: NSColor?, _ part: Part, own: Bool) -> NSColor? {
        guard let colour else { return nil }
        let rect = path(part).bounds, at = NSPoint(x: rect.midX, y: rect.midY)
        switch part.kind {
        case .key, .dpad, .pedal: break
        case .wheel, .ring:
            // the slot's own animation on the encoder's still colour (R4); without one, the layers' (stackLed)
            guard own, let cell = part.slot.flatMap({ slotAnimation?($0) }), cell != LedAnims.none else { return colour }
            return animate(colour, cell: cell, at: at, wave: false)
        default: return colour
        }
        if let cell = part.slot.flatMap({ slotAnimation?($0) }), cell != LedAnims.none {
            return animate(colour, cell: cell, at: at, wave: false)
        }
        if own { return colour }
        if let below, belowAnim(part, in: below) != LedAnims.none { return colour } // already its own (stackLed)
        guard let cell = profileAnimation?(), LedAnims.targets(cell).contains("leds") else { return colour }
        return animate(colour, cell: cell, at: at, wave: true)
    }

    // a key's or dpad's animation cell on a layer
    private func belowAnim(_ part: Part, in layer: BaseLayer) -> String {
        switch part.kind {
        case .key(_, let led?) where led < layer.ledAnims.count: return layer.ledAnims[led]
        case .dpad(_, let led?, _) where led < layer.dpadAnims.count: return layer.dpadAnims[led]
        case .pedal(let i, _) where i < layer.pedalAnims.count: return layer.pedalAnims[i]
        default: return LedAnims.none
        }
    }

    /// A colour as an animation cell has it now, as the firmware's `led_anim_rgb`. `at`: where the led is drawn, for a
    /// stagger (one sweep across the board per cycle) and a wave (construction as diagonal stripes moving across).
    private func animate(_ colour: NSColor, cell: String, at point: NSPoint?, wave: Bool) -> NSColor {
        guard let anim = LedAnims.resolve(cell, presets: animationPresets), let effect = anim.effect, anim.period > 0 else { return colour }
        animating = true
        let width = Double(max(Self.size(of: device).width * scale, 1))
        // where the led is in keyboard.json's units: the board's width is about 224 of them
        let across = point.map { (Double($0.x - origin.x) / width, Double($0.y - origin.y) / width) }
        var t = animationClock()
        if anim.stagger, let across { t += max(0, min(1, across.0)) * Double(anim.period) }
        var phase = t.truncatingRemainder(dividingBy: Double(anim.period)) / Double(anim.period) // 0..<1
        if wave, effect.name == "construction", let across {
            let units = (across.0 + across.1) * 224
            phase = (phase - units.truncatingRemainder(dividingBy: 24) / 24 + 1).truncatingRemainder(dividingBy: 1)
        }
        guard let rgb = colour.usingColorSpace(.deviceRGB) else { return colour }
        var (h, s, v) = (rgb.hueComponent, rgb.saturationComponent, rgb.brightnessComponent)
        if let own = anim.colour.flatMap(animColour)?.usingColorSpace(.deviceRGB) { (h, s) = (own.hueComponent, own.saturationComponent) }
        if effect.name == "rainbow" {
            return NSColor(hue: (h + phase).truncatingRemainder(dividingBy: 1), saturation: s < 0.5 ? 1 : s, brightness: v, alpha: 1)
        }
        guard h != 0 || s > 0.01 else { return colour } // white shows the base effect, as an unanimated led does
        let from = NSColor(hue: h, saturation: s, brightness: v, alpha: 1)
        let to = anim.colour2.flatMap(animColour)?.usingColorSpace(.deviceRGB)
            .map { NSColor(hue: $0.hueComponent, saturation: $0.saturationComponent, brightness: v, alpha: 1) } ?? .black
        let level: Double
        switch effect.name {
        case "breathe": level = (1 - cos(phase * 2 * .pi)) / 2
        case "pulse": level = phase < 0.125 ? 1 - phase * 8 : (phase - 0.125) / 0.875
        default: level = phase < 0.5 ? 0 : 1 // blink, construction
        }
        return from.blended(withFraction: level * Double(min(anim.depth, 100)) / 100, of: to) ?? from
    }

    /// An animation's colour field: a colour name, or `[h, s]`.
    private func animColour(_ value: Any) -> NSColor? {
        if let name = value as? String { return led(name) }
        if let hs = value as? [Int], hs.count == 2 { return NSColor(hue: CGFloat(hs[0]) / 255, saturation: CGFloat(hs[1]) / 255, brightness: 1, alpha: 1) }
        return nil
    }

    /// Redraws 20 times a second while an animated led is drawn and the board shows; stops otherwise.
    private func followAnimation() {
        let want = animating && window?.isVisible == true && !isHiddenOrHasHiddenAncestor
        if want, animationTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
                guard let self else { return }
                if self.window?.isVisible == true, !self.isHiddenOrHasHiddenAncestor { self.needsDisplay = true } else { self.stopAnimation() }
            }
            RunLoop.main.add(timer, forMode: .common)
            animationTimer = timer
        } else if !want {
            stopAnimation()
        }
    }

    private func stopAnimation() {
        animationTimer?.invalidate()
        animationTimer = nil
    }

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
            guard let f = focused, clickable(parts[f]) else { return }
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
        let point = convert(event.locationInWindow, from: nil)
        hover = part(at: point)
        let ball = hover == nil ? trackballSide(at: point) : nil
        hoverBall = ball?.left
        if ball != nil { toolTip = "\(ball!.left ? "Left" : "Right") trackball: its settings on this \(appMode ? "profile" : "layer"), and the automouse" }
        let opens = ball != nil || (interactive && hover.map { clickable(parts[$0]) } == true)
        (opens ? NSCursor.pointingHand : NSCursor.arrow).set()
    }

    override func mouseExited(with event: NSEvent) {
        hover = nil
        hoverBall = nil
        NSCursor.arrow.set()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    // MARK: the pedals' fixture: what a pedal does, read only

    var popover: NSPopover?

    func popoverDidClose(_ notification: Notification) {
        guard notification.object as? NSPopover === popover else { return }
        popover = nil
        openSlot = nil
    }

    // MARK: accessibility

    override func accessibilityChildren() -> [Any]? {
        guard interactive else { return nil }
        return parts.filter { clickable($0) }.map { part in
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
