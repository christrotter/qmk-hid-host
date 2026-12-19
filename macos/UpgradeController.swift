import AppKit

/// Upgrade… from Settings' devices list (the firmware's board-templates.md, phase 4): the board's template version, the
/// one to take (the newest by default) with its changelog, the cells that take the new default by themselves, and a
/// Yes / No for each cell both the board and the template changed. Apply writes the board (layers.json), which the
/// host puts on the keyboard as it does a save; one undo.
final class UpgradeController: NSViewController {
    var popover: NSPopover?
    var done: (String) -> Void = { _ in }

    private let template: BoardTemplate
    private let undo: UndoManager?
    private let preferred: String?
    private let versions: [TemplateVersion]
    private let fromPopup = ThemedPopUpButton(frame: .zero, pullsDown: false)
    private let toPopup = ThemedPopUpButton(frame: .zero, pullsDown: false)
    private let notes = NSTextField(wrappingLabelWithString: "")
    private let takenField = NSTextField(wrappingLabelWithString: "")
    private let clashList = NSStackView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let apply = ThemedButton(title: "Apply", target: nil, action: nil)
    private var merge: TemplateMerge?
    private var answers: [String: Bool] = [:] // cell: yes (the template's) or no (the board's)
    private var controls: [String: ThemedSegmentedControl] = [:]
    private static let width: CGFloat = 560

    init(template: BoardTemplate, preferred: String?, undo: UndoManager?) {
        self.template = template
        self.preferred = preferred
        self.undo = undo
        versions = BoardTemplates.versions(template.id)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func label(_ text: String, bold: Bool = false) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = bold ? Theme.heading : Theme.label
        l.textColor = Theme.text
        return l
    }

