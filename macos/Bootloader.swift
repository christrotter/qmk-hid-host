import Foundation

// The Bootloader sub-tab's logic (the firmware's bootloader.md, step 5), apart from its page (BootloaderPage.swift):
// tinyuf2 and a firmware build written to a half through the STM32's ROM DFU bootloader with dfu-util, one half at a
// time, then both halves wiped and the kept settings and files put back. The HID work (pull, wipe, push) is the host's
// (src/bootloader.rs), asked through bootloader-request.json; the build scripts are the firmware repo's tools/.
//
// A run is about one board, named by serial (bootloader.md, "Which board"): each half's USB serial once it's known,
// and the DFU serial the ROM shows, worked out from the USB serial (Dfu.serial(fromUSB:)), so a chip in DFU that isn't
// the half picked is never written. bootloader-run.json names the run's halves for the host while the run is on.

// MARK: where things are

enum Tinyuf2Repo {
    static let defaultsKey = "tinyuf2Repo"
    /// The tinyuf2 fork tools/tinyuf2-build.py builds from (default ~/git/tinyuf2)
    static var url: URL {
        get { URL(fileURLWithPath: UserDefaults.standard.string(forKey: defaultsKey) ?? NSHomeDirectory() + "/git/tinyuf2") }
        set { UserDefaults.standard.set(newValue.path, forKey: defaultsKey) }
    }
}

/// One command through a login shell (Homebrew's PATH, as Build runs build.sh), its output line by line to `line`, and
/// its exit status and whole output to `done`, both on the main thread.
@discardableResult
func runShell(_ args: [String], in cwd: URL?, line: @escaping (String) -> Void, done: @escaping (Int32, String) -> Void) -> Process? {
    let quoted = args.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-l", "-c", "export PATH=\"$HOME/.local/bin:$PATH\"; " + quoted]
    if let cwd { p.currentDirectoryURL = cwd }
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    var all = ""
    let lock = NSLock()
    pipe.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
        lock.lock(); all += text; lock.unlock()
        DispatchQueue.main.async {
            for l in text.split(separator: "\n") where !l.trimmingCharacters(in: .whitespaces).isEmpty { line(String(l)) }
        }
    }
    p.terminationHandler = { proc in
        pipe.fileHandleForReading.readabilityHandler = nil
        let rest = pipe.fileHandleForReading.readDataToEndOfFile()
        lock.lock(); all += String(data: rest, encoding: .utf8) ?? ""; let output = all; lock.unlock()
        DispatchQueue.main.async { done(proc.terminationStatus, output) }
    }
    do {
        try p.run()
        return p
    } catch {
        DispatchQueue.main.async { done(-1, "couldn't start: \(error)") }
        return nil
    }
}

/// The last line of a tool's output that is a JSON object (tinyuf2-build.py and firmware-bin.py print one with --json)
func lastJSON(_ output: String) -> [String: Any]? {
    for line in output.split(separator: "\n").reversed() where line.hasPrefix("{") {
        if let d = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] { return d }
    }
    return nil
}

// MARK: dfu-util

enum Dfu {
    static let vendorProduct = "0483:df11"
    /// The firmware's address: tinyuf2 is below it (BOARD_FLASH_APP_START)
    static let appStart = 0x0801_0000
    static let flashStart = 0x0800_0000
    /// what step 4 reads to see what's on a half: tinyuf2's whole space (its linker's limit is 31 KB)
    static let probeLength = 32768

