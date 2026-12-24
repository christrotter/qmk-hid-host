import Foundation
import IOKit

// Build & Flash's Pedals side, the logic (the firmware's multiple-boards.md, phase 4), apart from its page
// (PedalsFlashPage.swift) so it can be tried without a window: the pedals' archive (a left and a right .uf2 per build),
// the host's pedals-status.json, the checks, and the walkthrough. Each foot is flashed over its own USB port by the
// RP2040's rom bootloader (the RPI-RP2 drive), so the cable moves once: there's no flash over the split link.

/// One build in the pedals' archive (their build.sh): each foot has its own image, since each writes its own handedness.
struct PedalsBuild {
    static let family: UInt32 = 0xE48B_FF56 // the rp2040's
    static let flashStart: UInt32 = 0x1000_0000
    /// The first version whose feet report their image's checksum
    static let reportsCrc = "1.8.0"

    let name: String // 20261224-103559_v1.8.0_e5c0f6f77f+dirty[_label]
    let knownGood: Bool
    let left: URL, right: URL

    func uf2(_ side: String) -> URL { side == "left" ? left : right }
    private var parts: [Substring] { name.split(separator: "_") }
    var version: String? { parts.first { $0.hasPrefix("v") }.map { String($0.dropFirst()) } }
    var git: String? { parts.count > 2 ? String(parts[2]) : nil }
    var built: Date? {
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        return parts.first.flatMap { stamp.date(from: String($0)) }
    }
    var feetReportCrc: Bool { version.map { $0.compare(Self.reportsCrc, options: .numeric) != .orderedAscending } ?? false }

    static func directory(repo: URL) -> URL? { FirmwareHistory.directory(repo: repo)?.appendingPathComponent("arcpedals_mk2") }

    /// Every pair, newest first, known-good ones too; a build with only one foot's file isn't one.
    static func load(_ dir: URL) -> [PedalsBuild] {
        func list(_ folder: URL, _ good: Bool) -> [PedalsBuild] {
            let names = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            return names.filter { $0.hasSuffix("_left.uf2") }.compactMap { file in
                let name = String(file.dropLast("_left.uf2".count))
                guard names.contains(name + "_right.uf2") else { return nil }
                return PedalsBuild(name: name, knownGood: good, left: folder.appendingPathComponent(file),
                                   right: folder.appendingPathComponent(name + "_right.uf2"))
            }
        }
        return (list(dir, false) + list(dir.appendingPathComponent("known-good"), true)).sorted { $0.name > $1.name }
    }

    /// Why a foot's .uf2 can't be flashed, or nil.
    func problem(_ side: String) -> String? {
        do {
            let image = try UF2.read(uf2(side))
            if image.base != Self.flashStart { return String(format: "the %@ foot's .uf2 starts at 0x%08x, not 0x%08x", side, image.base, Self.flashStart) }
            if image.families != [Self.family] { return "the \(side) foot's .uf2 isn't for the RP2040" }
            return nil
        } catch {
            return "can't read the \(side) foot's .uf2: \(error)"
        }
    }

    // a foot reports its image's length and crc; a .uf2 pads the image to its 256-byte blocks, so the crc is taken over
    // the length the foot gives. kept by file and length: the archive's files never change
    private static var crcs: [String: UInt32] = [:]
    private func crc(_ side: String, length: Int) -> UInt32? {
        let key = "\(uf2(side).path)@\(length)"
        if let known = Self.crcs[key] { return known }
        guard let data = try? UF2.read(uf2(side)).data, length <= data.count, data.count - length < 256 else { return nil }
        let value = crc32(data.prefix(length))
        Self.crcs[key] = value
        return value
    }

    /// Whether a foot runs this build's image for its side: nil when the foot doesn't report a checksum.
    func runs(on foot: HalfStatus?) -> Bool? {
        guard let foot, let side = foot.side, let length = foot.imageLength, let want = foot.imageCrc else { return nil }
        return crc(side, length: length) == want
    }
}