    override func loadView() {
        let title = label("Upgrade the board: \(template.name)", bold: true)
        fromPopup.target = self
        fromPopup.action = #selector(changed)
        toPopup.target = self
        toPopup.action = #selector(changed)
        for f in [notes, takenField, message] {
            f.font = Theme.label
            f.textColor = Theme.secondaryText
            f.preferredMaxLayoutWidth = Self.width
        }
        message.textColor = Theme.problem
        clashList.orientation = .vertical
        clashList.alignment = .leading
        clashList.spacing = 6
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let clip = FlippedView()
        clip.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(clashList)
        clashList.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            clashList.topAnchor.constraint(equalTo: clip.topAnchor), clashList.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            clashList.trailingAnchor.constraint(equalTo: clip.trailingAnchor), clashList.bottomAnchor.constraint(equalTo: clip.bottomAnchor),
        ])
        scroll.documentView = clip
        clip.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        scroll.heightAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
        let fit = scroll.heightAnchor.constraint(equalTo: clashList.heightAnchor)
        fit.priority = .defaultHigh
        fit.isActive = true
        scroll.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        apply.target = self
        apply.action = #selector(applyClicked)
        apply.isPrimary = true
        let cancel = ThemedButton(title: "Cancel", target: self, action: #selector(cancelClicked))
        cancel.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [NSView(), cancel, apply])
        let from = NSStackView(views: [label("From"), fromPopup, label("To"), toPopup])
        from.spacing = 8
        let stack = NSStackView(views: [title, from, notes, takenField, scroll, message, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        buttons.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        view = stack
        fillFrom()
        changed()
    }

    /// The board's version, or every version when the board names none: the one whose cells match it best first.
    private func fillFrom() {
        fromPopup.removeAllItems()
        let board = BoardTemplates.board
        if let v = board?.version, board?.id == template.id {
            fromPopup.addItem(withTitle: v)
            fromPopup.isEnabled = false
            return
        }
        let mine = board.map { TemplateMerge.cells($0.doc) } ?? [:]
        let scored = versions.map { v -> (TemplateVersion, Int) in
            let theirs = TemplateMerge.cells(v.doc)
            return (v, theirs.filter { TemplateMerge.same(mine[$0.key], $0.value) }.count)
        }
        let best = scored.max { $0.1 < $1.1 }?.0.version
        for v in versions { fromPopup.addItem(withTitle: v.version + (v.version == best ? " (matches best)" : "")) }
        fromPopup.lastItem?.representedObject = nil
        if let best, let i = versions.firstIndex(where: { $0.version == best }) { fromPopup.selectItem(at: i) }
        fromPopup.isEnabled = true
    }

    private var fromVersion: String? {
        fromPopup.titleOfSelectedItem?.components(separatedBy: " ").first
    }

    @objc private func changed() {
        let from = fromVersion ?? ""
        // the versions after the board's, newest first; the one asked for (a new device's) or the newest picked
        let later = versions.filter { BoardTemplates.newer($0.version, than: from) }
        let keep = toPopup.titleOfSelectedItem
        toPopup.removeAllItems()
        for v in later { toPopup.addItem(withTitle: v.version) }
        if let keep, later.contains(where: { $0.version == keep }) { toPopup.selectItem(withTitle: keep) }
        else if let preferred, later.contains(where: { $0.version == preferred }) { toPopup.selectItem(withTitle: preferred) }
        toPopup.isEnabled = !later.isEmpty
        guard let to = toPopup.titleOfSelectedItem, let theirs = versions.first(where: { $0.version == to }),
              let base = versions.first(where: { $0.version == from }), let board = BoardTemplates.board else {
            merge = nil
            notes.stringValue = later.isEmpty ? "The board is on the newest version, \(from)." : ""
            takenField.stringValue = ""
            showClashes()
            return
        }
        // each version's changelog lines from the board's to the one picked
        let between = later.filter { !BoardTemplates.newer($0.version, than: to) }.reversed()
        notes.stringValue = between.map { v in
            let text = BoardTemplates.changelog(template.id, v.version)
            return "\(v.version) (\(v.date)): " + (text.isEmpty ? "no changelog lines" : text.replacingOccurrences(of: "\n", with: " "))
        }.joined(separator: "\n")
        let m = TemplateMerge(base: base.doc, theirs: theirs.doc, mine: board.doc)
        merge = m
        answers = answers.filter { cell, _ in m.clashes.contains { $0.cell == cell } }
        let names = m.taken.map(\.cell)
        takenField.stringValue = names.isEmpty ? "No keys take the new defaults by themselves."
            : "\(names.count == 1 ? "1 key takes" : "\(names.count) keys take") the new default by itself (you hadn't changed \(names.count == 1 ? "it" : "them")): "
                + names.prefix(12).joined(separator: ", ") + (names.count > 12 ? ", …" : "")
        showClashes()
    }

    private static func describe(_ v: Any?) -> String {
        guard let v else { return "nothing" }
        if let s = v as? String { return s }
        guard let data = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .fragmentsAllowed]) else { return "\(v)" }
        return String(decoding: data, as: UTF8.self)
    }

    /// A row per clash: the cell, yours and the template's, and Yes (take the template's) / No (keep yours).
    private func showClashes() {
        clashList.arrangedSubviews.forEach { $0.removeFromSuperview() }
        controls = [:]
        guard let merge else { return update() }
        if !merge.clashes.isEmpty {
            clashList.addArrangedSubview(label("Keys you changed that this version changes too: take the template's?", bold: false))
        }
        for clash in merge.clashes {
            let name = label(clash.cell)
            name.widthAnchor.constraint(equalToConstant: 170).isActive = true
            let what = NSTextField(wrappingLabelWithString: "yours \(Self.describe(clash.mine)), the template's \(Self.describe(clash.theirs))")
            what.font = Theme.label
            what.textColor = Theme.secondaryText
            what.preferredMaxLayoutWidth = 250
            let pick = ThemedSegmentedControl(labels: ["Yes", "No"], trackingMode: .selectOne, target: self, action: #selector(answered(_:)))
            pick.toolTip = "Yes: take the template's. No: keep yours."
            if let a = answers[clash.cell] { pick.selectedSegment = a ? 0 : 1 }
            controls[clash.cell] = pick
            let row = NSStackView(views: [name, what, NSView(), pick])
            row.spacing = 8
            row.widthAnchor.constraint(equalToConstant: Self.width - 16).isActive = true
            clashList.addArrangedSubview(row)
        }
        update()
    }

    @objc private func answered(_ sender: ThemedSegmentedControl) {
        guard let cell = controls.first(where: { $0.value === sender })?.key else { return }
        answers[cell] = sender.selectedSegment == 0
        update()
    }

    private func update() {
        guard let merge else {
            apply.isEnabled = false
            message.stringValue = ""
            return
        }
        let open = merge.clashes.filter { answers[$0.cell] == nil }.count
        if !merge.otherLayers.isEmpty {
            message.stringValue = "This version adds or takes away layers (\(merge.otherLayers.joined(separator: ", "))): flash a build of it, and the flash brings them in."
        } else if open > 0 {
            message.stringValue = open == 1 ? "Answer the key above: Yes or No." : "Answer the \(open) keys above: Yes or No."
        } else {
            message.stringValue = ""
        }
        apply.title = toPopup.titleOfSelectedItem.map { "Apply \($0)" } ?? "Apply"
        apply.isEnabled = open == 0 && merge.otherLayers.isEmpty
    }

    @objc private func applyClicked() {
        guard let merge, apply.isEnabled, let to = toPopup.titleOfSelectedItem, let board = BoardTemplates.board,
              let before = try? Data(contentsOf: board.url) else { return }
        let yes = Set(answers.filter(\.value).map(\.key))
        let out = merge.apply(to: board.doc, yes: yes, template: (template.id, to))
        do {
            try LayerFile.write(out, to: board.url)
        } catch {
            message.stringValue = "Not upgraded: \(error.localizedDescription)"
            return
        }
        let url = board.url
        // the keys that came in, marked on the board until cleared
        let marksBefore = BoardMarks.raw
        let came = TemplateMerge.cells(out)
        let keys = merge.taken.map(\.cell) + yes.sorted()
        BoardMarks.write(reason: "the upgrade to \(template.name) \(to)",
                         cells: Dictionary(keys.compactMap { k in came[k].map { (k, $0) } }, uniquingKeysWith: { a, _ in a }))
        undo?.registerUndo(withTarget: self) { _ in
            try? before.write(to: url, options: .atomic)
            BoardMarks.restore(marksBefore)
        }
        undo?.setActionName("Upgrade to \(template.name) \(to)")
        let n = merge.taken.count + yes.count
        done("The board is on \(template.name) \(to): \(n == 1 ? "1 key" : "\(n) keys") took its defaults, \(merge.clashes.count - yes.count) of yours kept. The host puts it on the keyboard.")
        popover?.close()
    }

    @objc private func cancelClicked() { popover?.close() }
}

