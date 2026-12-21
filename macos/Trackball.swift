import AppKit

/// A layer's trackball settings (the firmware's trackball-and-haptics.md, T1; firmware 5.36.0): layers.json's optional
/// layer `trackball`, `{"right": {ball}, "left": {ball}, "automouse": {"on", "timeout"}}`. Every field optional: one
/// left out falls through to the layers below, then the keyboard's own setting (Settings, Keyboard). The host's
/// `trackball.rs` and gen-layers.py check the same ranges.
struct TrackballBall: Equatable {
    static let modes = ["pointer", "scroll", "off"]
    static let cpiRange = 100...12_000, cpiStep = 100
    static let divisorRange = 1...64

    var mode: String?
    var cpi: Int?
    var divisor: Int?
    var invertX: Bool?
    var invertY: Bool?
    var swapXY: Bool?

    init() {}

    init(json: [String: Any]?) {
        guard let json else { return }
        mode = (json["mode"] as? String).flatMap { Self.modes.contains($0) ? $0 : nil }
        cpi = json["cpi"] as? Int
        divisor = json["divisor"] as? Int
        invertX = json["invertX"] as? Bool
        invertY = json["invertY"] as? Bool
        swapXY = json["swapXY"] as? Bool
    }

    var json: [String: Any] {
        var out: [String: Any] = [:]
        out["mode"] = mode
        out["cpi"] = cpi
        out["divisor"] = divisor
        out["invertX"] = invertX
        out["invertY"] = invertY
        out["swapXY"] = swapXY
        return out
    }

    var isEmpty: Bool { json.isEmpty }

    /// What it sets, in a few words: "scroll, 400 CPI, ÷4, Y flipped"; nil when nothing.
    var summary: String? {
        var bits: [String] = []
        if let mode { bits.append(mode) }
        if let cpi { bits.append("\(cpi) CPI") }
        if let divisor { bits.append("÷\(divisor)") }
        for (flag, on, off) in [(invertX, "X flipped", "X not flipped"), (invertY, "Y flipped", "Y not flipped"), (swapXY, "X and Y swapped", "not swapped")] {
            if let flag { bits.append(flag ? on : off) }
        }
        return bits.isEmpty ? nil : bits.joined(separator: ", ")
    }
}

struct LayerTrackball: Equatable {
    static let timeoutRange = 100...10_000

    var right = TrackballBall()
    var left = TrackballBall()
    var automouse: Bool?
    var timeout: Int?

    init() {}

    init(json: Any?) {
        guard let json = json as? [String: Any] else { return }
        right = TrackballBall(json: json["right"] as? [String: Any])
        left = TrackballBall(json: json["left"] as? [String: Any])
        let auto = json["automouse"] as? [String: Any]
        automouse = auto?["on"] as? Bool
        timeout = auto?["timeout"] as? Int
    }

    /// As layers.json has it, only the parts that set something; nil when nothing does, so the field is left out.
    var json: [String: Any]? {
        var out: [String: Any] = [:]
        if !right.isEmpty { out["right"] = right.json }
        if !left.isEmpty { out["left"] = left.json }
        var auto: [String: Any] = [:]
        auto["on"] = automouse
        auto["timeout"] = timeout
        if !auto.isEmpty { out["automouse"] = auto }
        return out.isEmpty ? nil : out
    }

    var isEmpty: Bool { json == nil }

    /// One line for the base layer's page: what this layer changes, or that it changes nothing.
    var summary: String {
        var bits: [String] = []
        if let r = right.summary { bits.append("right: \(r)") }
        if let l = left.summary { bits.append("left: \(l)") }
        var auto: [String] = []
        if let automouse { auto.append(automouse ? "on" : "off") }
        if let timeout { auto.append("\(timeout) ms") }
        if !auto.isEmpty { bits.append("automouse: " + auto.joined(separator: ", ")) }
        return bits.isEmpty ? "As the layers below (and the keyboard's own settings)" : bits.joined(separator: "; ")
    }
}

/// The trackball popover for a base layer: each ball's mode, CPI, scroll divisor and axes, and the automouse, each
/// "Layer below" (left out) or a value. A change is handed to `onChange` at once (a text field on Return or when it
/// loses focus), which makes it an undoable edit of the layer's draft; Use Default goes back to the template's.
final class TrackballEditor: NSViewController, NSTextFieldDelegate {
    var onChange: ((LayerTrackball, String) -> Void)?

