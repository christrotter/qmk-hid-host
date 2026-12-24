import DiskArbitration
import Foundation
import IOKit

// Build & Flash's logic (the firmware's build-and-flash.md, step 3), apart from its page (FlashPage.swift) so it can be
// tried without a window: the firmware history build.sh keeps, a .uf2's checks, the host's firmware-status.json, the
// settings plan (keep, carry over, or blocked), the preflight checks, and the walkthrough that flashes the keyboard.

// MARK: settings

struct SettingsField: Equatable {
    let name: String
    let offset: Int, size: Int, block: Int
    let format: UInt32

    init(name: String, offset: Int, size: Int, block: Int, format: UInt32) {
        self.name = name; self.offset = offset; self.size = size; self.block = block; self.format = format
    }

    init?(_ d: [String: Any]) {
        guard let name = d["name"] as? String, let offset = d["offset"] as? Int, let size = d["size"] as? Int,
              let block = d["block"] as? Int, let format = (d["format"] as? NSNumber)?.uint32Value else { return nil }
        self.init(name: name, offset: offset, size: size, block: block, format: format)
    }

    /// The versions the firmware writes itself, and bytes nobody uses: never copied.
    var isBookkeeping: Bool { name == "magic" || name == "user_version" || format == 0 }
}

func hexData(_ text: String?) -> Data? {
    guard let text, text.count % 2 == 0 else { return nil }
    var out = Data(capacity: text.count / 2)
    var i = text.startIndex
    while i < text.endIndex {
        let j = text.index(i, offsetBy: 2)
        guard let b = UInt8(text[i..<j], radix: 16) else { return nil }
        out.append(b)
        i = j
    }
    return out
}