/// A new device's board: which template and version it's made from (the newest by default), or none (pedals, or a
/// device without one). Asked when a device is added in Settings' devices list.
final class NewDeviceTemplateController: NSViewController {
    var popover: NSPopover?
    var chosen: ((id: String, version: String)?) -> Void = { _ in }
    private let templatePopup = ThemedPopUpButton(frame: .zero, pullsDown: false)
    private let versionPopup = ThemedPopUpButton(frame: .zero, pullsDown: false)
    private let templates = BoardTemplates.available

    override func loadView() {
        let title = NSTextField(labelWithString: "Which template is the new device's board made from?")
        title.font = Theme.heading
        title.textColor = Theme.text
        templatePopup.addItem(withTitle: "None: pedals, or a device without one")
        for t in templates { templatePopup.addItem(withTitle: t.name) }
        if !templates.isEmpty { templatePopup.selectItem(at: 1) }
        templatePopup.target = self
        templatePopup.action = #selector(templatePicked)
        let ok = ThemedButton(title: "OK", target: self, action: #selector(okClicked))
        ok.isPrimary = true
        ok.keyEquivalent = "\r"
        let row = NSStackView(views: [templatePopup, versionPopup, ok])
        row.spacing = 8
        let stack = NSStackView(views: [title, row])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        view = stack
        templatePicked()
    }

    private var template: BoardTemplate? {
        let i = templatePopup.indexOfSelectedItem - 1
        return i >= 0 && i < templates.count ? templates[i] : nil
    }

    @objc private func templatePicked() {
        versionPopup.removeAllItems()
        guard let template else {
            versionPopup.isHidden = true
            return
        }
        versionPopup.isHidden = false
        let versions = BoardTemplates.versions(template.id).map(\.version)
        // the newest released, else the file's own (not yet committed)
        for v in versions.isEmpty ? [template.version] : versions { versionPopup.addItem(withTitle: v) }
        versionPopup.selectItem(at: 0)
    }

    @objc private func okClicked() {
        chosen(template.flatMap { t in versionPopup.titleOfSelectedItem.map { (t.id, $0) } })
        popover?.close()
    }
}
