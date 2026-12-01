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
    let chromeTabMappings: [String: String]?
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

/// Keeps recent lines for the log window and appends them to a file. Main thread only.
final class LogStore {
    static let maxLines = 5000
    static let maxFileSize: UInt64 = 5_000_000
    private(set) var lines: [String] = []
    var onAppend: ((String) -> Void)?
    private let url: URL
    private var handle: FileHandle?

    init(path: String) {
        url = URL(fileURLWithPath: path)
        open()
    }

    func append(_ raw: String) {
        let line = raw.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        lines.append(line)
        if lines.count > Self.maxLines { lines.removeFirst(lines.count - Self.maxLines) }
        if let size = try? handle?.offset(), size > Self.maxFileSize { rotate() }
        try? handle?.write(contentsOf: Data((line + "\n").utf8))
        onAppend?(line)
    }

    private func open() {
        let files = FileManager.default
        try? files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !files.fileExists(atPath: url.path) { files.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    private func rotate() {
        try? handle?.close()
        let old = URL(fileURLWithPath: url.path + ".1")
        try? FileManager.default.removeItem(at: old)
        try? FileManager.default.moveItem(at: url, to: old)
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
    var onChange: (() -> Void)?
    private let host: String, config: String, log: LogStore
    private var process: Process?
    private var startedAt = Date()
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
        child.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        child.standardOutput = pipe
        child.standardError = pipe
        var pending = Data()
        pipe.fileHandleForReading.readabilityHandler = { [log] handle in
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
                DispatchQueue.main.async { log.append(line) }
            }
        }
        child.terminationHandler = { [weak self] child in
            DispatchQueue.main.async { self?.exited(child) }
        }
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
