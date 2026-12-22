import AppKit

// Draws the menu-bar app's board views offscreen to PNGs, and compares two sets of them, so a change to the board can
// be checked before and after without opening the app (ui-change-proposal.md, phase 0). Built by `pipeline.sh render`
// from macos/*.swift (all but main.swift) and this file.
//
//   render-board render <fixtures dir> <out dir>       every view, look and appearance, one PNG each
//   render-board leds <fixtures dir> <positions json> <out png>
//                                                      the keyboard's board with each led where tools/led-positions.py
//                                                      puts it, labelled (led-animations.md, R0)
//   render-board compare <baseline dir> <current dir> <diff dir>
//                                                      per PNG: same, or how many pixels differ, with a diff image
//
// The fixtures (layers.json and layer-names.json, copied from the firmware repo and the keyboard, and the keymap's layer
// colours in layer-colours.json) are fixed, so a
// difference is the code's, not the data's. It never reads the config folder or the app's settings.

let arguments = CommandLine.arguments
func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(2)
}

// MARK: render

/// A profile for app mode, the same every time: every fifth slot set with a colour, the rest unset.
func fixtureState(_ slot: String) -> BoardSlotState {
    guard let i = editorSlots.firstIndex(where: { $0.name == slot }) else { return BoardSlotState(set: false, led: nil, summary: "") }
    guard i % 5 == 0 else { return BoardSlotState(set: false, led: nil, summary: "", label: "") }
    let led = i % 10 == 0 ? NSColor(hue: CGFloat(i % 12) / 12, saturation: 0.8, brightness: 1, alpha: 1) : nil
    return BoardSlotState(set: true, led: led, summary: slot, label: "SET \(i)")
}

func png(_ view: NSView, size: NSSize, appearance: NSAppearance, to url: URL) {
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = appearance
    let background = NSView(frame: NSRect(origin: .zero, size: size))
    background.wantsLayer = true
    window.contentView = background
    view.frame = background.bounds
    background.addSubview(view)
    appearance.performAsCurrentDrawingAppearance {
        background.layer?.backgroundColor = Theme.windowBackground.cgColor
        guard let rep = background.bitmapImageRepForCachingDisplay(in: background.bounds) else { fail("no bitmap for \(url.lastPathComponent)") }
        background.layoutSubtreeIfNeeded() // the views laid out by constraints (the Keycodes tab); the board draws itself
        background.cacheDisplay(in: background.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { fail("no png for \(url.lastPathComponent)") }
        do { try data.write(to: url) } catch { fail("can't write \(url.path): \(error.localizedDescription)") }
    }
}

/// The font, the repo's device definitions and the fixtures' layers and colours, as every render uses them.
func setUp(fixtures: URL) -> (layers: [BaseLayer], colours: LedColours) {
    if let font = URL(string: "../../macos/Resources/VT323-Regular.ttf", relativeTo: URL(fileURLWithPath: #filePath)) {
        CTFontManagerRegisterFontsForURL(font.absoluteURL as CFURL, .process, nil)
    }
    guard NSFont(name: "VT323", size: 12) != nil else { fail("VT323 didn't load: the 8-bit renders would use the fallback font") }
    // the repo's device definitions, never the config folder's copy
    Devices.useConfigFolder = false
    Devices.folder = URL(string: "../../devices/", relativeTo: URL(fileURLWithPath: #filePath))?.absoluteURL
    do {
        let layers = try BaseLayers.parse(Data(contentsOf: fixtures.appendingPathComponent("layers.json")))
        var names = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtures.appendingPathComponent("layer-names.json"))) as? [String: Any] ?? [:]
        // the layer colours, which the keyboard's layer-names.json doesn't carry (yet)
        let extra = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtures.appendingPathComponent("layer-colours.json"))) as? [String: Any]
        names["colours"] = (names["colours"] as? [[String: Any]] ?? []) + (extra?["colours"] as? [[String: Any]] ?? [])
        return (layers, LedColours(names: names))
    } catch { fail("fixtures: \(error.localizedDescription)") }
}

