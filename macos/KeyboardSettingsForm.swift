import AppKit

/// The Settings tab's Keyboard section (custom-keycodes.md's phase 4; firmware 5.27.0): the hold mode, the tapping term
/// and the one-shot timeout, the user datablock's `hold_mode`, `tapping_term` and `oneshot_timeout`; and the global
/// trackball and haptic settings (2026-12-20), the kb word's `cpi_right`, `cpi_left`, `cpi_dragscroll` and the user
/// datablock's `haptic_effect`, what the config screen's `MOUSE` and `HAPTIC` tabs change. Read from the host's
/// `firmware-status.json` (the settings and their schema) every 2 s while the tab shows; Write & Restart Keyboard sends
/// `firmware-request.json`'s `write-settings` for the fields that changed, with `then_reboot` (the keyboard reads them
/// at boot), and follows it until the keyboard is back with them. The host writes the half on the cable, which uses
/// them. The other half keeps its own tap settings (improvements.md, an idea), but takes the CPIs and effects from the
/// half on the cable over the split link (the ui sync) and saves them too.
///
/// Their encoding (the firmware's `custom_keycodes.c`, `setting16`): `hold_mode` 1 byte, 0 the default (Vial), 1 Vial,
/// 2 QMK permissive; the two times 2 bytes little-endian, ms + 1, 0 the `config.h` default. A CPI is one byte of sensor
/// steps (`arcboard_mk22.c`'s `cpi_load`: the PMW3360's 100 CPI, 1 to 120), anything else the `config.h` default. An
/// effect is one byte per device in `enum haptic_device`'s order (ring, upper top, lower top, keys), the effect + 1
/// (`haptics.c`), 0 or past the library the default. `haptic_when` (firmware 5.38.0, T2; optional, so older firmware
/// still has the rest): when keys buzz past the bottom layer, 0 press (config.h's default), 1 both, 2 release, + 1.
final class KeyboardSettingsForm: NSObject, NSTextFieldDelegate {
    static let termRange = 50...1_000, termDefault = 225
    static let oneShotRange = 250...10_000, oneShotDefault = 2_000
    /// The PMW3360's (drivers/sensors/pmw3360.h); the defaults are the keymap config.h's, right, left, drag-scroll.
    static let cpiStep = 100, cpiRange = 100...12_000
    static let cpiDefaults = [500, 100, 100]
    static let cpiFields = ["cpi_right", "cpi_left", "cpi_dragscroll"]
    /// The keymap config.h's `HAPTIC_*_EFFECT`, every device's: sharp click 100.
    static let effectDefault = 4
    /// `haptic_effect`'s bytes, by `enum haptic_device`.
    enum Device: Int, CaseIterable { case ring, topUpper, topLower, keys }
    static let fieldNames = ["hold_mode", "tapping_term", "oneshot_timeout", "haptic_effect"] + cpiFields
    static let whenField = "haptic_when"

