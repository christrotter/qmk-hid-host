import AppKit

/// Build & Flash's Pedals side (the firmware's multiple-boards.md, phase 4): the pedals' archived builds on the left; on
/// the right the checks, then the walkthrough's steps, what to do now, and the log (also in qmk-hid-host-flash.log).
/// Build runs the pedals' `build.sh build`. A foot that turns up in its bootloader by itself (dead firmware) is offered
/// the selected build once the person says which foot it is, since a drive can't. The logic is in PedalsFlash.swift.
final class PedalsFlashPage: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private(set) lazy var view: NSView = build()
    var hostRunning: () -> Bool = { true }
    var isRunning: Bool { run.map { !$0.finished } ?? false }

    private let dir: URL
    private var builds: [PedalsBuild] = []
    private var status: PedalsStatus
    private var checks: [PreflightItem] = []
    private var run: PedalsRun?
    private var building: Process?
    private var timer: Timer?
    private var showing = false
    private var shown = "" // what the page was last drawn from
    private var strayDrive: BootloaderDrive.Drive?
    private var confirming: String? // the build Flash Pedals was pressed for, with a foot already on it

    private let table = NSTableView()
    private var report: NSTextView!
    private var logView: NSTextView!
    private let note = NSTextField(wrappingLabelWithString: "")
    private let instructions = NSTextField(wrappingLabelWithString: "")
    private let danger = NSTextField(labelWithString: "")
    private let acknowledge = NSButton(checkboxWithTitle: "Go ahead despite the warnings", target: nil, action: nil)
    /// Which set, when more than one is plugged in, by its board id
    private let setPopup = ThemedPopUpButton()
    private let buildButton = ThemedButton(title: "Build", target: nil, action: nil)
    private let flashButton = ThemedButton(title: "Flash Pedals", target: nil, action: nil)
    private let leftButton = ThemedButton(title: "It's the Left Foot", target: nil, action: nil)
    private let rightButton = ThemedButton(title: "It's the Right Foot", target: nil, action: nil)
    private let anywayButton = ThemedButton(title: "Flash Anyway", target: nil, action: nil)
    private let skipItButton = ThemedButton(title: "Skip It", target: nil, action: nil)
    private let skipButton = ThemedButton(title: "Skip Other Foot", target: nil, action: nil)
    private let cancelButton = ThemedButton(title: "Cancel", target: nil, action: nil)
    private let doneButton = ThemedButton(title: "Done", target: nil, action: nil)

    init(dir: URL) {
        self.dir = dir
        status = PedalsStatus.read(dir: dir)
        super.init()
    }

    private var folder: URL? { FirmwareRepo.url.map { $0.appendingPathComponent("keyboards/handwired/arcpedals_mk2") } }
    private var selected: PedalsBuild? { builds.indices.contains(table.selectedRow) ? builds[table.selectedRow] : nil }
    private var selectedSet: PedalsStatus.Set? {
        status.set(setPopup.selectedItem?.representedObject as? String) ?? status.sets.first(where: \.active) ?? status.sets.first
    }

    func didShow() {
        showing = true
        reload()
        startTimer()
    }

    func didHide() {
        showing = false
        stopTimerIfIdle() // a run goes on with the tab hidden
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func stopTimerIfIdle() {
        if !showing && !isRunning { timer?.invalidate(); timer = nil }
    }

    // MARK: the view

    private func build() -> NSView {
        table.addTableColumn(NSTableColumn(identifier: .init("build")))
        table.headerView = nil
        table.rowHeight = 58
        table.dataSource = self
        table.delegate = self
        let list = NSScrollView()
        list.documentView = table
        list.hasVerticalScroller = true
        let (reportScroll, reportText) = makeTextView(editable: false)
        let (logScroll, logText) = makeTextView(editable: false)
        report = reportText
        logView = logText
        for (button, action) in [(buildButton, #selector(buildFirmware)), (flashButton, #selector(flash)), (leftButton, #selector(flashLeft)),
                                 (rightButton, #selector(flashRight)), (anywayButton, #selector(flashAnyway)), (skipItButton, #selector(flashSkipping)),
                                 (skipButton, #selector(skipOther)), (cancelButton, #selector(cancel)), (doneButton, #selector(finish))] {
            button.target = self
            button.action = action
        }
        acknowledge.target = self
        acknowledge.action = #selector(acknowledged)
        setPopup.target = self
        setPopup.action = #selector(setPicked)
        setPopup.toolTip = "Which set of pedals to flash. The one the host uses carries on as it is while another is flashed"
        buildButton.toolTip = "The pedals' ./build.sh build: lint, compile both feet, archive the pair"
        flashButton.toolTip = "Flashes the foot on the cable, then the other once you move the cable to it"
        for field in [note, instructions] { field.maximumNumberOfLines = 4; field.preferredMaxLayoutWidth = 560 }
        danger.wantsLayer = true
        danger.alignment = .center
        let actions = NSStackView(views: [leftButton, rightButton, anywayButton, skipItButton, skipButton, cancelButton, doneButton])
        actions.spacing = 8
        let right = NSStackView(views: [danger, reportScroll, acknowledge, instructions, actions, logScroll])
        right.orientation = .vertical
        right.alignment = .leading
        right.spacing = 8
        for v in [danger, reportScroll, logScroll] { v.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true }
        reportScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        logScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        reportScroll.setContentHuggingPriority(.init(200), for: .vertical)
        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(list)
        split.addArrangedSubview(right)
        list.widthAnchor.constraint(greaterThanOrEqualToConstant: 320).isActive = true
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        let page = makePage(content: split, bar: [note, buildButton, setPopup, flashButton])
        followTheme(nil, textViews: [reportText, logText]) { [weak self] in self?.applyTheme() }
        applyTheme()
        return page
    }

    private func applyTheme() {
        for field in [note, instructions] { field.font = Theme.label; field.textColor = Theme.text }
        danger.font = Theme.heading
        danger.textColor = .white
        danger.layer?.backgroundColor = Theme.cgColor(.systemRed, in: danger)
        acknowledge.font = Theme.label
        logView.font = Theme.mono
        logView.textColor = Theme.editorText
        renderReport()
        table.reloadData()
    }

    // MARK: the lists

    private func reload() {
        let keep = selected?.name
        builds = FirmwareRepo.url.flatMap(PedalsBuild.directory).map(PedalsBuild.load) ?? []
        table.reloadData()
        let row = builds.firstIndex { $0.name == keep } ?? (builds.isEmpty ? -1 : 0)
        if row >= 0 { table.selectRowIndexes([row], byExtendingSelection: false) }
        fillSets()
        refresh()
    }

    private func fillSets() {
        let keep = setPopup.selectedItem?.representedObject as? String
        setPopup.removeAllItems()
        for s in status.sets {
            setPopup.addItem(withTitle: "Pedals: \(formatSerial(s.board))" + (s.active ? " (in use)" : ""))
            setPopup.lastItem?.representedObject = s.serial
        }
        if let i = status.sets.firstIndex(where: { $0.serial == keep }) ?? status.sets.firstIndex(where: \.active) { setPopup.selectItem(at: i) }
        setPopup.isHidden = status.sets.count < 2
    }

    func numberOfRows(in tableView: NSTableView) -> Int { builds.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let b = builds[row]
        let date = b.built.map { DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short) } ?? "?"
        let on = [selectedSet?.this, selectedSet?.other].compactMap { $0 }.filter { b.runs(on: $0) == true }.compactMap(\.side)
        let label = NSTextField(wrappingLabelWithString: ["\(b.version ?? "?")  \(date)", (b.git ?? "?") + (b.knownGood ? ", known-good" : ""),
                                                          on.isEmpty ? nil : "▶ ON \(on.joined(separator: " + ").uppercased())"].compactMap { $0 }.joined(separator: "\n"))
        label.maximumNumberOfLines = 3
        label.font = Theme.small
        label.textColor = Theme.text
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        acknowledge.state = .off
        confirming = nil
        refresh()
    }

    // MARK: drawing

    private func refresh() {
        checks = selected.map { pedalsPreflight(build: $0, set: selectedSet, history: builds, hostRunning: hostRunning()) } ?? []
        if !HomeBase.isOn {
            note.stringValue = "This Mac is away: building and flashing are for the home base, the Mac with the firmware repo (Settings)."
        } else if let problem = FirmwareRepo.problem {
            note.stringValue = problem
        } else if builds.isEmpty {
            note.stringValue = "No pedal builds yet: Build makes one"
        } else if let set = selectedSet {
            func foot(_ h: HalfStatus?) -> String { h.map { "\($0.side ?? "?") \($0.version ?? "?")" } ?? "other foot not known" }
            note.stringValue = "Pedals: \(set.this == nil ? "not answering" : foot(set.this) + " (connected), " + foot(set.other))"
        } else {
            note.stringValue = "No pedals plugged in"
        }
        updateControls()
        renderReport()
    }

    private func updateControls() {
        let busy = building != nil || isRunning
        let warns = checks.contains { $0.result == .warn }, fails = checks.contains { $0.result == .fail }
        let ready = !busy && confirming == nil && selected != nil && HomeBase.isOn
        acknowledge.isHidden = !warns || busy
        setPopup.isEnabled = !busy
        buildButton.isEnabled = !busy && FirmwareRepo.problem == nil && HomeBase.isOn
        flashButton.isEnabled = ready && !fails && (!warns || acknowledge.state == .on)
        flashButton.wantsAttention = flashButton.isEnabled
        let imagesFail = checks.contains { ["Images", "Host"].contains($0.name) && $0.result == .fail }
        for b in [leftButton, rightButton] { b.isHidden = !ready || strayDrive == nil || imagesFail }
        for b in [anywayButton, skipItButton] { b.isHidden = confirming == nil }
        skipButton.isHidden = !(run?.canSkip ?? false)
        cancelButton.isHidden = confirming == nil && !(isRunning && run?.danger == nil)
        doneButton.isHidden = !(run?.finished ?? false)
        if confirming != nil {
            instructions.stringValue = "A foot already runs this build. Flash Anyway writes both feet; Skip It flashes only a foot that isn't on it."
        } else if let run, !run.instructions.isEmpty {
            instructions.stringValue = run.instructions
        } else if ready, let strayDrive, let b = selected {
            instructions.stringValue = "A foot is in its bootloader (\(strayDrive.url.lastPathComponent)). To flash \(b.name) to it, say which foot it is: the wrong one swaps the feet until it's flashed again."
        } else if !busy, BootloaderDrive.denied != nil {
            instructions.stringValue = BootloaderDrive.deniedHelp
        } else {
            instructions.stringValue = ""
        }
        instructions.isHidden = instructions.stringValue.isEmpty
        danger.isHidden = run?.danger == nil
        danger.stringValue = run?.danger.map { "DO NOT UNPLUG THE CABLE: \($0)" } ?? ""
    }

    private func renderReport() {
        guard let report else { return }
        let out = NSMutableAttributedString()
        func line(_ symbol: String, _ colour: NSColor, _ text: String) {
            out.append(NSAttributedString(string: symbol + "  ", attributes: [.font: Theme.label, .foregroundColor: colour]))
            out.append(NSAttributedString(string: text + "\n", attributes: [.font: Theme.label, .foregroundColor: Theme.text]))
        }
        func heading(_ text: String) {
            out.append(NSAttributedString(string: text + "\n", attributes: [.font: Theme.heading, .foregroundColor: Theme.text]))
        }
        if let run {
            heading("Flashing \(run.build.name)")
            for step in run.steps {
                switch step.state {
                case .waiting: line("·", Theme.secondaryText, step.text)
                case .active: line("▶", Theme.accent, step.text)
                case .done: line("✓", Theme.text, step.text)
                case .warning: line("!", Theme.warning, step.text)
                case .failed: line("✗", Theme.problem, step.text)
                }
            }
            if case .done(let text) = run.phase { line("✓", Theme.text, text) }
            out.append(NSAttributedString(string: "\n"))
        }
        if let b = selected {
            let fails = checks.filter { $0.result == .fail }.count, warns = checks.filter { $0.result == .warn }.count
            heading("Checks for \(b.name): " + (fails > 0 ? "\(fails) failed, can't flash" : warns > 0 ? "\(warns) to acknowledge" : "all passed"))
            for c in checks {
                switch c.result {
                case .pass: line("✓", Theme.text, "\(c.name): \(c.message)")
                case .warn: line("!", Theme.warning, "\(c.name): \(c.message)")
                case .fail: line("✗", Theme.problem, "\(c.name): \(c.message)")
                }
            }
        }
        report.textStorage?.setAttributedString(out)
    }

    private func log(_ text: String) {
        LogStore.flash.append("\(ISO8601DateFormatter.string(from: Date(), timeZone: TimeZone(identifier: "UTC")!, formatOptions: [.withInternetDateTime, .withFractionalSeconds]))  pedals: \(text)")
        guard let logView else { return }
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logView.textStorage?.append(NSAttributedString(string: "\(stamp)  \(text)\n", attributes: [.font: Theme.mono, .foregroundColor: Theme.editorText]))
        logView.scrollToEndOfDocument(nil)
    }

    private func tick() {
        status = PedalsStatus.read(dir: dir)
        if isRunning { run?.tick() }
        if !isRunning {
            let drives = BootloaderDrive.mounted(rp2040: true)
            strayDrive = drives.count == 1 ? drives[0] : nil
        }
        if showing {
            // redrawn only when something it shows changed, so the list keeps its selection and its scroll
            func foot(_ h: HalfStatus?) -> String { h.map { "\($0.side ?? "-") \($0.version ?? "-") \($0.imageCrc ?? 0)" } ?? "-" }
            let now = status.sets.map { "\($0.serial) \($0.board) \($0.active) \($0.canBoot) \(foot($0.this)) \(foot($0.other))" }.joined(separator: "|")
                + "|\(hostRunning())|\(strayDrive?.url.path ?? "-")"
            if now != shown {
                shown = now
                let row = table.selectedRow
                fillSets()
                table.reloadData()
                if row >= 0 && row < builds.count && table.selectedRow != row { table.selectRowIndexes([row], byExtendingSelection: false) }
                refresh()
            }
        }
        stopTimerIfIdle()
    }

    // MARK: actions

    @objc private func acknowledged() { updateControls() }
    @objc private func setPicked() { acknowledge.state = .off; confirming = nil; table.reloadData(); refresh() }

    @objc private func buildFirmware() {
        guard let folder else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // as the keyboard's Build (FlashPage.buildFirmware): a login shell's PATH, and ~/.local/bin for qmk
        p.arguments = ["-l", "-c", "export PATH=\"$HOME/.local/bin:$PATH\"; ./build.sh build"]
        p.currentDirectoryURL = folder
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    self?.log(String(line).replacingOccurrences(of: "\u{1b}\\[[0-9;]*m", with: "", options: .regularExpression))
                }
            }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                pipe.fileHandleForReading.readabilityHandler = nil
                self?.building = nil
                self?.log(proc.terminationStatus == 0 ? "Build done" : "Build failed (exit \(proc.terminationStatus))")
                self?.table.deselectAll(nil)
                self?.reload()
            }
        }
        do {
            try p.run()
            building = p
            log("Building: the pedals' ./build.sh build")
            updateControls()
        } catch {
            log("Couldn't start build.sh: \(error)")
        }
    }

    @objc private func flash() {
        guard let b = selected, let set = selectedSet else { return }
        if [set.this, set.other].contains(where: { b.runs(on: $0) == true }) {
            confirming = b.name
            updateControls()
        } else {
            start(reflash: false)
        }
    }

    @objc private func flashAnyway() { start(reflash: true) }
    @objc private func flashSkipping() { start(reflash: false) }

    private func start(reflash: Bool) {
        confirming = nil
        guard let b = selected, let set = selectedSet, let side = set.this?.side else { updateControls(); return }
        startRun(PedalsRun(build: b, dir: dir, set: set, side: side, reflash: reflash) { [weak self] in self?.log($0) })
    }

    @objc private func flashLeft() { flashStray("left") }
    @objc private func flashRight() { flashStray("right") }

    private func flashStray(_ side: String) {
        guard let b = selected, let drive = strayDrive else { return }
        strayDrive = nil
        startRun(PedalsRun(build: b, dir: dir, set: nil, side: side, drive: drive.url) { [weak self] in self?.log($0) })
    }

    private func startRun(_ r: PedalsRun) {
        run = r
        r.onChange = { [weak self] in
            self?.renderReport()
            self?.updateControls()
        }
        log("Flash: \(r.build.name)")
        startTimer()
        r.onChange()
    }

    @objc private func skipOther() { run?.skipOtherFoot() }

    @objc private func cancel() {
        if confirming != nil { confirming = nil; updateControls() } else { run?.cancel() }
    }

    @objc private func finish() {
        run = nil
        reload()
    }
}
