import AppKit

// Haptics per layer and per key (the firmware's trackball-and-haptics.md, T2; firmware 5.38.0): layers.json's layer
// `haptic` (`keys`, `ring`, `upper`, `lower`, `when`), its `haptics` cells (shaped as `keys`: an effect, OFF, or
// `{"effect"?, "when"?}`) and `encoderHaptics` (shaped as `encoders`). Each falls through: a key's own cell, then its
// layer's field, then the layers below, then the keyboard's own (Settings, Keyboard). The host's `haptics.rs` and
// gen-layers.py check the same. Picking an effect plays it on the keyboard (`haptic-request.json`, the host's
// providers/haptic.rs), on the half the key is on.

enum Haptics {
    static let transparent = "___t___"
    static let off = "OFF"
    /// When a key buzzes, as layers.json has it, and as the editor says it.
    static let whens = ["press", "both", "release"]
    static let whenTitles = ["Press", "Press and release", "Release"]

    /// The effect an id names (drv2605l.h's name without DRV2605L_EFFECT_), nil for OFF or one the library hasn't got.
    static func effect(_ id: String) -> HapticEffect? {
        id == off ? nil : HapticEffect.all.first { $0.id == id && $0.number != 0 }
    }

    /// An effect cell in words: "Sharp click, 100%", "Off", or the id as it is when the library hasn't got it.
    static func title(_ id: String) -> String {
        id == off ? "Off" : effect(id)?.name ?? id
    }

    /// The number the keyboard plays an id as: 0 for OFF.
    static func number(_ id: String) -> Int? {
        id == off ? 0 : effect(id)?.number
    }

    /// Each effect's family, the effect list's headings, in the order they're listed.
    static let families = ["Clicks", "Ticks", "Bumps", "Double and triple clicks", "Buzzes and alerts", "Pulsing", "Transitions", "Hums", "Ramps"]

    static func family(_ id: String) -> String {
        if id.contains("RAMP") { return "Ramps" }
        if id.hasPrefix("TRANSITION") { return "Transitions" }
        if id.contains("HUM") { return "Hums" }
        if id.hasPrefix("PULSING") { return "Pulsing" }
        if id.contains("BUZZ") || id.contains("ALERT") { return "Buzzes and alerts" }
        if id.contains("DOUBLE") || id.contains("TRIPLE") { return "Double and triple clicks" }
        if id.contains("TICK") { return "Ticks" }
        if id.contains("BUMP") || id.contains("FUZZ") { return "Bumps" }
        return "Clicks"
    }

    // MARK: recent picks, first in the effect list

    private static let recentsKey = "hapticRecents"

    static var recents: [String] { UserDefaults.standard.stringArray(forKey: recentsKey) ?? [] }

    static func remember(_ id: String) {
        guard effect(id) != nil else { return }
        UserDefaults.standard.set(Array(([id] + recents.filter { $0 != id }).prefix(6)), forKey: recentsKey)
    }

    // MARK: the preview

    /// Plays an effect on the keyboard: haptic-request.json next to the config, which the host takes and deletes. Half
    /// 0 left, 1 right, 2 both. Nothing for OFF; quietly nothing if the file can't be written (the preview is a nicety).
    static func preview(_ id: String, half: Int) {
        guard let n = number(id), n > 0 else { return }
        let url = HomeBase.configDir.appendingPathComponent("haptic-request.json")
        try? Data("{\"effect\": \(n), \"half\": \(half)}\n".utf8).write(to: url, options: .atomic)
    }

    /// The effect list's entries: Transparent (with what it comes to) and Off, the recent picks, then every effect under
    /// its family's heading; the effect's id is what's picked.
    static func candidates(transparentTip: String) -> [KeycodeCandidate] {
        var out = [KeycodeCandidate(keycode: transparent, title: "Transparent", detail: transparentTip),
                   KeycodeCandidate(keycode: off, title: "Off", detail: "no buzz")]
        for id in recents {
            guard let e = effect(id) else { continue }
            out.append(KeycodeCandidate(keycode: id, title: e.name, detail: e.screen, group: "Recent"))
        }
        let all = HapticEffect.all.filter { $0.number != 0 }
        for f in families {
            for e in all where family(e.id) == f {
                out.append(KeycodeCandidate(keycode: e.id, title: e.name, detail: e.screen, group: f))
            }
        }
        return out
    }
}