/// The host's pedals-status.json (its pedals.rs): every set of pedals plugged in.
struct PedalsStatus {
    struct Set {
        let serial: String, board: String
        let active: Bool        // the one the host uses
        let opened: Double      // ms since the epoch: when the host's link to this foot was opened
        let canBoot: Bool       // it takes the bootloader request (pedals 1.8.0)
        let this: HalfStatus?   // the foot on the cable
        let other: HalfStatus?  // nil until the feet have met, and before 1.8.0
    }
    static let file = "pedals-status.json"
    static let requestFile = "pedals-request.json"
    let sets: [Set]
    let request: [String: Any]?

    static func read(dir: URL) -> PedalsStatus {
        let d = (try? Data(contentsOf: dir.appendingPathComponent(file))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        func half(_ v: Any?) -> HalfStatus? { HalfStatus(v).flatMap { $0.known ? $0 : nil } }
        return PedalsStatus(sets: (d?["sets"] as? [[String: Any]] ?? []).map {
            Set(serial: $0["serial"] as? String ?? "", board: $0["board"] as? String ?? "", active: $0["state"] as? String == "active",
                opened: ($0["opened"] as? NSNumber)?.doubleValue ?? 0, canBoot: $0["can_boot"] as? Bool ?? false,
                this: half($0["this"]), other: half($0["other"]))
        }, request: d?["request"] as? [String: Any])
    }

    func set(_ serial: String?) -> Set? { serial.flatMap { s in sets.first { $0.serial.caseInsensitiveCompare(s) == .orderedSame } } }

    /// Asks the host to put the foot on the cable in its bootloader; the answer is in `request`, under the id returned.
    static func askBootloader(dir: URL, serial: String, side: String) -> String {
        let id = UUID().uuidString
        let body: [String: Any] = ["id": id, "action": "bootloader", "serial": serial, "side": side,
                                   "sent": Int(Date().timeIntervalSince1970 * 1000)]
        if let data = try? JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted]) {
            try? data.write(to: dir.appendingPathComponent(requestFile), options: .atomic)
        }
        return id
    }
}

/// Which USB port a device is on (IOKit's locationID). The RP2040's bootloader is in its rom, so its drive can't be told
/// apart by a serial of the foot's as tinyuf2's can; but a foot that resets into it stays on the port it was on.
enum UsbPort {
    static func of(serial: String) -> UInt32? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let device = IOIteratorNext(iterator), device != 0 {
            defer { IOObjectRelease(device) }
            func property(_ key: String) -> Any? { IORegistryEntryCreateCFProperty(device, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }
            if (property("USB Serial Number") as? String)?.caseInsensitiveCompare(serial) == .orderedSame {
                return (property("locationID") as? NSNumber)?.uint32Value
            }
        }
        return nil
    }
}

/// Flashing the pedals: the foot on the cable (into its bootloader over HID from 1.8.0, by hand before, copy its .uf2,
/// wait for it to come back running it), then the other foot once the cable is moved. A foot already on the build is
/// skipped unless `reflash`. Driven by `tick()`, from a timer.
final class PedalsRun {
    enum Phase: Equatable { case enter, waitDrive, copy, waitBack, moveCable, finalCheck, done(String), failed(String), skipped }

    let build: PedalsBuild
    let dir: URL
    let reflash: Bool
    private(set) var phase: Phase = .enter
    private(set) var steps: [FlashRun.Step] = []
    private(set) var instructions = ""
    var onChange: () -> Void = {}

    private var serial: String?     // the foot being flashed; nil for one found in its bootloader, until it's back
    private var side: String
    private var board: String?
    private var port: UInt32?       // the usb port it's on
    private let present: Set<String> // the serials plugged in when the run started, upper case
    private let onlySet: Bool       // no other pedals were, so the one new drive can only be this foot's
    private let foreign: Set<URL>   // RP2040 drives already mounted at the start: not this run's, unless on its port
    private var second = false      // on the second foot
    private var waitingFor: String?
    private var since = Date()
    private var copiedAt = 0.0      // ms since the epoch
    private var drive: URL?
    private var copying = false
    private let log: (String) -> Void
    // the hardware, replaceable to try a run without it
    private let drives: () -> [BootloaderDrive.Drive]
    private let portOf: (String) -> UInt32?