func hexString(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

func hex32(_ value: Any?) -> UInt32? {
    guard let text = value as? String else { return nil }
    return UInt32(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text, radix: 16)
}

/// What a flash from one firmware to another does to a half's settings, field by field (build-and-flash.md,
/// "Settings"). QMK resets everything at boot when its magic number changes, and the user datablock when its version
/// does; then the fields are copied back by name. Without a reset the new firmware reads the bytes where they are,
/// which only works if nothing moved.
struct SettingsPlan {
    enum Verdict { case kept, carried, blocked, unknown }
    let verdict: Verdict
    let summary: String
    /// Fields whose bytes the half keeps or gets back: (where they were, where they go)
    let carried: [(from: SettingsField, to: SettingsField)]
    let resets: [String]
    let blockers: [String]

    static func make(old: [SettingsField]?, new: [SettingsField]?) -> SettingsPlan {
        guard let old, !old.isEmpty else {
            return SettingsPlan(verdict: .unknown, summary: "the keyboard hasn't described its settings (firmware older than 5.12.0, or the host couldn't read them), so they can't be checked or backed up; the build's own check compares with the last build", carried: [], resets: [], blockers: [])
        }
        guard let new, !new.isEmpty else {
            return SettingsPlan(verdict: .unknown, summary: "this build has no settings schema (built before 5.12.0)", carried: [], resets: [], blockers: [])
        }
        let oldBy = Dictionary(old.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let newBy = Dictionary(new.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let qmkReset = oldBy["magic"]?.format != newBy["magic"]?.format
        let userReset = qmkReset || oldBy["user_version"]?.format != newBy["user_version"]?.format
        var carried: [(SettingsField, SettingsField)] = [], resets: [String] = [], blockers: [String] = []
        for f in new where !f.isBookkeeping {
            guard let o = oldBy[f.name] else { continue } // new: starts at its default
            let reset = f.block == 2 ? userReset : qmkReset // the kb word goes with QMK's reset
            let same = o.offset == f.offset && o.size == f.size && o.format == f.format
            if !reset {
                if same { carried.append((o, f)) } else { blockers.append(f.name) }
            } else if o.size == f.size && o.format == f.format {
                carried.append((o, f))
            } else {
                resets.append(f.name)
            }
        }
        if !blockers.isEmpty {
            return SettingsPlan(verdict: .blocked, summary: "the new firmware would read \(blockers.joined(separator: ", ")) wrong: it moved or changed without a reset, and there's no rule to convert it", carried: carried, resets: resets, blockers: blockers)
        }
        if qmkReset || userReset {
            var text = (qmkReset ? "QMK's settings format changed, so QMK resets every setting at boot" : "the user settings' version changed, so QMK resets them at boot")
                + "; the flash copies \(carried.count) back by name"
            if !resets.isEmpty { text += ", and \(resets.joined(separator: ", ")) go\(resets.count == 1 ? "es" : "") back to \(resets.count == 1 ? "its default" : "their defaults")" }
            return SettingsPlan(verdict: .carried, summary: text + ". No EE_CLR needed", carried: carried, resets: resets, blockers: [])
        }
        return SettingsPlan(verdict: .kept, summary: "kept: the new firmware stores them the same way. No EE_CLR needed", carried: carried, resets: [], blockers: [])
    }

    /// The bytes each carried field should hold after the flash, from the backup taken before it.
    func expected(from backup: Data) -> [(field: SettingsField, bytes: Data)] {
        carried.compactMap { from, to in
            guard from.offset + from.size <= backup.count else { return nil }
            return (to, backup.subdata(in: from.offset..<from.offset + from.size))
        }
    }

    /// firmware-request.json's writes for those bytes.
    func writes(from backup: Data) -> [[String: Any]] {
        expected(from: backup).map { ["offset": $0.field.offset, "hex": hexString($0.bytes)] }
    }

    /// The fields whose bytes in `now` aren't what `backup` says they should be.
    func mismatches(backup: Data, now: Data) -> [String] {
        expected(from: backup).compactMap { field, bytes in
            field.offset + field.size <= now.count && now.subdata(in: field.offset..<field.offset + field.size) == bytes ? nil : field.name
        }
    }
}

// MARK: the firmware history

struct BuildCheck {
    let check: String, result: String, message: String
}

/// One build in build.sh's history, with its sidecar (build-checks.py) when it has one.
struct ArchivedBuild {
    let uf2: URL
    let knownGood: Bool
    let version: String?
    let git: String?
    let dirty: Bool
    let built: Date?
    let imageLength: Int?
    let imageCrc: UInt32?
    let split: UInt32?
    let settings: [SettingsField]?
    let checks: [BuildCheck]
    let hasSidecar: Bool

    var name: String { uf2.deletingPathExtension().lastPathComponent }
    var warnings: [BuildCheck] { checks.filter { $0.result == "WARN" } }
    var failures: [BuildCheck] { checks.filter { $0.result == "FAIL" } }
    func sibling(_ ext: String) -> URL {
        uf2.deletingLastPathComponent().appendingPathComponent(uf2.deletingPathExtension().lastPathComponent + "." + ext)
    }
    /// What build.sh archives for a build, by sibling extension: the image, its sidecar, its .elf, and the layers it was
    /// built from with their names (the firmware's layers-on-keyboard.md).
    static let files = ["uf2", "json", "elf", "layers.json", "layer-names.json"]

    init(uf2: URL, knownGood: Bool) {
        self.uf2 = uf2
        self.knownGood = knownGood
        let name = uf2.deletingPathExtension().lastPathComponent // 20261212-174044_v5.12.0_be58813101+dirty[_label]
        let parts = name.split(separator: "_")
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        built = parts.first.flatMap { stamp.date(from: String($0)) }
        let side = (try? Data(contentsOf: uf2.deletingPathExtension().appendingPathExtension("json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        hasSidecar = side != nil
        version = side?["version"] as? String ?? parts.first(where: { $0.hasPrefix("v") }).map { String($0.dropFirst()) }
        git = side?["git"] as? String ?? (parts.count > 2 ? String(parts[2]).replacingOccurrences(of: "+dirty", with: "") : nil)
        dirty = side?["dirty"] as? Bool ?? name.contains("+dirty")
        let image = side?["image"] as? [String: Any]
        imageLength = image?["length"] as? Int
        imageCrc = hex32(image?["crc"])
        split = hex32(side?["split_fingerprint"])
        settings = ((side?["settings"] as? [String: Any])?["fields"] as? [[String: Any]])?.compactMap(SettingsField.init)
        checks = ((side?["checks"] as? [[String: Any]]) ?? []).map {
            BuildCheck(check: $0["check"] as? String ?? "?", result: $0["result"] as? String ?? "?", message: $0["message"] as? String ?? "")
        }
    }
}

enum FirmwareHistory {
    /// build.sh's history folder: $USERSPACE_DIR/firmware-history, as the script sets it.
    static func directory(repo: URL) -> URL? {
        let script = repo.appendingPathComponent(FirmwareRepo.keyboardPath + "/build.sh")
        guard let text = try? String(contentsOf: script, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.hasPrefix("USERSPACE_DIR=") {
            return URL(fileURLWithPath: String(line.dropFirst("USERSPACE_DIR=".count))).appendingPathComponent("firmware-history")
        }
        return nil
    }

    /// Every archived build, newest first, known-good ones too.
    static func load(_ dir: URL) -> [ArchivedBuild] {
        func list(_ folder: URL, _ good: Bool) -> [ArchivedBuild] {
            ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "uf2" }.map { ArchivedBuild(uf2: $0, knownGood: good) }
        }
        let all = list(dir, false) + list(dir.appendingPathComponent("known-good"), true)
        return all.sorted { ($0.built ?? .distantPast, $0.name) > ($1.built ?? .distantPast, $1.name) }
    }

    /// What the list is made from, as names and modification times: each `.uf2` and its sidecar `.json`, in the folder
    /// and known-good. A change means a build was added, kept, trashed or got its sidecar, here or outside the app.
    static func signature(_ dir: URL) -> String {
        func entries(_ folder: URL) -> [String] {
            let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            return urls.filter { ["uf2", "json"].contains($0.pathExtension) }.map { url in
                let time = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
                return "\(url.lastPathComponent)@\(time)"
            }
        }
        return (entries(dir) + entries(dir.appendingPathComponent("known-good")).map { "known-good/" + $0 }).sorted().joined(separator: "|")
    }

    /// The build whose image a half reports, if any.
    static func matching(_ crc: UInt32?, length: Int?, in builds: [ArchivedBuild]) -> ArchivedBuild? {
        guard let crc else { return nil }
        return builds.first { $0.imageCrc == crc && (length == nil || $0.imageLength == length) }
    }

    /// Copies a build into known-good, as `build.sh keep` does: its name plus a label, with its sidecar, .elf and layers.
    static func keep(_ build: ArchivedBuild, label: String, in dir: URL) throws -> URL {
        let safe = String(label.map { $0.isLetter || $0.isNumber || "._-".contains($0) ? $0 : "-" })
        let base = build.name + (safe.isEmpty ? "" : "_" + safe)
        let target = dir.appendingPathComponent("known-good")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        for ext in ArchivedBuild.files {
            let from = build.sibling(ext)
            guard FileManager.default.fileExists(atPath: from.path) else { continue }
            try FileManager.default.copyItem(at: from, to: target.appendingPathComponent(base + "." + ext))
        }
        return target.appendingPathComponent(base + ".uf2")
    }
}

// MARK: .uf2

struct UF2 {
    static let stm32f4Family: UInt32 = 0x57755A57
    static let appStart: UInt32 = 0x0801_0000
    let base: UInt32
    let data: Data
    let families: Set<UInt32>

    enum Problem: Error, CustomStringConvertible {
        case notUF2(Int), gap(UInt32)
        var description: String {
            switch self {
            case .notUF2(let at): return "the block at byte \(at) isn't a UF2 block"
            case .gap(let at): return String(format: "it has a gap before 0x%08x", at)
            }
        }
    }

    static func read(_ url: URL) throws -> UF2 {
        let raw = try Data(contentsOf: url)
        func u32(_ at: Int) -> UInt32 { raw.subdata(in: at..<at + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } }
        var blocks: [UInt32: Data] = [:], families = Set<UInt32>()
        var at = 0
        while at + 512 <= raw.count {
            guard u32(at) == 0x0A32_4655, u32(at + 4) == 0x9E5D_5157 else { throw Problem.notUF2(at) }
            if u32(at + 8) & 0x2000 != 0 { families.insert(u32(at + 28)) }
            let size = Int(u32(at + 16))
            blocks[u32(at + 12)] = raw.subdata(in: at + 32..<at + 32 + min(size, 476))
            at += 512
        }
        guard let base = blocks.keys.min() else { throw Problem.notUF2(0) }
        var image = Data()
        for addr in blocks.keys.sorted() {
            guard addr == base + UInt32(image.count) else { throw Problem.gap(addr) }
            image.append(blocks[addr]!)
        }
        return UF2(base: base, data: image, families: families)
    }
}

/// zlib's crc-32, as build-checks.py and the firmware take it.
func crc32(_ data: Data) -> UInt32 {
    var table = [UInt32](repeating: 0, count: 256)
    for i in 0..<256 {
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        table[i] = c
    }
    var crc: UInt32 = 0xFFFF_FFFF
    for b in data { crc = table[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8) }
    return crc ^ 0xFFFF_FFFF
}

// MARK: the host's side

/// One half, as firmware-status.json has it.
struct HalfStatus {
    let known: Bool
    let side: String?
    let master: Bool
    let version: String?
    let imageLength: Int?
    let imageCrc: UInt32?
    let split: UInt32?

    init?(_ d: Any?) {
        guard let d = d as? [String: Any] else { return nil }
        known = d["known"] as? Bool ?? false
        side = d["side"] as? String
        master = d["master"] as? Bool ?? false
        version = d["version"] as? String
        let image = d["image"] as? [String: Any]
        imageLength = image?["length"] as? Int
        imageCrc = hex32(image?["crc"])
        split = hex32(d["split_fingerprint"])
    }

    var otherSide: String? { side.map { $0 == "left" ? "right" : "left" } }
}

/// firmware-status.json, written by the host's firmware.rs.
struct FirmwareStatus {
    let keyboard: String // ok, asking, unsupported, offline; "no host" when there's no file
    let this: HalfStatus?
    let other: HalfStatus?
    let match: String
    let settings: Data?
    let fields: [SettingsField]
    let backup: String?
    let settingsError: String?
    let request: [String: Any]?
    /// the connected half's usb serial (the host's boards.rs): its settings backups are in settings-backups/<serial>/
    let board: String?
    /// the status is of the board picked in Build & Flash's Board popup, on its own link (picked.rs)
    let picked: Bool

    static let file = "firmware-status.json"

    /// Whether the host has written firmware-status.json (or `file`) since `date`.
    static func written(dir: URL, after date: Date, file: String = FirmwareStatus.file) -> Bool {
        let attrs = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(file).path)
        return (attrs?[.modificationDate] as? Date).map { $0 > date } ?? false
    }

    static func read(dir: URL, file: String = FirmwareStatus.file) -> FirmwareStatus {
        let d = (try? Data(contentsOf: dir.appendingPathComponent(file))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return FirmwareStatus(d)
    }

    init(_ d: [String: Any]?) {
        keyboard = d?["keyboard"] as? String ?? "no host"
        this = HalfStatus(d?["this"]).flatMap { $0.known ? $0 : nil }
        other = HalfStatus(d?["other"]).flatMap { $0.known ? $0 : nil }
        match = d?["match"] as? String ?? "unknown"
        let s = d?["settings"] as? [String: Any]
        settings = hexData(s?["hex"] as? String)
        fields = (s?["fields"] as? [[String: Any]] ?? []).compactMap(SettingsField.init)
        backup = s?["backup"] as? String
        settingsError = d?["settings_error"] as? String
        request = d?["request"] as? [String: Any]
        board = d?["board"] as? String
        picked = d?["picked"] as? Bool ?? false
    }

    var connected: Bool { keyboard == "ok" || keyboard == "unsupported" || keyboard == "asking" }
}

enum FirmwareRequest {
    static let file = "firmware-request.json"

    /// Asks the host for something (firmware.rs's actions); the answer turns up in firmware-status.json's request,
    /// under the id returned.
    @discardableResult
    static func send(dir: URL, action: String, side: String? = nil, extra: [String: Any] = [:], file: String = FirmwareRequest.file) -> String {
        let id = UUID().uuidString
        var body: [String: Any] = ["id": id, "action": action]
        if let side { body["side"] = side }
        for (k, v) in extra { body[k] = v }
        if let data = try? JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted]) {
            try? data.write(to: dir.appendingPathComponent(file), options: .atomic)
        }
        return id
    }
}

/// Which board Build & Flash talks to: the host's own (firmware-status.json, firmware-request.json), or the one picked in
/// its Board popup, which the host reaches on a link of its own (picked.rs: firmware-status-picked.json,
/// firmware-request-picked.json, the same shapes), so the host's board carries on as it is (multiple-boards.md).
struct FirmwareFiles: Equatable {
    let status: String
    let request: String
    var picked: Bool { self != .host }
    static let host = FirmwareFiles(status: FirmwareStatus.file, request: FirmwareRequest.file)
    static let picked = FirmwareFiles(status: "firmware-status-picked.json", request: "firmware-request-picked.json")
}

/// A half in its bootloader: a mounted volume with tinyuf2's INFO_UF2.TXT.
extension FirmwareStatus {
    /// What the keyboard's own FIRMWARE MISMATCH band says, for the app's (the firmware's `firmware_match`: the older
    /// version is the half to flash; the same version on different images, both): nil while they match or either is unknown.
    var mismatch: String? {
        guard keyboard == "ok", let a = this, let b = other, let av = a.version, let bv = b.version else { return nil }
        let an = "\(a.side ?? "connected") half", bn = "\(b.side ?? "other") half"
        switch av.compare(bv, options: .numeric) {
        case .orderedAscending: return "the \(an) runs \(av), the \(bn) \(bv): flash the \(an)"
        case .orderedDescending: return "the \(bn) runs \(bv), the \(an) \(av): flash the \(bn)"
        case .orderedSame:
            guard let ac = a.imageCrc, let bc = b.imageCrc, ac != bc || a.imageLength != b.imageLength else { return nil }
            return "both halves say \(av) but run different builds: flash both halves"
        }
    }
}

/// Reads firmware-status.json every 2 s for the window's FIRMWARE MISMATCH band and the menu-bar icon's badge.
final class FirmwareMonitor {
    private let dir: URL
    private var timer: Timer?
    private var ticks = 0
    private(set) var mismatch: String?
    /// The flash of the other half over the split link, while it runs and for a while after it fails.
    private(set) var flashOther: FlashOtherStatus?
    var onChange: (() -> Void)?

    init(configPath: String) { dir = URL(fileURLWithPath: configPath).deletingLastPathComponent() }

    func start() {
        poll()
        // flash-other-status.json every 0.5 s, so the band moves; firmware-status.json every 2 s, as before
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
    }

    private func poll() {
        var changed = false
        let flash = FlashOtherStatus.read(dir: dir)
        if flash != flashOther { flashOther = flash; changed = true }
        if ticks % 4 == 0 {
            let now = FirmwareStatus.read(dir: dir).mismatch
            if now != mismatch { mismatch = now; changed = true }
        }
        ticks += 1
        if changed { onChange?() }
    }
}

/// The host's flash-other-status.json: the connected half flashing the other over the split link (firmware 5.14.0,
/// `claude-tools/flash-other.swift`), from the keyboard's progress packets.
struct FlashOtherStatus: Equatable {
    enum State: Equatable { case running, failed(String) }
    var state: State
    var step: Int
    var stepName: String
    var done: Int, total: Int
    var updated = Date.distantPast

    /// A failure before the erase (sync or identify): nothing was written, and the other half's rom bootloader, once it
    /// hasn't answered, doesn't answer a retry either until the power is cut (the firmware's issue 42), so the way out is
    /// a replug, not Try Again. From the erase on, the half has no firmware and waits for a retry: don't unplug it
    var needsReplug: Bool {
        if case .failed = state { return step == 3 || step == 4 }
        return false
    }

    /// A running flash whose last packet is older than this has stopped reporting (the host stopped, the keyboard reset).
    static let staleAfter: TimeInterval = 25
    /// How long a failure stays up.
    static let failedFor: TimeInterval = 120

    static func read(dir: URL, now: Date = Date()) -> FlashOtherStatus? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("flash-other-status.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let updated = (json["updated"] as? NSNumber)?.doubleValue else { return nil }
        let age = now.timeIntervalSince1970 - updated / 1000
        let state: State
        switch json["state"] as? String {
        case "running" where age < staleAfter: state = .running
        case "failed" where age < failedFor: state = .failed(json["error"] as? String ?? "failed")
        default: return nil
        }
        return FlashOtherStatus(state: state, step: (json["step"] as? NSNumber)?.intValue ?? 0,
                                stepName: json["step_name"] as? String ?? "",
                                done: (json["done"] as? NSNumber)?.intValue ?? 0, total: (json["total"] as? NSNumber)?.intValue ?? 0,
                                updated: Date(timeIntervalSince1970: updated / 1000))
    }

    /// The whole flash as one fraction: checking the image is the first 10%, reaching, identifying and erasing the
    /// other half the next 10%, writing up to 97% (it's most of the ~55 s), restarting the rest.
    var fraction: Double {
        let part = total > 0 ? min(1, Double(done) / Double(total)) : 0
        switch step {
        case ...1: return 0
        case 2: return 0.1 * part
        case 3: return 0.1
        case 4: return 0.13
        case 5: return 0.16
        case 6: return 0.2 + 0.77 * part
        case 7: return 0.97
        default: return 0.99
        }
    }

    var text: String {
        switch state {
        case .running:
            let percent = step == 6 && total > 0 ? " \(Int((Double(done) / Double(total) * 100).rounded(.down)))%" : ""
            return "FLASHING THE OTHER HALF: DO NOT UNPLUG THE CABLE · \(stepName)\(percent)"
        case .failed(let error) where needsReplug:
            return "FLASHING THE OTHER HALF FAILED (\(error)): nothing was written; unplug and replug the cable, then flash it again"
        case .failed(let error) where step >= 5:
            return "FLASHING THE OTHER HALF FAILED (\(error)): don't unplug it; Try Again (or flash-other.swift --staged)"
        case .failed(let error):
            return "FLASHING THE OTHER HALF FAILED (\(error)): nothing was written; Try Again"
        }
    }
}

/// A tinyuf2 drive: a small removable volume with an INFO_UF2.TXT. Reading a file on a removable volume needs macOS's
/// removable-volumes permission, asked for (once per Mac) the first time, which is while the half is in its bootloader and
/// the keyboard can't click it (issue 31). So only small removable volumes are looked inside, not a USB stick someone
/// plugs in, and a refused read is reported rather than looking like no drive.
///
/// With more than one board plugged in (the firmware's multiple-boards.md, phase 3) the drive is told apart by its USB
/// serial, read from IOKit above the volume's media: tinyuf2's serial is 6 bytes mixed from the chip id
/// (`tinyuf2Serial`), so the serials each half of the board being flashed would show are known before it gets there.
enum BootloaderDrive {
    private static let readOnce = "bootloaderDriveRead" // the app has read one on this Mac, so macOS has said yes
    private static let keys: [URLResourceKey] = [.volumeIsRemovableKey, .volumeIsEjectableKey, .volumeTotalCapacityKey]
    /// A drive that looked like a bootloader's but that macOS wouldn't let the app read.
    private(set) static var denied: URL?
    /// The last find's bootloader drives that weren't the one asked for: another board's, or (asked for any) more than one
    private(set) static var others: [(url: URL, serial: String?)] = []

    /// The permission has been seen to work on this Mac.
    static var accessSeen: Bool { UserDefaults.standard.bool(forKey: readOnce) }

    /// A mounted bootloader drive. `port`: the USB port it's on (IOKit's locationID)
    struct Drive { let url: URL, info: String, serial: String?, port: UInt32? }

    /// The bootloader drives mounted: tinyuf2's (the keyboard's), or the RP2040's rom's (the pedals', the firmware's
    /// multiple-boards.md phase 4), never both, so neither is offered the other's firmware.
    static func mounted(rp2040: Bool) -> [Drive] {
        denied = nil
        var drives: [Drive] = []
        for volume in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? [] {
            guard let v = try? volume.resourceValues(forKeys: Set(keys)), v.volumeIsRemovable == true || v.volumeIsEjectable == true,
                  (v.volumeTotalCapacity ?? .max) <= 256 << 20 else { continue } // tinyuf2's is a few MB, the RP2040's 128 MB
            let info = volume.appendingPathComponent("INFO_UF2.TXT")
            do {
                let text = try String(contentsOf: info, encoding: .utf8)
                if !accessSeen { UserDefaults.standard.set(true, forKey: readOnce) }
                guard text.contains("RPI-RP2") == rp2040 else { continue }
                drives.append(Drive(url: volume, info: text, serial: usbSerial(of: volume), port: usbPort(of: volume)))
            } catch let error as CocoaError where error.code == .fileReadNoPermission {
                denied = volume
            } catch {
                continue // not a bootloader's drive
            }
        }
        return drives
    }

    /// The bootloader drive to flash. `expect`: the tinyuf2 serials it may have (both halves of the board being
    /// flashed), or nil for any; but with more than one bootloader drive mounted, nil finds none (`others` has them), so
    /// a copy never goes to a drive it can't tell is the right one.
    static func find(expect: Set<String>? = nil) -> (url: URL, info: String)? {
        let drives = mounted(rp2040: false)
        let pick: Drive?
        if let expect {
            pick = drives.first { $0.serial.map { expect.contains($0) } ?? false }
                // a drive whose serial can't be read is taken only when it's the one bootloader drive mounted
                ?? (drives.count == 1 && drives[0].serial == nil ? drives[0] : nil)
        } else {
            pick = drives.count == 1 ? drives[0] : nil
        }
        others = drives.filter { $0.url != pick?.url }.map { ($0.url, $0.serial) }
        return pick.map { ($0.url, $0.info) }
    }

    /// The USB serial of the device a volume is on, or nil if it can't be read
    static func usbSerial(of volume: URL) -> String? {
        for key in ["USB Serial Number", "kUSBSerialNumberString"] {
            if let v = usbProperty(key, of: volume) as? String, !v.isEmpty { return v.uppercased() }
        }
        return nil
    }

    /// The USB port it's on (IOKit's locationID, as UsbPort has a device's)
    static func usbPort(of volume: URL) -> UInt32? { (usbProperty("locationID", of: volume) as? NSNumber)?.uint32Value }

    /// A property of the USB device a volume is on (IOKit: the volume's media, then up through its parents)
    private static func usbProperty(_ key: String, of volume: URL) -> Any? {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, volume as CFURL) else { return nil }
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        return IORegistryEntrySearchCFProperty(media, kIOServicePlane, key as CFString, kCFAllocatorDefault, options)
    }

    /// The serial tinyuf2 since d972c72 (`~/git/tinyuf2` `ports/stm32f4/boards.c`, `board_usb_get_serial`) shows for a chip, from the USB
    /// serial QMK sends (its 12-byte unique id in hex): uid[11], uid[10]+uid[2], uid[9], uid[8]+uid[0], uid[7], uid[6].
    /// Seen on the board 2026-12-24: 4C004200… is 377237843335
    static func tinyuf2Serial(fromUSB usb: String) -> String? {
        let hex = Array(usb.prefix(24))
        guard hex.count == 24 else { return nil }
        var b: [UInt8] = []
        for i in stride(from: 0, to: 24, by: 2) {
            guard let v = UInt8(String(hex[i..<i + 2]), radix: 16) else { return nil }
            b.append(v)
        }
        return [b[11], b[10] &+ b[2], b[9], b[8] &+ b[0], b[7], b[6]].map { String(format: "%02X", $0) }.joined()
    }

    /// Every USB serial seen for the board a half is on: the half's own, and the others boards.json (the host's
    /// boards.rs) puts on the same board, so a cable moved to the other half still finds its drive
    static func boardSerials(dir: URL, serial: String) -> [String] {
        let key = serial.uppercased()
        let reg = (try? Data(contentsOf: dir.appendingPathComponent("boards.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["serials"] as? [String: String] ?? [:]
        let board = reg[key] ?? key
        var out = Set(reg.filter { $0.value == board }.map(\.key))
        out.insert(key)
        out.insert(board)
        return out.sorted()
    }

    /// The tinyuf2 serials of both halves of the board a half is on, in either form tinyuf2 has used: the 12-byte
    /// chip id in hex (before `~/git/tinyuf2`'s d972c72, 2026-09-01: the daily board's, seen 2026-12-24 as
    /// 4C0041001651353338373037) and the 6 mixed bytes after it (`tinyuf2Serial`; a board given tinyuf2 by the
    /// Bootloader tab, seen as 377237843335)
    static func expected(dir: URL, serial: String) -> Set<String> {
        var out = Set<String>()
        for s in boardSerials(dir: dir, serial: serial) {
            if let mixed = tinyuf2Serial(fromUSB: s) { out.insert(mixed) }
            if s.count >= 24 { out.insert(String(s.prefix(24)).uppercased()) }
        }
        return out
    }

    /// Why no drive was found while others are mounted, for the person: nil if there are none
    static func othersHelp(expecting: Bool) -> String? {
        guard !others.isEmpty else { return nil }
        let names = others.map { $0.url.lastPathComponent + ($0.serial.map { " (\($0))" } ?? "") }.joined(separator: ", ")
        return expecting
            ? "A bootloader drive is mounted, but not this board's: \(names). Leave it; this board's half needs to be in its bootloader"
            : "More than one bootloader drive is mounted (\(names)): unplug the ones you're not flashing"
    }

    static let deniedHelp = "macOS won't let QMK HID Host use the bootloader drive: in System Settings › Privacy & Security › Files & Folders, turn on Removable Volumes under QMK HID Host, then double-tap the half's reset button"
}

/// layers-status.json's keyboard line (the overlay's state on the keyboard).
func layersKeyboardState(dir: URL) -> String? {
    (try? Data(contentsOf: dir.appendingPathComponent("layers-status.json")))
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["keyboard"] as? String
}

/// layers-status.json's files_ready: while the host's sync is paused for a flash run, whether the keyboard's files have
/// answered since it connected (issue 51); nil when not paused, or from an older host.
func layersFilesReady(dir: URL) -> Bool? {
    (try? Data(contentsOf: dir.appendingPathComponent("layers-status.json")))
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["files_ready"] as? Bool
}

/// The newest settings backup for a half (firmware.rs's settings-backups/<serial>/<side>-<time>.json): its fields and
/// bytes. `board`: that half's usb serial, whose folder alone is looked in, so another board's never stands in for it
/// (multiple-boards.md); nil looks in every folder, for what only the layout matters to (the other half's).
func latestSettingsBackup(dir: URL, side: String, board: String?) -> (name: String, fields: [SettingsField], bytes: Data)? {
    let root = dir.appendingPathComponent("settings-backups")
    let fm = FileManager.default
    let folders: [URL]
    if let board {
        let name = board.filter { $0.isLetter || $0.isNumber }.uppercased()
        folders = [name.isEmpty ? root : root.appendingPathComponent(name)]
    } else {
        folders = [root] + ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []).filter { $0.hasDirectoryPath }
    }
    // names start with the side then the time, so the newest is the last by name
    let found = folders.flatMap { folder in
        ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(side + "-") && $0.hasSuffix(".json") }.map { ($0, folder) }
    }.sorted { $0.0 < $1.0 }
    guard let (name, folder) = found.last,
          let d = (try? Data(contentsOf: folder.appendingPathComponent(name))).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
          let bytes = hexData(d["hex"] as? String) else { return nil }
    return (name, (d["fields"] as? [[String: Any]] ?? []).compactMap(SettingsField.init), bytes)
}

// MARK: preflight

struct PreflightItem {
    enum Result { case pass, warn, fail }
    let name: String
    let result: Result
    let message: String
}

/// The checks before a flash, like a pre-commit run: a fail blocks it, a warning has to be acknowledged.
func preflight(build: ArchivedBuild, status: FirmwareStatus, history: [ArchivedBuild], layers: String?, hostRunning: Bool,
               usbDevices: UsbDevices? = nil) -> (items: [PreflightItem], plan: SettingsPlan) {
    var items: [PreflightItem] = []
    func add(_ name: String, _ result: PreflightItem.Result, _ message: String) { items.append(PreflightItem(name: name, result: result, message: message)) }

    if !build.hasSidecar {
        add("Build checks", .warn, "built before the checks (5.12.0's build.sh): nothing was recorded")
    } else if !build.failures.isEmpty {
        add("Build checks", .fail, build.failures.map { "\($0.check): \($0.message)" }.joined(separator: "; "))
    } else {
        add("Build checks", .pass, "\(build.checks.count) passed or warned at build time")
        // uncommitted (+dirty) isn't a reason to stop a flash (the user, 2026-12-21): it stays in the build's log only
        for w in build.warnings where w.check != "uncommitted" { add("Build: \(w.check)", .warn, w.message) }
    }

    do {
        let image = try UF2.read(build.uf2)
        if image.base != UF2.appStart {
            add("Image", .fail, String(format: "the .uf2 starts at 0x%08x, not 0x%08x, past tinyuf2", image.base, UF2.appStart))
        } else if image.families != [UF2.stm32f4Family] {
            add("Image", .fail, "the .uf2 isn't for the STM32F4 (family \(image.families.map { String(format: "0x%08x", $0) }.joined(separator: ", ")))")
        } else if let length = build.imageLength, let crc = build.imageCrc {
            if length > image.data.count || crc32(image.data.prefix(length)) != crc {
                add("Image", .fail, "the .uf2 isn't the one this build's checks were made on: it changed since")
            } else {
                add("Image", .pass, "STM32F4, \(length / 1024) KB from 0x08010000, as built")
            }
        } else {
            add("Image", .pass, "STM32F4, from 0x08010000 (no recorded checksum to compare)")
        }
    } catch {
        add("Image", .fail, "can't read the .uf2: \(error)")
    }

    if !hostRunning {
        add("Host", .fail, "the host isn't running: start it at the top of the Settings tab, so it can talk to the keyboard")
    } else {
        add("Host", .pass, "running")
    }
    if !BootloaderDrive.accessSeen {
        add("Drive access", .warn, "the first flash on this Mac: macOS will ask to let QMK HID Host use a removable volume once the half is in its bootloader, when the keyboard and its trackball can't click Allow. Have a mouse or trackpad ready. Without one: unplug the cable and plug it back in (the prompt comes before anything is written, so the half starts its old firmware), click Allow, and flash again")
    }

    // two keyboards plugged in (multiple-boards.md, phase 3): the run flashes the board the host uses, and finds its
    // bootloader drive by the drive's USB serial, so the other one can stay plugged in
    let keyboards = Set(Devices.available("keyboard").map(\.id))
    for entry in usbDevices?.entries ?? [] where keyboards.contains(entry.name) && entry.devices.count > 1 {
        let others = entry.devices.filter { $0.state != "active" }.map { formatSerial($0.serial) }
        let onIt = entry.active.map { a in status.board.map { $0.caseInsensitiveCompare(a) == .orderedSame } ?? false } ?? false
        if let pick = entry.flashPick {
            // Build & Flash's Board popup picked another board: the host talks to it on a link of its own (picked.rs),
            // and its own board carries on as it is
            if status.picked, let b = status.board, !b.isEmpty {
                add("Boards", .pass, "flashing the board picked here (\(formatSerial(pick))) on a connection of its own; the board the host uses (\(formatSerial(entry.defaultBoard ?? entry.active ?? "?"))) carries on as it is, and its bootloader drive is told apart by its USB serial")
            } else {
                add("Boards", .fail, "the host is opening the board picked here (\(formatSerial(pick))): a few seconds" + (status.keyboard == "no host" ? "" : " (\(status.keyboard))"))
            }
        } else if let active = entry.active, onIt {
            add("Boards", .pass, "\(entry.devices.count) \(entry.name) boards are plugged in: flashing the one in use (\(formatSerial(entry.activeBoard ?? active))); "
                + "the other (\(others.joined(separator: ", "))) stays as it is, and its bootloader drive is told apart by its USB serial")
        } else {
            add("Boards", .fail, "\(entry.devices.count) \(entry.name) boards are plugged in and the host isn't using one of them yet: pick one in Settings › Host settings")
        }
    }

    switch status.keyboard {
    case "ok":
        let this = status.this
        add("Keyboard", .pass, "the \(this?.side ?? "?") half is connected, running \(this?.version ?? "?")"
            + (status.other.map { "; the other half runs \($0.version ?? "?")" } ?? "; the other half isn't answering"))
    case "unsupported":
        add("Keyboard", .warn, "the connected half runs firmware older than 5.12.0: you'll put each half into its bootloader by hand, and its settings can't be backed up")
    default:
        add("Keyboard", .warn, "no keyboard is talking to the host: you'll put a half into its bootloader by hand")
    }

    for half in [status.this, status.other].compactMap({ $0 }) {
        if half.imageCrc == nil { continue }
        if let running = FirmwareHistory.matching(half.imageCrc, length: half.imageLength, in: history) {
            add("Running: \(half.side ?? "?")", .pass, "runs \(running.name), so there's a way back to it")
        } else {
            add("Running: \(half.side ?? "?")", .warn, "runs firmware that isn't in the archive: once it's replaced there's no going back to it")
        }
    }
    if let crc = build.imageCrc, status.this?.imageCrc == crc, status.other?.imageCrc == crc {
        add("Same firmware", .warn, "both halves already run this build")
    }

    let plan = SettingsPlan.make(old: status.keyboard == "ok" ? status.fields : nil, new: build.settings)
    switch plan.verdict {
    case .kept: add("Settings (EE_CLR?)", .pass, plan.summary)
    case .carried: add("Settings (EE_CLR?)", .warn, plan.summary)
    case .blocked: add("Settings (EE_CLR?)", .fail, plan.summary)
    case .unknown: add("Settings (EE_CLR?)", .warn, plan.summary)
    }
    if status.keyboard == "ok" {
        if let backup = status.backup, status.settings != nil {
            add("Settings backup", .pass, "\(backup); taken again just before each half is flashed")
        } else {
            add("Settings backup", .fail, "the host couldn't read the settings: \(status.settingsError ?? "no settings yet")")
        }
    }

    if let split = build.split, let running = status.this?.split {
        if split == running {
            add("Split link", .pass, "unchanged: the halves keep talking between the two flashes")
        } else {
            add("Split link", .warn, "changed: between the two flashes the halves can't talk, so the other half's keys don't work until it's flashed too")
        }
    }

    switch layers {
    case "applied", "none", "pending", nil:
        add("Layers overlay", .pass, "\(layers ?? "none"); if the new firmware numbers its layers differently the host rebuilds it by itself")
    default:
        add("Layers overlay", .warn, "the keyboard says \(layers!); the host rebuilds it after the flash")
    }
    add("Lockout", .pass, "the build checked its template's layers have a way out, and the keyboard refuses an overlay without one")
    return (items, plan)
}

// MARK: the walkthrough

/// While a walkthrough runs, `flash-run.json` next to the config tells the host (`src/providers/flash_run.rs`), which puts
/// construction stripes on the keyboard's middle panel (firmware 5.16.0) and on WLED's bezel sides until it's gone.
/// Rewritten every `refresh`, since the host takes a file older than 30 s as left behind by an app that died; deleted
/// as soon as the run is over.
enum FlashRunFlag {
    static let file = "flash-run.json"
    static let refresh: TimeInterval = 5
    private static var written: Date?

    /// `board`: the usb serial of the run's board, so the host shows the stripes on it and holds its sync, and leaves
    /// another board alone (flash_run.rs)
    static func update(dir: URL, build: String?, board: String? = nil) {
        let url = dir.appendingPathComponent(file)
        if let build {
            if let written, Date().timeIntervalSince(written) < refresh { return }
            var body: [String: Any] = ["build": build, "updated": Int(Date().timeIntervalSince1970 * 1000)]
            if let board, !board.isEmpty { body["board"] = board }
            if let data = try? JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: url, options: .atomic)
            }
            written = Date()
        } else if written != nil || FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
            written = nil
        }
    }
}

/// Flashing the keyboard, as build-and-flash.md walks it: the connected half by its bootloader (back up, bootloader over
/// HID or by hand, copy, wait for it to come back with this image, its settings, the overlay), then the other half over
/// the split link (`claude-tools/flash-other.swift`, firmware 5.14.0), with no cable move. A half that already runs the
/// build is skipped, unless the person chose to flash it anyway (`reflash`). Moving the cable is the fallback, when the link can't be used (`linkProblem`). At the end both
/// halves have to report the same image. Driven by `tick()`, from a timer.
final class FlashRun {
    enum Phase: Equatable {
        case backup, enter, waitDrive, copy, waitBack, writeSettings, waitReboot, verifySettings, overlay
        case linkFlash, moveCable, waitUnplug, waitOtherHalf, finalCheck
        case done(String), failed(String), skipped
    }

    struct Step {
        let text: String
        var state: State
        enum State { case waiting, active, done, warning, failed }
    }

    let build: ArchivedBuild
    let dir: URL
    let repo: URL
    let reflash: Bool // flash a half even when it already runs this build
    /// the board's status and request files: the host's own board, or the one picked in the Board popup
    let files: FirmwareFiles
    private(set) var phase: Phase
    private(set) var half = 0 // 0 the first half flashed, 1 the second
    private(set) var steps: [Step] = []
    private(set) var instructions = "" // what the person has to do now, if anything
    private(set) var settingsProblem: [String] = [] // fields that didn't come back as they should
    var onChange: () -> Void = {}

    private var expectedSide: String?
    private var firstSide: String?
    private var plan: SettingsPlan?
    private var backup: Data?
    private var waitingFor: String? // a request id
    private var asked = false // this phase's request went
    private var since = Date()
    private var copying = false // the copy to the bootloader drive is under way
    private var drive: URL? // the bootloader drive found for this half
    /// the USB serial of the board's half on the cable when the run started (firmware-status.json's board): its drive is
    /// the one with a tinyuf2 serial of one of the board's halves, and flash-other.swift opens this board (multiple-boards.md
    /// phase 3). nil when the run started with no keyboard talking: then any one bootloader drive, as before
    private var runBoard: String?
    private var drivesLogged = "" // findDrive's last log line
    /// the run's board, for flash-run.json (the host shows the stripes on it and holds its sync, and leaves another alone)
    var board: String? { runBoard }
    private var linking: Process?
    private var linkOutput = "" // flash-other.swift's last line, for a failure
    private var linkStarted = Date.distantPast // when flash-other.swift started, so an older flash-other-status.json isn't taken for its result
    private(set) var linkFailed = false // the link flash failed: Try Again runs it again
    private var oldCrc: UInt32? // the half's image before the copy, so a status from before it isn't taken as the result
    private var otherAtStart: HalfStatus? // the other half as the connected one reported it before anything was flashed
    private var log: (String) -> Void

    init(build: ArchivedBuild, dir: URL, repo: URL, startAtDrive: Bool, reflash: Bool = false, files: FirmwareFiles = .host, log: @escaping (String) -> Void) {
        self.build = build
        self.dir = dir
        self.repo = repo
        self.reflash = reflash
        self.files = files
        self.log = log
        phase = startAtDrive ? .copy : .backup
        begin(startAtDrive ? .copy : .backup)
    }

    /// While unplugging the half would leave it half-written: from the copy until it's back on the new image (tinyuf2 writing
    /// the MCU's flash; the bootloader itself is never touched, so a double tap of reset still gets back to it), and while its
    /// settings are written and it reboots. nil the rest of the time, including when the cable is meant to move.
    var danger: String? {
        switch phase {
        case .copy, .waitBack: return "writing the firmware to \(sideName)"
        case .writeSettings, .waitReboot: return "writing \(sideName)'s settings"
        case .linkFlash: return "writing \(otherName) over the split link"
        default: return nil
        }
    }

    var finished: Bool {
        switch phase {
        case .done, .failed, .skipped: return true
        default: return false
        }
    }

    private var sideName: String { expectedSide.map { "the \($0) half" } ?? "this half" }
    private var otherName: String { (firstSide ?? expectedSide).map { $0 == "left" ? "the right half" : "the left half" } ?? "the other half" }
    private var linkTool: URL { repo.appendingPathComponent(FirmwareRepo.keyboardPath + "/claude-tools/flash-other.swift") }

    private func begin(_ next: Phase) {
        phase = next
        since = Date()
        asked = false
        instructions = ""
        switch next {
        case .backup: push("Back up \(sideName)'s settings")
        case .enter: push("Put \(sideName) in its bootloader")
        case .waitDrive:
            instructions = "Put \(sideName) in its bootloader: double-tap its reset button, or hold its first thumb key while plugging it in (keeps the settings from 5.12.0 on), or press QK_BOOT on _MGMT."
        case .copy: push("Copy \(build.name) to it")
        case .waitBack: push("Wait for it to come back running this build")
        case .writeSettings: push("Put its settings back (\(plan?.carried.count ?? 0) fields)")
        case .waitReboot: break
        case .verifySettings: push("Check its settings")
        case .overlay: push("Check the layers overlay")
        case .linkFlash:
            push("Flash \(otherName) over the split link (no cable move, about a minute; its progress is in the band)")
            linkFailed = false
            startLink()
        case .moveCable, .waitUnplug:
            let other = firstSide.map { $0 == "left" ? "right" : "left" }
            push("Move the cable to the \(other ?? "other") half")
            instructions = "Unplug the cable and plug it into the \(other ?? "other") half."
            phase = .waitUnplug
        case .waitOtherHalf: break
        case .finalCheck: push("Both halves report this build")
        case .done(let text): log(text)
        case .failed(let text):
            if !steps.isEmpty { steps[steps.count - 1].state = .failed }
            log("Flash stopped: " + text)
            instructions = text
        case .skipped: break
        }
        onChange()
    }

    private func push(_ text: String) {
        if let last = steps.indices.last, steps[last].state == .active { steps[last].state = .done }
        steps.append(Step(text: text, state: .active))
    }

    private func finishStep(_ state: Step.State = .done) {
        if let last = steps.indices.last { steps[last].state = state }
    }

    /// The person chose not to flash the other half now.
    func skipOtherHalf() {
        finishStep(.warning)
        steps.append(Step(text: "Other half skipped: it shows FIRMWARE MISMATCH until it's flashed", state: .warning))
        phase = .skipped
        instructions = ""
        onChange()
    }

    /// Writes the backup's bytes back to the fields that didn't match, then reboots the half.
    func restoreSettings() {
        guard let plan, let backup else { return }
        let writes = plan.expected(from: backup).filter { settingsProblem.contains($0.field.name) }.map { ["offset": $0.field.offset, "hex": hexString($0.bytes)] as [String: Any] }
        waitingFor = FirmwareRequest.send(dir: dir, action: "write-settings", side: expectedSide, extra: ["writes": writes, "then_reboot": true], file: files.request)
        settingsProblem = []
        begin(.writeSettings)
    }

    private func answer(_ status: FirmwareStatus) -> (ok: Bool, error: String?)? {
        guard let id = waitingFor, let r = status.request, r["id"] as? String == id else { return nil }
        waitingFor = nil
        return (r["ok"] as? Bool ?? false, r["error"] as? String)
    }

    func tick() {
        let status = FirmwareStatus.read(dir: dir, file: files.status)
        let elapsed = Date().timeIntervalSince(since)
        switch phase {
        case .backup:
            if runBoard == nil, let b = status.board, !b.isEmpty { runBoard = b }
            guard status.keyboard == "ok", let this = status.this else {
                // nothing to ask: by hand, settings unchecked
                plan = SettingsPlan.make(old: nil, new: build.settings)
                finishStep(.warning)
                steps[steps.count - 1] = Step(text: "No settings backup: the keyboard can't describe itself (firmware older than 5.12.0, or not connected)", state: .warning)
                begin(.waitDrive)
                return
            }
            if expectedSide == nil {
                expectedSide = this.side
                steps[steps.count - 1] = Step(text: "Back up \(sideName)'s settings", state: .active)
            }
            if half == 0, otherAtStart == nil { otherAtStart = status.other }
            if half == 0, !reflash, let want = build.imageCrc, this.imageCrc == want {
                // nothing to do on this half: straight to the other one
                plan = SettingsPlan.make(old: status.fields, new: build.settings)
                firstSide = this.side
                steps[steps.count - 1] = Step(text: "\(sideName.capitalized) already runs this build", state: .done)
                log("\(sideName.capitalized) already runs \(build.name)")
                afterHalf()
                return
            }
            if !asked {
                asked = true
                waitingFor = FirmwareRequest.send(dir: dir, action: "refresh", side: expectedSide, file: files.request)
                return
            }
            guard let r = answer(status) else {
                if elapsed > 15 { begin(.failed("the host didn't answer the settings backup request")) }
                return
            }
            guard r.ok, let settings = status.settings else {
                begin(.failed("couldn't back up the settings: \(r.error ?? status.settingsError ?? "no settings")"))
                return
            }
            backup = settings
            oldCrc = this.imageCrc
            plan = SettingsPlan.make(old: status.fields, new: build.settings)
            if plan?.verdict == .blocked {
                begin(.failed(plan!.summary))
                return
            }
            log("Backed up \(sideName)'s settings (\(status.backup ?? "?")); plan: \(plan!.summary)")
            begin(.enter)
            waitingFor = FirmwareRequest.send(dir: dir, action: "bootloader", side: expectedSide, file: files.request)
        case .enter:
            if findDrive() { finishStep(); begin(.copy); return }
            if let help = BootloaderDrive.othersHelp(expecting: runBoard != nil), instructions != help { instructions = help; onChange() }
            if let r = answer(status) {
                if r.ok { log("\(sideName.capitalized) is entering its bootloader") }
                else {
                    log("The bootloader request failed: \(r.error ?? "?")")
                    begin(.waitDrive)
                }
            } else if elapsed > 10 {
                begin(.waitDrive)
            }
        case .waitDrive:
            if findDrive() { finishStep(); begin(.copy) }
            else if BootloaderDrive.denied != nil, !instructions.hasPrefix("macOS") { instructions = BootloaderDrive.deniedHelp; onChange() }
            else if let help = BootloaderDrive.othersHelp(expecting: runBoard != nil), instructions != help { instructions = help; onChange() }
        case .copy:
            if !copying { startCopy() }
        case .waitBack:
            if status.keyboard == "ok", let this = status.this {
                if let side = expectedSide, this.side != side {
                    instructions = "That's the \(this.side ?? "other") half: plug the cable back into the \(side) half."
                    onChange()
                    return
                }
                guard let crc = this.imageCrc else { return } // still checksumming itself
                // on a reflash the image doesn't change, so only a status the host wrote after the copy shows it's back:
                // the reconnect rewrites it, and nothing does while the half is away (with the pedals plugged in the
                // host never says offline, issue 34)
                if let old = oldCrc, crc == old, crc != build.imageCrc || (reflash && !FirmwareStatus.written(dir: dir, after: since, file: files.status)) {
                    // the host hasn't seen the half go yet (firmware-status.json from before the copy), or it hasn't rebooted
                    if elapsed > 90 { begin(.failed("\(sideName) still runs its old build after 90 s: the copy didn't take. Double-tap its reset button and flash again")) }
                    return
                }
                if let want = build.imageCrc, crc != want {
                    begin(.failed(String(format: "%@ came back running another build (image %08x, not %08x)", sideName, crc, want)))
                    return
                }
                if expectedSide == nil { expectedSide = this.side }
                if firstSide == nil { firstSide = this.side }
                log("\(sideName.capitalized) runs \(build.name)")
                if let plan, plan.verdict == .carried, let backup {
                    begin(.writeSettings)
                    waitingFor = FirmwareRequest.send(dir: dir, action: "write-settings", side: expectedSide, extra: ["writes": plan.writes(from: backup), "then_reboot": true], file: files.request)
                } else if plan?.verdict == .kept, backup != nil {
                    begin(.verifySettings)
                } else if differsFromBackup(status) {
                    begin(.verifySettings)
                } else {
                    begin(.overlay)
                }
            } else if elapsed > 90 {
                begin(.failed("\(sideName) didn't come back within 90 s. If its screen is dark, double-tap its reset button and flash again: the bootloader is never overwritten"))
            }
        case .writeSettings:
            if let r = answer(status) {
                if r.ok { phase = .waitReboot; since = Date() }
                else { begin(.failed("writing the settings back failed: \(r.error ?? "?"); the backup is \(status.backup ?? "in settings-backups")")) }
            } else if elapsed > 20 {
                begin(.failed("the host didn't answer the settings write"))
            }
        case .waitReboot:
            // the half reboots to read its settings again: wait for it to go and come back
            if elapsed > 1.5, status.keyboard == "ok", status.this?.imageCrc != nil, status.settings != nil {
                begin(.verifySettings)
            } else if elapsed > 60 {
                begin(.failed("\(sideName) didn't come back after its reboot"))
            }
        case .verifySettings:
            guard let plan, let backup, let now = status.settings else {
                if elapsed > 15 { begin(.failed("couldn't read the settings back")) }
                return
            }
            let problem = plan.mismatches(backup: backup, now: now)
            let changed = problem != settingsProblem
            settingsProblem = problem
            if settingsProblem.isEmpty {
                log("\(sideName.capitalized)'s settings are as they were (\(plan.carried.count) fields)")
                begin(.overlay)
            } else {
                guard changed else { return }
                finishStep(.failed)
                instructions = "These settings aren't as they were: \(settingsProblem.joined(separator: ", ")). Restore Settings writes the backup's values and reboots the half; Continue goes on without."
                onChange()
            }
        case .overlay:
            let layers = layersKeyboardState(dir: dir)
            if files.picked {
                // the host's layers-status.json is its own board's: the picked board's storage mounts 3-8 s after it
                // enumerates (issue 51), and nothing of the host's watches it, so give it that before the staging
                guard elapsed > 8 else { return }
                log("The board picked here keeps its layers as they are; the host syncs only the board it uses")
                finishStep()
                afterHalf()
            } else if layers == "paused" {
                // the host leaves the keyboard's files alone during a run (issue 48) and checks the layers after it. The
                // half mounts its storage 3-8 s after it enumerates, and flash-other.swift's staging fails with
                // "no storage" before that (issue 51), so wait until the host has seen the files answer
                let ready = layersFilesReady(dir: dir)
                guard ready == true || elapsed > 20 else { return }
                if ready != true { log("The keyboard's files haven't answered in 20 s; going on anyway") }
                log("The host checks the layers on the keyboard once the flash is over")
                finishStep()
                afterHalf()
            } else if ["applied", "none"].contains(layers ?? "") || layers == nil {
                finishStep()
                afterHalf()
            } else if elapsed > 15 {
                finishStep(.warning)
                log("The layers overlay is \(layers ?? "?") on \(sideName); the host keeps trying")
                afterHalf()
            }
        case .waitUnplug:
            if !status.connected || status.this?.side == firstSide.map({ $0 == "left" ? "right" : "left" }) { phase = .waitOtherHalf; since = Date() }
        case .waitOtherHalf:
            guard status.connected else { return }
            let other = firstSide.map { $0 == "left" ? "right" : "left" }
            if status.keyboard == "asking" { return }
            if let side = status.this?.side, side == firstSide {
                instructions = "That's the \(side) half again: plug the cable into the \(other ?? "other") half."
                onChange()
                return
            }
            finishStep()
            half = 1
            expectedSide = status.this?.side ?? other
            plan = nil
            backup = nil
            begin(.backup)
        case .finalCheck:
            if status.match == "same", status.this?.imageCrc == build.imageCrc {
                finishStep()
                begin(.done("Both halves run \(build.name)"))
            } else if elapsed > 20 {
                finishStep(.warning)
                begin(.done("The halves don't report the same firmware yet (\(status.match)); check the keyboard's screens"))
            }
        case .done, .failed, .skipped, .moveCable, .linkFlash:
            break
        }
    }

    private func afterHalf() {
        guard half == 0 else { begin(.finalCheck); return }
        let status = FirmwareStatus.read(dir: dir, file: files.status)
        // the other half isn't touched before this, so what it ran at the start still holds: the connected half, just
        // restarted, may not have heard from it yet, and its status then has no crc for it (issue 54)
        if !reflash, let want = build.imageCrc, status.other?.imageCrc == want || otherAtStart?.imageCrc == want {
            log("\(otherName.capitalized) already runs \(build.name)")
            begin(.finalCheck)
        } else if let problem = linkProblem(status) {
            log("Moving the cable for \(otherName): \(problem)")
            begin(.moveCable)
        } else {
            begin(.linkFlash)
        }
    }

    /// Why the other half can't be flashed over the split link, or nil when it can: the connected half (now on this
    /// build) has to be 5.14.0 or later, the other half 5.13.0 or later, and the settings have to be stored as before,
    /// as the host can only write settings back to the connected half. The other half's own settings layout comes from
    /// its newest backup, else the connected half's.
    private func linkProblem(_ status: FirmwareStatus) -> String? {
        func atLeast(_ v: String?, _ min: String) -> Bool { v.map { $0.compare(min, options: .numeric) != .orderedAscending } ?? false }
        guard FileManager.default.fileExists(atPath: linkTool.path) else { return "no \(linkTool.path)" }
        guard atLeast(build.version, "5.14.0") else { return "\(build.version ?? "this build") is older than 5.14.0, which flashes over the link" }
        let other = otherAtStart ?? status.other
        guard atLeast(other?.version, "5.13.0") else {
            return other?.version.map { "it runs \($0), older than 5.13.0, which the link needs" } ?? "the connected half hasn't heard from it, so its firmware is unknown"
        }
        let side = other?.side ?? firstSide.map { $0 == "left" ? "right" : "left" }
        let verdict = side.flatMap { latestSettingsBackup(dir: dir, side: $0, board: nil) }.map { SettingsPlan.make(old: $0.fields, new: build.settings).verdict } ?? plan?.verdict
        guard verdict == .kept else { return "this build stores the settings differently, and only the connected half's can be written back" }
        return nil
    }

    /// The link flash failed: runs it again (the other half may be waiting in its rom bootloader; don't unplug it).
    func retryLink() {
        guard linkFailed else { return }
        begin(.linkFlash)
    }

    private func startLink() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
        p.arguments = [linkTool.path, build.uf2.path]
        p.currentDirectoryURL = linkTool.deletingLastPathComponent()
        // the board on the cable now, so another mk22 plugged in isn't the one flashed (flash-other.swift and the
        // keyboard-files.swift it stages with both read KEYBOARD_SERIAL)
        if let serial = FirmwareStatus.read(dir: dir, file: files.status).board.flatMap({ $0.isEmpty ? nil : $0 }) ?? runBoard {
            var env = ProcessInfo.processInfo.environment
            env["KEYBOARD_SERIAL"] = serial
            p.environment = env
            log("flash-other: the board on the cable is \(serial)")
        }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    self?.linkOutput = String(line)
                    self?.log("flash-other: \(line)")
                }
            }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                pipe.fileHandleForReading.readabilityHandler = nil
                guard let self else { return }
                self.linking = nil
                if proc.terminationStatus == 0 {
                    self.finishStep()
                    self.begin(.finalCheck)
                } else {
                    let why = self.linkOutput.isEmpty ? "exit \(proc.terminationStatus)" : self.linkOutput
                    if let status = FlashOtherStatus.read(dir: self.dir), status.updated >= self.linkStarted, status.needsReplug {
                        // nothing written, and a retry fails the same way until the power is cut (the firmware's issue 42)
                        self.begin(.failed("nothing was written to \(self.otherName): its rom bootloader didn't answer over the split link, and trying again doesn't help until the power is cut. Unplug the keyboard's cable and plug it back in, then Flash Keyboard and pick Skip It, which flashes only \(self.otherName)"))
                        self.log("flash-other: failed before the erase (step \(status.stepName)): replug, then Flash Keyboard")
                        self.linkFailed = false
                    } else {
                        self.begin(.failed("flashing \(self.otherName) over the split link failed (\(why)). Don't unplug the keyboard: Try Again runs it again"))
                        self.linkFailed = true
                    }
                    self.onChange()
                }
            }
        }
        do {
            try p.run()
            linking = p
            linkOutput = ""
            linkStarted = Date()
            log("Running flash-other.swift \(build.uf2.lastPathComponent)")
        } catch {
            begin(.failed("couldn't run flash-other.swift: \(error)"))
        }
    }

    /// A half flashed without a backup first (by hand, or from an old firmware): true if its settings differ from its
    /// newest backup, which then becomes what it's checked against, so Restore Settings can put them back.
    private func differsFromBackup(_ status: FirmwareStatus) -> Bool {
        guard let side = status.this?.side, let now = status.settings, let saved = latestSettingsBackup(dir: dir, side: side, board: status.board) else { return false }
        let restore = SettingsPlan.make(old: saved.fields, new: status.fields)
        let differ = restore.mismatches(backup: saved.bytes, now: now)
        guard !differ.isEmpty else { return false }
        plan = SettingsPlan(verdict: .carried, summary: "from \(saved.name)", carried: restore.carried, resets: [], blockers: [])
        backup = saved.bytes
        log("\(sideName.capitalized)'s settings differ from its last backup, \(saved.name): \(differ.joined(separator: ", "))")
        return true
    }

    /// Goes on without putting the settings back.
    func continueWithoutSettings() {
        guard phase == .verifySettings else { return }
        settingsProblem = []
        finishStep(.warning)
        log("Went on without restoring \(sideName)'s settings")
        begin(.overlay)
    }

    /// The board's drive, by its tinyuf2 serial once the run knows the board (`drive` keeps it for the copy)
    private func findDrive() -> Bool {
        let expect = runBoard.map { BootloaderDrive.expected(dir: dir, serial: $0) }
        drive = BootloaderDrive.find(expect: expect)?.url
        // what was seen, each time it changes, so a drive that isn't taken says why in the log
        let seen = (drive.map { ["\($0.lastPathComponent) (\(BootloaderDrive.usbSerial(of: $0) ?? "no serial read"), taken)"] } ?? [])
            + BootloaderDrive.others.map { "\($0.url.lastPathComponent) (\($0.serial ?? "no serial read"))" }
        let line = "bootloader drives: " + (seen.isEmpty ? "none" : seen.joined(separator: ", "))
            + (expect.map { "; this board's would be " + $0.sorted().joined(separator: " or ") } ?? "; any one")
        if line != drivesLogged {
            drivesLogged = line
            log(line)
        }
        return drive != nil
    }

    // writes the .uf2 to the drive as NEW.UF2, as uf2conv.py --deploy did, but to this board's drive alone (uf2conv
    // writes to every bootloader drive mounted). tinyuf2 restarts as soon as it has the last block, which can take the
    // drive away before the file's close and fail a write that landed (issue 38): once bytes have gone, whether it took
    // is the wait's to say, by the image the half comes back with
    private func startCopy() {
        if drive == nil, !findDrive() {
            if let help = BootloaderDrive.othersHelp(expecting: runBoard != nil) { begin(.failed(help)) }
            else { begin(.failed("no bootloader drive to copy to: double-tap the half's reset button and try again")) }
            return
        }
        guard let drive, let data = try? Data(contentsOf: build.uf2) else {
            begin(.failed("couldn't read \(build.uf2.path)"))
            return
        }
        copying = true
        let target = drive.appendingPathComponent("NEW.UF2")
        log("Copying \(build.uf2.lastPathComponent) to the bootloader drive \(drive.lastPathComponent)"
            + (BootloaderDrive.usbSerial(of: drive).map { " (\($0))" } ?? ""))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var written = 0
            var failure: String?
            if FileManager.default.createFile(atPath: target.path, contents: nil), let handle = try? FileHandle(forWritingTo: target) {
                let chunk = 64 << 10
                while written < data.count {
                    let end = min(written + chunk, data.count)
                    do { try handle.write(contentsOf: data[written..<end]) } catch { failure = "\(error.localizedDescription)"; break }
                    written = end
                }
                do { try handle.close() } catch { if failure == nil { failure = "\(error.localizedDescription)" } }
            } else {
                failure = "couldn't create \(target.path)"
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.copying = false
                if failure == nil {
                    self.log("Copied \(data.count) bytes")
                    self.begin(.waitBack)
                } else if written > 0 {
                    self.log("The copy stopped after \(written) of \(data.count) bytes (\(failure!)); waiting to see which build \(self.sideName) comes back with")
                    self.begin(.waitBack)
                } else {
                    self.begin(.failed("copying to the bootloader drive failed (\(failure!)); double-tap reset and try again"))
                }
            }
        }
    }
}