    private var value = LayerTrackball()
    private var factory = LayerTrackball()
    private var editable = true
    private let heading = NSTextField(labelWithString: "Trackball")
    private let note = NSTextField(wrappingLabelWithString: "")
    private let problem = NSTextField(wrappingLabelWithString: "")
    private let useDefault = ThemedButton(title: "Use Default", target: nil, action: nil)
    private var balls: [(mode: ThemedPopUpButton, cpi: NSTextField, divisor: NSTextField, x: ThemedPopUpButton, y: ThemedPopUpButton, swap: ThemedPopUpButton)] = []
    private let automouse = ThemedPopUpButton()
    private let timeout = NSTextField()

    private static let below = "Layer below"

    /// What's wrong with a field, for the line under the grid.
    struct Problem: Error { let text: String }

    override func loadView() {
        func popup(_ items: [String], _ tip: String) -> ThemedPopUpButton {
            let p = ThemedPopUpButton()
            p.addItems(withTitles: [Self.below] + items)
            p.toolTip = tip
            p.target = self
            p.action = #selector(changed)
            return p
        }
        func field(_ tip: String) -> NSTextField {
            let f = NSTextField()
            f.placeholderString = Self.below.lowercased()
            f.toolTip = tip
            f.delegate = self
            f.target = self
            f.action = #selector(changed)
            f.font = Theme.field
            f.textColor = Theme.text
            f.widthAnchor.constraint(equalToConstant: 112).isActive = true
            return f
        }
        func label(_ text: String) -> NSTextField {
            let l = NSTextField(labelWithString: text)
            l.font = Theme.label
            return l
        }
        for side in ["right", "left"] {
            balls.append((
                mode: popup(["Pointer", "Scroll", "Off"], "What the \(side) ball does on this layer"),
                cpi: field("Counts per inch, 100 to 12,000 in steps of 100. Empty: the layers below, then Settings' CPI for the mode"),
                divisor: field("Sensor counts per scroll step while it scrolls, 1 to 64: higher scrolls slower"),
                x: popup(["Flipped", "Not flipped"], "Flip the \(side) ball's left and right (or the scroll's)"),
                y: popup(["Flipped", "Not flipped"], "Flip the \(side) ball's up and down (or the scroll's)"),
                swap: popup(["Swapped", "Not swapped"], "Swap the \(side) ball's X and Y (or the scroll's)")
            ))
        }
        automouse.addItems(withTitles: [Self.below, "On", "Off"])
        automouse.toolTip = "Whether moving a ball that's a pointer raises the mouse layer while this layer is on"
        automouse.target = self
        automouse.action = #selector(changed)
        timeout.placeholderString = Self.below.lowercased()
        timeout.toolTip = "How long the mouse layer stays up after the last movement, 100 to 10,000 ms"
        timeout.delegate = self
        timeout.target = self
        timeout.action = #selector(changed)
        timeout.widthAnchor.constraint(equalToConstant: 112).isActive = true
        timeout.font = Theme.field
        timeout.textColor = Theme.text

        let none = NSGridCell.emptyContentView
        var rows: [[NSView]] = [[none, label("Right ball"), label("Left ball")]]
        let names = ["Mode", "CPI", "Scroll divisor", "Flip X", "Flip Y", "Swap X and Y"]
        for (i, name) in names.enumerated() {
            let views: [NSView] = balls.map { b in [b.mode, b.cpi, b.divisor, b.x, b.y, b.swap][i] }
            rows.append([label(name)] + views)
        }
        rows.append([label("Automouse"), automouse, none])
        rows.append([label("Timeout (ms)"), timeout, none])
        let grid = NSGridView(views: rows)
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.columnSpacing = 10
        grid.rowSpacing = 8
        grid.row(at: rows.count - 2).topPadding = 8

        heading.font = Theme.isPixel ? Theme.label : .boldSystemFont(ofSize: NSFont.systemFontSize)
        for t in [note, problem] {
            t.font = Theme.isPixel ? Theme.small : .systemFont(ofSize: NSFont.smallSystemFontSize)
            t.preferredMaxLayoutWidth = 380
        }
        note.textColor = Theme.secondaryText
        note.stringValue = "Each setting left at Layer below comes from the layers under this one, then the keyboard's own "
            + "(Settings, Keyboard). Drag-scroll still wins on the right ball. Needs keyboard firmware 5.36.0."
        problem.textColor = Theme.problem
        useDefault.target = self
        useDefault.action = #selector(useDefaultClicked)
        useDefault.toolTip = "The template's trackball settings for this layer"
        let stack = NSStackView(views: [heading, grid, note, problem, useDefault])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        view = stack
    }

