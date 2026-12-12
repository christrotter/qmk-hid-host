import AppKit

/// The Host tab: what `./pipeline.sh status` shows, as a page. The host process this app runs (running, its pid and
/// uptime, or why not) with Start / Restart / Stop, the build installed and the one before it (install.sh's stamps next
/// to the host), the keyboards this run, the last profile the keyboard acked, WLED's state, the keyboard backup, and
/// this run's errors and warnings. It refreshes every 2 s while it's showing, and when the host's state changes.
final class HostPage: NSObject, TabPage {
    private(set) lazy var view: NSView = build()
    let undoManager = UndoManager()
    /// Opens the Logs tab; set by the main window's owner.
    var showLogs: () -> Void = {}

    private let supervisor: Supervisor, log: LogStore, sync: SyncMonitor
    private let stamp: URL, dir: URL, configURL: URL
    private var timer: Timer?
    private var wledInFlight = false
    private var wledLine = "checking…", wledColour: NSColor?

    private let hostValue = HostPage.value(), installedValue = HostPage.value(), previousValue = HostPage.value()
    private let devicesValue = HostPage.value(), profileValue = HostPage.value(), wledValue = HostPage.value()
    private let backupValue = HostPage.value(), logValue = HostPage.value(), lastErrorValue = HostPage.value()
    private let swatch = Swatch()
    private let startButton = ThemedButton(title: "Restart Host", target: nil, action: nil)
    private let stopButton = ThemedButton(title: "Stop Host", target: nil, action: nil)
    private let logsButton = ThemedButton(title: "Show Logs", target: nil, action: nil)
    private var labels: [NSTextField] = []

    init(supervisor: Supervisor, log: LogStore, sync: SyncMonitor, hostPath: String, configPath: String) {
        self.supervisor = supervisor
        self.log = log
        self.sync = sync
        stamp = URL(fileURLWithPath: hostPath + ".deployed")
        configURL = URL(fileURLWithPath: configPath)
        dir = configURL.deletingLastPathComponent()
        super.init()
    }

