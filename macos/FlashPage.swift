import AppKit

/// The Build & Flash tab (the firmware's build-and-flash.md, step 3): build.sh's firmware history on the left, newest
/// first, with which half runs which; on the right the selected build's preflight checks (a fail blocks the flash, a
/// warning has to be acknowledged), then the walkthrough's steps while it flashes the keyboard, and the log. Build runs
/// `build.sh build` through a login shell, for Homebrew's PATH. While the tab is open, a half that turns up in its
/// bootloader for any reason is offered the selected build. The logic is in Flash.swift. Its Bootloader side
/// (BootloaderPage.swift, the firmware's bootloader.md) puts tinyuf2 on a half through the STM32's DFU bootloader.
final class FlashPage: NSObject, TabPage, NSTableViewDataSource, NSTableViewDelegate {
    private(set) lazy var view: NSView = build()
    let undoManager = UndoManager()
    /// Whether the host process is running; set by the window's owner.
    var hostRunning: () -> Bool = { true }

    private let dir: URL
    private var builds: [ArchivedBuild] = []
    private var status = FirmwareStatus(nil)
    private var statusKey = ""
    private var checks: [PreflightItem] = []
    private var run: FlashRun?
    /// A walkthrough is under way, here or on the Bootloader side: quitting would stop the host in the middle of it.
    var isFlashing: Bool { runningHere || bootloader.isRunning || pedals.isRunning }
    private var runningHere: Bool { run.map { !$0.finished } ?? false }
    /// The Firmware | Bootloader | Pedals switch above the sides
    private let switcher = ThemedSegmentedControl(labels: ["Firmware", "Bootloader", "Pedals"], trackingMode: .selectOne, target: nil, action: nil)
    private lazy var bootloader: BootloaderPage = {
        let page = BootloaderPage(dir: dir)
        page.hostRunning = { [weak self] in self?.hostRunning() ?? false }
        return page
    }()
    /// The foot pedals' builds and their flash (PedalsFlashPage.swift)
    private lazy var pedals: PedalsFlashPage = {
        let page = PedalsFlashPage(dir: dir)
        page.hostRunning = { [weak self] in self?.hostRunning() ?? false }
        return page
    }()
    private var firmwarePane: NSView!
    private var showingBootloader: Bool { switcher.selectedSegment == 1 }
    private var showingPedals: Bool { switcher.selectedSegment == 2 }
    private var building: Process?
    private var timer: Timer?
    private var showing = false
    /// The archive as the list last read it (`FirmwareHistory.signature`), and when it was last compared, once a second
    /// while the tab shows, so a build made, kept or trashed outside the app turns up by itself
    private var archiveSignature = ""
    private var archiveChecked = Date.distantPast
    private var drive: (url: URL, info: String)?
    /// Flash Keyboard was pressed with a half already on the build: the page asks, in its instructions line, before it starts
    private var confirming: (build: String, question: String, both: Bool)?