    /// Shows a layer's settings; `factory` is the template's, for Use Default.
    func show(_ t: LayerTrackball, factory: LayerTrackball, layer: String, editable: Bool) {
        _ = view
        value = t
        self.factory = factory
        self.editable = editable
        heading.stringValue = "Trackball on \(layer)"
        for (b, ball) in zip(balls, [t.right, t.left]) {
            b.mode.selectItem(at: ball.mode.flatMap { TrackballBall.modes.firstIndex(of: $0) }.map { $0 + 1 } ?? 0)
            b.cpi.stringValue = ball.cpi.map(String.init) ?? ""
            b.divisor.stringValue = ball.divisor.map(String.init) ?? ""
            for (p, flag) in [(b.x, ball.invertX), (b.y, ball.invertY), (b.swap, ball.swapXY)] {
                p.selectItem(at: flag.map { $0 ? 1 : 2 } ?? 0)
            }
        }
        automouse.selectItem(at: t.automouse.map { $0 ? 1 : 2 } ?? 0)
        timeout.stringValue = t.timeout.map(String.init) ?? ""
        problem.stringValue = ""
        problem.isHidden = true
        let controls: [NSControl] = balls.flatMap { [$0.mode, $0.cpi, $0.divisor, $0.x, $0.y, $0.swap] as [NSControl] } + [automouse, timeout]
        for c in controls { c.isEnabled = editable }
        useDefault.isEnabled = editable && t != factory
    }

    /// The controls as a value, or what's wrong with a field.
    private func read() -> Result<LayerTrackball, Problem> {
        func number(_ f: NSTextField, _ name: String, _ range: ClosedRange<Int>, step: Int = 1) -> Result<Int?, Problem> {
            let text = f.stringValue.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return .success(nil) }
            guard let n = Int(text), range.contains(n), n % step == 0 else {
                return .failure(Problem(text: "\(name) must be \(range.lowerBound) to \(range.upperBound.formatted())"
                    + (step > 1 ? " in steps of \(step)" : "") + ", or empty for the layer below."))
            }
            return .success(n)
        }
        func flag(_ p: ThemedPopUpButton) -> Bool? { p.indexOfSelectedItem == 0 ? nil : p.indexOfSelectedItem == 1 }
        var out = LayerTrackball()
        for (i, b) in balls.enumerated() {
            let side = i == 0 ? "The right ball's" : "The left ball's"
            var ball = TrackballBall()
            ball.mode = b.mode.indexOfSelectedItem == 0 ? nil : TrackballBall.modes[b.mode.indexOfSelectedItem - 1]
            switch number(b.cpi, "\(side) CPI", TrackballBall.cpiRange, step: TrackballBall.cpiStep) {
            case .success(let n): ball.cpi = n
            case .failure(let why): return .failure(why)
            }
            switch number(b.divisor, "\(side) scroll divisor", TrackballBall.divisorRange) {
            case .success(let n): ball.divisor = n
            case .failure(let why): return .failure(why)
            }
            ball.invertX = flag(b.x)
            ball.invertY = flag(b.y)
            ball.swapXY = flag(b.swap)
            if i == 0 { out.right = ball } else { out.left = ball }
        }
        out.automouse = flag(automouse)
        switch number(timeout, "The automouse timeout", LayerTrackball.timeoutRange) {
        case .success(let n): out.timeout = n
        case .failure(let why): return .failure(why)
        }
        return .success(out)
    }

    @objc private func changed() {
        guard editable else { return }
        switch read() {
        case .failure(let why):
            problem.stringValue = why.text
            problem.isHidden = false
        case .success(let t):
            problem.isHidden = true
            guard t != value else { return }
            value = t
            useDefault.isEnabled = t != factory
            onChange?(t, "Change Trackball")
        }
    }

    // a field's edit counts when it ends (Return, Tab, a click elsewhere), so one change is one undo
    func controlTextDidEndEditing(_ obj: Notification) { changed() }

    @objc private func useDefaultClicked() {
        guard editable else { return }
        value = factory
        onChange?(factory, "Use Default Trackball")
    }
}