    /// The set on the cable; or `drive`, a foot already in its bootloader, whose side the person says.
    init(build: PedalsBuild, dir: URL, set: PedalsStatus.Set?, side: String, drive: URL? = nil, reflash: Bool = false,
         drives: @escaping () -> [BootloaderDrive.Drive] = { BootloaderDrive.mounted(rp2040: true) },
         portOf: @escaping (String) -> UInt32? = UsbPort.of(serial:), log: @escaping (String) -> Void) {
        self.build = build
        self.dir = dir
        self.reflash = reflash
        self.side = side
        self.drives = drives
        self.portOf = portOf
        self.log = log
        let status = PedalsStatus.read(dir: dir)
        present = Set(status.sets.map { $0.serial.uppercased() })
        onlySet = status.sets.count <= 1
        foreign = Set(drives().map(\.url)).subtracting([drive].compactMap { $0 })
        serial = set?.serial
        board = set?.board
        if let drive {
            self.drive = drive
            begin(.copy)
        } else {
            startFoot(set)
        }
    }

    var finished: Bool {
        switch phase {
        case .done, .failed, .skipped: return true
        default: return false
        }
    }
    /// While unplugging the foot would leave it half-written.
    var danger: String? { phase == .copy || phase == .waitBack ? "writing the firmware to the \(side) foot" : nil }
    var canSkip: Bool { phase == .moveCable }
    private var otherSide: String { side == "left" ? "right" : "left" }

    private func push(_ text: String) {
        finishStep(ifActive: true)
        steps.append(FlashRun.Step(text: text, state: .active))
    }

    private func finishStep(_ state: FlashRun.Step.State = .done, ifActive: Bool = false) {
        guard let last = steps.indices.last, !ifActive || steps[last].state == .active else { return }
        steps[last].state = state
    }

    private static let byHand = "double-press its boot button, or hold its left pedal while plugging it in"

    private func begin(_ next: Phase) {
        phase = next
        since = Date()
        instructions = ""
        switch next {
        case .enter: push("Put the \(side) foot in its bootloader")
        case .waitDrive: instructions = "Put the \(side) foot in its bootloader: \(Self.byHand)."
        case .copy: push("Copy \(build.uf2(side).lastPathComponent) to the \(side) foot")
        case .waitBack: push("Wait for the \(side) foot to come back running this build")
        case .moveCable:
            push("Move the cable to the \(otherSide) foot")
            instructions = "Unplug the cable from the \(side) foot and plug it into the \(otherSide) foot."
        case .finalCheck: push("Both feet report this build")
        case .done(let text): log(text)
        case .failed(let text):
            finishStep(.failed)
            instructions = text
            log("Pedals flash stopped: " + text)
        case .skipped: break
        }
        onChange()
    }

    private func startFoot(_ set: PedalsStatus.Set?) {
        if !reflash, build.runs(on: set?.this) == true {
            steps.append(FlashRun.Step(text: "The \(side) foot already runs this build", state: .done))
            log("The \(side) foot already runs \(build.name)")
            footDone()
            return
        }
        drive = nil
        port = serial.flatMap(portOf)
        log("The \(side) foot: \(serial ?? "?"), usb port \(port.map { String(format: "0x%08x", $0) } ?? "unknown")")
        begin(.enter)
        if let serial, set?.canBoot == true {
            waitingFor = PedalsStatus.askBootloader(dir: dir, serial: serial, side: side)
        } else {
            log("Its firmware takes no bootloader request (older than \(PedalsBuild.reportsCrc)): by hand")
            begin(.waitDrive)
        }
    }

    private func footDone() {
        let other = PedalsStatus.read(dir: dir).set(serial)?.other
        if second || (!reflash && build.runs(on: other) == true) {
            begin(.finalCheck)
        } else {
            begin(.moveCable)
        }
    }

    /// The person chose not to flash the other foot now.
    func skipOtherFoot() {
        guard canSkip else { return }
        finishStep(.warning)
        steps.append(FlashRun.Step(text: "The \(otherSide) foot skipped: until it runs this build too, the feet may not talk to each other", state: .warning))
        phase = .skipped
        instructions = ""
        log("Skipped the \(otherSide) foot")
        onChange()
    }

    func cancel() {
        guard !finished, danger == nil else { return }
        begin(.failed("cancelled; a foot in its bootloader stays there until a build is copied to it, or it's unplugged and plugged back in"))
    }

