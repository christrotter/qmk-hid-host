import AppKit

/// The Settings tab's Keyboard section (custom-keycodes.md's phase 4; firmware 5.27.0): the hold mode, the tapping term
/// and the one-shot timeout, the user datablock's `hold_mode`, `tapping_term` and `oneshot_timeout`. Read from the host's
/// `firmware-status.json` (the settings and their schema) every 2 s while the tab shows; Write & Restart Keyboard sends
/// `firmware-request.json`'s `write-settings` for the fields that changed, with `then_reboot` (the keyboard reads them
/// at boot), and follows it until the keyboard is back with them. The host writes the half on the cable, which uses
/// them; the other half keeps its own (improvements.md, an idea).
///
/// Their encoding (the firmware's `custom_keycodes.c`, `setting16`): `hold_mode` 1 byte, 0 the default (Vial), 1 Vial,
/// 2 QMK permissive; the two times 2 bytes little-endian, ms + 1, 0 the `config.h` default.
final class KeyboardSettingsForm: NSObject, NSTextFieldDelegate {
    static let termRange = 50...1_000, termDefault = 225
    static let oneShotRange = 250...10_000, oneShotDefault = 2_000

    let holdMode = ThemedSegmentedControl(labels: ["Vial", "QMK permissive"], trackingMode: .selectOne, target: nil, action: nil)
    let term = NSTextField()
    let termNote = NSTextField(labelWithString: "ms, \(KeyboardSettingsForm.termRange.lowerBound) to 1,000 (225 if empty)")
    let oneShot = NSTextField()
    let oneShotNote = NSTextField(labelWithString: "ms, \(KeyboardSettingsForm.oneShotRange.lowerBound) to 10,000 (2,000 if empty)")
    let explain = NSTextField(wrappingLabelWithString: "")
    let status = spacerLabel()
    let revert = ThemedButton(title: "Revert", target: nil, action: nil)
    let write = ThemedButton(title: "Write & Restart Keyboard", target: nil, action: nil)
    var dirtyChanged: () -> Void = {}

    /// What the keyboard has, and what the form shows: the hold mode (1 Vial, 2 permissive) and the two times in ms,
    /// nil for the default.
    private struct Values: Equatable {
        var holdMode: Int
        var term: Int?
        var oneShot: Int?
    }

    private enum Phase {
        case idle
        /// The host hasn't answered the request yet.
        case writing(id: String, target: Values, since: Date)
        /// Written and rebooting: waiting for the keyboard to go (the reboot) and come back with them.
        case restarting(target: Values, since: Date, side: String, sawGone: Bool)
    }

    private let dir: URL
    private var keyboard: Values?
    private var fields: [String: SettingsField] = [:]
    private var side: String?
    private var unavailable: String?
    private var phase = Phase.idle
    private var timer: Timer?
    /// The last write's result, kept until the tab is left or the form changes.
    private var result: (text: String, problem: Bool)?

    init(configDir: URL) {
        dir = configDir
        super.init()
        holdMode.target = self
        holdMode.action = #selector(changed)
        holdMode.toolTip = "When a press counts as a hold. Vial: the key still down at the term. QMK permissive: also when another key "
            + "is pressed and let go while it's down. A keycode with a hold mode of its own (the Keycodes tab) keeps it."
        holdMode.setToolTip("Only the time counts; a key pressed meanwhile waits until it's decided", forSegment: 0)
        holdMode.setToolTip("Holding it while you tap another key counts as held too, before the term", forSegment: 1)
        term.placeholderString = "\(Self.termDefault)"
        term.toolTip = "How long a mod-tap, layer-tap or tap / hold must be down to count as held, unless it has a term of its own"
        oneShot.placeholderString = "\(Self.oneShotDefault)"
        oneShot.toolTip = "How long a one-shot key waits for the next key before it lets go"
        for f in [term, oneShot] {
            f.delegate = self
            f.widthAnchor.constraint(equalToConstant: 80).isActive = true
        }
        explain.stringValue = "Kept on the keyboard, in the half on the cable (which uses them), and read when it starts: "
            + "writing them restarts the keyboard, a few seconds without typing. The other half keeps its own until the cable moves to it."
        revert.target = self
        revert.action = #selector(revertClicked)
        write.target = self
        write.action = #selector(writeClicked)
        write.toolTip = "Writes the changed settings to the half on the cable, reads them back, and restarts the keyboard"
        refresh()
    }

