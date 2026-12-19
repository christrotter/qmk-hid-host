import Foundation

// MARK: - Config

/// Mirrors src/config.rs, so a bad edit is caught before the host tries to load it.
private struct HostConfig: Decodable {
    struct Device: Decodable {
        let name: String?
        let productId: String
        let usage: UInt16?
        let usagePage: UInt16?
    }
    let devices: [Device]
    let layouts: [String]
    let apiEndpoint: String?
    let reconnectDelay: UInt64?
}

/// Returns a description of the problem, or nil if the host should accept the text.
func configProblem(_ text: String) -> String? {
    do {
        let data = Data(text.utf8)
        let config = try JSONDecoder().decode(HostConfig.self, from: data)
        let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if raw?["apiEndpoint"] is NSNull || config.apiEndpoint?.isEmpty == true { return "apiEndpoint must not be empty." }
        for (index, device) in config.devices.enumerated() where
            device.productId.range(of: "^(0x)?[0-9a-fA-F]{1,4}$", options: .regularExpression) == nil {
            return "devices[\(index)].productId must be hex, like \"0xf022\"."
        }
        return nil
    } catch let DecodingError.keyNotFound(key, context) {
        return "\(path(context.codingPath + [key])) is missing."
    } catch let DecodingError.typeMismatch(_, context) {
        return "\(path(context.codingPath)): \(context.debugDescription)"
    } catch let DecodingError.valueNotFound(_, context) {
        return "\(path(context.codingPath)): \(context.debugDescription)"
    } catch let DecodingError.dataCorrupted(context) {
        let detail = (context.underlyingError as NSError?)?.userInfo[NSDebugDescriptionErrorKey] as? String
        return "\(path(context.codingPath)): \(detail ?? context.debugDescription)"
    } catch {
        return error.localizedDescription
    }
}

private func path(_ keys: [CodingKey]) -> String {
    if keys.isEmpty { return "Config" }
    return keys.reduce("") { result, key in
        if let index = key.intValue { return "\(result)[\(index)]" }
        return result.isEmpty ? key.stringValue : "\(result).\(key.stringValue)"
    }
}

// MARK: - Log

/// The host's log lines carry ANSI color codes.
func stripColors(_ line: String) -> String {
    line.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
}

/// Keeps recent lines for the log window and appends them to a file. Main thread only.
/// A log file in ~/Library/Logs, as every log type keeps them (CLAUDE.md, "Diagnostic output"): past `maxFileSize` it
/// moves to `<name>.1.log`, each older one up one, and the oldest (`.9`) goes: 10 files and ~50 MB at most.
final class LogStore {
    static let maxLines = 5000
    static let maxFileSize: UInt64 = 5_000_000
    static let keep = 10 // files in all, this one and .1 to .9

    /// The Build & Flash tab's log: every line of its log pane, the builds' and the flash runs' (uf2conv,
    /// flash-other.swift), with UTC times as the host's log
    static let flash = LogStore(path: NSHomeDirectory() + "/Library/Logs/qmk-hid-host-flash.log")
    private(set) var lines: [String] = []
    private let url: URL
    private var handle: FileHandle?

    init(path: String) {
        url = URL(fileURLWithPath: path)
        open()
    }

    func append(_ raw: String) {
        let line = stripColors(raw)
        lines.append(line)
        if lines.count > Self.maxLines { lines.removeFirst(lines.count - Self.maxLines) }
        if let size = try? handle?.offset(), size > Self.maxFileSize { rotate() }
        try? handle?.write(contentsOf: Data((line + "\n").utf8))
    }

