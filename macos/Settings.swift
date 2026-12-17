import AppKit

/// The Settings tab (Settings…, ⌘,): the look, whether 8-bit takes the keyboard's colour palette, light / dark, the
/// firmware repo and home base, and the keyboard and pedals the board draws.
/// New app-wide settings go here, not in the menu.
final class SettingsWindow: NSObject, TabPage {
    private(set) lazy var view: NSView = build()
    let undoManager = UndoManager()
    private let look = ThemedSegmentedControl(labels: Theme.Look.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private let match = NSButton(checkboxWithTitle: "Match keyboard colour palette", target: nil, action: nil)
    private let swatches = PaletteSwatches()
    private let paletteNote = NSTextField(labelWithString: "")
    private let appearance = ThemedSegmentedControl(labels: Theme.Appearance.allCases.map(\.title), trackingMode: .selectOne,
                                                target: nil, action: nil)
    private var labels: [NSTextField] = []
    private let repoPath = NSTextField(labelWithString: "")
    private let repoNote = NSTextField(labelWithString: "")
    private let chooseRepo = ThemedButton(title: "Choose…", target: nil, action: nil)
    private let homeBase = NSButton(checkboxWithTitle: "Home base: I make firmware changes on this Mac", target: nil, action: nil)
    private let homeNote = NSTextField(wrappingLabelWithString: "")
    private let keyboardDevice = ThemedPopUpButton(), pedalDevice = ThemedPopUpButton()
    private let deviceNote = NSTextField(wrappingLabelWithString: "")

    func willShow() { refresh() }
    /// The switch moved: the window dims Build & Flash away from home base.
    var onHomeBaseChange: (() -> Void)?

    private func build() -> NSView {
        look.target = self
        look.action = #selector(lookChanged)
        match.target = self
        match.action = #selector(matchChanged)
        match.toolTip = "8-bit in the keyboard's sparkle palette (UI_PALETTE on _MGMT), following it when it changes"
        appearance.target = self
        appearance.action = #selector(appearanceChanged)
        paletteNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        func label(_ text: String) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            labels.append(field)
            return field
        }
        let palette = NSStackView(views: [swatches, paletteNote])
        palette.spacing = 8
        chooseRepo.target = self
        chooseRepo.action = #selector(chooseRepoClicked)
        chooseRepo.toolTip = "The qmk_firmware folder with the arcboard_mk22 keyboard: the Keyboard tab reads its layers from there"
        repoPath.lineBreakMode = .byTruncatingMiddle
        repoPath.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let repo = NSStackView(views: [repoPath, chooseRepo])
        repo.spacing = 8
        homeBase.target = self
        homeBase.action = #selector(homeBaseChanged)
        homeBase.toolTip = "At home base, layer changes go into the repo's layers.json; away, they go to the keyboard, and Build & Flash is off"
        homeNote.preferredMaxLayoutWidth = 460
        for popup in [keyboardDevice, pedalDevice] {
            popup.target = self
            popup.action = #selector(deviceChanged(_:))
        }
        keyboardDevice.toolTip = "The keyboard the Keyboard tab draws; Automatic is the one last connected"
        pedalDevice.toolTip = "The foot pedals drawn under it; None hides them, and a profile's pedal slots are kept as they are"
        deviceNote.preferredMaxLayoutWidth = 460
        let grid = NSGridView(views: [
            [label("Look"), look],
            [NSGridCell.emptyContentView, match],
            [NSGridCell.emptyContentView, palette],
            [label("Appearance"), appearance],
            [label("Firmware repo"), repo],
            [NSGridCell.emptyContentView, repoNote],
            [NSGridCell.emptyContentView, homeBase],
            [NSGridCell.emptyContentView, homeNote],
            [label("Keyboard"), keyboardDevice],
            [label("Pedals"), pedalDevice],
            [NSGridCell.emptyContentView, deviceNote],
        ])
        grid.row(at: 8).topPadding = 8 // Keyboard, after the home base rows
        grid.row(at: 4).topPadding = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.row(at: 2).rowAlignment = .none
        grid.row(at: 2).yPlacement = .center
        grid.row(at: 3).topPadding = 8
        grid.columnSpacing = 12
        grid.rowSpacing = 10
        grid.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView()
        root.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            grid.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),
            grid.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -20), // at the top left of the tab
        ])
        followTheme(nil, textViews: []) { [weak self] in self?.refresh() }
        return root
    }

    /// The controls from the current settings, and the colours and fonts that don't follow the look by themselves.
    private func refresh() {
        look.selectedSegment = Theme.Look.allCases.firstIndex(of: Theme.look) ?? 0
        appearance.selectedSegment = Theme.Appearance.allCases.firstIndex(of: Theme.appearance) ?? 0
        match.state = Theme.matchesKeyboard ? .on : .off
        match.isEnabled = Theme.isPixel
        match.attributedTitle = NSAttributedString(string: match.title, attributes: [
            .foregroundColor: Theme.isPixel ? Theme.text : Theme.faintText, .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
        ])
        labels.forEach {
            $0.textColor = Theme.secondaryText
            $0.font = Theme.label
        }
        let name = Theme.keyboardPaletteName
        paletteNote.stringValue = name.map { "\($0), from the keyboard" } ?? "none from the keyboard yet (firmware 5.6.0)"
        paletteNote.textColor = Theme.secondaryText
        paletteNote.font = Theme.isPixel ? Theme.small : .systemFont(ofSize: NSFont.smallSystemFontSize)
        swatches.colours = Theme.keyboardColours
        repoPath.stringValue = FirmwareRepo.url.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "not set"
        repoPath.font = Theme.label
        repoPath.textColor = Theme.text
        repoNote.stringValue = FirmwareRepo.problem ?? (HomeBase.isOn ? "The Keyboard tab's layers are its layers.json." : "Not used: this Mac is away.")
        repoNote.textColor = FirmwareRepo.problem == nil || !HomeBase.isOn ? Theme.secondaryText : Theme.problem
        repoNote.font = paletteNote.font
        homeBase.state = HomeBase.isOn ? .on : .off
        homeBase.attributedTitle = NSAttributedString(string: homeBase.title, attributes: [
            .foregroundColor: Theme.text, .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
        ])
        if let h = HomeBase.handedOver {
            homeNote.stringValue = "\(h.name) became the home base\(h.at.isEmpty ? "" : " on \(h.at.prefix(10))"), so this Mac is away."
        } else {
            homeNote.stringValue = HomeBase.isOn
                ? "Layer changes go into the repo's layers.json, and the keyboard gets them from there. One Mac should be the home base: two would each write changes into their own repo."
                : "Away: the layers come from the keyboard, and changes are saved to it. Build & Flash is for the home base."
        }
        homeNote.textColor = Theme.secondaryText
        homeNote.font = paletteNote.font
        fillDevices(keyboardDevice, kind: "keyboard", none: false)
        fillDevices(pedalDevice, kind: "pedals", none: true)
        deviceNote.stringValue = "Automatic follows the keyboard and pedals connected, and keeps the last ones seen. "
            + "Definitions are the app's devices/*.json; one in the config folder's devices/ is used instead."
        deviceNote.textColor = Theme.secondaryText
        deviceNote.font = paletteNote.font
    }

    /// A kind's choices: Automatic (naming what it is now), each definition found, and None for the pedals.
    private func fillDevices(_ popup: NSPopUpButton, kind: String, none: Bool) {
        popup.removeAllItems()
        let definitions = Devices.available(kind)
        func add(_ title: String, _ value: String) {
            popup.addItem(withTitle: title)
            popup.lastItem?.representedObject = value
        }
        let auto = Devices.automaticId(kind)
        let autoName = definitions.first { $0.id == auto }?.name ?? auto
        let seen = Devices.detected(kind) == nil ? "default" : "last connected"
        add("Automatic: \(autoName) (\(seen))", Devices.automatic)
        for d in definitions { add(d.name, d.id) }
        if none { add("None", Devices.none) }
        let choice = Devices.choice(kind)
        popup.selectItem(at: max(0, popup.itemArray.firstIndex { $0.representedObject as? String == choice } ?? 0))
    }

    @objc private func deviceChanged(_ sender: NSPopUpButton) {
        guard let value = sender.selectedItem?.representedObject as? String else { return }
        Devices.setChoice(sender === keyboardDevice ? "keyboard" : "pedals", value)
        refresh()
    }

    @objc private func chooseRepoClicked() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose your qmk_firmware folder"
        panel.directoryURL = FirmwareRepo.url
        guard let window = view.window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            FirmwareRepo.url = url
            HomeBase.set(HomeBase.isOn) // the host reads the repo from home-base.json
            self?.refresh()
        }
    }

    @objc private func homeBaseChanged() {
        HomeBase.set(homeBase.state == .on)
        refresh()
        onHomeBaseChange?()
    }

    @objc private func lookChanged() {
        Theme.look = Theme.Look.allCases[max(0, look.selectedSegment)]
    }

    @objc private func matchChanged() {
        Theme.matchesKeyboard = match.state == .on
    }

    @objc private func appearanceChanged() {
        Theme.appearance = Theme.Appearance.allCases[max(0, appearance.selectedSegment)]
        refresh()
    }
}

/// The keyboard's palette colours as squares, for Settings.
private final class PaletteSwatches: NSView {
    var colours: [NSColor] = [] {
        didSet {
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    private static let size: CGFloat = 16, gap: CGFloat = 4

    override var intrinsicContentSize: NSSize {
        NSSize(width: colours.isEmpty ? 0 : CGFloat(colours.count) * (Self.size + Self.gap) - Self.gap, height: Self.size)
    }

    override func draw(_ dirtyRect: NSRect) {
        for (i, colour) in colours.enumerated() {
            let r = NSRect(x: CGFloat(i) * (Self.size + Self.gap), y: 0, width: Self.size, height: Self.size)
            colour.setFill()
            r.fill()
            Theme.text.setFill()
            r.frame(withWidth: Theme.isPixel ? 2 : 1)
        }
    }
}