/// A `haptics` cell: its effect (nil transparent, OFF, or an id) and when (nil transparent).
struct HapticCell: Equatable {
    var effect: String?
    var when: String?

    init(effect: String? = nil, when: String? = nil) {
        self.effect = effect
        self.when = when
    }

    init(json: Any?) {
        if let s = json as? String {
            effect = s == Haptics.transparent ? nil : s
        } else if let d = json as? [String: Any] {
            effect = d["effect"] as? String
            when = (d["when"] as? String).flatMap { Haptics.whens.contains($0) ? $0 : nil }
        }
    }

    var isTransparent: Bool { effect == nil && when == nil }

    /// As layers.json has it: ___t___, an effect, or an object when it has a when.
    var json: Any {
        guard let when else { return effect ?? Haptics.transparent }
        var out: [String: Any] = ["when": when]
        out["effect"] = effect
        return out
    }

    /// In a few words, for a tooltip: "Sharp click, 100%, on release".
    var summary: String? {
        guard !isTransparent else { return nil }
        let w = when.flatMap { Haptics.whens.firstIndex(of: $0) }.map { "on " + Haptics.whenTitles[$0].lowercased() }
        return [effect.map(Haptics.title), w].compactMap { $0 }.joined(separator: ", ")
    }
}

/// A layer's `haptic`: each device's effect (nil inherited, OFF, an id) and when keys buzz.
struct LayerHaptic: Equatable {
    /// The fields, by layers.json's names, in the popover's order.
    static let fields = ["keys", "ring", "upper", "lower"]
    static let fieldTitles = ["Keys", "Ring encoders", "Upper top encoders", "Lower top encoders"]

    var effects: [String: String] = [:]
    var when: String?

    init() {}

    init(json: Any?) {
        guard let d = json as? [String: Any] else { return }
        for f in Self.fields { effects[f] = d[f] as? String }
        when = (d["when"] as? String).flatMap { Haptics.whens.contains($0) ? $0 : nil }
    }

    /// As layers.json has it; nil when it sets nothing, so the field is left out.
    var json: [String: Any]? {
        var out: [String: Any] = effects
        out["when"] = when
        return out.isEmpty ? nil : out
    }

    var summary: String? {
        var bits = Self.fields.enumerated().compactMap { i, f in effects[f].map { "\(Self.fieldTitles[i].lowercased()) \(Haptics.title($0).lowercased())" } }
        if let w = when.flatMap({ Haptics.whens.firstIndex(of: $0) }) { bits.append("keys on \(Haptics.whenTitles[w].lowercased())") }
        return bits.isEmpty ? nil : bits.joined(separator: ", ")
    }
}

// MARK: the effect list

/// A popover listing every effect to pick from, searchable as the key editor's keycode list is. Moving through it with
/// the arrows plays each; a pick plays it, then closes.
final class HapticPicker: NSObject, NSPopoverDelegate {
    private var popover: NSPopover?
    private let entry = KeycodeEntry()
    private var half = 2