    private let table = NSTableView()
    private var report: NSTextView!
    private var logView: NSTextView!
    private let note = NSTextField(wrappingLabelWithString: "")
    private let instructions = NSTextField(wrappingLabelWithString: "")
    /// DO NOT UNPLUG THE CABLE, big and red, while `FlashRun.danger` says unplugging would leave a half half-written
    private let danger = NSStackView()
    private let dangerTitle = NSTextField(labelWithString: "DO NOT UNPLUG THE CABLE")
    private let dangerDetail = NSTextField(labelWithString: "")
    private static let blink: TimeInterval = 0.5
    private var blinkTimer: Timer?
    private let acknowledge = NSButton(checkboxWithTitle: "Go ahead despite the warnings", target: nil, action: nil)
    private let buildButton = ThemedButton(title: "Build", target: nil, action: nil)
    private let flashButton = ThemedButton(title: "Flash Keyboard", target: nil, action: nil)
    private let keepButton = ThemedButton(title: "Keep…", target: nil, action: nil)
    private let trashButton = ThemedButton(title: "Move to Trash", target: nil, action: nil)
    private let driveButton = ThemedButton(title: "Flash It", target: nil, action: nil)
    private let restoreButton = ThemedButton(title: "Restore Settings", target: nil, action: nil)
    private let continueButton = ThemedButton(title: "Continue", target: nil, action: nil)
    private let skipButton = ThemedButton(title: "Skip Other Half", target: nil, action: nil)
    private let retryButton = ThemedButton(title: "Try Again", target: nil, action: nil)
    private let doneButton = ThemedButton(title: "Done", target: nil, action: nil)
    private let anywayButton = ThemedButton(title: "Flash Anyway", target: nil, action: nil)
    private let skipItButton = ThemedButton(title: "Skip It", target: nil, action: nil)
    private let cancelButton = ThemedButton(title: "Cancel", target: nil, action: nil)
    /// Which board to flash (the firmware's multiple-boards.md): the one the host uses, or another mk22 plugged in, by
    /// board id. Another one is written to flash-board.json while it's picked, and the host switches to it (boards.rs),
    /// so the whole run reaches it; back on the default, or the tab left, the file goes and the host switches back
    private let boardPopup = ThemedPopUpButton()
    private var boardsText: String?
    private var boardsSignature = ""
    private var pickedBoard: String? // nil: the board the host would use anyway
    /// whose status and requests the page and a new run go by: a run keeps the ones it started with
    private var files: FirmwareFiles {
        if let run, !run.finished { return run.files }
        return pickedBoard == nil ? .host : .picked
    }
    private var pickWritten = Date.distantPast
    private var keyboardEntry: UsbDevices.Entry? // the mk22 entry of usb-devices.json, as last read

    init(configPath: String) {
        dir = URL(fileURLWithPath: configPath).deletingLastPathComponent()
        super.init()
    }

    private var repo: URL? { FirmwareRepo.url }
    private var historyDir: URL? { repo.flatMap(FirmwareHistory.directory) }
    private var selected: ArchivedBuild? {
        let row = table.selectedRow
        return row >= 0 && row < builds.count ? builds[row] : nil
    }

    func didShow() {
        if showingBootloader { bootloader.didShow(); return }
        if showingPedals { pedals.didShow(); return }
        showing = true
        reload()
        startTimer()
    }

    func didHide() {
        bootloader.didHide()
        pedals.didHide()
        showing = false
        if run == nil || run!.finished { setPick(nil); fillBoards() } // the host goes back to its own board
        if run == nil || run!.finished { timer?.invalidate(); timer = nil } // a flash goes on with the tab hidden
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
    }

    // MARK: building the view

    private func build() -> NSView {
        firmwarePane = buildFirmwarePane()
        switcher.selectedSegment = 0
        switcher.target = self
        switcher.action = #selector(switched)
        switcher.setToolTip("build.sh's builds, flashed through tinyuf2", forSegment: 0)
        switcher.setToolTip("tinyuf2 and a build on a half through the STM32's own DFU bootloader: a new board, or a half without tinyuf2", forSegment: 1)
        switcher.setToolTip("The foot pedals' builds, flashed one foot at a time through the RP2040's own bootloader", forSegment: 2)
        let root = NSView()
        for v in [switcher, firmwarePane!, bootloader.view, pedals.view] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        NSLayoutConstraint.activate([
            switcher.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            switcher.centerXAnchor.constraint(equalTo: root.centerXAnchor),
        ])
        for pane in [firmwarePane!, bootloader.view, pedals.view] {
            NSLayoutConstraint.activate([
                pane.topAnchor.constraint(equalTo: switcher.bottomAnchor, constant: 4),
                pane.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                pane.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                pane.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ])
        }
        bootloader.view.isHidden = true
        pedals.view.isHidden = true
        return root
    }

    @objc private func switched() {
        firmwarePane.isHidden = showingBootloader || showingPedals
        bootloader.view.isHidden = !showingBootloader
        pedals.view.isHidden = !showingPedals
        if !showingBootloader { bootloader.didHide() }
        if !showingPedals { pedals.didHide() }
        if showingBootloader || showingPedals {
            showing = false
            if run == nil || run!.finished { setPick(nil); fillBoards() }
        }
        didShow()
    }