    static var path: String? {
        ["/opt/homebrew/bin/dfu-util", "/usr/local/bin/dfu-util"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// One STM32 in its ROM DFU bootloader: its serial, and alt 0's flash layout.
    struct Device: Equatable {
        let serial: String
        let layout: String
    }

    /// The chips in ROM DFU now, from `dfu-util -l`'s alt 0 lines.
    static func parse(_ output: String) -> [Device] {
        var out: [Device] = []
        for line in output.split(separator: "\n") where line.contains("[\(vendorProduct)]") && line.contains("alt=0") {
            func field(_ name: String) -> String? {
                guard let r = line.range(of: name + "=\"") else { return nil }
                return line[r.upperBound...].split(separator: "\"", maxSplits: 1).first.map(String.init)
            }
            guard let serial = field("serial") else { continue }
            out.append(Device(serial: serial.uppercased(), layout: field("name") ?? ""))
        }
        return out
    }

    /// The serial the ROM's DFU shows for a chip, from the USB serial QMK sends (its 96-bit unique id as 24 hex digits,
    /// little-endian words): (word 0 + word 2, word 1's top half) as %08X%04X. Checked on two chips, 2026-12-22
    static func serial(fromUSB usb: String) -> String? {
        let hex = Array(usb.prefix(24))
        guard hex.count == 24 else { return nil }
        var bytes: [UInt32] = []
        for i in stride(from: 0, to: 24, by: 2) {
            guard let b = UInt32(String(hex[i..<i + 2]), radix: 16) else { return nil }
            bytes.append(b)
        }
        func word(_ n: Int) -> UInt32 { bytes[n * 4] | bytes[n * 4 + 1] << 8 | bytes[n * 4 + 2] << 16 | bytes[n * 4 + 3] << 24 }
        return String(format: "%08X%04X", word(0) &+ word(2), word(1) >> 16)
    }

    /// What step 4's read of the first 32 KB says is on the half.
    enum Contents: Equatable {
        case blank
        case tinyuf2(String)
        case unknown
    }

    static func classify(_ data: Data) -> Contents {
        if !data.isEmpty && data.allSatisfy({ $0 == 0xFF }) { return .blank }
        let marker = Data("TinyUF2 Bootloader ".utf8)
        if let r = data.range(of: marker) {
            let rest = data[r.upperBound...].prefix(80).prefix { $0 >= 0x20 && $0 < 0x7F }
            let version = String(decoding: rest, as: UTF8.self).components(separatedBy: " - ").first ?? ""
            return .tinyuf2(version)
        }
        return .unknown
    }
}

// MARK: the host's side

enum BootloaderHost {
    static let runFile = "bootloader-run.json"
    static let requestFile = "bootloader-request.json"
    static let statusFile = "bootloader-status.json"

    /// The run's halves, for the host: rewritten every few seconds while the run is on (stale after 30 s)
    static func writeRun(dir: URL, serials: [String], live: Bool) {
        let body: [String: Any] = ["serials": serials, "live_board": live]
        if let data = try? JSONSerialization.data(withJSONObject: body) { try? data.write(to: dir.appendingPathComponent(runFile), options: .atomic) }
    }

    static func endRun(dir: URL) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(runFile))
    }

    /// Sends one request; returns its id
    static func send(dir: URL, action: String, serial: String, live: Bool, extra: [String: Any] = [:]) -> Int {
        let id = Int.random(in: 1...(1 << 30))
        var body: [String: Any] = ["id": id, "action": action, "serial": serial, "live_board": live]
        body.merge(extra) { _, new in new }
        if let data = try? JSONSerialization.data(withJSONObject: body) { try? data.write(to: dir.appendingPathComponent(requestFile), options: .atomic) }
        return id
    }

    struct Answer {
        let done: Bool
        let ok: Bool
        let step: String?
        let error: String?
        let result: [String: Any]
    }

