import AppKit

/// A released version of a board template: the template as of the commit where its `version` first became this one
/// (the firmware's board-templates.md, phase 4: the versions come from git history).
struct TemplateVersion {
    let version: String
    let commit: String
    let date: String
    let data: Data
    var doc: [String: Any] { (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:] }
}

extension BoardTemplates {
    private static var versionCache: (key: String, versions: [String: [TemplateVersion]])?

    private static func git(_ args: [String]) -> Data? {
        guard let repo = FirmwareRepo.url else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", repo.path] + args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? data : nil
    }

    /// A template's released versions, newest first; none without the repo. Read once per commit of the repo.
    static func versions(_ id: String) -> [TemplateVersion] {
        guard let head = git(["rev-parse", "HEAD"]).map({ String(decoding: $0, as: UTF8.self) }) else { return [] }
        if versionCache?.key != head { versionCache = (head, [:]) }
        if let known = versionCache?.versions[id] { return known }
        let path = FirmwareRepo.keyboardPath + "/board-templates/\(id)/template.json"
        let log = git(["log", "--reverse", "--format=%H%x09%cs", "--", path]).map { String(decoding: $0, as: UTF8.self) } ?? ""
        var found: [TemplateVersion] = []
        for line in log.split(separator: "\n") {
            let parts = line.split(separator: "\t").map(String.init)
            guard parts.count == 2, let data = git(["show", "\(parts[0]):\(path)"]),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let version = root["version"] as? String, !found.contains(where: { $0.version == version }) else { continue }
            found.append(TemplateVersion(version: version, commit: parts[0], date: parts[1], data: data))
        }
        let out = Array(found.reversed())
        versionCache?.versions[id] = out
        return out
    }

    /// A version's section of the template's CHANGELOG.md (its lines under `## <version>`), or "".
    static func changelog(_ id: String, _ version: String) -> String {
        guard let folder, let text = try? String(contentsOf: folder.appendingPathComponent("\(id)/CHANGELOG.md"), encoding: .utf8) else { return "" }
        var out: [String] = [], inside = false
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("## ") { inside = line.hasPrefix("## \(version) ") || line == "## \(version)"; continue }
            if inside { out.append(line) }
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Semver order: whether `a` comes after `b`.
    static func newer(_ a: String, than b: String) -> Bool {
        let n = { (v: String) in v.split(separator: ".").map { Int($0) ?? 0 } }
        return n(a).lexicographicallyPrecedes(n(b)) == false && n(a) != n(b)
    }

    /// This Mac's board (layers.json, the repo's at home base) and the template it names.
    static var board: (url: URL, doc: [String: Any], id: String?, version: String?)? {
        guard let url = HomeBase.layersFile, let data = try? Data(contentsOf: url),
              let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let t = doc["template"] as? [String: Any]
        return (url, doc, t?["id"] as? String, t?["version"] as? String)
    }

    /// The template the keyboard's image was built from, as its layers-factory.json names it.
    static var image: (id: String, version: String)? {
        let url = HomeBase.configDir.appendingPathComponent(BaseLayers.factoryName)
        guard let data = try? Data(contentsOf: url), let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let t = doc["template"] as? [String: Any], let id = t["id"] as? String, let v = t["version"] as? String else { return nil }
        return (id, v)
    }

    /// The template at the board's version, what the board's change dots and Use Default compare with: nil when that
    /// version isn't in the repo's history (away, or a board with no template), so the keyboard's factory file is used.
    static func boardDefaults(_ doc: [String: Any]) -> Data? {
        guard FirmwareRepo.url != nil, let t = doc["template"] as? [String: Any], let id = t["id"] as? String,
              let version = t["version"] as? String else { return nil }
        return versions(id).first { $0.version == version }?.data
    }
}

/// The three-way merge of a board with a new template version, per cell, as the host's `factory_merge`: a cell the
/// board still has at the old default takes the new one, a cell only the board changed keeps it, and a cell both changed
/// is a clash, which the person answers (yes, the template's; no, the board's).
struct TemplateMerge {
    struct Clash {
        let cell: String
        let mine: Any?
        let theirs: Any?
    }

    /// The parts whose values are rows of cells, as layers.json has them; a layer's other fields are cells themselves.
    static let rowParts = ["keys", "leds", "dpad", "encoders", "encoderLeds", "pedalKeys", "pedalLeds", "panelLeds",
        "ledAnims", "dpadAnims", "encoderAnims", "encoderTurns", "pedalAnims", "haptics", "encoderHaptics"]

    /// Every cell of a board or template, by the host's names (`layer.part.row.column`, `layer.label`, `keycodes.NAME`,
    /// `animations.NAME`).
    static func cells(_ doc: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for layer in doc["layers"] as? [[String: Any]] ?? [] {
            guard let name = layer["name"] as? String else { continue }
            for (key, value) in layer where key != "name" && key != "host" {
                if rowParts.contains(key), let rows = value as? [[Any]] {
                    for (r, row) in rows.enumerated() {
                        for (c, cell) in row.enumerated() { out["\(name).\(key).\(r).\(c)"] = cell }
                    }
                } else {
                    out["\(name).\(key)"] = value
                }
            }
        }
        for section in LayerFile.sections {
            for (name, entry) in doc[section] as? [String: Any] ?? [:] { out["\(section).\(name)"] = entry }
        }
        return out
    }