func render(fixtures: URL, out: URL) {
    let (layers, colours) = setUp(fixtures: fixtures)
    let shown = layers.filter { !$0.host }
    guard let bottom = shown.first, let nav = shown.first(where: { $0.name == "_NAV" }) else { fail("fixtures: no _QWERTY or _NAV") }
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    // the Settings tab's folders: empty ones, never the config folder or the logs (no home-base.json, no log files),
    // and a firmware repo that doesn't exist, in the registration domain so nothing is written to the defaults
    let empty = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("render-board-empty")
    try? FileManager.default.removeItem(at: empty)
    try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    HomeBase.configDir = empty
    Cleanup.tempFolder = empty
    UserDefaults.standard.register(defaults: [FirmwareRepo.defaultsKey: "/opt/qmk_firmware"])

    let width: CGFloat = 1400
    let boardSize = NSSize(width: width, height: (width / DeviceBoardView(device: Devices.keyboard).aspect).rounded())
    var count = 0
    for look in Theme.Look.allCases {
        Theme.look = look
        for dark in [false, true] {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
            NSApp.appearance = appearance
            let suffix = "\(look.rawValue)-\(dark ? "dark" : "light").png"
            // the wing panel: QWERTY's left logo set, its right the firmware's; NAV's right logo and surround its own, its
            // left logo QWERTY's
            var panelQwerty = bottom, panelNav = nav
            panelQwerty.panelLeds = ["PURPLE", "___t___", "___t___", "___t___"]
            panelNav.panelLeds = ["___t___", "___t___", "ORANGE", "{5, 5, 255}"]
            for (name, layer) in [("base-qwerty", panelQwerty), ("base-nav", panelNav)] {
                let board = DeviceBoardView(device: Devices.keyboard)
                board.colours = colours
                board.below = panelQwerty
                board.shown = layer
                if name == "base-nav" {
                    // a few parts changed from the factory layer, for their dots: keys, a dpad button, an encoder
                    board.changed = { target in
                        switch target {
                        case .key(let index, _): return index % 7 == 0
                        case .dpad(let index, _): return index == 66
                        case .encoder(let e): return e == 4
                        case .pedal: return false
                        case .panel(let i): return i == 2
                        }
                    }
                    // and a few an upgrade brought in, for their diamonds: one also changed, a key, the dpad, an encoder
                    board.marked = { target in
                        switch target {
                        case .key(let index, _): return index == 14 || index == 3
                        case .dpad(let index, _): return index == 67
                        case .encoder(let e): return e == 1
                        case .pedal, .panel: return false
                        }
                    }
                    board.markedWhy = "the upgrade to arcboard mk22 1.1.0"
                }
                png(board, size: boardSize, appearance: appearance, to: out.appendingPathComponent("board-\(name)-\(suffix)"))
                count += 1
            }
            let app = DeviceBoardView(device: Devices.keyboard)
            app.colours = colours
            app.below = bottom
            app.screenTitle = { "CHROME" }
            app.layerColour = { Theme.qmkColour("TEAL") }
            app.slotState = fixtureState
            png(app, size: boardSize, appearance: appearance, to: out.appendingPathComponent("board-app-\(suffix)"))
            // a profile's slots with haptics of their own (T3): a key, the dpad, a ring's turn
            app.slotHaptic = { ["L_R2_C3": "Soft bump, 60%", "R_DPAD_DOWN": "Off", "R_RING": "⟳ sharp tick 1, 100%"][$0] }
            png(app, size: boardSize, appearance: appearance, to: out.appendingPathComponent("board-app-haptics-\(suffix)"))
            app.slotHaptic = nil
            // the pedals, as wide as they're shown under the keyboard (ProfileForm, the layer page)
            let pedalWidth = (boardSize.width * DeviceBoardView.pedalShare).rounded()
            let pedalSize = NSSize(width: pedalWidth, height: (pedalWidth / DeviceBoardView(device: Devices.pedals).aspect).rounded())
            let pedals = DeviceBoardView(device: Devices.pedals)
            pedals.slotState = fixtureState
            pedals.screenTitle = { "CHROME" }
            pedals.layerColour = { Theme.qmkColour("TEAL") }
            png(pedals, size: pedalSize, appearance: appearance, to: out.appendingPathComponent("pedals-app-\(suffix)"))
            png(DeviceBoardView(device: Devices.pedals), size: pedalSize, appearance: appearance, to: out.appendingPathComponent("pedals-base-\(suffix)"))
            // a base layer's pedal cells (the fixture's layers.json predates them: the repo's _QWERTY and _MGMT cells),
            // and on NAV, all transparent, the bottom layer's faint with two marked changed
            var qwerty = bottom, mgmt = nav
            qwerty.pedalKeys = ["MS_BTN1", "MS_WHLD", "MO(_MGMT)", "MS_WHLR", "MS_WHLL", "MS_WHLU", "MO(_MGMT)", "MS_BTN3"]
            qwerty.pedalLeds = ["ORANGE", "RED", "CYAN", "PINK", "PINK", "GREEN", "{5, 5, 255}", "SPRING"]
            mgmt.pedalKeys = ["_______", "KC_M", "_______", "_______", "_______", "_______", "_______", "_______"]
            mgmt.pedalLeds = ["___t___", "BLUE", "___t___", "___t___", "___t___", "___t___", "___t___", "___t___"]
            for (name, layer) in [("qwerty", qwerty), ("nav", mgmt)] {
                let base = DeviceBoardView(device: Devices.pedals)
                base.colours = colours
                base.below = qwerty
                base.shown = layer
                if name == "nav" {
                    base.changed = { target in target == .pedal(1) || target == .pedal(6) }
                    base.marked = { target in target == .pedal(1) || target == .pedal(3) }
                }
                png(base, size: pedalSize, appearance: appearance, to: out.appendingPathComponent("pedals-base-\(name)-\(suffix)"))
            }
            count += 5
            // the Keycodes tab (KeycodesPage.swift) on the fixture's keycodes, a draft in the create area, at the
            // window's usual size; and a keycode's edit form as its popover shows it
            let store = CustomKeycodeStore()
            store.fixedFile = fixtures.appendingPathComponent("layers.json")
            let page = KeycodesPage(store: store)
            page.draft(CustomKeycode(name: "COPY_PATH", entry: ["kind": "combo", "mods": ["shift", "option"], "key": "KC_C", "led": "CYAN",
                                                                "detail": "copy the file's path"]))
            png(page.view, size: NSSize(width: 1400, height: 900), appearance: appearance, to: out.appendingPathComponent("keycodes-\(suffix)"))
            let form = KeycodeForm(mode: .edit, store: store)
            if let k = store.keycode("HOME_J") { form.load(k) }
            png(form, size: NSSize(width: 720, height: 430), appearance: appearance, to: out.appendingPathComponent("keycodes-edit-\(suffix)"))
            // the behaviours' forms: a macro drafted in the create area, and a tap / hold's popover
            page.draft(CustomKeycode(name: "SIGNOFF", entry: ["kind": "macro", "steps": [["down": "KC_LSFT"], ["tap": "KC_ENT"], ["up": "KC_LSFT"],
                                                                                         ["text": "cheers,"], ["wait": 200], ["tap": "LGUI(KC_S)"]],
                                                              "detail": "sign off and save"]))
            png(page.view, size: NSSize(width: 1400, height: 1000), appearance: appearance, to: out.appendingPathComponent("keycodes-macro-\(suffix)"))
            let tapHold = KeycodeForm(mode: .edit, store: store)
            tapHold.load(CustomKeycode(name: "MAGIPLAY", entry: ["kind": "tapHold", "tap": "KC_MPLY", "hold": "KC_MNXT", "doubleTap": "KC_MPRV",
                                                                 "term": 300, "holdMode": "permissive", "led": "PINK"]))
            png(tapHold, size: NSSize(width: 720, height: 430), appearance: appearance, to: out.appendingPathComponent("keycodes-taphold-\(suffix)"))
            page.draft(CustomKeycode(name: "holdy", entry: ["kind": "tapHold", "doubleTap": "KC_B", "tapThenHold": "KC_L", "term": 2000, "led": "RED"]))
            png(page.view, size: NSSize(width: 1400, height: 900), appearance: appearance, to: out.appendingPathComponent("keycodes-taphold-locked-\(suffix)"))
            page.draft(CustomKeycode(name: "holdy", entry: ["kind": "tapHold", "tap": "KC_H", "hold": "MO(_NAV)", "doubleTap": "KC_B", "tapThenHold": "KC_L",
                                                            "term": 300, "holdMode": "permissive", "led": "RED"]))
            png(page.view, size: NSSize(width: 1400, height: 900), appearance: appearance, to: out.appendingPathComponent("keycodes-taphold-create-\(suffix)"))
            count += 6
            // the Settings tab: a repo that isn't there and an empty config folder, so it's away, the same everywhere; the
            // host's config is the fixture's
            let settings = SettingsWindow(configPath: fixtures.appendingPathComponent("qmk-hid-host.json").path, logFolder: empty)
            settings.willShow()
            png(settings.view, size: NSSize(width: 1080, height: 1500), appearance: appearance,
                to: out.appendingPathComponent("settings-\(suffix)"))
            count += 1
            // a base layer's trackball popover (the firmware's trackball-and-haptics.md, T1): the right ball scrolling
            // slower with its Y flipped, the automouse off, the rest the layer below's
            let trackball = TrackballEditor()
            var t = LayerTrackball()
            t.right.mode = "scroll"
            t.right.divisor = 4
            t.right.invertY = true
            t.left.cpi = 400
            t.automouse = false
            for (left, name) in [(true, "left"), (false, "right")] {
                trackball.show(t, factory: LayerTrackball(), layer: "NAV", left: left, editable: true)
                png(trackball.view, size: NSSize(width: 340, height: 440), appearance: appearance,
                    to: out.appendingPathComponent("trackball-\(name)-\(suffix)"))
                count += 1
            }
            // the key editor (issue 44) and its Reset: MGMT's left row 1, column 4 and its left ring, as the template has
            // them (Reset dimmed), then the key with a colour of its own (Reset on)
            let edits = LayerEditController()
            var edited = layers
            edits.layer = { name in edited.first { $0.name == name } }
            edits.factory = { name in layers.first { $0.name == name } }
            edits.layerNames = { layers.map(\.name) }
            edits.colours = colours
            edits.change = { name, _, body in
                if let i = edited.firstIndex(where: { $0.name == name }) { body(&edited[i]) }
            }
            for (target, name, file, height) in [(BoardTarget.key(index: 3, led: 3), "Left row 1, column 4", "key", 700.0),
                                                 (.encoder(2), "Left ring", "ring", 720.0)] {
                png(edits.preview(layer: "_MGMT", target: target, name: name), size: NSSize(width: Theme.isPixel ? 532 : 472, height: height),
                    appearance: appearance, to: out.appendingPathComponent("key-editor-\(file)-\(suffix)"))
                count += 1
            }
            _ = edits.preview(layer: "_MGMT", target: .key(index: 3, led: 3), name: "Left row 1, column 4")
            edits.editorSetLed("RED", led: 0)
            png(edits.preview(layer: "_MGMT", target: .key(index: 3, led: 3), name: "Left row 1, column 4"),
                size: NSSize(width: Theme.isPixel ? 532 : 472, height: 700), appearance: appearance,
                to: out.appendingPathComponent("key-editor-key-changed-\(suffix)"))
            count += 1
            // haptics (T2): NAV with its own haptic on a few keys, a dpad button and an encoder's turn, for the squiggles
            var haptic = nav
            haptic.haptics[0] = HapticCell(effect: "SOFT_BUMP_60")
            haptic.haptics[15] = HapticCell(effect: "OFF")
            haptic.haptics[30] = HapticCell(when: "release")
            haptic.haptics[66] = HapticCell(effect: "DOUBLE_CLICK_100", when: "both")
            haptic.encoderHaptics[2][1] = HapticCell(effect: "SHARP_TICK_1_100")
            haptic.encoderHaptics[4][0] = HapticCell(effect: "OFF")
            let hapticBoard = DeviceBoardView(device: Devices.keyboard)
            hapticBoard.colours = colours
            hapticBoard.below = bottom
            hapticBoard.shown = haptic
            png(hapticBoard, size: boardSize, appearance: appearance, to: out.appendingPathComponent("board-base-haptics-\(suffix)"))
            // the layer's popover: keys a soft bump, the rings off, keys on release
            let layerHaptic = LayerHapticEditor()
            var lh = LayerHaptic()
            lh.effects["keys"] = "SOFT_BUMP_100"
            lh.effects["ring"] = "OFF"
            lh.when = "release"
            layerHaptic.show(lh, layer: "NAV", editable: true)
            png(layerHaptic.view, size: NSSize(width: 460, height: 260), appearance: appearance, to: out.appendingPathComponent("haptic-layer-\(suffix)"))
            // the key editor's section, a key's (with its when) and an encoder turn's
            let controls = HapticControls()
            controls.show(KeyEditorHaptic(cell: HapticCell(effect: "SHARP_CLICK_60", when: "both"), inherited: "", inheritedWhen: "this layer's, release",
                                          hasWhen: true, half: 0))
            png(controls.view, size: NSSize(width: 500, height: 80), appearance: appearance, to: out.appendingPathComponent("haptic-key-\(suffix)"))
            controls.show(KeyEditorHaptic(cell: HapticCell(), inherited: "this layer's: soft bump, 100%", inheritedWhen: "", hasWhen: false, half: 1))
            png(controls.view, size: NSSize(width: 500, height: 80), appearance: appearance, to: out.appendingPathComponent("haptic-encoder-\(suffix)"))
            // the effect list as the picker shows it, nothing typed
            let entry = KeycodeEntry()
            entry.docs = ("QMK's haptic effects", "https://docs.qmk.fm/features/haptic_feedback")
            entry.candidates = Haptics.candidates(transparentTip: "this layer's: soft bump, 100%")
            entry.current = "SHARP_CLICK_60"
            entry.placeholder = "Search the effects: click, bump, buzz…"
            entry.clear()
            entry.refresh()
            entry.view.widthAnchor.constraint(equalToConstant: 380).isActive = true
            png(entry.view, size: NSSize(width: 400, height: 260), appearance: appearance, to: out.appendingPathComponent("haptic-effects-\(suffix)"))
            count += 5
        }
    }
    print("rendered \(count) images to \(out.path)")
}