    /// Shows the list by `anchor`, the current cell marked; `picked` gets the id (Transparent's ___t___ or OFF too).
    func show(by anchor: NSView, current: String?, transparentTip: String, half: Int, picked: @escaping (String) -> Void) {
        popover?.close()
        self.half = half
        let controller = NSViewController()
        entry.docs = ("QMK's haptic effects", "https://docs.qmk.fm/features/haptic_feedback")
        entry.candidates = Haptics.candidates(transparentTip: transparentTip)
        entry.current = current ?? Haptics.transparent
        entry.placeholder = "Search the effects: click, bump, buzz…"
        entry.check = { text in Haptics.number(text) == nil && text != Haptics.transparent ? "Not one of the effects: pick one from the list" : nil }
        entry.onHighlight = { [weak self] id in Haptics.preview(id, half: self?.half ?? 2) }
        entry.done = { [weak self] id in
            guard let self else { return }
            Haptics.remember(id)
            Haptics.preview(id, half: self.half)
            picked(id)
            self.popover?.close()
        }
        let holder = NSView()
        entry.view.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(entry.view)
        NSLayoutConstraint.activate([
            entry.view.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 12),
            entry.view.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -12),
            entry.view.topAnchor.constraint(equalTo: holder.topAnchor, constant: 12),
            entry.view.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: -12),
            holder.widthAnchor.constraint(equalToConstant: Theme.isPixel ? 420 : 360),
        ])
        controller.view = holder
        entry.clear()
        entry.refresh()
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = controller
        p.delegate = self
        popover = p
        p.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxX)
        holder.window?.makeFirstResponder(entry.field)
    }

    func close() { popover?.close() }
}

// MARK: the key editor's Haptic section

/// A key's or encoder turn's haptic, as the key editor shows it.
struct KeyEditorHaptic {
    var cell: HapticCell
    /// What Transparent gives it, in words: "the layer's: soft bump, 60%", "the keyboard's: sharp click, 100%".
    var inherited: String
    var inheritedWhen: String
    /// A key has a when; an encoder turn doesn't (it buzzes each step).
    var hasWhen: Bool
    /// The half it's on, for the preview: 0 left, 1 right.
    var half: Int
}

extension KeyEditorSource {
    func editorHaptic(cell: Int) -> KeyEditorHaptic? { nil }
    func editorSetHaptic(_ haptic: HapticCell, cell: Int) {}
}

final class HapticControls: NSObject {
    let view = NSStackView()
    /// The cell changed.
    var onChange: (HapticCell) -> Void = { _ in }