    let holdMode = ThemedSegmentedControl(labels: ["Vial", "QMK permissive"], trackingMode: .selectOne, target: nil, action: nil)
    let term = NSTextField()
    let termNote = NSTextField(labelWithString: "ms, \(KeyboardSettingsForm.termRange.lowerBound) to 1,000 (225 if empty)")
    let oneShot = NSTextField()
    let oneShotNote = NSTextField(labelWithString: "ms, \(KeyboardSettingsForm.oneShotRange.lowerBound) to 10,000 (2,000 if empty)")
    /// Right (the pointer), left (always scroll), drag-scroll (the right ball while `DRG_TOG` is on).
    let cpi = [NSTextField(), NSTextField(), NSTextField()]
    let cpiNotes = ["the pointer", "scrolling", "the right ball while drag-scroll is on"].enumerated().map { i, what in
        NSTextField(labelWithString: "CPI, \(what) (\(KeyboardSettingsForm.cpiDefaults[i]) if empty)")
    }
    /// By `Device`.
    let effects = Device.allCases.map { _ in ThemedPopUpButton() }
    /// When keys buzz, by `Haptics.whens`.
    let hapticWhen = ThemedSegmentedControl(labels: ["Press", "Press and release", "Release"], trackingMode: .selectOne, target: nil, action: nil)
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
        /// By `cpiFields`, in CPI.
        var cpi: [Int?]
        /// By `Device`, the effect's number.
        var effects: [Int?]
        /// When keys buzz (0 press, 1 both, 2 release); nil from firmware older than 5.38.0.
        var when: Int?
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
        for (i, f) in cpi.enumerated() {
            f.placeholderString = "\(Self.cpiDefaults[i])"
            f.toolTip = "Counts per inch, \(Self.cpiRange.lowerBound) to \(Self.cpiRange.upperBound.formatted()) "
                + "in steps of \(Self.cpiStep): "
                + "higher moves further for the same roll. The config screen's MOUSE tab changes the same setting"
        }
        for f in [term, oneShot] + cpi {
            f.delegate = self
            f.widthAnchor.constraint(equalToConstant: 80).isActive = true
        }
        for (device, popup) in zip(Device.allCases, effects) {
            popup.target = self
            popup.action = #selector(changed)
            popup.menu = Self.effectMenu()
            popup.toolTip = "The buzz for " + ["each step of the ring encoders", "each step of the upper top encoders",
                                               "each step of the lower top encoders", "each key press, and combos"][device.rawValue]
                + ". The config screen's HAPTIC tab changes the same setting, with its short names"
        }
        hapticWhen.target = self
        hapticWhen.action = #selector(changed)
        hapticWhen.toolTip = "When keys buzz: as they go down, as they come up, or both. A layer or key with its own (the Keyboard tab) "
            + "beats this. Firmware 5.38.0 and later"
        explain.stringValue = "Kept on the keyboard, in the half on the cable (which uses them), and read when it starts: "
            + "writing them restarts the keyboard, a few seconds without typing. The other half takes the trackball speeds and "
            + "buzzes from it, but keeps its own tap settings until the cable moves to it."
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

    /// Default, then every effect by number, each named as the app does with the config screen's name in its tooltip.
    private static func effectMenu() -> NSMenu {
        let menu = NSMenu()
        let fallback = HapticEffect.all[effectDefault]
        let first = NSMenuItem(title: "Default (\(fallback.name))", action: nil, keyEquivalent: "")
        first.tag = -1
        first.toolTip = "The firmware's config.h default"
        menu.addItem(first)
        menu.addItem(.separator())
        for e in HapticEffect.all {
            let item = NSMenuItem(title: "\(e.number)  \(e.name)", action: nil, keyEquivalent: "")
            item.tag = e.number
            item.toolTip = "\"\(e.screen)\" on the keyboard's config screen; DRV2605L_EFFECT_\(e.id)"
            menu.addItem(item)
        }
        return menu
    }

    func applyTheme() {
        for f in [term, oneShot] + cpi {
            f.font = Theme.field
            f.textColor = Theme.text
        }
        for note in [termNote, oneShotNote, explain] + cpiNotes {
            note.font = Theme.isPixel ? Theme.small : .systemFont(ofSize: NSFont.smallSystemFontSize)
            note.textColor = Theme.secondaryText
        }
        update()
    }

    // MARK: reading