// MARK: compare

/// A PNG as 8-bit RGBA bytes, drawn into one known layout so two files compare byte for byte.
// MARK: leds

/// One led as tools/led-positions.py places it: in the right half's render pixels (the left half mirrored when drawn),
/// with its segment's short name and its place in that segment's chain.
struct LedPosition: Decodable {
    let index: Int
    let left: Bool
    let segment: String
    let label: String
    let x: CGFloat, y: CGFloat
}

/// Draws the leds over a board, at the board's own mapping, so they sit where the app draws the parts.
final class LedOverlay: NSView {
    let board: DeviceBoardView
    let leds: [LedPosition]
    init(board: DeviceBoardView, leds: [LedPosition]) {
        self.board = board
        self.leds = leds
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    static let colours: [String: NSColor] = ["key": .systemBlue, "thumb": .systemGreen, "dpad": .systemOrange, "ring": .systemPurple,
                                             "encoder": .systemPink, "fin": .systemYellow, "panel": .systemGray, "logo": .systemTeal]

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.35).setFill()
        bounds.fill()
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .bold)
        for led in leds {
            let p = board.place(NSPoint(x: led.x, y: led.y), left: led.left)
            let colour = Self.colours[led.segment] ?? .white
            let dot = NSBezierPath(ovalIn: NSRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10))
            colour.setFill()
            dot.fill()
            NSColor.black.setStroke()
            dot.lineWidth = 1.5
            dot.stroke()
            let text = NSAttributedString(string: led.label, attributes: [
                .font: font, .foregroundColor: NSColor.white, .strokeColor: NSColor.black, .strokeWidth: -4])
            text.draw(at: NSPoint(x: p.x + 6, y: p.y - 7))
        }
    }
}