    // the foot's own drive: the one on its port. A foot replugged while holding its pedal may be on another, so with no
    // other pedals about, the one RP2040 drive that wasn't there before is taken once the foot itself has gone
    private func findDrive(_ status: PedalsStatus) -> Bool {
        let all = drives()
        if let port, let d = all.first(where: { $0.port == port }) {
            drive = d.url
        } else if onlySet, status.set(serial) == nil, case let new = all.filter({ !foreign.contains($0.url) }), new.count == 1 {
            drive = new[0].url
        } else {
            drive = nil
            if phase == .waitDrive, let d = all.first {
                show("\(d.url.lastPathComponent) is mounted, but it isn't on the \(side) foot's USB port, so it's left alone. Put the \(side) foot in its bootloader: \(Self.byHand).")
            }
        }
        return drive != nil
    }

    private func show(_ text: String) {
        guard instructions != text else { return }
        instructions = text
        onChange()
    }

    func tick() {
        let status = PedalsStatus.read(dir: dir)
        let elapsed = Date().timeIntervalSince(since)
        switch phase {
        case .enter:
            if findDrive(status) { begin(.copy); return }
            if let id = waitingFor, let r = status.request, r["id"] as? String == id {
                waitingFor = nil
                if r["ok"] as? Bool != true {
                    log("The bootloader request failed: \(r["error"] as? String ?? "?")")
                    begin(.waitDrive)
                }
            } else if elapsed > 10 {
                begin(.waitDrive)
            }
        case .waitDrive:
            if findDrive(status) { begin(.copy) }
            else if BootloaderDrive.denied != nil { show(BootloaderDrive.deniedHelp) }
        case .copy:
            if !copying { copy() }
        case .waitBack:
            waitBack(status, elapsed)
        case .moveCable:
            // the other foot: known to be this set's, or one that wasn't plugged in when the run started (the feet of a
            // set that hasn't met this version yet don't know each other)
            if let s = status.sets.first(where: { s in
                s.this?.side == otherSide && s.serial.caseInsensitiveCompare(serial ?? "") != .orderedSame
                    && (s.board.caseInsensitiveCompare(board ?? "") == .orderedSame || !present.contains(s.serial.uppercased()))
            }) {
                second = true
                side = otherSide
                serial = s.serial
                startFoot(s)
            } else if elapsed > 3, let s = status.set(serial), s.this != nil {
                show("That's the \(side) foot, done already: unplug the cable from it and plug it into the \(otherSide) foot.")
            }
        case .finalCheck:
            let set = status.set(serial)
            if build.runs(on: set?.this) == true, build.runs(on: set?.other) == true {
                finishStep()
                begin(.done("Both feet run \(build.name)"))
            } else if !build.feetReportCrc {
                finishStep(.warning)
                begin(.done("Both feet flashed with \(build.name); it's older than \(PedalsBuild.reportsCrc), so they can't confirm it by checksum"))
            } else if elapsed > 20 {
                finishStep(.warning)
                begin(.done("Both feet flashed, but the \(side) foot hasn't heard the \(otherSide) one report this build: check the cable between them"))
            }
        case .done, .failed, .skipped: break
        }
    }

    private func waitBack(_ status: PedalsStatus, _ elapsed: TimeInterval) {
        // only a link the host opened after the copy started: the status from before the foot went is still there at first
        let back = status.sets.first {
            $0.opened > copiedAt && (serial == nil ? !present.contains($0.serial.uppercased()) || onlySet : $0.serial.caseInsensitiveCompare(serial!) == .orderedSame)
        }
        guard let back, let this = back.this else {
            if elapsed > 60 { begin(.failed("the \(side) foot didn't come back within 60 s: \(Self.byHand), and flash it again. Its bootloader can't be overwritten")) }
            return
        }
        guard this.side == side else {
            begin(.failed("the foot came back as the \(this.side ?? "?"), not the \(side): it was given the wrong foot's firmware. Flash it again"))
            return
        }
        if build.feetReportCrc, this.imageCrc == nil, this.version == build.version {
            if elapsed > 60 { begin(.failed("the \(side) foot is back but never reported its checksum")) }
            return // still checksumming itself
        }
        let runs = build.runs(on: this) ?? (this.version == build.version)
        guard runs else {
            begin(.failed("the \(side) foot came back running \(this.version ?? "?"), not this build: the copy didn't take. Flash it again"))
            return
        }
        serial = back.serial
        board = back.board
        finishStep()
        log("The \(side) foot runs \(build.name)")
        footDone()
    }

