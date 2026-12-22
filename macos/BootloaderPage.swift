import AppKit

/// Build & Flash's Bootloader sub-tab (the firmware's bootloader.md, step 5): puts tinyuf2 and a firmware build on a
/// half through the STM32's ROM DFU bootloader, one half at a time, then wipes both halves and puts their kept settings
/// and files back. The checks first (dfu-util, the tinyuf2 fork, the build, the host), then the walkthrough's steps,
/// what to do now, its buttons, and the log (also in qmk-hid-host-flash.log). The logic is in Bootloader.swift.
final class BootloaderPage: NSObject {
    private(set) lazy var view: NSView = build()
    var hostRunning: () -> Bool = { true }
    /// A run is under way: quitting would stop the host in the middle of it
    var isRunning: Bool { run.map { !$0.finished } ?? false }

    private let dir: URL
    private var builds: [ArchivedBuild] = []
    private var run: BootloaderRun?
    private var timer: Timer?
    private var showing = false
    private var boards: [(serial: String, inUse: Bool)] = []

    private var report: NSTextView!
    private var logView: NSTextView!
    private let instructions = NSTextField(wrappingLabelWithString: "")
    private let tinyuf2Path = NSTextField(labelWithString: "")
    private let buildPopup = ThemedPopUpButton()
    private let boardPopup = ThemedPopUpButton()
    private let keepBox = NSButton(checkboxWithTitle: "Keep settings and files", target: nil, action: nil)
    private let eraseField = NSTextField(string: "")
    private let chooseButton = ThemedButton(title: "Choose…", target: nil, action: nil)
    private let startButton = ThemedButton(title: "Start", target: nil, action: nil)
    private let pickButton = ThemedButton(title: "Use This Half", target: nil, action: nil)
    private let readyButton = ThemedButton(title: "Ready", target: nil, action: nil)
    private let writeButton = ThemedButton(title: "Write", target: nil, action: nil)
    private let nextButton = ThemedButton(title: "Next Half", target: nil, action: nil)
    private let finishButton = ThemedButton(title: "Finish", target: nil, action: nil)
    private let skipButton = ThemedButton(title: "Skip", target: nil, action: nil)
    private let retryButton = ThemedButton(title: "Try Again", target: nil, action: nil)
    private let cancelButton = ThemedButton(title: "Cancel", target: nil, action: nil)
    private let doneButton = ThemedButton(title: "Done", target: nil, action: nil)
    private let labels = [NSTextField(labelWithString: "Firmware"), NSTextField(labelWithString: "tinyuf2")]

    init(dir: URL) {
        self.dir = dir
        super.init()
    }

    private var repo: URL? { FirmwareRepo.url }
    /// Builds with a sidecar (their length and crc cut the .bin), newest first
    private var selectedBuild: ArchivedBuild? {
        let i = buildPopup.indexOfSelectedItem
        return builds.indices.contains(i) ? builds[i] : nil
    }

    func didShow() {
        showing = true
        reload()
        startTimer()
    }

    func didHide() {
        showing = false
        if !isRunning { timer?.invalidate(); timer = nil } // a run goes on with the tab hidden
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
    }

    // MARK: building the view

