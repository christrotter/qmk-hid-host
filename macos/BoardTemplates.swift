import Foundation

/// A board template in the firmware repo (the firmware's board-templates.md): the keyboard's defaults, versioned, which
/// the image is built from. `board-templates/<id>/template.json` and its `CHANGELOG.md`.
struct BoardTemplate: Equatable {
    let id: String
    let name: String
    let version: String
    /// The device definition it's drawn with (devices/<device>.json).
    let device: String
    let url: URL

    var changelog: URL { url.deletingLastPathComponent().appendingPathComponent("CHANGELOG.md") }
    /// As Settings and the band name it.
    var title: String { "\(name) (template \(version))" }
    /// The file's path in the repo, for git.
    var repoPath: String { FirmwareRepo.keyboardPath + "/board-templates/\(id)/template.json" }
}

/// The templates, which one is being edited (Settings' Keyboard row: a template is picked like a device), and Release.
/// Editing a template is a no-functionality mode: the Keyboard and Keycodes tabs show and save the template, never the
/// board, so nothing reaches the keyboard (no layers.json, live edit, layers.bin or sync); the host carries on.
enum BoardTemplates {
    /// Settings' keyboard choice for a template: this, then its id.
    static let choicePrefix = "template:"

    static var folder: URL? { FirmwareRepo.url?.appendingPathComponent(FirmwareRepo.keyboardPath + "/board-templates") }

    /// Every template in the repo, by name; none without the repo.
    static var available: [BoardTemplate] {
        guard let folder else { return [] }
        let dirs = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { dir -> BoardTemplate? in
            let url = dir.appendingPathComponent("template.json")
            guard let data = try? Data(contentsOf: url), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  root["format"] as? Int == 1, let id = root["id"] as? String, id == dir.lastPathComponent else { return nil }
            return BoardTemplate(id: id, name: root["name"] as? String ?? id, version: root["version"] as? String ?? "?",
                                 device: root["device"] as? String ?? "", url: url)
        }.sorted { $0.name < $1.name }
    }

    /// The template being edited, or nil: the board is.
    static var editing: BoardTemplate? {
        let choice = Devices.choice("keyboard")
        guard choice.hasPrefix(choicePrefix) else { return nil }
        let id = String(choice.dropFirst(choicePrefix.count))
        return available.first { $0.id == id }
    }

    /// The template as last committed (`git show HEAD:`), what its change dots compare with; nil outside git.
    static func committed(_ template: BoardTemplate) -> Data? {
        guard let repo = FirmwareRepo.url else { return nil }
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-C", repo.path, "show", "HEAD:\(template.repoPath)"]
        let out = Pipe()
        git.standardOutput = out
        git.standardError = FileHandle.nullDevice
        do { try git.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        git.waitUntilExit()
        return git.terminationStatus == 0 ? data : nil
    }

    /// The repo's git index, whose time changes with a commit: when to read the committed template again.
    static var gitIndex: URL? { FirmwareRepo.url?.appendingPathComponent(".git/index") }

    enum Bump: Int, CaseIterable {
        case patch, minor, major
        var title: String { ["Patch", "Minor", "Major"][rawValue] }
    }

    /// The next version after `version`.
    static func next(_ version: String, _ bump: Bump) -> String? {
        let parts = version.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        switch bump {
        case .major: return "\(parts[0] + 1).0.0"
        case .minor: return "\(parts[0]).\(parts[1] + 1).0"
        case .patch: return "\(parts[0]).\(parts[1]).\(parts[2] + 1)"
        }
    }

    /// The version a change needs, by the CHANGELOG's rules: major when the layers change (one added, removed or
    /// reordered), minor when keys or keycodes do, patch for colours, leds and labels only.
    static func suggestedBump(committed: [String: Any]?, current: [String: Any]) -> Bump {
        guard let committed else { return .minor }
        let names = { (root: [String: Any]) in (root["layers"] as? [[String: Any]] ?? []).map { $0["name"] as? String ?? "" } }
        if names(committed) != names(current) { return .major }
        let keysOf = { (root: [String: Any]) -> [String: NSObject] in
            var out: [String: NSObject] = [:]
            for layer in root["layers"] as? [[String: Any]] ?? [] {
                let name = layer["name"] as? String ?? ""
                for part in ["keys", "encoders", "pedalKeys"] { out["\(name).\(part)"] = layer[part] as? NSObject }
            }
            out["keycodes"] = root["keycodes"] as? NSObject
            out["animations"] = root["animations"] as? NSObject // the presets; a key's animation is a patch, as its led
            return out
        }
        return NSDictionary(dictionary: keysOf(committed)).isEqual(to: keysOf(current)) ? .patch : .minor
    }

    struct ReleaseError: LocalizedError {
        let errorDescription: String?
    }

    /// Writes the next version into the template and a section for it at the top of its changelog, the note as its
    /// line. The commit is the person's. Returns the new version.
    @discardableResult
    static func release(_ template: BoardTemplate, bump: Bump, note: String, today: Date = Date()) throws -> String {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { throw ReleaseError(errorDescription: "Say what changed: the changelog's line.") }
        guard let data = try? Data(contentsOf: template.url), var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = root["version"] as? String, let newVersion = next(version, bump) else {
            throw ReleaseError(errorDescription: "Can't read the template's version.")
        }
        root["version"] = newVersion
        let day = ISO8601DateFormatter.string(from: today, timeZone: .current, formatOptions: [.withFullDate])
        let section = "## \(newVersion) (\(day))\n\n- \(note)\n\n"
        var changelog = (try? String(contentsOf: template.changelog, encoding: .utf8)) ?? "# \(template.name) template\n\n"
        // the newest first: before the first version's heading, else at the end
        if let at = changelog.range(of: "\n## ") {
            changelog.insert(contentsOf: "\n" + section.dropLast(), at: at.lowerBound)
        } else {
            changelog += (changelog.hasSuffix("\n\n") ? "" : "\n") + section
        }
        try LayerFile.write(root, to: template.url)
        try changelog.write(to: template.changelog, atomically: true, encoding: .utf8)
        return newVersion
    }
}