    private let title = NSTextField(labelWithString: "Haptic")
    private lazy var effectButton = ThemedButton(title: "", target: self, action: #selector(pickEffect))
    private let inherited = NSTextField(labelWithString: "")
    private let whenLabel = NSTextField(labelWithString: "When")
    private let whenControl = ThemedSegmentedControl()
    private lazy var whenRow = NSStackView(views: [whenLabel, whenControl])
    private let picker = HapticPicker()
    private var shown: KeyEditorHaptic?

    override init() {
        super.init()
        effectButton.toolTip = "The buzz for this key on this layer: Transparent takes its layer's, then the layers' below, then the keyboard's"
        whenControl.segmentCount = 4
        for (i, label) in ["Transparent", "Press", "Both", "Release"].enumerated() { whenControl.setLabel(label, forSegment: i) }
        whenControl.trackingMode = .selectOne
        whenControl.target = self
        whenControl.action = #selector(whenChosen)
        whenControl.toolTip = "When the key buzzes: as it goes down, as it comes up, or both. Transparent: its layer's, then the layers' below, then the keyboard's"
        inherited.lineBreakMode = .byTruncatingTail
        inherited.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let top = NSStackView(views: [title, effectButton, inherited])
        top.spacing = 8
        top.alignment = .firstBaseline
        whenRow.spacing = 8
        whenRow.alignment = .centerY
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 6
        view.addArrangedSubview(top)
        view.addArrangedSubview(whenRow)
        restyle()
    }

    func restyle() {
        for f in [title, whenLabel] {
            f.font = Theme.label
            f.textColor = Theme.text
        }
        inherited.font = Theme.label
        inherited.textColor = Theme.secondaryText
    }

    func show(_ haptic: KeyEditorHaptic?) {
        shown = haptic
        view.isHidden = haptic == nil
        guard let haptic else { return }
        effectButton.title = haptic.cell.effect.map(Haptics.title) ?? "Transparent"
        inherited.stringValue = haptic.cell.effect == nil ? haptic.inherited : ""
        whenRow.isHidden = !haptic.hasWhen
        whenControl.selectedSegment = haptic.cell.when.flatMap { Haptics.whens.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        whenControl.setToolTip("Transparent: \(haptic.inheritedWhen)", forSegment: 0)
    }

    @objc private func pickEffect() {
        guard let haptic = shown else { return }
        picker.show(by: effectButton, current: haptic.cell.effect, transparentTip: haptic.inherited, half: haptic.half) { [weak self] id in
            guard var cell = self?.shown?.cell else { return }
            cell.effect = id == Haptics.transparent ? nil : id
            self?.onChange(cell)
        }
    }

    @objc private func whenChosen() {
        guard var cell = shown?.cell, whenControl.selectedSegment >= 0 else { return }
        cell.when = whenControl.selectedSegment == 0 ? nil : Haptics.whens[whenControl.selectedSegment - 1]
        onChange(cell)
    }
}

// MARK: the layer's Haptics popover

/// The base layer page's Haptics popover: the layer's own effect for its keys and each kind of encoder, and when its
/// keys buzz; each Inherited (left out of the file) by default.
final class LayerHapticEditor: NSViewController {
    /// The new value and the change's name for Undo.
    var onChange: (LayerHaptic, String) -> Void = { _, _ in }

    private let stack = NSStackView()
    private let heading = NSTextField(labelWithString: "")
    private let note = NSTextField(wrappingLabelWithString: "")
    private var effectButtons: [ThemedButton] = []
    private let whenControl = ThemedSegmentedControl()
    private let picker = HapticPicker()
    private var shown = LayerHaptic()
    private var editable = true

    override func loadView() {
        heading.font = Theme.heading
        note.font = Theme.label
        note.textColor = Theme.secondaryText
        note.preferredMaxLayoutWidth = 380
        note.stringValue = "A key or encoder turn with its own haptic (its key editor) beats these. Inherited: the layers below, then the keyboard's own (Settings)."
        let grid = NSGridView()
        grid.rowSpacing = 8
        grid.columnSpacing = 10
        for (i, title) in LayerHaptic.fieldTitles.enumerated() {
            let label = NSTextField(labelWithString: title)
            label.font = Theme.label
            let b = ThemedButton(title: "Inherited", target: self, action: #selector(pick(_:)))
            b.tag = i
            effectButtons.append(b)
            grid.addRow(with: [label, b])
        }
        whenControl.segmentCount = 4
        for (i, label) in ["Inherited", "Press", "Both", "Release"].enumerated() { whenControl.setLabel(label, forSegment: i) }
        whenControl.trackingMode = .selectOne
        whenControl.target = self
        whenControl.action = #selector(whenChosen)
        whenControl.toolTip = "When this layer's keys buzz: as they go down, as they come up, or both"
        let whenLabel = NSTextField(labelWithString: "Keys buzz on")
        whenLabel.font = Theme.label
        grid.addRow(with: [whenLabel, whenControl])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        for v in [heading, grid, note] as [NSView] { stack.addArrangedSubview(v) }
        view = stack
    }

    func show(_ haptic: LayerHaptic, layer: String, editable: Bool) {
        _ = view
        shown = haptic
        self.editable = editable
        heading.stringValue = "\(layer): haptics"
        for (i, f) in LayerHaptic.fields.enumerated() {
            effectButtons[i].title = haptic.effects[f].map(Haptics.title) ?? "Inherited"
            effectButtons[i].isEnabled = editable
        }
        whenControl.selectedSegment = haptic.when.flatMap { Haptics.whens.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        whenControl.isEnabled = editable
    }

    @objc private func pick(_ sender: ThemedButton) {
        let field = LayerHaptic.fields[sender.tag]
        picker.show(by: sender, current: shown.effects[field], transparentTip: "inherited: the layers below, then the keyboard's own",
                    half: 2) { [weak self] id in
            guard let self else { return }
            var h = self.shown
            h.effects[field] = id == Haptics.transparent ? nil : id
            self.onChange(h, "Change the Layer's Haptic")
        }
    }

    @objc private func whenChosen() {
        guard whenControl.selectedSegment >= 0 else { return }
        var h = shown
        h.when = whenControl.selectedSegment == 0 ? nil : Haptics.whens[whenControl.selectedSegment - 1]
        onChange(h, "Change When the Layer's Keys Buzz")
    }
}