    private func open() {
        let files = FileManager.default
        try? files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !files.fileExists(atPath: url.path) { files.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    var file: URL { url }

    /// Empties the file, for Settings' clean-up: it's open for writing, so it's truncated, not removed. The lines kept
    /// in memory (Settings' Host rows, this run's) stay.
    func emptyFile() {
        try? handle?.truncate(atOffset: 0)
        _ = try? handle?.seekToEnd()
    }

    /// The n-th older file: qmk-hid-host.1.log for 1
    func older(_ n: Int) -> URL {
        url.deletingPathExtension().appendingPathExtension("\(n)").appendingPathExtension(url.pathExtension)
    }

    private func rotate() {
        try? handle?.close()
        let files = FileManager.default
        try? files.removeItem(at: older(Self.keep - 1))
        for n in stride(from: Self.keep - 2, through: 1, by: -1) where files.fileExists(atPath: older(n).path) {
            try? files.moveItem(at: older(n), to: older(n + 1))
        }
        try? files.moveItem(at: url, to: older(1))
        open()
    }
}

// MARK: - Host process

/// Runs the host as a child process and restarts it if it exits. Main thread only.
final class Supervisor {
    enum State: Equatable {
        case stopped, running(pid: Int32), stopping, waiting(seconds: Int)
    }

    private(set) var state: State = .stopped { didSet { onChange?() } }
    /// Names from the host's "<name>: connected" log lines, in connect order. A list, as names can repeat.
    private(set) var connectedDevices: [String] = [] { didSet { onChange?() } }
    /// Devices that connected since the host started and have disconnected since, for the icon's slash.
    private(set) var missingDevices: [String] = [] { didSet { onChange?() } }
    var onChange: (() -> Void)?
    private let host: String, config: String, log: LogStore
    private var process: Process?
    private(set) var startedAt = Date()
    private var backoff = 1
    private var startWhenStopped = false
    private var generation = 0

    init(host: String, config: String, log: LogStore) {
        self.host = host
        self.config = config
        self.log = log
    }

    func start() {
        generation += 1
        guard process == nil else { startWhenStopped = true; return }
        // Without a config the host would write a default one for the wrong keyboard.
        guard FileManager.default.fileExists(atPath: config) else {
            log.append("[tray] not starting: no config at \(config)")
            state = .stopped
            return
        }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: host)
        child.arguments = ["--config", config]
        // the meeting helper is in this bundle, which isn't next to the host (src/providers/meeting.rs)
        var environment = ProcessInfo.processInfo.environment
        if let helper = Bundle.main.url(forAuxiliaryExecutable: "qmk-meeting") {
            environment["QMK_MEETING_HELPER"] = helper.path
        }
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        child.standardOutput = pipe
        child.standardError = pipe
        var pending = Data()
        pipe.fileHandleForReading.readabilityHandler = { [log, weak self, weak child] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                if pending.isEmpty { return }
                pending.append(10)
            }
            pending.append(data)
            while let end = pending.firstIndex(of: 10) {
                let line = String(decoding: pending[pending.startIndex..<end], as: UTF8.self)
                pending = Data(pending[(end + 1)...])
                DispatchQueue.main.async { [weak self] in
                    log.append(line)
                    // Skip lines from a previous host that arrive after a restart.
                    if let self, let child, self.process === child { self.trackDevice(line) }
                }
            }
        }
        child.terminationHandler = { [weak self] child in
            DispatchQueue.main.async { self?.exited(child) }
        }
        connectedDevices = []
        missingDevices = []
        do {
            try child.run()
            process = child
            startedAt = Date()
            log.append("[tray] started host, pid \(child.processIdentifier)")
            state = .running(pid: child.processIdentifier)
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            log.append("[tray] could not start host: \(error.localizedDescription)")
            retryLater()
        }
    }

    func stop() {
        generation += 1
        startWhenStopped = false
        guard let child = process else { state = .stopped; return }
        state = .stopping
        child.terminate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            if self?.process === child { kill(child.processIdentifier, SIGKILL) }
        }
    }

    func restart() {
        backoff = 1
        stop()
        start()
    }

    /// For app exit: blocks until the child is gone, because the main queue won't run again.
    func stopAndWait() {
        guard let pid = process?.processIdentifier else { return }
        process?.terminate()
        for _ in 0..<40 where !hasExited(pid) { usleep(50_000) }
        if !hasExited(pid) { kill(pid, SIGKILL) }
    }

    private func hasExited(_ pid: Int32) -> Bool {
        var info = siginfo_t()
        // WNOWAIT leaves the exit status for Process to collect.
        return waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) != 0 || info.si_pid == pid
    }

    private func exited(_ child: Process) {
        guard process === child else { return }
        process = nil
        connectedDevices = []
        missingDevices = []
        let reason = child.terminationReason == .uncaughtSignal ? "signal" : "status"
        log.append("[tray] host exited, \(reason) \(child.terminationStatus)")
        if state == .stopping {
            state = .stopped
            if startWhenStopped {
                startWhenStopped = false
                start()
            }
        } else {
            if Date().timeIntervalSince(startedAt) > 60 { backoff = 1 }
            retryLater()
        }
    }

    /// Matches src/keyboard.rs: `tracing::info!("{}: connected", name)` and `warn!("{}: disconnected", name)`.
    private func trackDevice(_ line: String) {
        let line = stripColors(line)
        guard let range = line.range(of: "qmk_hid_host::keyboard: ") else { return }
        let message = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
        if message.hasSuffix(": connected") {
            let name = String(message.dropLast(": connected".count))
            connectedDevices.append(name)
            if let index = missingDevices.firstIndex(of: name) { missingDevices.remove(at: index) }
        } else if message.hasSuffix(": disconnected") {
            let name = String(message.dropLast(": disconnected".count))
            if let index = connectedDevices.firstIndex(of: name) {
                connectedDevices.remove(at: index)
                missingDevices.append(name)
            }
        }
    }

    private func retryLater() {
        let delay = backoff
        backoff = min(backoff * 2, 30)
        generation += 1
        let expected = generation
        log.append("[tray] restarting host in \(delay)s")
        state = .waiting(seconds: delay)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self] in
            guard let self, self.generation == expected else { return }
            self.start()
        }
    }
}