/// The keyboard's base layer, plain, in the System look's dark appearance, with the leds over it.
func renderLeds(fixtures: URL, positions: URL, out: URL) {
    let (layers, colours) = setUp(fixtures: fixtures)
    let leds: [LedPosition]
    do { leds = try JSONDecoder().decode([LedPosition].self, from: Data(contentsOf: positions)) } catch { fail("positions: \(error)") }
    guard let bottom = layers.first(where: { !$0.host }) else { fail("fixtures: no base layer") }
    Theme.look = .system
    let appearance = NSAppearance(named: .darkAqua)!
    NSApp.appearance = appearance
    let width: CGFloat = 2800
    let size = NSSize(width: width, height: (width / DeviceBoardView(device: Devices.keyboard).aspect).rounded())
    let board = DeviceBoardView(device: Devices.keyboard)
    board.colours = colours
    board.below = bottom
    board.shown = bottom
    let container = NSView(frame: NSRect(origin: .zero, size: size))
    board.frame = container.bounds
    container.addSubview(board)
    let overlay = LedOverlay(board: board, leds: leds)
    overlay.frame = container.bounds
    container.addSubview(overlay)
    png(container, size: size, appearance: appearance, to: out)
}

func pixels(_ url: URL) -> (width: Int, height: Int, bytes: [UInt8])? {
    guard let data = try? Data(contentsOf: url), let source = NSBitmapImageRep(data: data), let image = source.cgImage else { return nil }
    let (w, h) = (image.width, image.height)
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    return drawn ? (w, h, bytes) : nil
}

