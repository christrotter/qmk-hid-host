import AppKit

// The key editor's Animate section (the firmware's led-animations.md, R1): a led's animation on a base layer, its
// preset from the board's (layers.json's `animations`) and this key's own speed, depth and stagger over it. A tuned
// field is kept on the cell (the user, 2026-12-20: a key's tuning sits on its cell); one set back to the preset's goes.

/// A led's animation, as the editor shows it.
struct KeyEditorAnim {
    var preset: String? // nil: not animated
    var presets: [String] // the board's, by name
    var effectWords: String // what the preset does
    var period: Int
    var depth: Int
    var stagger: Bool
    var tuned: Set<String> // the fields the cell sets itself
    /// An encoder's turn style (R4, firmware 5.33.0): `___t___`, `sides` or `meter`; nil for anything else, which hides
    /// the Turn row.
    var turn: String? = nil
}

extension KeyEditorSource {
    func editorAnim(led: Int) -> KeyEditorAnim? { nil }
    func editorSetAnim(preset: String?, tuning: [String: Any], led: Int) {}
    func editorSetTurn(_ turn: String) {}
}

final class AnimationControls: NSObject, NSTextFieldDelegate {
    let view = NSStackView()
    /// The change: a preset (nil: none) and the tuning for it.
    var onChange: (String?, [String: Any]) -> Void = { _, _ in }
    /// An encoder's turn style chosen.
    var onTurn: (String) -> Void = { _ in }
    /// The Turn row's choices, as layers.json has them.
    static let turns = ["sides", "meter", "___t___"]

