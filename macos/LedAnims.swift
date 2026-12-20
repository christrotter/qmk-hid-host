import Foundation

// The led animations (the firmware's led-animations.md, R1; firmware 5.30.0): the effects and their defaults, and a
// cell resolved against the board's presets, as the host's led_anims.rs and gen-layers.py's anim_tables resolve them.
// Keep the three in step. No AppKit.

enum LedAnims {
    struct Effect {
        let name: String
        let period: Int // ms, one cycle
        let depth: Int // %, how far towards colour2 (or dark)
        let words: String
        var colour: String? = nil // the colour it runs in over the led's own, by default
    }

    static let effects = [
        Effect(name: "breathe", period: 3000, depth: 60, words: "fades down and back up"),
        Effect(name: "pulse", period: 1500, depth: 60, words: "a quick flash that fades out"),
        Effect(name: "blink", period: 1000, depth: 60, words: "on and off"),
        Effect(name: "construction", period: 1500, depth: 100, words: "yellow and black stripes, one then the other", colour: "YELLOW"),
        Effect(name: "rainbow", period: 4000, depth: 100, words: "the hue turning through the rainbow"),
    ]
    static let periodRange = 200...20000
    static let none = "___t___"
    /// What a layer's own animation runs on (R2): the leds that fall through it, its fin, WLED's layer segment; and
    /// those it has without `targets`.
    static let targets = ["leds", "fin", "wled"]
    static let defaultTargets = ["leds", "fin"]

    /// A layer's animation cell's targets, in `targets`' order.
    static func targets(_ cell: String) -> [String] {
        guard cell.hasPrefix("{"), let d = BaseLayers.animJSON(cell) as? [String: Any], let list = d["targets"] as? [String] else { return defaultTargets }
        return targets.filter(list.contains)
    }

    /// What a cell runs at: its preset's name, and the period, depth and stagger its tuning gives over the preset's, over
    /// the effect's defaults; and which fields the cell sets itself.
    struct Resolved {
        let preset: String
        let effect: Effect?
        let period: Int
        let depth: Int
        let stagger: Bool
        /// Its colour over the led's own, and the one it goes towards instead of dark: a colour name or `[h, s]`.
        let colour: Any?
        let colour2: Any?
        let tuning: [String: Any]
    }

    /// The cell (BaseLayer's: a name, or a tuned cell's JSON text) against the presets; nil for none.
    static func resolve(_ cell: String, presets: [String: [String: Any]]) -> Resolved? {
        guard cell != none else { return nil }
        var name = cell, tuning: [String: Any] = [:]
        if cell.hasPrefix("{"), let d = BaseLayers.animJSON(cell) as? [String: Any] {
            name = d["preset"] as? String ?? ""
            tuning = d.filter { $0.key != "preset" }
        }
        let preset = presets[name] ?? [:]
        let effect = effects.first { $0.name == preset["effect"] as? String }
        let field = { (key: String) in tuning[key] ?? preset[key] }
        return Resolved(preset: name, effect: effect, period: field("period") as? Int ?? effect?.period ?? 1000,
                        depth: field("depth") as? Int ?? effect?.depth ?? 60, stagger: field("stagger") as? Bool ?? false,
                        colour: field("colour") ?? effect?.colour, colour2: field("colour2"), tuning: tuning)
    }

    /// A cell for a preset and the tuning that differs from it: its name alone without any, else its JSON text.
    static func cell(preset: String, tuning: [String: Any], presets: [String: [String: Any]]) -> String {
        let p = presets[preset] ?? [:]
        let effect = effects.first { $0.name == p["effect"] as? String }
        let own: [String: Any] = ["period": p["period"] as? Int ?? effect?.period as Any, "depth": p["depth"] as? Int ?? effect?.depth as Any,
                                  "stagger": p["stagger"] as? Bool ?? false]
        var kept = tuning.filter { key, value in !((own[key] as? NSObject)?.isEqual(value) ?? false) }
        kept = kept.filter { $0.key != "preset" && $0.key != "effect" }
        guard !kept.isEmpty else { return preset }
        kept["preset"] = preset
        return LayerFile.pyValue(kept)
    }
}