    /// The keyboard's settings from firmware-status.json, and the form from them unless it has edits.
    func refresh() {
        let s = FirmwareStatus.read(dir: dir)
        fields = Dictionary(s.fields.filter { Self.fieldNames.contains($0.name) || $0.name == Self.whenField }.map { ($0.name, $0) },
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
        } else if !Self.fieldNames.allSatisfy({ fields[$0] != nil }) {
            unavailable = "The keyboard's firmware doesn't list all of these settings: they're in 5.27.0 and later."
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
        guard let mode = bytes("hold_mode"), let t = bytes("tapping_term"), let o = bytes("oneshot_timeout"), t.count == 2, o.count == 2,
              let haptic = bytes("haptic_effect"), haptic.count == Device.allCases.count else {
            return nil
        }
        var cpi: [Int?] = []
        for name in Self.cpiFields {
            guard let b = bytes(name), b.count == 1 else { return nil }
            let steps = Int(b[0])
            cpi.append(Self.cpiRange.contains(steps * Self.cpiStep) ? steps * Self.cpiStep : nil) // as cpi_load reads it
        }
        let effects = haptic.map { (1...HapticEffect.all.count).contains(Int($0)) ? Int($0) - 1 : nil } // as haptics_post_init
        func ms(_ b: [UInt8], _ range: ClosedRange<Int>) -> Int? {
            let stored = Int(b[0]) | Int(b[1]) << 8
            return stored == 0 ? nil : min(max(stored - 1, range.lowerBound), range.upperBound) // as the firmware clamps it
        }
        // as haptics_post_init: 0 or past the three the default, press
        let when = bytes(Self.whenField).flatMap(\.first).map { (1...3).contains($0) ? Int($0) - 1 : 0 }
        return Values(holdMode: mode.first == 2 ? 2 : 1, term: ms(t, Self.termRange), oneShot: ms(o, Self.oneShotRange), cpi: cpi,
                      effects: effects, when: when)
    }

    private func show(_ v: Values) {
        holdMode.selectedSegment = v.holdMode == 2 ? 1 : 0
        term.stringValue = v.term.map(String.init) ?? ""
        oneShot.stringValue = v.oneShot.map(String.init) ?? ""
        for (field, value) in zip(cpi, v.cpi) { field.stringValue = value.map(String.init) ?? "" }
        for (popup, value) in zip(effects, v.effects) { popup.selectItem(withTag: value ?? -1) }
        hapticWhen.selectedSegment = v.when ?? 0
    }

    private func values() -> Values {
        let n = { (f: NSTextField) in Int(f.stringValue.trimmingCharacters(in: .whitespaces)) }
        return Values(holdMode: holdMode.selectedSegment == 1 ? 2 : 1, term: n(term), oneShot: n(oneShot), cpi: cpi.map(n),
                      effects: effects.map { $0.selectedTag() < 0 ? nil : $0.selectedTag() },
                      when: keyboard?.when == nil ? nil : max(0, hapticWhen.selectedSegment))
    }

    private func problem() -> String? {
        for (field, name, range) in [(term, "The tapping term", Self.termRange), (oneShot, "The one-shot timeout", Self.oneShotRange)] {
            let text = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            guard let ms = Int(text), range.contains(ms) else {
                return "\(name) must be a whole number of ms from \(range.lowerBound) to \(range.upperBound.formatted()), or empty for the default."
            }
        }
        for (field, name) in zip(cpi, ["The right trackball's CPI", "The left trackball's CPI", "The drag-scroll CPI"]) {
            let text = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            guard let value = Int(text), Self.cpiRange.contains(value), value % Self.cpiStep == 0 else {
                return "\(name) must be \(Self.cpiRange.lowerBound) to \(Self.cpiRange.upperBound.formatted()) "
                    + "in steps of \(Self.cpiStep), "
                    + "or empty for the default."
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
        for (i, name) in Self.cpiFields.enumerated() where v.cpi[i] != keyboard.cpi[i] {
            if let f = fields[name] { writes.append(["offset": f.offset, "hex": String(format: "%02x", (v.cpi[i] ?? 0) / Self.cpiStep)]) }
        }
        for device in Device.allCases where v.effects[device.rawValue] != keyboard.effects[device.rawValue] {
            // one byte each, so a device left alone keeps following config.h's default, as the config screen does
            if let f = fields["haptic_effect"] {
                let stored = v.effects[device.rawValue].map { $0 + 1 } ?? 0
                writes.append(["offset": f.offset + device.rawValue, "hex": String(format: "%02x", stored)])
            }
        }
        if v.when != keyboard.when, let when = v.when, let f = fields[Self.whenField] {
            writes.append(["offset": f.offset, "hex": String(format: "%02x", when + 1)])
        }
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
        for c in [holdMode, term, oneShot] + cpi + effects as [NSControl] { c.isEnabled = available }
        hapticWhen.isEnabled = available && keyboard?.when != nil
        if keyboard != nil, keyboard?.when == nil { hapticWhen.toolTip = "The keyboard's firmware is older than 5.38.0, which buzzes on press only" }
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