    private let animate = NSButton(checkboxWithTitle: "Animate", target: nil, action: nil)
    private let presetPopup = ThemedPopUpButton()
    private let words = NSTextField(labelWithString: "")
    private let periodLabel = NSTextField(labelWithString: "Cycle")
    private let periodField = NSTextField()
    private let periodStepper = NSStepper()
    private let periodUnit = NSTextField(labelWithString: "ms")
    private let depthLabel = NSTextField(labelWithString: "Depth")
    private let depthField = NSTextField()
    private let depthStepper = NSStepper()
    private let depthUnit = NSTextField(labelWithString: "%")
    private let stagger = NSButton(checkboxWithTitle: "Stagger", target: nil, action: nil)
    private lazy var presetButton = ThemedButton(title: "Preset's", target: self, action: #selector(usePreset))
    private lazy var tuningRow = NSStackView(views: [periodLabel, periodField, periodStepper, periodUnit, depthLabel, depthField, depthStepper,
                                                     depthUnit, stagger, presetButton])
    private let turnLabel = NSTextField(labelWithString: "Turn")
    private let turnControl = ThemedSegmentedControl()
    private lazy var turnRow = NSStackView(views: [turnLabel, turnControl])
    private var shown: KeyEditorAnim?

    override init() {
        super.init()
        animate.target = self
        animate.action = #selector(animateToggled)
        animate.toolTip = "Animate this key's led, as set on this layer (it shows while this layer gives the key its colour)"
        presetPopup.target = self
        presetPopup.action = #selector(presetChosen)
        presetPopup.toolTip = "The board's animation presets (layers.json's animations)"
        for (field, stepper, range, step) in [(periodField, periodStepper, LedAnims.periodRange, 100.0), (depthField, depthStepper, 0...100, 5.0)] {
            field.delegate = self
            field.alignment = .right
            field.widthAnchor.constraint(equalToConstant: 58).isActive = true
            stepper.minValue = Double(range.lowerBound)
            stepper.maxValue = Double(range.upperBound)
            stepper.increment = step
            stepper.valueWraps = false
            stepper.target = self
            stepper.action = #selector(stepped(_:))
        }
        periodField.toolTip = "One cycle, in ms (\(LedAnims.periodRange.lowerBound)-\(LedAnims.periodRange.upperBound)): for construction, both colours"
        depthField.toolTip = "How far it fades (0-100%): towards black, or the preset's second colour"
        stagger.target = self
        stagger.action = #selector(staggerToggled)
        stagger.toolTip = "Off: every led with this animation is in step. On: each starts a little later, left to right across the board"
        presetButton.toolTip = "Drop this key's own speed, depth and stagger: the preset's again"
        turnControl.segmentCount = 3
        for (i, label) in ["Sides", "Meter", "Transparent"].enumerated() { turnControl.setLabel(label, forSegment: i) }
        turnControl.trackingMode = .selectOne
        turnControl.target = self
        turnControl.action = #selector(turnChosen)
        turnControl.toolTip = "Sides: the side the turn heads to fades to its colour. Meter: a bar that fills as fast as it turns, "
            + "and empties when it stops. Transparent: the layer below's"
        turnRow.spacing = 8
        turnRow.alignment = .centerY
        words.lineBreakMode = .byTruncatingTail
        let top = NSStackView(views: [animate, presetPopup, words])
        top.spacing = 8
        top.alignment = .firstBaseline
        tuningRow.spacing = 4
        tuningRow.alignment = .centerY
        tuningRow.setCustomSpacing(12, after: periodUnit)
        tuningRow.setCustomSpacing(12, after: depthUnit)
        tuningRow.setCustomSpacing(12, after: stagger)
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 6
        view.addArrangedSubview(top)
        view.addArrangedSubview(tuningRow)
        view.addArrangedSubview(turnRow)
        restyle()
    }

    /// What the Animate checkbox says it does.
    var animateTip: String {
        get { animate.toolTip ?? "" }
        set { animate.toolTip = newValue }
    }

    func restyle() {
        for f in [words, periodLabel, periodUnit, depthLabel, depthUnit, turnLabel] {
            f.font = Theme.label
            f.textColor = f === words ? Theme.secondaryText : Theme.text
        }
        for f in [periodField, depthField] { f.font = Theme.field }
        for b in [animate, stagger] { b.font = Theme.label }
    }

    func show(_ anim: KeyEditorAnim?) {
        shown = anim
        view.isHidden = anim == nil
        guard let anim else { return }
        let on = anim.preset != nil
        animate.state = on ? .on : .off
        animate.isEnabled = !anim.presets.isEmpty
        presetPopup.removeAllItems()
        presetPopup.addItems(withTitles: anim.presets)
        if let p = anim.preset {
            if !anim.presets.contains(p) { presetPopup.addItem(withTitle: p) } // a cell naming one the board hasn't got
            presetPopup.selectItem(withTitle: p)
        }
        presetPopup.isEnabled = on
        words.stringValue = anim.presets.isEmpty ? "No presets in this board's layers.json" : on ? anim.effectWords : ""
        tuningRow.isHidden = !on
        periodField.stringValue = "\(anim.period)"
        periodStepper.integerValue = anim.period
        depthField.stringValue = "\(anim.depth)"
        depthStepper.integerValue = anim.depth
        stagger.state = anim.stagger ? .on : .off
        // a field the key sets itself is in bold, the preset's plain
        let bold = NSFontManager.shared.convert(Theme.field, toHaveTrait: .boldFontMask)
        periodField.font = anim.tuned.contains("period") ? bold : Theme.field
        depthField.font = anim.tuned.contains("depth") ? bold : Theme.field
        stagger.font = anim.tuned.contains("stagger") ? NSFontManager.shared.convert(Theme.label, toHaveTrait: .boldFontMask) : Theme.label
        presetButton.isEnabled = !anim.tuned.isEmpty
        turnRow.isHidden = anim.turn == nil
        turnControl.selectedSegment = Self.turns.firstIndex(of: anim.turn ?? "") ?? 2
    }

    @objc private func turnChosen() {
        guard turnControl.selectedSegment >= 0 else { return }
        onTurn(Self.turns[turnControl.selectedSegment])
    }

    // the tuning as shown, with one field changed
    private func tuning(_ key: String? = nil, _ value: Any? = nil) -> [String: Any] {
        guard let anim = shown else { return [:] }
        var out: [String: Any] = ["period": anim.period, "depth": anim.depth, "stagger": anim.stagger]
        if let key { out[key] = value }
        return out
    }

    @objc private func animateToggled() {
        guard let anim = shown else { return }
        if animate.state == .on {
            onChange(anim.presets.contains("breathe") ? "breathe" : anim.presets.first, [:])
        } else {
            onChange(nil, [:])
        }
    }

    @objc private func presetChosen() {
        // the key's own tuning stays with it; a field that's now the new preset's own value goes
        guard let anim = shown, let p = presetPopup.titleOfSelectedItem else { return }
        onChange(p, anim.tuned.reduce(into: [:]) { out, key in out[key] = tuning()[key] })
    }

    @objc private func stepped(_ sender: NSStepper) {
        commit(sender === periodStepper ? "period" : "depth", sender.integerValue)
    }

    @objc private func staggerToggled() { commit("stagger", stagger.state == .on) }

    @objc private func usePreset() {
        guard let p = shown?.preset else { return }
        onChange(p, [:])
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let anim = shown else { return }
        let isPeriod = field === periodField
        let range = isPeriod ? LedAnims.periodRange : 0...100
        guard let v = Int(field.stringValue.trimmingCharacters(in: .whitespaces)) else {
            field.stringValue = "\(isPeriod ? anim.period : anim.depth)"
            return
        }
        commit(isPeriod ? "period" : "depth", min(max(v, range.lowerBound), range.upperBound))
    }

    // a field changed: everything shown goes as the tuning, and LedAnims.cell keeps only what differs from the preset
    private func commit(_ key: String, _ value: Any) {
        guard let anim = shown, let p = anim.preset else { return }
        var t = tuning(key, value)
        for k in t.keys where k != key && !anim.tuned.contains(k) { t[k] = nil } // the preset's own stays the preset's
        onChange(p, t)
    }
}