    private func buildFirmwarePane() -> NSView {
        let column = NSTableColumn(identifier: .init("build"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 40
        table.dataSource = self
        table.delegate = self
        let list = NSScrollView()
        list.documentView = table
        list.hasVerticalScroller = true

        let (reportScroll, reportText) = makeTextView(editable: false)
        let (logScroll, logText) = makeTextView(editable: false)
        report = reportText
        logView = logText
        logText.font = Theme.mono

        for (button, action) in [(buildButton, #selector(buildFirmware)), (flashButton, #selector(flash)), (keepButton, #selector(keep)),
                                 (trashButton, #selector(trash)), (driveButton, #selector(flashDrive)), (restoreButton, #selector(restoreSettings)),
                                 (continueButton, #selector(continueRun)), (skipButton, #selector(skipOther)), (retryButton, #selector(retryLink)),
                                 (doneButton, #selector(finishRun)), (anywayButton, #selector(flashAnyway)), (skipItButton, #selector(flashSkipping)),
                                 (cancelButton, #selector(cancelFlash))] {
            button.target = self
            button.action = action
        }
        acknowledge.target = self
        acknowledge.action = #selector(acknowledged)
        flashButton.toolTip = "Flashes the connected half by its bootloader (settings backed up and checked), then the other half over the split link; a half already on the build asks whether to flash it anyway"
        buildButton.toolTip = "./build.sh build: the checks, lint, compile, archive"
        for field in [note, instructions] { field.maximumNumberOfLines = 4; field.preferredMaxLayoutWidth = 560 }

        anywayButton.toolTip = "Flashes both halves, even the one already on this build"
        skipItButton.toolTip = "Flashes only the half that isn't on this build"
        let actions = NSStackView(views: [anywayButton, skipItButton, cancelButton, driveButton, restoreButton, continueButton, skipButton, retryButton, doneButton])
        actions.spacing = 8
        danger.orientation = .vertical
        danger.alignment = .centerX
        danger.spacing = 2
        danger.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        danger.wantsLayer = true
        danger.addArrangedSubview(dangerTitle)
        danger.addArrangedSubview(dangerDetail)
        danger.isHidden = true
        let right = NSStackView(views: [danger, reportScroll, acknowledge, instructions, actions, logScroll])
        right.orientation = .vertical
        right.alignment = .leading
        right.spacing = 8
        for v in [danger, reportScroll, logScroll] { v.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true }
        reportScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
        logScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        reportScroll.setContentHuggingPriority(.init(200), for: .vertical)

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(list)
        split.addArrangedSubview(right)
        list.widthAnchor.constraint(greaterThanOrEqualToConstant: 320).isActive = true
        split.setHoldingPriority(.init(260), forSubviewAt: 0)

        boardPopup.target = self
        boardPopup.action = #selector(boardPicked)
        boardPopup.toolTip = "Which board to flash: the one the host uses, or another mk22 plugged in. The host talks to another on a connection of its own, and its own board carries on as it is"
        boardPopup.isHidden = true
        let page = makePage(content: split, bar: [note, buildButton, keepButton, trashButton, boardPopup, flashButton])
        followTheme(nil, textViews: [reportText, logText]) { [weak self] in self?.applyTheme() }
        applyTheme()
        return page
    }

    private func applyTheme() {
        danger.layer?.backgroundColor = Theme.cgColor(.systemRed, in: danger)
        dangerTitle.font = Theme.alarm
        dangerDetail.font = Theme.heading
        for field in [dangerTitle, dangerDetail] { field.textColor = .white; field.alignment = .center }
        for field in [note, instructions] {
            field.font = Theme.label
            field.textColor = Theme.text
        }
        acknowledge.font = Theme.label
        logView.textColor = Theme.editorText
        renderReport()
        table.reloadData()
    }

    // MARK: the list

    private func reload() {
        let keep = selected?.uf2
        let acknowledged = acknowledge.state
        archiveSignature = historyDir.map(FirmwareHistory.signature) ?? ""
        archiveChecked = Date()
        builds = historyDir.map(FirmwareHistory.load) ?? []
        table.reloadData()
        let row = builds.firstIndex { $0.uf2 == keep } ?? (builds.isEmpty ? -1 : 0)
        if row >= 0 { table.selectRowIndexes([row], byExtendingSelection: false) }
        if keep != nil && selected?.uf2 == keep { acknowledge.state = acknowledged } // the same build: its warnings stay accepted
        status = FirmwareStatus.read(dir: dir, file: files.status)
        refreshChecks()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { builds.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let b = builds[row]
        let date = b.built.map { DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short) } ?? "?"
        let first = "\(b.version ?? "?")  \(date)"
        var second = (b.git ?? "?") + (b.dirty ? "+dirty" : "")
        if b.knownGood { second += ", known-good" }
        if !b.hasSidecar { second += ", no checks" }
        else if !b.warnings.isEmpty { second += ", \(b.warnings.count) warning\(b.warnings.count == 1 ? "" : "s")" }
        // which half runs it, on a line of its own: the others fill the column in the pixel font
        let on = runningOn(b)
        let label = NSTextField(wrappingLabelWithString: [first, second, on.isEmpty ? nil : "▶ ON \(on.joined(separator: " + ").uppercased())"]
            .compactMap { $0 }.joined(separator: "\n"))
        label.maximumNumberOfLines = 3
        label.font = Theme.small
        label.textColor = Theme.text
        return label
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        runningOn(builds[row]).isEmpty ? 40 : 58
    }

    private func runningOn(_ b: ArchivedBuild) -> [String] {
        [status.this, status.other].compactMap { $0 }.filter { $0.imageCrc != nil && $0.imageCrc == b.imageCrc }.compactMap(\.side)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        acknowledge.state = .off
        refreshChecks()
    }

    // MARK: checks and the report

    private func refreshChecks() {
        if !HomeBase.isOn {
            note.stringValue = "This Mac is away: building and flashing are for the home base, the Mac with the firmware repo (Settings)."
        } else if let problem = FirmwareRepo.problem {
            note.stringValue = problem
        } else if historyDir == nil {
            note.stringValue = "Can't find the firmware history: build.sh sets no USERSPACE_DIR"
        } else if builds.isEmpty {
            note.stringValue = "No builds yet: Build makes one"
        } else {
            note.stringValue = keyboardLine()
        }
        if let b = selected {
            checks = preflight(build: b, status: status, history: builds, layers: layersKeyboardState(dir: dir), hostRunning: hostRunning(),
                               usbDevices: UsbDevices.read(dir.appendingPathComponent("usb-devices.json"))).items
        } else {
            checks = []
        }
        updateControls()
        renderReport()
    }

    private func keyboardLine() -> String {
        switch status.keyboard {
        case "ok":
            let this = status.this.map { "\($0.side ?? "?") \($0.version ?? "?")" } ?? "?"
            let other = status.other.map { "\($0.side ?? "?") \($0.version ?? "?")" } ?? "other half not answering"
            let match = status.match == "different" ? ", HALVES DIFFER" : status.match == "same" ? ", halves match" : ""
            return "Keyboard: \(this) (connected), \(other)\(match)"
        case "unsupported": return "Keyboard: firmware older than 5.12.0 (it can't describe itself)"
        case "no host": return "The host hasn't written firmware-status.json: is it running a build with Build & Flash?"
        default: return "Keyboard: \(status.keyboard)"
        }
    }

    private func updateControls() {
        let busy = building != nil || (run.map { !$0.finished } ?? false)
        if let c = confirming, busy || c.build != selected?.name { confirming = nil } // another build picked, or something started
        let warns = checks.contains { $0.result == .warn }, fails = checks.contains { $0.result == .fail }
        acknowledge.isHidden = !warns || busy
        boardPopup.isEnabled = !busy && confirming == nil
        flashButton.isEnabled = !busy && confirming == nil && selected != nil && !fails && (!warns || acknowledge.state == .on) && HomeBase.isOn
        flashButton.wantsAttention = flashButton.isEnabled
        buildButton.isEnabled = !busy && FirmwareRepo.problem == nil && HomeBase.isOn
        keepButton.isEnabled = !busy && selected != nil && selected?.knownGood == false
        trashButton.isEnabled = !busy && selected != nil
        let phase = run?.phase
        driveButton.isHidden = busy || drive == nil || selected == nil
        restoreButton.isHidden = !(phase == .verifySettings && !(run?.settingsProblem.isEmpty ?? true))
        continueButton.isHidden = restoreButton.isHidden
        skipButton.isHidden = !(phase == .waitUnplug || phase == .waitOtherHalf)
        retryButton.isHidden = !(run?.linkFailed ?? false)
        doneButton.isHidden = !(run?.finished ?? false)
        anywayButton.isHidden = confirming == nil
        anywayButton.wantsAttention = confirming != nil
        cancelButton.isHidden = confirming == nil
        skipItButton.isHidden = confirming.map { $0.both } ?? true
        if let c = confirming {
            instructions.stringValue = c.question
        } else if let run, !run.finished || !run.instructions.isEmpty {
            instructions.stringValue = run.instructions
        } else if let drive, !busy, let b = selected {
            instructions.stringValue = "A half is in its bootloader (\(drive.url.lastPathComponent)). Flash \(b.name) to it?"
        } else if BootloaderDrive.denied != nil {
            instructions.stringValue = BootloaderDrive.deniedHelp
        } else if !busy, let help = BootloaderDrive.othersHelp(expecting: false) {
            instructions.stringValue = help
        } else {
            instructions.stringValue = ""
        }
        instructions.isHidden = instructions.stringValue.isEmpty
        let risk = run?.danger
        danger.isHidden = risk == nil
        // the big words blink white and black while it shows, as the keyboard's own band does
        if risk == nil {
            blinkTimer?.invalidate()
            blinkTimer = nil
        } else if blinkTimer == nil {
            dangerTitle.textColor = .white
            blinkTimer = Timer.scheduledTimer(withTimeInterval: Self.blink, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.dangerTitle.textColor = self.dangerTitle.textColor == .white ? .black : .white
            }
        }
        dangerDetail.stringValue = risk.map { "\($0): wait until this goes away" } ?? ""
        instructions.textColor = run?.phase.isFailure == true ? Theme.problem : Theme.text
    }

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
            if case .done(let text) = run.phase { line("✓", Theme.text, text, bold: true) }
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
        LogStore.flash.append("\(ISO8601DateFormatter.string(from: Date(), timeZone: TimeZone(identifier: "UTC")!, formatOptions: [.withInternetDateTime, .withFractionalSeconds]))  \(text)")
        guard let logView else { return }
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logView.textStorage?.append(NSAttributedString(string: "\(stamp)  \(text)\n", attributes: [.font: Theme.mono, .foregroundColor: Theme.editorText]))
        logView.scrollToEndOfDocument(nil)
    }

    // MARK: the timer

    // MARK: the board to flash

    /// Rereads usb-devices.json and refills the popup when it changed; keeps flash-board.json fresh while another board
    /// is picked. True when the boards changed
    private func refreshBoards() -> Bool {
        if let picked = pickedBoard, Date().timeIntervalSince(pickWritten) >= 5 { writePick(picked) }
        let text = try? String(contentsOf: dir.appendingPathComponent("usb-devices.json"), encoding: .utf8)
        guard text != boardsText else { return false }
        boardsText = text
        let entry = text.flatMap { UsbDevices.parse(Data($0.utf8)) }?.entries.first { $0.productId.lowercased() == "0xf022" && !$0.devices.isEmpty }
        // only what the popup and the checks show: the file can be rewritten with nothing in it changed (an older host
        // listed the boards in no fixed order), and each refresh took the build list's selection away (2026-12-24)
        let signature = [entry?.active, entry?.defaultBoard, entry?.flashPick, entry?.reason].map { $0 ?? "-" }.joined(separator: "|") + "|"
            + (entry?.devices ?? []).map { "\($0.serial):\($0.boardId):\($0.state)" }.sorted().joined(separator: ",")
        keyboardEntry = entry
        guard signature != boardsSignature else { return false }
        boardsSignature = signature
        fillBoards()
        return true
    }

    private func fillBoards() {
        let devices = (keyboardEntry?.devices ?? []).filter { !$0.serial.isEmpty }
        var boards: [String] = []
        for d in devices where !boards.contains(where: { $0.caseInsensitiveCompare(d.boardId) == .orderedSame }) { boards.append(d.boardId) }
        let home = keyboardEntry?.defaultBoard
        boardPopup.removeAllItems()
        for b in boards {
            let isHome = home.map { $0.caseInsensitiveCompare(b) == .orderedSame } ?? false
            boardPopup.addItem(withTitle: "Board: \(formatSerial(b))" + (isHome ? " (in use)" : ""))
            boardPopup.lastItem?.representedObject = b
        }
        // the pick, if it's still plugged in; else the board in use
        func at(_ board: String?) -> Int? { board.flatMap { w in boards.firstIndex { $0.caseInsensitiveCompare(w) == .orderedSame } } }
        let index = at(pickedBoard) ?? at(home) ?? 0
        if !boards.isEmpty { boardPopup.selectItem(at: index) }
        boardPopup.isHidden = boards.count < 2
    }

    @objc private func boardPicked() {
        let b = boardPopup.selectedItem?.representedObject as? String
        let home = keyboardEntry?.defaultBoard
        setPick(b.flatMap { b in home.map { $0.caseInsensitiveCompare(b) == .orderedSame } == true ? nil : b })
        log(pickedBoard.map { "Board: \(formatSerial($0)) picked; the host talks to it on a connection of its own" } ?? "Board: back to the one in use")
        status = FirmwareStatus.read(dir: dir, file: files.status)
        statusKey = ""
        refreshChecks()
    }

    private func setPick(_ board: String?) {
        pickedBoard = board
        if let board { writePick(board) } else { try? FileManager.default.removeItem(at: dir.appendingPathComponent("flash-board.json")) }
    }

    private func writePick(_ board: String) {
        guard let entry = keyboardEntry?.name else { return }
        let body: [String: Any] = ["entry": entry, "board": board, "updated": Int(Date().timeIntervalSince1970 * 1000)]
        if let data = try? JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted]) {
            try? data.write(to: dir.appendingPathComponent("flash-board.json"), options: .atomic)
        }
        pickWritten = Date()
    }

    private func tick() {
        _ = refreshBoards()
        let now = FirmwareStatus.read(dir: dir, file: files.status)
        let key = [now.keyboard, now.match, now.this?.side, now.this?.imageCrc.map { String($0) }, now.other?.imageCrc.map { String($0) }, now.backup,
                   now.board, boardsSignature]
            .map { $0 ?? "-" }.joined(separator: "|") + "|\(hostRunning())"
        status = now
        let found = BootloaderDrive.find()
        let driveChanged = (found?.url != drive?.url)
        drive = found
        if let run, !run.finished {
            run.tick()
        }
        FlashRunFlag.update(dir: dir, build: runningHere ? run?.build.name : nil, board: run?.board)
        var archiveChanged = false
        if showing && Date().timeIntervalSince(archiveChecked) >= 1 {
            archiveChecked = Date()
            archiveChanged = (historyDir.map(FirmwareHistory.signature) ?? "") != archiveSignature
        }
        if archiveChanged {
            statusKey = key
            reload() // rereads the list and the status, and refreshes the checks
        } else if key != statusKey || driveChanged {
            statusKey = key
            if showing {
                let row = table.selectedRow
                refreshChecks()
                table.reloadData()
                if row >= 0 && row < builds.count && table.selectedRow != row { table.selectRowIndexes([row], byExtendingSelection: false) }
            }
        } else {
            updateControls()
        }
        if !showing && (run == nil || run!.finished) { timer?.invalidate(); timer = nil }
    }

    // MARK: actions

    @objc private func acknowledged() { updateControls() }

    @objc private func buildFirmware() {
        guard let repo else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // a login shell for Homebrew's PATH (/etc/paths.d); plus ~/.local/bin, where uv and pipx put qmk, which their
        // installers add to .zshrc and .profile, and a non-interactive login zsh reads neither
        p.arguments = ["-l", "-c", "export PATH=\"$HOME/.local/bin:$PATH\"; ./build.sh build"]
        p.currentDirectoryURL = repo.appendingPathComponent(FirmwareRepo.keyboardPath)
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
                self?.log(proc.terminationStatus == 0 ? "Build done" : "Build failed (exit \(proc.terminationStatus)): see the checks above")
                self?.table.deselectAll(nil)
                self?.reload()
            }
        }
        do {
            try p.run()
            building = p
            log("Building: ./build.sh build")
            updateControls()
        } catch {
            log("Couldn't start build.sh: \(error)")
        }
    }

    @objc private func flash() {
        guard let b = selected else { return }
        let on = [status.this, status.other].compactMap { $0 }.filter { b.imageCrc != nil && $0.imageCrc == b.imageCrc }
        guard !on.isEmpty else { startFlash(reflash: false); return }
        let both = on.count == 2
        let question = both
            ? "Both halves already run \(b.name). Flash anyway? Flash Anyway writes it to both again, with the settings backed up and checked as usual."
            : "The \(on[0].side ?? "connected") half already runs \(b.name). Flash anyway? Flash Anyway writes both halves; Skip It flashes only the other one."
        confirming = (b.name, question, both)
        updateControls()
    }

    @objc private func flashAnyway() { startFlash(reflash: true) }
    @objc private func flashSkipping() { startFlash(reflash: false) }
    @objc private func cancelFlash() {
        confirming = nil
        updateControls()
    }

    private func startFlash(reflash: Bool) {
        confirming = nil
        guard let b = selected, let repo else { updateControls(); return }
        startRun(FlashRun(build: b, dir: dir, repo: repo, startAtDrive: false, reflash: reflash, files: files) { [weak self] in self?.log($0) })
    }

    @objc private func flashDrive() {
        guard let b = selected, let repo else { return }
        startRun(FlashRun(build: b, dir: dir, repo: repo, startAtDrive: true, files: files) { [weak self] in self?.log($0) })
    }

    private func startRun(_ r: FlashRun) {
        run = r
        r.onChange = { [weak self] in
            self?.renderReport()
            self?.updateControls()
        }
        log("Flash: \(r.build.name)")
        startTimer()
        r.onChange()
    }

    @objc private func restoreSettings() { run?.restoreSettings() }
    @objc private func continueRun() { run?.continueWithoutSettings() }
    @objc private func skipOther() { run?.skipOtherHalf() }
    @objc private func retryLink() { run?.retryLink() }

    /// The app is quitting: the stripes come down with it.
    func endFlashRun() {
        FlashRunFlag.update(dir: dir, build: nil)
        BootloaderHost.endRun(dir: dir)
    }

    @objc private func finishRun() {
        run = nil
        FlashRunFlag.update(dir: dir, build: nil)
        reload()
    }

    @objc private func keep() {
        guard let b = selected, let historyDir else { return }
        let alert = NSAlert()
        alert.messageText = "Keep \(b.name) as known-good?"
        alert.informativeText = "A copy goes in known-good, which build.sh never prunes. A label helps find it later."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "label, e.g. before-qmk-update"
        alert.accessoryView = field
        alert.addButton(withTitle: "Keep")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            let url = try FirmwareHistory.keep(b, label: field.stringValue, in: historyDir)
            log("Kept as \(url.lastPathComponent)")
            reload()
        } catch {
            log("Couldn't keep it: \(error.localizedDescription)")
        }
    }

    @objc private func trash() {
        guard let b = selected else { return }
        if [status.this, status.other].contains(where: { $0?.imageCrc != nil && $0?.imageCrc == b.imageCrc }) {
            log("\(b.name) is what a half runs: it's the way back to it, so it stays")
            return
        }
        for ext in ArchivedBuild.files where FileManager.default.fileExists(atPath: b.sibling(ext).path) {
            try? FileManager.default.trashItem(at: b.sibling(ext), resultingItemURL: nil)
        }
        log("Moved \(b.name) to the Trash")
        table.deselectAll(nil)
        reload()
    }
}

private extension FlashRun.Phase {
    var isFailure: Bool { if case .failed = self { return true } else { return false } }
}
