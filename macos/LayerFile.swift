import Foundation

// layers.json as gen-layers.py's --format writes it (canonical_json), and the host's layer_file.rs (format): one row per
// line, so a change to a key is a one-line diff in the repo. Keep the three in step. No AppKit, so it can be checked on
// its own against the repo's file.

enum LayerFile {
    /// A layer's parts in the file's order; then the foot pedals' two (the pedals' layers-on-pedals.md), the wing
    /// panel's leds, the led animations (the firmware's led-animations.md) and the haptics (trackball-and-haptics.md,
    /// T2), optional.
    static let parts = ["keys", "leds", "dpad", "encoders", "encoderLeds", "pedalKeys", "pedalLeds", "panelLeds",
        "ledAnims", "dpadAnims", "encoderAnims", "encoderTurns", "pedalAnims", "haptics", "encoderHaptics"]
    /// The top-level sections of named entries, after the layers in this order: the custom keycodes and the led
    /// animation presets.
    static let sections = ["keycodes", "animations"]
    /// A layer's own fields, after its name (and host), before its parts; optional, a host layer's too (firmware 5.20.0).
    static let fields = ["label", "colour", "animation", "trackball", "haptic"]

    /// A string as Python's json.dumps writes it (ensure_ascii).
    static func pyString(_ s: String) -> String {
        var out = "\""
        for unit in s.unicodeScalars {
            switch unit {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0c}": out += "\\f"
            case _ where unit.value < 0x20 || unit.value > 0x7e:
                for u in String(unit).utf16 { out += String(format: "\\u%04x", u) }
            default: out.unicodeScalars.append(unit)
            }
        }
        return out + "\""
    }

    /// Any JSON value as json.dumps writes it with its default separators.
    static func pyValue(_ v: Any) -> String {
        switch v {
        case let s as String: return pyString(s)
        case let a as [Any]: return "[" + a.map(pyValue).joined(separator: ", ") + "]"
        // an object with its keys sorted, as json.dumps(sort_keys=True) writes the custom keycodes' entries
        case let d as [String: Any]: return "{" + d.keys.sorted().map { "\(pyString($0)): \(pyValue(d[$0]!))" }.joined(separator: ", ") + "}"
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            return n.stringValue
        default: return "null"
        }
    }

    /// The template's own fields, in gen-layers.py's order (TEMPLATE_FIELDS).
    static let templateFields = ["format", "id", "name", "version", "device"]

    /// Writes a board (layers.json) or a board template (template.json, which has `format`) as gen-layers.py's
    /// `--format` / `--format-board` would. A template's `colours` are kept as the file on disk has them: their names'
    /// order is the editor's, which JSONSerialization doesn't keep, and nothing here edits them.
    static func write(_ root: [String: Any], to url: URL) throws {
        guard root["format"] != nil else {
            try format(root).write(to: url, options: .atomic)
            return
        }
        let disk = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try formatTemplate(root, colours: colourLines(disk)).write(to: url, options: .atomic)
    }

    /// A template's `"colours": {...}` lines as written, or none.
    static func colourLines(_ text: String) -> [String] {
        let lines = text.components(separatedBy: "\n")
        guard let start = lines.firstIndex(of: "  \"colours\": {"), let end = lines[start...].firstIndex(of: "  }") else { return [] }
        return Array(lines[start...end])
    }

    /// A template as gen-layers.py's canonical_template writes it: its own fields, the layers and keycodes as a board's,
    /// then `colours` (the lines given).
    static func formatTemplate(_ root: [String: Any], colours: [String]) -> Data {
        var board = root
        for key in templateFields + ["colours", "template", "homeBase"] { board[key] = nil }
        board["version"] = 1
        var body = String(decoding: format(board), as: UTF8.self).components(separatedBy: "\n")
        // drop the board's "{", its version, and the closing "}" and the empty line after it
        body = Array(body.dropFirst(2).dropLast(2))
        let head = templateFields.map { "  \"\($0)\": \(pyValue(root[$0] ?? NSNull()))," }
        if !colours.isEmpty, !body.isEmpty {
            body[body.count - 1] += ","
            body += colours
        }
        return (["{"] + head + body + ["}", ""]).joined(separator: "\n").data(using: .utf8)!
    }

    /// The whole file, from its JSON (JSONSerialization's), template as id then version, homeBase as name then id.
    static func format(_ root: [String: Any]) -> Data {
        var lines = ["{", "  \"version\": \((root["version"] as? Int) ?? 1),"]
        // the template and version the board came from (the firmware's board-templates.md)
        if let template = root["template"] as? [String: Any] {
            let fields = ["id", "version"].compactMap { k in template[k].map { "\(pyString(k)): \(pyValue($0))" } }
            lines.append("  \"template\": {\(fields.joined(separator: ", "))},")
        }
        if let home = root["homeBase"] as? [String: Any] {
            let fields = ["name", "id"].compactMap { k in home[k].map { "\(pyString(k)): \(pyValue($0))" } }
            lines.append("  \"homeBase\": {\(fields.joined(separator: ", "))},")
        }
        lines.append("  \"layers\": [")
        let list = root["layers"] as? [[String: Any]] ?? []
        for (i, layer) in list.enumerated() {
            var fields = ["\"name\": \(pyString(layer["name"] as? String ?? ""))"]
            let host = layer["host"] as? Bool == true
            if host { fields.append("\"host\": true") }
            for field in Self.fields {
                if let value = layer[field] { fields.append("\"\(field)\": \(pyValue(value))") }
            }
            if !host {
                for part in parts {
                    guard let rows = layer[part] as? [Any] else { continue }
                    let inner = rows.map { "        " + pyValue($0) }.joined(separator: ",\n")
                    fields.append("\"\(part)\": [\n\(inner)\n      ]")
                }
            }
            lines.append("    {\n      " + fields.joined(separator: ",\n      ") + "\n    }" + (i + 1 < list.count ? "," : ""))
        }
        // the custom keycodes (CustomKeycodes.swift), then the led animation presets, one a line by name
        lines.append("  ]")
        for section in sections {
            guard let entries = root[section] as? [String: Any] else { continue }
            lines[lines.count - 1] += ","
            if entries.isEmpty {
                lines.append("  \"\(section)\": {}")
            } else {
                lines.append("  \"\(section)\": {")
                lines.append(entries.keys.sorted().map { "    \(pyString($0)): \(pyValue(entries[$0]!))" }.joined(separator: ",\n"))
                lines.append("  }")
            }
        }
        lines += ["}", ""]
        return Data(lines.joined(separator: "\n").utf8)
    }

    /// A flat list of cells as rows of the given lengths.
    static func rows<T>(_ cells: [T], _ lengths: [Int]) -> [[T]] {
        var out: [[T]] = []
        var at = 0
        for n in lengths {
            out.append(Array(cells[at..<min(at + n, cells.count)]))
            at += n
        }
        return out
    }

    private static let table: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    /// crc-32 as zlib, the keyboard and the host take it: what the host's layers-status.json names a layers.json by.
    static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in data { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}
