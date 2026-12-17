import AppKit

/// A device the board draws, from its definition file (`devices/<id>.json` in the repo, bundled into the app's
/// Resources/devices by install.sh; a copy in the config folder's `devices/` wins, so a board can be tried without a
/// rebuild). Everything is in the measured image's pixels for one half (`extent`), the other half its mirror (`mirror`).
/// ui-change-proposal.md, decision D and phase 3.
struct DeviceDefinition: Decodable {
    /// Something on the device a person presses or turns.
    struct Part: Decodable {
        let kind: String        // keyboard: key, thumb, paddle, dpad, wheel, ring; pedals: main, secondary, side
        let side: String        // left or right
        let slot: String?       // the profile slot it is (app-profiles.md), if a profile can set it
        let name: String        // for its tooltip, accessibility and the profile editor
        var base: String?       // what it does without a profile, where the board can't say (an encoder, the fixed dpad, a pedal)
        var layout: Int?        // its index in the keymap's LAYOUT (layers.json's keys)
        var led: Int?           // its index in the half's LEDMAP, DPADMAP (a dpad direction) or the foot's leds
        var encoder: Int?       // a wheel's or ring's index in ENCODER_CCW_CW's order
        var direction: String?  // a dpad's: up, right, down, left, press
        var cell: Int?          // a pedal's index in layers.json's pedal parts (foot * 4 + pedal)
        var at: [CGFloat]?      // the centre
        var size: [CGFloat]?    // width, height
        var rot: CGFloat?       // degrees, clockwise on screen
        var radii: [CGFloat]?   // a ring's inner and outer
        var arc: [CGFloat]?     // a ring's, degrees clockwise from 3 o'clock
        var rect: [CGFloat]?    // a pedal's button: x, y, width, height
        var hit: [CGFloat]?     // where a pedal is clicked, when more than its button (a side button's legend on its rail)

        var left: Bool { side == "left" }
        var centre: NSPoint { NSPoint(x: at?[0] ?? 0, y: at?[1] ?? 0) }
        var extent: NSSize { NSSize(width: size?[0] ?? 0, height: size?[1] ?? 0) }
        var rectangle: NSRect { DeviceDefinition.rect(rect) }
        var hitRect: NSRect { hit.map { DeviceDefinition.rect($0) } ?? rectangle }
    }

    struct Circle: Decodable {
        let at: [CGFloat]
        let radius: CGFloat
        var press: CGFloat? // the dpad's: its press button's radius
        var centre: NSPoint { NSPoint(x: at[0], y: at[1]) }
    }

    struct Fin: Decodable {
        let at: [CGFloat]
        let size: [CGFloat]
        let rot: CGFloat
    }

    struct Indicators: Decodable {
        let leds: [Int]
        let posts: [[CGFloat]]
    }

    /// The parts that aren't pressed: the shell and what's drawn on it. Each device has its own.
    struct Case: Decodable {
        // the mk22
        var frame, neck, surround, palmRest, wing, finTray: [[CGFloat]]?
        var housing, trackball, dpad: Circle?
        var fins: [Fin]?
        var display: [CGFloat]?
        // the pedals
        var plate: [CGFloat]?
        var rails: [[CGFloat]]?
        var indicators: Indicators?
    }

    let format: Int
    let id: String
    let name: String
    let kind: String          // keyboard or pedals
    let title: String         // the title bar's
    let mirror: String        // the half drawn mirrored
    let extent: [CGFloat]     // what a half shows: min x, min y, max x, max y
    let gap: CGFloat          // between the halves
    let titleBar: CGFloat
    let parts: [Part]
    let `case`: Case

    static func rect(_ r: [CGFloat]?) -> NSRect {
        guard let r, r.count == 4 else { return .zero }
        return NSRect(x: r[0], y: r[1], width: r[2], height: r[3])
    }

    static func points(_ l: [[CGFloat]]?) -> [NSPoint] { (l ?? []).map { NSPoint(x: $0[0], y: $0[1]) } }

    /// Drawn when a definition can't be read: nothing but the title bar.
    static func missing(_ id: String) -> DeviceDefinition {
        DeviceDefinition(format: 1, id: id, name: id, kind: "", title: "\(id.uppercased()): NO DEFINITION", mirror: "left",
                         extent: [0, 0, 1000, 600], gap: 0, titleBar: 64, parts: [], case: Case())
    }
}

enum Devices {
    /// Where the bundled definitions are; the render tool points it at the repo's `devices/`.
    static var folder: URL? = Bundle.main.resourceURL?.appendingPathComponent("devices")
    /// Whether the config folder's copy wins (not for the render tool, which draws the repo's).
    static var useConfigFolder = true

    static let keyboard = load("arcboard_mk22")
    static let pedals = load("arcpedals_mk2")

    /// The config folder's copy, else the bundled one; a definition that can't be read draws as missing.
    static func load(_ id: String) -> DeviceDefinition {
        let candidates = [useConfigFolder ? HomeBase.configDir.appendingPathComponent("devices/\(id).json") : nil,
                          folder?.appendingPathComponent("\(id).json")]
        for url in candidates.compactMap({ $0 }) where FileManager.default.fileExists(atPath: url.path) {
            do {
                let definition = try JSONDecoder().decode(DeviceDefinition.self, from: Data(contentsOf: url))
                guard definition.format == 1, definition.extent.count == 4 else {
                    NSLog("devices: \(url.path): format \(definition.format) isn't one this app reads")
                    continue
                }
                return definition
            } catch {
                NSLog("devices: \(url.path): \(error)")
            }
        }
        NSLog("devices: no definition for \(id)")
        return .missing(id)
    }
}