    static func answer(dir: URL, id: Int) -> Answer? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(statusFile)),
              let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any], d["id"] as? Int == id else { return nil }
        return Answer(done: d["state"] as? String == "done", ok: d["ok"] as? Bool ?? false, step: d["step"] as? String,
                      error: d["error"] as? String, result: d["result"] as? [String: Any] ?? [:])
    }

    /// The mk22 boards plugged in, from usb-devices.json: each USB half's serial and whether the host uses it.
    /// The mk22 serials the host uses (active or wanted), plugged in or not: a board in DFU is off the keyboard list
    static func hostSerials(dir: URL) -> [String] {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("usb-devices.json")),
              let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = d["entries"] as? [[String: Any]] else { return [] }
        return entries.filter { ($0["product_id"] as? String)?.lowercased() == "0xf022" }
            .flatMap { e in usedSerials(e) }
    }

    /// An entry's serials in use: the active half, the pick, and since the board id (multiple-boards.md phase 2) the
    /// pick's board and every serial seen for it, so neither half of the host's board is offered
    private static func usedSerials(_ e: [String: Any]) -> [String] {
        var v = [e["active"], e["active_board"], e["default_active"], e["default_board"], e["wanted"], e["wanted_board"]].compactMap { ($0 as? String)?.uppercased() }
        v += (e["wanted_serials"] as? [String] ?? []).map { $0.uppercased() }
        return v.filter { !$0.isEmpty }
    }

    static func keyboards(dir: URL) -> [(serial: String, inUse: Bool)] {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("usb-devices.json")),
              let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = d["entries"] as? [[String: Any]] else { return [] }
        var out: [(String, Bool)] = []
        for e in entries where (e["product_id"] as? String)?.lowercased() == "0xf022" {
            let used = usedSerials(e)
            for dev in e["devices"] as? [[String: Any]] ?? [] {
                guard let s = (dev["serial"] as? String)?.uppercased(), !s.isEmpty else { continue }
                let board = (dev["board"] as? String)?.uppercased() ?? s
                out.append((s, used.contains(s) || used.contains(board)))
            }
        }
        return out
    }
}