    var isDirty: Bool { keyboard.map { values() != $0 } ?? false }

    func didShow() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }

    func didHide() {
        timer?.invalidate()
        timer = nil
        if case .idle = phase { result = nil }
    }

    func confirmDiscard() -> Bool {
        guard isDirty else { return true }
        let alert = NSAlert()
        alert.messageText = "Discard the keyboard settings you haven't written?"
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func applyTheme() {
        for f in [term, oneShot] {
            f.font = Theme.field
            f.textColor = Theme.text
        }
        for note in [termNote, oneShotNote, explain] {
            note.font = Theme.isPixel ? Theme.small : .systemFont(ofSize: NSFont.smallSystemFontSize)
            note.textColor = Theme.secondaryText
        }
        update()
    }

    // MARK: reading

    /// The keyboard's settings from firmware-status.json, and the form from them unless it has edits.
    func refresh() {
        let s = FirmwareStatus.read(dir: dir)
        fields = Dictionary(s.fields.filter { ["hold_mode", "tapping_term", "oneshot_timeout"].contains($0.name) }.map { ($0.name, $0) },
                            uniquingKeysWith: { a, _ in a })
        side = s.this?.side
        let before = keyboard
        keyboard = nil
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent(FlashRunFlag.file).path) {
            unavailable = "Not while a flash runs (Build & Flash)."
        } else if s.keyboard == "no host" {
            unavailable = "The host hasn't said anything about the keyboard yet: is it running (the top of this tab)?"
        } else if s.keyboard == "offline" {
            unavailable = "No keyboard connected."
        } else if s.keyboard == "unsupported" {
            unavailable = "The keyboard's firmware is older than 5.12.0, which can't have its settings read or written."
        } else if s.keyboard != "ok" || s.settings == nil {
            unavailable = s.settingsError.map { "The keyboard's settings couldn't be read: \($0)" } ?? "Reading the keyboard's settings…"
        } else if fields.count < 3 {
            unavailable = "The keyboard's firmware has no tap settings: they're in 5.27.0 and later."
        } else if let settings = s.settings, let v = decode(settings) {
            unavailable = nil
            keyboard = v
        } else {
            unavailable = "The keyboard's settings are shorter than its schema says."
        }
        follow(s)
        if let keyboard, case .idle = phase, !isDirtyAgainst(before) { show(keyboard) }
        update()
    }

    /// The form had no edits against what the keyboard had before this read, so it can take the new values.
    private func isDirtyAgainst(_ before: Values?) -> Bool { before.map { values() != $0 } ?? false }

    private func decode(_ settings: Data) -> Values? {
        func bytes(_ name: String) -> [UInt8]? {
            guard let f = fields[name], f.offset + f.size <= settings.count else { return nil }
            return [UInt8](settings.subdata(in: f.offset..<f.offset + f.size))
        }
        guard let mode = bytes("hold_mode"), let t = bytes("tapping_term"), let o = bytes("oneshot_timeout"), t.count == 2, o.count == 2 else {
            return nil
        }
        func ms(_ b: [UInt8], _ range: ClosedRange<Int>) -> Int? {
            let stored = Int(b[0]) | Int(b[1]) << 8
            return stored == 0 ? nil : min(max(stored - 1, range.lowerBound), range.upperBound) // as the firmware clamps it
        }
        return Values(holdMode: mode.first == 2 ? 2 : 1, term: ms(t, Self.termRange), oneShot: ms(o, Self.oneShotRange))
    }

    private func show(_ v: Values) {
        holdMode.selectedSegment = v.holdMode == 2 ? 1 : 0
        term.stringValue = v.term.map(String.init) ?? ""
        oneShot.stringValue = v.oneShot.map(String.init) ?? ""
    }

    private func values() -> Values {
        let n = { (f: NSTextField) in Int(f.stringValue.trimmingCharacters(in: .whitespaces)) }
        return Values(holdMode: holdMode.selectedSegment == 1 ? 2 : 1, term: n(term), oneShot: n(oneShot))
    }

    private func problem() -> String? {
        for (field, name, range) in [(term, "The tapping term", Self.termRange), (oneShot, "The one-shot timeout", Self.oneShotRange)] {
            let text = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            guard let ms = Int(text), range.contains(ms) else {
                return "\(name) must be a whole number of ms from \(range.lowerBound) to \(range.upperBound.formatted()), or empty for the default."
            }
        }
        return nil
    }

    // MARK: writing

    @objc private func writeClicked() {
        guard let keyboard, isDirty, problem() == nil, let side else { return }
        let v = values()
        func le(_ ms: Int?) -> String { ms.map { hexString(Data([UInt8((($0 + 1) & 0xFF)), UInt8(($0 + 1) >> 8)])) } ?? "0000" }
        var writes: [[String: Any]] = []
        if v.holdMode != keyboard.holdMode, let f = fields["hold_mode"] { writes.append(["offset": f.offset, "hex": String(format: "%02x", v.holdMode)]) }
        if v.term != keyboard.term, let f = fields["tapping_term"] { writes.append(["offset": f.offset, "hex": le(v.term)]) }
        if v.oneShot != keyboard.oneShot, let f = fields["oneshot_timeout"] { writes.append(["offset": f.offset, "hex": le(v.oneShot)]) }
        guard !writes.isEmpty else { return }
        let id = FirmwareRequest.send(dir: dir, action: "write-settings", side: side, extra: ["writes": writes, "then_reboot": true])
        phase = .writing(id: id, target: v, since: Date())
        result = nil
        update()
    }

    /// A write in progress: the host's answer, then the keyboard back with the settings.
    private func follow(_ s: FirmwareStatus) {
        switch phase {
        case .idle:
            return
        case .writing(let id, let target, let since):
            if let r = s.request, r["id"] as? String == id {
                if r["ok"] as? Bool == true {
                    phase = .restarting(target: target, since: Date(), side: side ?? "connected", sawGone: false)
                } else {
                    finish("Not written: \(r["error"] as? String ?? "the host said no"). The keyboard wasn't restarted.", problem: true)
                }
            } else if Date().timeIntervalSince(since) > 10 {
                finish("The host didn't answer within 10 s, so nothing was written: is it running (the top of this tab)?", problem: true)
            }
        case .restarting(let target, let since, let side, var sawGone):
            // the host's answer already shows the settings read back, so it's the keyboard going (offline, asking)
            // and coming back with them, read again on its connect, that says the restart happened
            if keyboard == nil {
                sawGone = true
                phase = .restarting(target: target, since: since, side: side, sawGone: true)
            }
            if sawGone, keyboard == target {
                let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
                finish("Written to the \(side) half, read back, and the keyboard restarted with them (\(time)).", problem: false)
                show(target)
            } else if Date().timeIntervalSince(since) > 45 {
                finish(sawGone ? "Written and read back, but the keyboard hasn't come back with them after 45 s: see the Logs tab."
                       : "Written and read back, but the keyboard didn't seem to restart, so it may not use them yet: unplug it and plug it back in.",
                       problem: true)
            }
        }
    }

    private func finish(_ text: String, problem: Bool) {
        phase = .idle
        result = (text, problem)
    }

    @objc private func revertClicked() {
        result = nil
        if let keyboard { show(keyboard) }
        update()
    }

    @objc private func changed() {
        result = nil
        update()
    }

    func controlTextDidChange(_ obj: Notification) { changed() }

    private func update() {
        let busy: Bool
        switch phase {
        case .idle: busy = false
        default: busy = true
        }
        let available = keyboard != nil && !busy
        for c in [holdMode, term, oneShot] as [NSControl] { c.isEnabled = available }
        let dirty = isDirty, problem = self.problem()
        write.isEnabled = available && dirty && problem == nil
        write.wantsAttention = write.isEnabled
        revert.isEnabled = available && dirty
        let text: String, bad: Bool
        switch phase {
        case .writing: (text, bad) = ("Writing them to the \(side ?? "connected") half…", false)
        case .restarting: (text, bad) = ("Written and read back. The keyboard is restarting…", false)
        case .idle:
            if let unavailable { (text, bad) = (unavailable, keyboard == nil && !unavailable.hasPrefix("Reading")) }
            else if let problem { (text, bad) = (problem, true) }
            else if dirty { (text, bad) = ("Not written yet: Write & Restart Keyboard.", false) }
            else if let result { (text, bad) = result }
            else { (text, bad) = (side.map { "As the \($0) half has them." } ?? "", false) }
        }
        status.stringValue = text
        status.textColor = bad ? Theme.problem : Theme.secondaryText
        dirtyChanged()
    }
}