    private static func value() -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: "")
        field.isSelectable = true
        field.maximumNumberOfLines = 3
        field.preferredMaxLayoutWidth = 640
        return field
    }

    func didShow() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
    }

    func didHide() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: building

    private func build() -> NSView {
        startButton.target = self
        startButton.action = #selector(startOrRestart)
        stopButton.target = self
        stopButton.action = #selector(stop)
        logsButton.target = self
        logsButton.action = #selector(openLogs)
        logsButton.toolTip = "⌘4"

        func label(_ text: String) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            labels.append(field)
            return field
        }
        let wled = NSStackView(views: [wledValue, swatch]) // the text first, so the row's baseline is its
        wled.spacing = 6
        wled.alignment = .centerY
        let grid = NSGridView(views: [
            [label("Host"), hostValue],
            [label("Installed"), installedValue],
            [label("Previous"), previousValue],
            [label("Keyboards"), devicesValue],
            [label("Profile"), profileValue],
            [label("WLED"), wled],
            [label("Keyboard backup"), backupValue],
            [label("Log"), logValue],
            [NSGridCell.emptyContentView, lastErrorValue],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.columnSpacing = 12
        grid.rowSpacing = 10
        let buttons = NSStackView(views: [startButton, stopButton, logsButton])
        buttons.spacing = 8
        let stack = NSStackView(views: [grid, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView()
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -20), // at the top left of the tab
        ])
        followTheme(nil, textViews: []) { [weak self] in self?.refresh() }
        return root
    }

    // MARK: refreshing

    /// Everything from what's at hand; WLED's state is asked for and filled in when it answers.
    func refresh() {
        guard timer != nil || view.window != nil else { return }
        let running: Bool
        switch supervisor.state {
        case .running(let pid):
            running = true
            hostValue.stringValue = "running, pid \(pid), up \(duration(Date().timeIntervalSince(supervisor.startedAt)))"
        case .stopping:
            running = true
            hostValue.stringValue = "stopping…"
        case .stopped:
            running = false
            hostValue.stringValue = "stopped"
        case .waiting(let seconds):
            running = false
            hostValue.stringValue = "exited; starting again (\(seconds) s wait)"
        }
        startButton.title = running ? "Restart Host" : "Start Host"
        stopButton.isEnabled = supervisor.state != .stopped // waiting: stops the retries

        installedValue.stringValue = describe(stamp)
        previousValue.stringValue = describe(URL(fileURLWithPath: stamp.path + ".prev"))

        let connected = supervisor.connectedDevices, missing = supervisor.missingDevices
        if case .running = supervisor.state {
            devicesValue.stringValue = (connected.map { "\($0) connected" } + missing.map { "\($0) disconnected" }).joined(separator: ", ")
            if devicesValue.stringValue.isEmpty { devicesValue.stringValue = "none this run" }
        } else {
            devicesValue.stringValue = "the host isn't running"
        }

        let lines = runLines()
        profileValue.stringValue = lastProfile(lines)
        backupValue.stringValue = sync.menuLines.map { $0.replacingOccurrences(of: "Keyboard backup: ", with: "") }.joined(separator: "\n")
        let errors = lines.filter { $0.contains(" ERROR ") }, warnings = lines.filter { $0.contains(" WARN ") }.count
        logValue.stringValue = "\(errors.count) error\(errors.count == 1 ? "" : "s"), \(warnings) warning\(warnings == 1 ? "" : "s") this run"
        lastErrorValue.stringValue = errors.last.map { "last error: " + String($0.prefix(240)) } ?? ""
        lastErrorValue.isHidden = errors.isEmpty

        wledValue.stringValue = wledLine
        swatch.colour = wledColour
        swatch.isHidden = wledColour == nil
        askWled()

        for field in labels {
            field.textColor = Theme.secondaryText
            field.font = Theme.label
        }
        for field in [hostValue, installedValue, previousValue, devicesValue, profileValue, wledValue, backupValue, logValue] {
            field.textColor = Theme.text
            field.font = Theme.isPixel ? Theme.field : .systemFont(ofSize: NSFont.systemFontSize)
        }
        lastErrorValue.textColor = Theme.problem
        lastErrorValue.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hostValue.textColor = running ? Theme.text : Theme.problem
    }

    /// This run's lines: from the last "host: started" on (logged by main.rs), as pipeline.sh's status reads them.
    private func runLines() -> [String] {
        let lines = log.lines
        guard let start = lines.lastIndex(where: { $0.contains(" host: started, pid ") }) else { return [] }
        return Array(lines[start...])
    }

    /// The pusher's "profiles: Focus { ... } -> <profile>" line: logged once the keyboard has acked the push.
    private func lastProfile(_ lines: [String]) -> String {
        guard let line = lines.last(where: { $0.contains("profiles: Focus ") }), let arrow = line.range(of: " -> ", options: .backwards)
        else { return "none pushed this run" }
        let time = line.count > 19 ? String(line.dropFirst(11).prefix(8)) : ""
        return "\(line[arrow.upperBound...]) (keyboard acked at \(time) UTC)"
    }

    /// install.sh's stamp: "<key> <value>" lines, the last of each key winning.
    private func describe(_ url: URL) -> String {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return "unknown (no deploy stamp)" }
        var values: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2 { values[String(parts[0])] = String(parts[1]) }
        }
        var out = values["commit"] ?? "unknown commit"
        if let profile = values["profile"] { out += ", \(profile) build" }
        if let deployed = values["deployed"] { out += ", deployed \(deployed)" }
        if let rolledBack = values["rolledback"] { out += ", reinstalled by rollback \(rolledBack)" }
        return out
    }

    private func duration(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }

    // MARK: WLED

    /// Asks WLED for its state at the config's apiEndpoint, one request at a time; the layer segment is 1 and the
    /// mouse segment 2, as in pipeline.sh.
    private func askWled() {
        guard !wledInFlight else { return }
        let config = (try? Data(contentsOf: configURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        guard let endpoint = config?["apiEndpoint"] as? String, let url = URL(string: endpoint) else {
            setWled("no apiEndpoint in \(configURL.lastPathComponent)", nil)
            return
        }
        wledInFlight = true
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        let asleep = FileManager.default.fileExists(atPath: dir.appendingPathComponent("wled-sleep.json").path)
        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            var line = "not answering at \(endpoint)", colour: NSColor?
            if error == nil, let data, let state = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let segments = state["seg"] as? [[String: Any]] {
                var parts = [asleep ? "asleep" : "awake"]
                if let layer = segments.first(where: { $0["id"] as? Int == 1 }),
                   let rgb = (layer["col"] as? [[Int]])?.first, rgb.count >= 3 {
                    parts.append("layer \(rgb[0]),\(rgb[1]),\(rgb[2])")
                    colour = NSColor(srgbRed: CGFloat(rgb[0]) / 255, green: CGFloat(rgb[1]) / 255, blue: CGFloat(rgb[2]) / 255, alpha: 1)
                }
                if let mouse = segments.first(where: { $0["id"] as? Int == 2 }) {
                    parts.append(mouse["on"] as? Bool == true ? "mouse on, fx \(mouse["fx"] as? Int ?? 0)" : "mouse off")
                }
                line = parts.joined(separator: "; ") + " (\(endpoint))"
            }
            DispatchQueue.main.async {
                self?.wledInFlight = false
                self?.setWled(line, colour)
            }
        }.resume()
    }

    private func setWled(_ line: String, _ colour: NSColor?) {
        wledLine = line
        wledColour = colour
        wledValue.stringValue = line
        swatch.colour = colour
        swatch.isHidden = colour == nil
    }

    // MARK: actions

    @objc private func startOrRestart() {
        if case .stopped = supervisor.state { supervisor.start() } else { supervisor.restart() }
    }

    @objc private func stop() { supervisor.stop() }

    @objc private func openLogs() { showLogs() }
}

/// A square of WLED's layer colour.
private final class Swatch: NSView {
    var colour: NSColor? { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: 12, height: 12) }

    override func draw(_ dirtyRect: NSRect) {
        guard let colour else { return }
        colour.setFill()
        bounds.fill()
        Theme.text.setFill()
        bounds.frame(withWidth: Theme.isPixel ? 2 : 1)
    }
}