/// The settings to write back after a wipe: every field of the new build's schema that the pulled settings have by
/// name, with the same size and format. A wipe resets everything, so a field that moved is just written where it is now
func wipeRestoreWrites(old: [SettingsField], bytes: Data, new: [SettingsField]) -> (writes: [[String: Any]], carried: [String], reset: [String]) {
    let oldBy = Dictionary(old.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    var writes: [[String: Any]] = [], carried: [String] = [], reset: [String] = []
    for f in new where !f.isBookkeeping {
        guard let o = oldBy[f.name] else { continue }
        guard o.size == f.size, o.format == f.format, o.offset + o.size <= bytes.count else { reset.append(f.name); continue }
        writes.append(["offset": f.offset, "hex": hexString(bytes.subdata(in: o.offset..<o.offset + o.size))])
        carried.append(f.name)
    }
    return (writes, carried, reset)
}

// MARK: the walkthrough

/// One half's part of a run.
struct BootloaderHalf {
    /// its USB serial, once it's known (picked, or seen when it boots the new firmware)
    var usb: String?
    var side: String?
    /// the pull taken before its flash (bootloader-backups/...), and its settings
    var backup: String?
    var settings: (fields: [SettingsField], bytes: Data)?
    var settingsRestored = false
}

final class BootloaderRun {
    enum Phase: Equatable {
        case pick               // which half is on USB: a running one from the list, or a blank one
        case pulling            // the host keeps its settings and files
        case waitDFU            // BOOT held, reset: waiting for the ROM's DFU
        case reading            // what's on it
        case confirm            // Write, or ERASE typed
        case writing, verifying
        case pressReset         // reset, not BOOT: waiting for the half to come back on the build
        case halfDone           // another half, or on to the wipe
        case reconnect          // the split cable back in, USB in either half
        case wiping, pushing, settings
        case otherSettings      // the cable moved to the other half for its settings, or skipped
        case done
        case failed(String)
    }

    struct Step {
        enum State { case active, done, warning, failed }
        let text: String
        var state: State
    }

    let dir: URL
    let repo: URL
    let build: ArchivedBuild
    let keep: Bool
    private(set) var phase: Phase = .pick
    private(set) var steps: [Step] = []
    /// What the page asks the user now, in a sentence
    private(set) var instruction = ""
    private(set) var halves: [BootloaderHalf] = []
    private var current = 0
    /// a picked half the host uses: every request says live_board, and the ERASE confirmation names it
    private(set) var live = false
    private(set) var dfu: Dfu.Device?
    private(set) var contents: Dfu.Contents?
    /// other chips in DFU that aren't the half picked: never written
    private(set) var strangers: [String] = []
    private var tinyuf2: (bin: URL, name: String)?
    private var firmwareBin: URL?
    private var request: (id: Int, action: String, sent: Date)?
    /// a failure with the half still in DFU (the write, its check, the read): Try Again goes back to waiting for DFU
    private(set) var canRetry = false
    private var job: Process?
    private var waitingSince = Date()
    /// waiting for DFU this long with nothing: suggest the split cable out (the ROM also listens on USART1, the split link)
    private static let dfuSplitHintAfter: TimeInterval = 10
    private var splitHinted = false
    private var lastRunWrite = Date.distantPast
    private var dfuPolled = Date.distantPast
    private let log: (String) -> Void
    var onChange: () -> Void = {}
    var finished: Bool { if case .done = phase { return true }; if case .failed = phase { return true }; return false }

    init(build: ArchivedBuild, dir: URL, repo: URL, keep: Bool, log: @escaping (String) -> Void) {
        self.build = build
        self.dir = dir
        self.repo = repo
        self.keep = keep
        self.log = log
        enter(.pick)
    }

    private var keyboardDir: URL { repo.appendingPathComponent(FirmwareRepo.keyboardPath) }
    private var half: BootloaderHalf { halves.indices.contains(current) ? halves[current] : BootloaderHalf() }
    private var serials: [String] { halves.compactMap(\.usb) }

    // MARK: steps

    private func enter(_ next: Phase) {
        phase = next
        waitingSince = Date()
        switch next {
        case .pick: instruction = "Plug the half to do into USB. Pick it below: a half running firmware by its serial, or Blank Half for one with none."
        case .pulling: instruction = "Keeping this half's settings and files…"
        case .waitDFU: instruction = "Hold BOOT, press and release reset, then release BOOT. Waiting for the STM32's DFU bootloader…"
        case .reading: instruction = "Reading what's on it…"
        case .confirm: instruction = confirmText()
        case .writing: instruction = "Writing tinyuf2 and the firmware. Don't unplug the cable."
        case .verifying: instruction = "Reading both back to check them…"
        case .pressReset: instruction = "Press and release reset (not BOOT). Waiting for the half to start \(build.version.map { "v" + $0 } ?? "the build")…"
        case .halfDone: instruction = "This half is done. To do the other half too, move USB to it and press Next Half. If both are done, press Finish."
        case .reconnect: instruction = "Plug the split cable in if it's out, with USB in either half, then press Ready."
        case .wiping: instruction = "Wiping both halves' settings and files…"
        case .pushing: instruction = "Putting the kept files back…"
        case .settings: instruction = "Putting this half's settings back…"
        case .otherSettings: instruction = "Move USB to the other half to put its settings back, or press Skip to leave it on the defaults."
        case .done: instruction = "Done."
        case .failed(let why): instruction = "Stopped: \(why)"
        }
        onChange()
    }

    private func push(_ text: String) {
        if let i = steps.indices.last, steps[i].state == .active { steps[i].state = .done }
        steps.append(Step(text: text, state: .active))
        log("Bootloader: \(text)")
    }

    private func finishStep(_ state: Step.State = .done, _ note: String? = nil) {
        if let i = steps.indices.last {
            steps[i].state = state
            if let note { steps[i] = Step(text: steps[i].text + ": " + note, state: state) }
        }
    }

    private func fail(_ why: String) {
        canRetry = [.waitDFU, .reading, .writing, .verifying].contains(phase)
        finishStep(.failed)
        log("Bootloader: stopped: \(why)")
        job?.terminate()
        job = nil
        enter(.failed(why))
    }

    private func confirmText() -> String {
        var what: String
        switch contents {
        case .blank: return "The half is factory-blank. Press Write to put tinyuf2 and \(build.name) on it."
        case .tinyuf2(let v): what = "tinyuf2 \(v) and the firmware on it"
        default: what = "an unknown bootloader and whatever else is on it"
        }
        var text = "This erases \(what), and writes tinyuf2 and \(build.name)."
        if half.backup != nil { text += " Its settings and files were kept." } else if keep { text += " Nothing was kept from it." }
        if live { text += " This is the board the host is using." }
        return text + " Type ERASE and press Write."
    }

    // MARK: the user's answers

    /// The half on USB, by its serial, or nil for a blank half (nothing to keep; its serial is learned when it boots).
    func pick(serial: String?, inUse: Bool) {
        guard phase == .pick else { return }
        if let serial, let i = halves.firstIndex(where: { $0.usb == serial }) {
            current = i // the cable moved back to a half this run already has
        } else {
            halves.append(BootloaderHalf(usb: serial))
            current = halves.count - 1
        }
        if inUse { live = true }
        renewRun(force: true)
        push(serial.map { "Half \(formatSerial($0))" + (inUse ? " (the board the host is using)" : "") } ?? "A blank half")
        if keep, let serial, halves[current].backup == nil {
            enter(.pulling)
            request = (BootloaderHost.send(dir: dir, action: "pull", serial: serial, live: live), "pull", Date())
            push("Keeping its settings and files")
        } else {
            waitForDFU()
        }
    }

    /// BOOT and reset, with the split cable in or out: the ROM picked USB over the split link's USART1 in the spike,
    /// so unplugging it is only suggested when DFU doesn't come (pollDFU)
    private func waitForDFU(_ text: String = "Waiting for DFU (BOOT and reset)") {
        push(text)
        strangers = []
        splitHinted = false
        enter(.waitDFU)
    }

    func ready() {
        switch phase {
        case .reconnect:
            push("Waiting for the board on the split cable")
            waitingSince = Date()
            reconnectWaiting = true
            onChange()
        default: break
        }
    }

    private var reconnectWaiting = false

    func write(typed: String) {
        guard phase == .confirm else { return }
        if contents != .blank && typed.trimmingCharacters(in: .whitespaces) != "ERASE" { return }
        guard let dfu, let tinyuf2, let firmwareBin, let path = Dfu.path else { fail("missing the images or dfu-util"); return }
        push("Writing tinyuf2 (\(tinyuf2.name))")
        enter(.writing)
        let base = [path, "-d", Dfu.vendorProduct, "-S", dfu.serial, "-a", "0"]
        job = runShell(base + ["-s", String(format: "0x%08x:mass-erase:force", Dfu.flashStart), "-D", tinyuf2.bin.path], in: nil, line: { [weak self] in self?.log("  \($0)") }) { [weak self] status, _ in
            guard let self, self.phase == .writing else { return }
            guard status == 0 else { self.fail("dfu-util couldn't write tinyuf2 (exit \(status)); the half is still in DFU: try again"); return }
            self.push("Writing \(self.build.name)")
            self.job = runShell(base + ["-s", String(format: "0x%08x", Dfu.appStart), "-D", firmwareBin.path], in: nil, line: { [weak self] in self?.log("  \($0)") }) { [weak self] status, _ in
                guard let self, self.phase == .writing else { return }
                guard status == 0 else { self.fail("dfu-util couldn't write the firmware (exit \(status)); the half is still in DFU: try again"); return }
                self.verify()
            }
        }
    }

    private func verify() {
        guard let dfu, let tinyuf2, let firmwareBin, let path = Dfu.path else { return }
        push("Reading both back")
        enter(.verifying)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("bootloader-verify-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let images = [(tinyuf2.bin, Dfu.flashStart), (firmwareBin, Dfu.appStart)]
        var left = images
        func next() {
            guard let (image, at) = left.first else {
                try? FileManager.default.removeItem(at: tmp)
                push("Press reset to start it")
                enter(.pressReset)
                return
            }
            left.removeFirst()
            let want = (try? Data(contentsOf: image)) ?? Data()
            let out = tmp.appendingPathComponent(image.lastPathComponent + ".read")
            job = runShell([path, "-d", Dfu.vendorProduct, "-S", dfu.serial, "-a", "0", "-s", String(format: "0x%08x:%d", at, want.count), "-U", out.path], in: nil, line: { _ in }) { [weak self] status, _ in
                guard let self, self.phase == .verifying else { return }
                let got = (try? Data(contentsOf: out)) ?? Data()
                guard status == 0, got == want else {
                    self.fail("\(image.lastPathComponent) read back differently from what was written; the half is still in DFU: try again")
                    return
                }
                next()
            }
        }
        next()
    }

    /// Another half: the USB cable moved to it
    func nextHalf() {
        guard phase == .halfDone else { return }
        push("The next half")
        enter(.pick)
    }

    /// Both halves (or all wanted) are done: on to the wipe and the restore
    func finishHalves() {
        guard phase == .halfDone else { return }
        enter(.reconnect)
    }

    func skipOtherSettings() {
        guard phase == .otherSettings else { return }
        finishStep(.warning, "skipped: the other half keeps its defaults")
        complete()
    }

    func cancel() {
        fail("cancelled")
        canRetry = false
        BootloaderHost.endRun(dir: dir)
    }

    /// After a failure with the half still in DFU: back to waiting for it, with the run's halves and what was kept
    func retry() {
        guard canRetry else { return }
        canRetry = false
        dfu = nil
        contents = nil
        waitForDFU("Waiting for DFU again (BOOT and reset, if it left DFU)")
    }

    private func complete() {
        push("Done")
        finishStep()
        BootloaderHost.endRun(dir: dir)
        enter(.done)
    }

    // MARK: the timer

    func tick() {
        guard !finished else { return }
        renewRun(force: false)
        switch phase {
        case .pulling: pollRequest { [weak self] a in
            guard let self else { return }
            let backup = a.result["backup"] as? String
            self.halves[self.current].backup = backup
            self.halves[self.current].settings = backup.flatMap(self.readSettings)
            self.finishStep(.done, "\(a.result["files"] as? Int ?? 0) files, \(a.result["settings_bytes"] as? Int ?? 0) settings bytes")
            self.waitForDFU()
        }
        case .waitDFU: pollDFU()
        case .pressReset: pollBack()
        case .reconnect where reconnectWaiting: pollReconnect()
        case .wiping: pollRequest { [weak self] _ in self?.afterWipe() }
        case .pushing: pollRequest { [weak self] a in
            self?.finishStep(.done, "\(a.result["pushed"] as? Int ?? 0) files")
            self?.restoreSettings()
        }
        case .settings: pollRequest { [weak self] _ in self?.afterSettings() }
        case .otherSettings: pollOtherHalf()
        default: break
        }
    }

    private func renewRun(force: Bool) {
        guard force || Date().timeIntervalSince(lastRunWrite) >= 5, !serials.isEmpty else { return }
        lastRunWrite = Date()
        BootloaderHost.writeRun(dir: dir, serials: serials, live: live)
    }

    private func pollRequest(_ then: @escaping (BootloaderHost.Answer) -> Void) {
        guard let request else { return }
        guard let a = BootloaderHost.answer(dir: dir, id: request.id) else {
            if Date().timeIntervalSince(request.sent) > 15 { fail("the host didn't take the \(request.action) request (is it running, and new enough?)") }
            return
        }
        guard a.done else { return }
        self.request = nil
        if a.ok { then(a) } else { fail(a.error ?? "\(request.action) failed") }
    }

    private func readSettings(_ backup: String) -> (fields: [SettingsField], bytes: Data)? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(backup).appendingPathComponent("manifest.json")),
              let m = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let s = m["settings"] as? [String: Any], let bytes = hexData(s["hex"] as? String) else { return nil }
        if halves.indices.contains(current) { halves[current].side = (m["this"] as? [String: Any])?["side"] as? String }
        return ((s["fields"] as? [[String: Any]] ?? []).compactMap(SettingsField.init), bytes)
    }

    private var dfuListing = false

    private func pollDFU() {
        guard !dfuListing, Date().timeIntervalSince(dfuPolled) >= 1, let path = Dfu.path else { return }
        dfuPolled = Date()
        dfuListing = true
        runShell([path, "-l"], in: nil, line: { _ in }) { [weak self] _, output in
            guard let self else { return }
            self.dfuListing = false
            guard self.phase == .waitDFU else { return }
            let found = Dfu.parse(output)
            let expected = self.half.usb.flatMap(Dfu.serial(fromUSB:))
            let chip = expected.map { e in found.first { $0.serial == e } } ?? (found.count == 1 ? found.first : nil)
            self.strangers = found.map(\.serial).filter { $0 != chip?.serial }
            // a blank half takes the only chip in DFU: never the host's board put in DFU by mistake
            if expected == nil, let chip, !self.live,
               let used = BootloaderHost.hostSerials(dir: self.dir).first(where: { Dfu.serial(fromUSB: $0) == chip.serial }) {
                self.fail("the chip in DFU is \(formatSerial(used)), the board the host is using, not a blank half. Reset it out of DFU; to do that board, pick it by its serial")
                return
            }
            if let chip {
                self.dfu = chip
                self.finishStep(.done, "DFU serial \(chip.serial)")
                self.probe()
            } else {
                if !self.splitHinted, Date().timeIntervalSince(self.waitingSince) >= Self.dfuSplitHintAfter {
                    self.splitHinted = true
                    self.instruction = "No DFU yet. If the split cable (the USB-C between the halves) is in, unplug it: the other half's serial traffic can keep the ROM off USB. Then hold BOOT, press and release reset, and release BOOT again."
                    self.log("Bootloader: no DFU after \(Int(Self.dfuSplitHintAfter)) s; suggested the split cable out")
                }
                self.onChange() // the strangers line, the hint
            }
        }
    }

    private func probe() {
        guard let dfu, let path = Dfu.path else { return }
        push("Reading what's on it")
        enter(.reading)
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("bootloader-probe-\(UUID().uuidString).bin")
        job = runShell([path, "-d", Dfu.vendorProduct, "-S", dfu.serial, "-a", "0", "-s", String(format: "0x%08x:%d", Dfu.flashStart, Dfu.probeLength), "-U", out.path], in: nil, line: { _ in }) { [weak self] status, _ in
            guard let self, self.phase == .reading else { return }
            let data = (try? Data(contentsOf: out)) ?? Data()
            try? FileManager.default.removeItem(at: out)
            guard status == 0 else { self.fail("dfu-util couldn't read the half (exit \(status))"); return }
            self.contents = Dfu.classify(data)
            switch self.contents {
            case .blank: self.finishStep(.done, "factory-blank")
            case .tinyuf2(let v): self.finishStep(.done, "tinyuf2 \(v)")
            default: self.finishStep(.warning, "an unknown bootloader")
            }
            self.prepareImages()
        }
    }

    /// tinyuf2 built (or already current) from the fork, and the firmware's .bin cut from the build's .uf2
    private func prepareImages() {
        if tinyuf2 != nil && firmwareBin != nil { enter(.confirm); return }
        push("Building tinyuf2 from \(Tinyuf2Repo.url.path)")
        job = runShell(["python3", "tools/tinyuf2-build.py", "--json", "--repo", Tinyuf2Repo.url.path], in: keyboardDir, line: { [weak self] in self?.log("  \($0)") }) { [weak self] status, output in
            guard let self, self.phase == .reading else { return }
            guard status == 0, let j = lastJSON(output), let name = j["name"] as? String else { self.fail("tools/tinyuf2-build.py failed (exit \(status)): see the log"); return }
            let bin = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("git/keyboards/qmk_userspace/firmware-history/bootloader/\(name).bin")
            guard FileManager.default.fileExists(atPath: bin.path) else { self.fail("tinyuf2's image isn't at \(bin.path)"); return }
            self.tinyuf2 = (bin, j["describe"] as? String ?? name)
            self.finishStep(.done, j["describe"] as? String ?? name)
            self.push("Cutting \(self.build.name)'s .bin")
            self.job = runShell(["python3", "tools/firmware-bin.py", "--json", self.build.uf2.path], in: self.keyboardDir, line: { [weak self] in self?.log("  \($0)") }) { [weak self] status, output in
                guard let self, self.phase == .reading else { return }
                guard status == 0, let j = lastJSON(output), let bin = j["bin"] as? String else { self.fail("tools/firmware-bin.py failed (exit \(status)): see the log"); return }
                self.firmwareBin = URL(fileURLWithPath: bin)
                self.finishStep()
                self.push("Confirm")
                self.enter(.confirm)
            }
        }
    }

    private func pollBack() {
        // the half's USB serial: the one picked, or for a blank half the plugged-in mk22 whose DFU serial is this chip's
        let boards = BootloaderHost.keyboards(dir: dir)
        let serial = half.usb ?? boards.first { Dfu.serial(fromUSB: $0.serial) == dfu?.serial }?.serial
        guard let serial, boards.contains(where: { $0.serial == serial }) else {
            if Date().timeIntervalSince(waitingSince) > 60 { fail("the half didn't start on the build within a minute of the write: press reset, or check it in Build & Flash") }
            return
        }
        if halves[current].usb == nil {
            halves[current].usb = serial
            if boards.first(where: { $0.serial == serial })?.inUse == true { live = true }
            renewRun(force: true)
        }
        guard request == nil else {
            pollRequest { [weak self] a in
                guard let self else { return }
                let this = a.result["this"] as? [String: Any]
                let version = this?["version"] as? String
                self.halves[self.current].side = this?["side"] as? String ?? self.halves[self.current].side
                if let want = self.build.version, version != want {
                    self.fail("the half started \(version ?? "something else"), not \(want)")
                    return
                }
                self.finishStep(.done, "\(self.half.side ?? "the") half on \(version ?? "?"), USB serial \(formatSerial(serial))")
                self.dfu = nil
                self.contents = nil
                self.push("This half is done")
                self.finishStep()
                self.enter(.halfDone)
            }
            return
        }
        request = (BootloaderHost.send(dir: dir, action: "info", serial: serial, live: live), "info", Date())
    }

    private func pollReconnect() {
        let plugged = Set(BootloaderHost.keyboards(dir: dir).map(\.serial))
        guard let i = halves.firstIndex(where: { $0.usb.map(plugged.contains) ?? false }), let serial = halves[i].usb else {
            if Date().timeIntervalSince(waitingSince) > 60 { fail("none of this run's halves came back on USB") }
            return
        }
        current = i
        reconnectWaiting = false
        finishStep(.done, "USB in the \(halves[i].side ?? "") half")
        push("Wiping both halves")
        enter(.wiping)
        request = (BootloaderHost.send(dir: dir, action: "wipe", serial: serial, live: live), "wipe", Date())
    }

    private func afterWipe() {
        finishStep()
        // the files are the same on both halves (the keyboard copies them across), so the newest pull has them all
        guard keep, let backup = halves.compactMap(\.backup).sorted().last, let serial = half.usb else {
            if keep { finishStep(.warning, "nothing was kept, so the board starts from the defaults") }
            complete()
            return
        }
        push("Putting the files back")
        enter(.pushing)
        request = (BootloaderHost.send(dir: dir, action: "push-files", serial: serial, live: live, extra: ["backup": backup]), "push-files", Date())
    }

    private func restoreSettings() {
        guard let serial = half.usb else { complete(); return }
        guard let kept = half.settings, let schema = build.settings else {
            push("This half's settings")
            finishStep(.warning, half.settings == nil ? "none were kept from it" : "the build has no settings schema")
            afterSettings(skip: true)
            return
        }
        let plan = wipeRestoreWrites(old: kept.fields, bytes: kept.bytes, new: schema)
        push("Putting the \(half.side ?? "") half's settings back (\(plan.carried.count) fields" + (plan.reset.isEmpty ? ")" : "; \(plan.reset.joined(separator: ", ")) to defaults)"))
        enter(.settings)
        request = (BootloaderHost.send(dir: dir, action: "write-settings", serial: serial, live: live, extra: ["writes": plan.writes, "then_reboot": true]), "write-settings", Date())
    }

    private func afterSettings(skip: Bool = false) {
        if !skip { finishStep() }
        halves[current].settingsRestored = true
        if halves.contains(where: { $0.usb != nil && $0.settings != nil && !$0.settingsRestored }) {
            push("The other half's settings")
            enter(.otherSettings)
        } else {
            complete()
        }
    }

    private func pollOtherHalf() {
        let plugged = Set(BootloaderHost.keyboards(dir: dir).map(\.serial))
        guard let i = halves.firstIndex(where: { !$0.settingsRestored && $0.settings != nil && ($0.usb.map(plugged.contains) ?? false) }) else { return }
        current = i
        finishStep()
        restoreSettings()
    }
}