    static func same(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return (a as? NSObject)?.isEqual(b) ?? false
        default: return false
        }
    }

    let taken: [(cell: String, value: Any?)]
    let clashes: [Clash]
    /// Layers the new version adds or takes away: a major version, which this doesn't merge.
    let otherLayers: [String]
    private let theirs: [String: Any]

    init(base: [String: Any], theirs: [String: Any], mine: [String: Any]) {
        let names = { (d: [String: Any]) in (d["layers"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String } }
        let mineNames = names(mine), theirNames = names(theirs)
        otherLayers = theirNames.filter { !mineNames.contains($0) } + mineNames.filter { !theirNames.contains($0) }
        self.theirs = theirs
        let b = Self.cells(base), t = Self.cells(theirs), m = Self.cells(mine)
        var taken: [(String, Any?)] = [], clashes: [Clash] = []
        for cell in Set(b.keys).union(t.keys).union(m.keys).sorted() {
            guard !Self.same(t[cell], b[cell]) else { continue } // the template didn't change it
            if Self.same(m[cell], t[cell]) { continue } // already the new default
            if Self.same(m[cell], b[cell]) { taken.append((cell, t[cell])) } else { clashes.append(Clash(cell: cell, mine: m[cell], theirs: t[cell])) }
        }
        self.taken = taken
        self.clashes = clashes
    }

    /// The board with the taken cells and the clashes answered yes set, and its template's version moved on.
    func apply(to mine: [String: Any], yes: Set<String>, template: (id: String, version: String)) -> [String: Any] {
        var set = Dictionary(taken.map { ($0.cell, $0.value) }, uniquingKeysWith: { a, _ in a })
        for clash in clashes where yes.contains(clash.cell) { set[clash.cell] = clash.theirs }
        var out = mine
        var layers = out["layers"] as? [[String: Any]] ?? []
        var named = Dictionary(uniqueKeysWithValues: LayerFile.sections.map { ($0, out[$0] as? [String: Any] ?? [:]) })
        for (cell, value) in set {
            let parts = cell.split(separator: ".").map(String.init)
            if LayerFile.sections.contains(parts[0]) {
                named[parts[0]]![parts.dropFirst().joined(separator: ".")] = value
                continue
            }
            guard let li = layers.firstIndex(where: { $0["name"] as? String == parts[0] }) else { continue }
            if parts.count == 4, let r = Int(parts[2]), let c = Int(parts[3]) {
                // a part the board doesn't have yet (pedal cells, encoder leds) starts as the template's
                let theirLayer = (theirs["layers"] as? [[String: Any]])?.first { $0["name"] as? String == parts[0] }
                var rows = layers[li][parts[1]] as? [[Any]] ?? theirLayer?[parts[1]] as? [[Any]] ?? []
                guard r < rows.count, c < rows[r].count, let value else { continue }
                rows[r][c] = value
                layers[li][parts[1]] = rows
            } else {
                layers[li][parts[1]] = value
            }
        }
        out["layers"] = layers
        for section in LayerFile.sections where !named[section]!.isEmpty || out[section] != nil { out[section] = named[section] }
        out["template"] = ["id": template.id, "version": template.version]
        return out
    }
}

/// Keys an upgrade brought into the board (the firmware's board-templates.md, phase 4), marked on the Keyboard tab's
/// board until the person clears them: board-marks.json next to the config, `{"reason", "at", "cells": {cell: value}}`
/// in the host's cell names. A mark shows only while its cell still has the value it came in with, so changing the key
/// takes its mark off. Bring Them In can mark its keys the same way.
enum BoardMarks {
    static var url: URL { url(in: HomeBase.configDir) }
    static func url(in dir: URL) -> URL { dir.appendingPathComponent("board-marks.json") }

    static func read(in dir: URL = HomeBase.configDir) -> (reason: String, at: String, cells: [String: Any])? {
        guard let data = try? Data(contentsOf: url(in: dir)), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cells = root["cells"] as? [String: Any], !cells.isEmpty else { return nil }
        return (root["reason"] as? String ?? "", root["at"] as? String ?? "", cells)
    }

    /// The file as it is, for an undo to put back (nil: there was none).
    static var raw: Data? { try? Data(contentsOf: url) }

    static func restore(_ data: Data?) {
        if let data { try? data.write(to: url, options: .atomic) } else { clear() }
    }

    static func write(reason: String, cells: [String: Any]) {
        let root: [String: Any] = ["reason": reason, "at": ISO8601DateFormatter().string(from: Date()), "cells": cells]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func clear() { try? FileManager.default.removeItem(at: url) }
}