    private func build() -> NSView {
        let (reportScroll, reportText) = makeTextView(editable: false)
        let (logScroll, logText) = makeTextView(editable: false)
        report = reportText
        logView = logText
        for (button, action) in [(chooseButton, #selector(chooseTinyuf2)), (startButton, #selector(start)), (pickButton, #selector(pick)),
                                 (readyButton, #selector(ready)), (writeButton, #selector(write)), (nextButton, #selector(nextHalf)),
                                 (finishButton, #selector(finishHalves)), (skipButton, #selector(skip)), (retryButton, #selector(retry)),
                                 (cancelButton, #selector(cancel)), (doneButton, #selector(done))] {
            button.target = self
            button.action = action
        }
        buildPopup.target = self
        buildPopup.action = #selector(buildChanged)
        keepBox.state = .on
        keepBox.toolTip = "Before a half is flashed, the host keeps its settings and every file it wrote (bootloader-backups/, next to the config), and puts them back after the wipe"
        startButton.toolTip = "Starts the walkthrough: one half at a time on USB, into DFU by hand"
        chooseButton.toolTip = "The tinyuf2 fork its image is built from (tools/tinyuf2-build.py); rebuilt when it has changed"
        writeButton.toolTip = "Mass-erases the half and writes tinyuf2, then the firmware, with dfu-util, and reads both back"
        eraseField.placeholderString = "ERASE"
        eraseField.widthAnchor.constraint(equalToConstant: 90).isActive = true
        tinyuf2Path.lineBreakMode = .byTruncatingMiddle
        tinyuf2Path.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        instructions.maximumNumberOfLines = 4
        instructions.preferredMaxLayoutWidth = 700

        let setup = NSStackView(views: [labels[0], buildPopup, keepBox, labels[1], tinyuf2Path, chooseButton])
        setup.spacing = 8
        let actions = NSStackView(views: [boardPopup, pickButton, readyButton, eraseField, writeButton, nextButton, finishButton, skipButton, retryButton, cancelButton, doneButton])
        actions.spacing = 8
        let column = NSStackView(views: [setup, reportScroll, instructions, actions, logScroll])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        for v in [reportScroll, logScroll] { v.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true }
        reportScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        logScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        reportScroll.setContentHuggingPriority(.init(200), for: .vertical)

        let page = makePage(content: column, bar: [startButton])
        followTheme(nil, textViews: [reportText, logText]) { [weak self] in self?.applyTheme() }
        applyTheme()
        return page
    }

    private func applyTheme() {
        for field in [instructions, tinyuf2Path] + labels {
            field.font = Theme.label
            field.textColor = Theme.text
        }
        keepBox.font = Theme.label
        logView.textColor = Theme.editorText
        renderReport()
    }

    // MARK: the lists

    private func reload() {
        let keep = selectedBuild?.uf2
        builds = (repo.flatMap(FirmwareHistory.directory).map(FirmwareHistory.load) ?? []).filter(\.hasSidecar)
        let menu = NSMenu()
        for b in builds { menu.addItem(withTitle: b.name + (b.knownGood ? "  (kept)" : ""), action: nil, keyEquivalent: "") }
        buildPopup.menu = menu
        buildPopup.selectItem(at: builds.firstIndex { $0.uf2 == keep } ?? 0)
        tinyuf2Path.stringValue = Tinyuf2Repo.url.path
        refreshBoards()
        updateControls()
    }

    private func refreshBoards() {
        let now = BootloaderHost.keyboards(dir: dir)
        guard now.map(\.serial) != boards.map(\.serial) || now.map(\.inUse) != boards.map(\.inUse) || boardPopup.numberOfItems == 0 else { return }
        boards = now
        let menu = NSMenu()
        for b in boards { menu.addItem(withTitle: formatSerial(b.serial) + (b.inUse ? "  (in use: the host's board)" : ""), action: nil, keyEquivalent: "") }
        menu.addItem(withTitle: "Blank half (no firmware)", action: nil, keyEquivalent: "")
        boardPopup.menu = menu
        // a board the host isn't using first: the bench board, never the daily one by default
        boardPopup.selectItem(at: boards.firstIndex { !$0.inUse } ?? boards.count)
    }

    /// The checks before Start: what's missing stops it, what's odd is said
    private func checks() -> [PreflightItem] {
        var items: [PreflightItem] = []
        func add(_ name: String, _ result: PreflightItem.Result, _ message: String) { items.append(PreflightItem(name: name, result: result, message: message)) }
        if let path = Dfu.path { add("dfu-util", .pass, path) } else { add("dfu-util", .fail, "not found: brew install dfu-util") }
        let fork = Tinyuf2Repo.url
        if FileManager.default.fileExists(atPath: fork.appendingPathComponent("ports/stm32f4/boards/arcboard_mk22").path) {
            add("tinyuf2", .pass, "\(fork.path): built, or rebuilt if it changed, when a half is written")
        } else {
            add("tinyuf2", .fail, "\(fork.path) has no ports/stm32f4/boards/arcboard_mk22: choose the fork")
        }
        if repo == nil { add("Firmware repo", .fail, "not set: choose it in Settings") }
        if let b = selectedBuild {
            if let v = b.version, v.compare("5.43.0", options: .numeric) != .orderedAscending {
                add("Build", .pass, "\(b.name): has the factory wipe of both halves")
            } else {
                add("Build", .warn, "\(b.name) is older than 5.43.0: it has no factory wipe of both halves, so the run's wipe will fail")
            }
            if b.settings == nil { add("Build", .warn, "no settings schema: kept settings can't be put back") }
        } else {
            add("Build", .fail, "no archived build with a sidecar: Build one on the Firmware side")
        }
        if hostRunning() { add("Host", .pass, "running: it keeps, wipes and puts back") } else { add("Host", .fail, "not running: it does the keeping, the wipe and the putting back") }
        let inUse = boards.filter(\.inUse).map { formatSerial($0.serial) }
        add("Boards", .pass, boards.isEmpty ? "no mk22 running firmware on USB: a blank half is fine"
            : "\(boards.count) on USB" + (inUse.isEmpty ? "" : "; in use by the host: \(inUse.joined(separator: ", ")), which needs ERASE typed like any other"))
        return items
    }

    // MARK: the report

    private func renderReport() {
        guard let report else { return }
        let out = NSMutableAttributedString()
        func line(_ symbol: String, _ colour: NSColor, _ text: String, bold: Bool = false) {
            let font = bold ? Theme.heading : Theme.label
            out.append(NSAttributedString(string: symbol + "  ", attributes: [.font: font, .foregroundColor: colour]))
            out.append(NSAttributedString(string: text + "\n", attributes: [.font: font, .foregroundColor: Theme.text]))
        }
        func heading(_ text: String) {
            out.append(NSAttributedString(string: text + "\n", attributes: [.font: Theme.heading, .foregroundColor: Theme.text]))
        }
        if let run {
            heading("Bootloader and \(run.build.name)" + (run.keep ? ", keeping settings and files" : ""))
            for step in run.steps {
                switch step.state {
                case .active: line("▶", Theme.accent, step.text)
                case .done: line("✓", Theme.text, step.text)
                case .warning: line("!", Theme.warning, step.text)
                case .failed: line("✗", Theme.problem, step.text)
                }
            }
            if !run.strangers.isEmpty && run.phase == .waitDFU {
                line("!", Theme.warning, "In DFU but not the half picked, so never written: \(run.strangers.joined(separator: ", "))")
            }
            out.append(NSAttributedString(string: "\n"))
        }
        if run == nil || run!.finished {
            let items = checks()
            let fails = items.filter { $0.result == .fail }.count
            heading("Checks: " + (fails > 0 ? "\(fails) failed, can't start" : "ready"))
            for c in items {
                switch c.result {
                case .pass: line("✓", Theme.text, "\(c.name): \(c.message)")
                case .warn: line("!", Theme.warning, "\(c.name): \(c.message)")
                case .fail: line("✗", Theme.problem, "\(c.name): \(c.message)")
                }
            }
        }
        report.textStorage?.setAttributedString(out)
    }

    private func updateControls() {
        let phase = run?.phase
        let running = isRunning
        let failedChecks = checks().contains { $0.result == .fail }
        startButton.isEnabled = !running && !failedChecks
        for c in [buildPopup, keepBox, chooseButton] as [NSControl] { c.isEnabled = !running }
        boardPopup.isHidden = phase != .pick
        pickButton.isHidden = phase != .pick
        readyButton.isHidden = phase != .reconnect
        let blank = run?.contents == .blank
        eraseField.isHidden = phase != .confirm || blank
        writeButton.isHidden = phase != .confirm
        writeButton.isEnabled = blank || eraseField.stringValue.trimmingCharacters(in: .whitespaces) == "ERASE"
        nextButton.isHidden = phase != .halfDone
        finishButton.isHidden = phase != .halfDone
        skipButton.isHidden = phase != .otherSettings
        retryButton.isHidden = !(run?.canRetry ?? false)
        cancelButton.isHidden = !running
        doneButton.isHidden = !(run?.finished ?? false)
        instructions.stringValue = run?.instruction ?? "Picks a firmware build, then Start: each half in turn gets tinyuf2 and the build through the STM32's own DFU bootloader, and then both are wiped and given back what was kept."
        renderReport()
    }

    private func log(_ text: String) {
        LogStore.flash.append("\(ISO8601DateFormatter.string(from: Date(), timeZone: TimeZone(identifier: "UTC")!, formatOptions: [.withInternetDateTime, .withFractionalSeconds]))  \(text)")
        guard let logView else { return }
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logView.textStorage?.append(NSAttributedString(string: "\(stamp)  \(text)\n", attributes: [.font: Theme.mono, .foregroundColor: Theme.editorText]))
        logView.scrollToEndOfDocument(nil)
    }

    private func tick() {
        refreshBoards()
        run?.tick()
        updateControls()
        if !showing && !isRunning { timer?.invalidate(); timer = nil }
    }

    // MARK: actions

    @objc private func buildChanged() { updateControls() }

    @objc private func chooseTinyuf2() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = Tinyuf2Repo.url
        panel.message = "The tinyuf2 fork (with ports/stm32f4/boards/arcboard_mk22)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Tinyuf2Repo.url = url
        reload()
    }

    @objc private func start() {
        guard let b = selectedBuild, let repo else { return }
        let r = BootloaderRun(build: b, dir: dir, repo: repo, keep: keepBox.state == .on) { [weak self] in self?.log($0) }
        r.onChange = { [weak self] in self?.updateControls() }
        run = r
        eraseField.stringValue = ""
        log("Bootloader: \(b.name)" + (r.keep ? ", keeping settings and files" : ""))
        startTimer()
        updateControls()
    }

    @objc private func pick() {
        let i = boardPopup.indexOfSelectedItem
        guard boards.indices.contains(i) else { run?.pick(serial: nil, inUse: false); return }
        let b = boards[i]
        if b.inUse && !confirmActiveBoard(b.serial) {
            log("Bootloader: \(formatSerial(b.serial)) is the host's board; not picked")
            return
        }
        run?.pick(serial: b.serial, inUse: b.inUse)
    }

    /// Picking the board the host uses (the one typed on every day) is almost always a slip, as when the bench board
    /// isn't plugged in: a loud, blinking warning, with Cancel as the default button
    private func confirmActiveBoard(_ serial: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Are you sure? This is the ACTIVE board."
        alert.informativeText = "\(formatSerial(serial)) is the board the host is using: the keyboard you type on. Carrying on wipes its settings and files on both halves and rewrites its bootloader and firmware.\n\nIf you meant the bench board, cancel and check that it's plugged in."
        let band = NSTextField(labelWithString: "THIS WILL WIPE THE ACTIVE BOARD")
        band.font = .boldSystemFont(ofSize: 15)
        band.alignment = .center
        band.textColor = .white
        band.drawsBackground = true
        band.backgroundColor = Theme.problem
        band.frame = NSRect(x: 0, y: 0, width: 300, height: 28)
        alert.accessoryView = band
        alert.addButton(withTitle: "Cancel")
        let go = alert.addButton(withTitle: "Wipe the Active Board")
        go.hasDestructiveAction = true
        // blink the band while the alert is up (the modal run loop runs .common timers)
        var on = true
        let blink = Timer(timeInterval: 0.4, repeats: true) { _ in
            on.toggle()
            band.backgroundColor = on ? Theme.problem : .black
            band.textColor = on ? .white : Theme.problem
        }
        RunLoop.main.add(blink, forMode: .common)
        NSSound.beep()
        NSApp.requestUserAttention(.criticalRequest)
        let answer = alert.runModal()
        blink.invalidate()
        return answer == .alertSecondButtonReturn
    }

    @objc private func ready() { run?.ready() }
    @objc private func write() {
        run?.write(typed: eraseField.stringValue)
        eraseField.stringValue = ""
    }
    @objc private func nextHalf() { run?.nextHalf() }
    @objc private func finishHalves() { run?.finishHalves() }
    @objc private func skip() { run?.skipOtherSettings() }
    @objc private func retry() { run?.retry() }
    @objc private func cancel() { run?.cancel() }
    @objc private func done() {
        run = nil
        updateControls()
    }
}