    // the rom bootloader restarts the foot as soon as it has the last block, which can take the drive away before the
    // file's close and fail a write that landed, as tinyuf2 does (issue 38): once bytes have gone, whether it took is for
    // the wait to say
    private func copy() {
        guard let drive, let data = try? Data(contentsOf: build.uf2(side)) else {
            begin(.failed("couldn't read \(build.uf2(side).path)"))
            return
        }
        copying = true
        copiedAt = Date().timeIntervalSince1970 * 1000
        log("Copying \(build.uf2(side).lastPathComponent) to \(drive.lastPathComponent) (usb port "
            + (BootloaderDrive.usbPort(of: drive).map { String(format: "0x%08x", $0) } ?? "not read") + ", serial \(BootloaderDrive.usbSerial(of: drive) ?? "not read"))")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let target = drive.appendingPathComponent("NEW.UF2")
            var written = 0
            var failure: String?
            if FileManager.default.createFile(atPath: target.path, contents: nil), let handle = try? FileHandle(forWritingTo: target) {
                do {
                    while written < data.count {
                        let end = min(written + 64 << 10, data.count)
                        try handle.write(contentsOf: data[written..<end])
                        written = end
                    }
                    try handle.close()
                } catch { failure = error.localizedDescription }
            } else {
                failure = "couldn't create \(target.path)"
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.copying = false
                if let failure, written == 0 {
                    self.begin(.failed("copying to the bootloader drive failed (\(failure)): \(Self.byHand), and flash it again"))
                    return
                }
                self.log(failure.map { "The copy ended after \(written) of \(data.count) bytes (\($0)); waiting to see what the foot runs" } ?? "Copied \(written) bytes")
                self.begin(.waitBack)
            }
        }
    }
}

/// The checks before the pedals are flashed: a fail blocks it, a warning has to be acknowledged.
func pedalsPreflight(build: PedalsBuild, set: PedalsStatus.Set?, history: [PedalsBuild], hostRunning: Bool) -> [PreflightItem] {
    var items: [PreflightItem] = []
    func add(_ name: String, _ result: PreflightItem.Result, _ message: String) { items.append(PreflightItem(name: name, result: result, message: message)) }
    let problems = ["left", "right"].compactMap(build.problem)
    add("Images", problems.isEmpty ? .pass : .fail, problems.isEmpty ? "a left and a right .uf2, for the RP2040" : problems.joined(separator: "; "))
    add("Host", hostRunning ? .pass : .fail, hostRunning ? "running" : "the host isn't running: start it at the top of the Settings tab")
    if !BootloaderDrive.accessSeen {
        add("Drive access", .warn, "the first flash on this Mac: macOS will ask to let QMK HID Host use a removable volume. Click Allow, or the copy can't start")
    }
    guard let set, let this = set.this, let side = this.side else {
        add("Pedals", .fail, set == nil ? "no pedals are plugged in" : "the pedals haven't said which foot is on the cable (firmware older than 1.2.0 can't): put a foot in its bootloader by hand and pick which it is")
        return items
    }
    add("Pedals", .pass, "the \(side) foot is on the cable, running \(this.version ?? "?")"
        + (set.other.map { "; the \($0.side ?? "other") foot runs \($0.version ?? "?")" } ?? "; the other foot isn't known to it"))
    if let other = set.other, other.side == side {
        add("Feet", .warn, "both feet say they're the \(side): one has the wrong foot's firmware. Flashing goes by what each foot says, so put the wrong one in its bootloader by hand and pick its real side")
    }
    if !set.canBoot { add("Bootloader", .warn, "this firmware is older than 1.8.0: you'll put each foot in its bootloader by hand") }
    for foot in [this, set.other].compactMap({ $0 }) where foot.imageCrc != nil {
        if let b = history.first(where: { $0.runs(on: foot) == true }) {
            add("Running: \(foot.side ?? "?")", .pass, "runs \(b.name), so there's a way back to it")
        } else {
            add("Running: \(foot.side ?? "?")", .warn, "runs firmware that isn't in the archive: once it's replaced there's no going back to it")
        }
    }
    return items
}