/// Prints one line per image, and writes a diff image (changed pixels red over a faded copy) for each that differs.
/// Exits 0 when every image is the same, 1 when any differs or is missing.
func compare(baseline: URL, current: URL, diffs: URL) {
    let fm = FileManager.default
    let names = Set(((try? fm.contentsOfDirectory(atPath: baseline.path)) ?? []) + ((try? fm.contentsOfDirectory(atPath: current.path)) ?? []))
        .filter { $0.hasSuffix(".png") }.sorted()
    guard !names.isEmpty else { fail("nothing to compare in \(baseline.path) or \(current.path)") }
    try? fm.removeItem(at: diffs)
    try? fm.createDirectory(at: diffs, withIntermediateDirectories: true)
    var differ = 0
    for name in names {
        guard let a = pixels(baseline.appendingPathComponent(name)) else { print("new      \(name) (not in the baseline)"); differ += 1; continue }
        guard let b = pixels(current.appendingPathComponent(name)) else { print("missing  \(name) (not rendered now)"); differ += 1; continue }
        guard a.width == b.width, a.height == b.height else {
            print("size     \(name): \(a.width)x\(a.height) -> \(b.width)x\(b.height)"); differ += 1; continue
        }
        // the diff: changed pixels red, the rest the current image faded towards white
        var out = [UInt8](repeating: 255, count: b.bytes.count)
        var changed = 0
        for i in stride(from: 0, to: b.bytes.count, by: 4) {
            if a.bytes[i..<i + 4] == b.bytes[i..<i + 4] {
                let grey = (Int(b.bytes[i]) + Int(b.bytes[i + 1]) + Int(b.bytes[i + 2])) / 3
                let faded = UInt8(190 + grey * 65 / 255)
                (out[i], out[i + 1], out[i + 2]) = (faded, faded, faded)
            } else {
                changed += 1
                (out[i], out[i + 1], out[i + 2]) = (255, 0, 0)
            }
        }
        if changed == 0 {
            print("same     \(name)")
        } else {
            differ += 1
            let total = b.width * b.height
            print(String(format: "differs  %@: %d pixels (%.2f%%)", name, changed, 100 * Double(changed) / Double(total)))
            let provider = CGDataProvider(data: Data(out) as CFData)!
            let image = CGImage(width: b.width, height: b.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: b.width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: diffs.appendingPathComponent(name))
        }
    }
    print("\(differ) of \(names.count) differ\(differ > 0 ? "; diff images in \(diffs.path)" : "")")
    exit(differ == 0 ? 0 : 1)
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
switch (arguments.count, arguments.count > 1 ? arguments[1] : "") {
case (4, "render"): render(fixtures: URL(fileURLWithPath: arguments[2]), out: URL(fileURLWithPath: arguments[3]))
case (5, "leds"): renderLeds(fixtures: URL(fileURLWithPath: arguments[2]), positions: URL(fileURLWithPath: arguments[3]),
                             out: URL(fileURLWithPath: arguments[4]))
case (5, "compare"): compare(baseline: URL(fileURLWithPath: arguments[2]), current: URL(fileURLWithPath: arguments[3]),
                             diffs: URL(fileURLWithPath: arguments[4]))
default: fail("usage: render-board render <fixtures dir> <out dir> | compare <baseline dir> <current dir> <diff dir> | leds <fixtures dir> <positions json> <out png>")
}
