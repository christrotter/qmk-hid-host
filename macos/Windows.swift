import AppKit

func makeTextView(editable: Bool) -> (NSScrollView, NSTextView) {
    let scroll = NSTextView.scrollableTextView()
    let text = scroll.documentView as! NSTextView
    text.isEditable = editable
    text.isRichText = false
    text.allowsUndo = editable
    text.usesFindBar = true
    text.font = Theme.mono
    text.textColor = Theme.editorText
    text.backgroundColor = Theme.editorBackground
    text.insertionPointColor = Theme.editorText
    text.textContainerInset = NSSize(width: 6, height: 6)
    // Any of these would corrupt JSON while typing.
    text.isAutomaticQuoteSubstitutionEnabled = false
    text.isAutomaticDashSubstitutionEnabled = false
    text.isAutomaticTextReplacementEnabled = false
    text.isAutomaticSpellingCorrectionEnabled = false
    text.isContinuousSpellCheckingEnabled = false
    return (scroll, text)
}

/// A page's content above a bar of buttons, inset from its edges: a tab of the main window, or a window's content.
func makePage(content: NSView, bar: [NSView]) -> NSView {
    let buttons = NSStackView(views: bar)
    let root = NSView()
    for view in [content, buttons] as [NSView] {
        view.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(view)
        view.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Theme.windowInset).isActive = true
        view.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Theme.windowInset).isActive = true
    }
    NSLayoutConstraint.activate([
        content.topAnchor.constraint(equalTo: root.topAnchor, constant: Theme.windowInset),
        buttons.topAnchor.constraint(equalTo: content.bottomAnchor, constant: 10),
        buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Theme.windowInset),
    ])
    return root
}

/// A window of its own for a page (Edit as JSON…; everything else is a tab of the main window).
func makeWindow(title: String, autosave: String, page: NSView) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 480),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    window.title = title
    window.isReleasedWhenClosed = false
    window.minSize = NSSize(width: 480, height: 240)
    window.contentView = page
    window.backgroundColor = Theme.windowBackground
    window.center()
    window.setFrameAutosaveName(autosave)
    return window
}

/// Keeps a page in the current look whenever it changes: its window's background (one of its own; the main window
/// keeps its own), its text views' background, and `also` for whatever else it set (text colours, labels). The pages
/// live as long as the app, so the observer is never removed.
func followTheme(_ window: NSWindow?, textViews: [NSTextView], also: @escaping () -> Void) {
    NotificationCenter.default.addObserver(forName: Theme.didChange, object: nil, queue: .main) { _ in
        window?.backgroundColor = Theme.windowBackground
        for text in textViews {
            text.backgroundColor = Theme.editorBackground
            text.insertionPointColor = Theme.editorText
        }
        also()
    }
}

func spacerLabel() -> NSTextField {
    let label = NSTextField(wrappingLabelWithString: "")
    label.textColor = Theme.secondaryText
    label.maximumNumberOfLines = 2
    label.setContentHuggingPriority(.init(1), for: .horizontal)
    label.setContentCompressionResistancePriority(.init(1), for: .horizontal)
    return label
}

// MARK: - Logs

final class LogWindow: NSObject, TabPage {
    let view: NSView
    let undoManager = UndoManager()
    private let text: NSTextView, scroll: NSScrollView, log: LogStore
    private let follow = NSButton(checkboxWithTitle: "Follow", target: nil, action: nil)
    private var shown = 0

    init(log: LogStore, path: String) {
        self.log = log
        (scroll, text) = makeTextView(editable: false)
        let label = spacerLabel()
        label.stringValue = (path as NSString).abbreviatingWithTildeInPath
        let clear = NSButton(title: "Clear View", target: nil, action: nil)
        follow.state = .on
        view = makePage(content: scroll, bar: [label, follow, clear])
        super.init()
        followTheme(nil, textViews: [text]) { [weak self] in
            label.textColor = Theme.secondaryText
            self?.recolour()
        }
        clear.target = self
        clear.action = #selector(clearView)
        follow.target = self
        follow.action = #selector(followChanged)
        log.lines.forEach { append($0) }
        log.onAppend = { [weak self] in self?.append($0) }
    }

    func didShow() { followChanged() }

    private func append(_ line: String) {
        guard let storage = text.textStorage else { return }
        storage.append(NSAttributedString(string: line + "\n", attributes: [
            .font: text.font as Any, .foregroundColor: color(line),
        ]))
        shown += 1
        // Trim in batches, since each trim has to relayout the text.
        if shown > LogStore.maxLines + 500 {
            let string = storage.string as NSString
            var end = 0
            for _ in 0..<500 { end = NSMaxRange(string.lineRange(for: NSRange(location: end, length: 0))) }
            storage.deleteCharacters(in: NSRange(location: 0, length: end))
            shown -= 500
        }
        if text.window?.isVisible == true { followChanged() }
    }

    /// Each line's colour again, from the current look; each line keeps the colour it was added with until then.
    private func recolour() {
        guard let storage = text.textStorage else { return }
        let string = storage.string as NSString
        var location = 0
        storage.beginEditing()
        while location < string.length {
            let range = string.lineRange(for: NSRange(location: location, length: 0))
            storage.addAttribute(.foregroundColor, value: color(string.substring(with: range)), range: range)
            location = NSMaxRange(range)
        }
        storage.endEditing()
    }

    private func color(_ line: String) -> NSColor {
        if line.contains(" ERROR ") || line.contains("panicked") { return Theme.problem }
        if line.contains(" WARN ") { return Theme.warning }
        return line.hasPrefix("[tray]") ? Theme.secondaryText : Theme.editorText
    }

    @objc private func followChanged() {
        if follow.state == .on { text.scrollToEndOfDocument(nil) }
    }

    @objc private func clearView() {
        text.string = ""
        shown = 0
    }
}

// MARK: - Config

final class ConfigWindow: NSObject, NSTextViewDelegate, NSWindowDelegate, TabPage {
    let view: NSView
    let undoManager = UndoManager()
    var dirtyChanged: () -> Void = {}
    /// Brings the page to the front: its tab in the main window (set by it), or its own window.
    var present: () -> Void = {}
    private var window: NSWindow? // only for a page of its own (Edit as JSON…)
    let text: NSTextView
    let status = spacerLabel()
    private let url: URL
    private let restart: () -> Void
    private let problem: (String) -> String?
    private let savedMessage: String
    private var loaded = ""
    private var readable = false
    private let save: NSButton
    private let revert = NSButton(title: "Revert", target: nil, action: nil)

    var isDirty: Bool { readable && text.string != loaded }

    /// Edits a JSON file: the host's config by default, which restarts the host on save. `problem` checks the text
    /// before it's saved; `restart` runs after a save. With a `title` it's a window of its own, otherwise a tab.
    init(path: String, title: String? = nil, saveTitle: String = "Save & Restart Host",
         autosave: String = "config", savedMessage: String = "Saved. Restarting host.",
         problem: @escaping (String) -> String? = configProblem, restart: @escaping () -> Void) {
        url = URL(fileURLWithPath: path)
        self.restart = restart
        self.problem = problem
        self.savedMessage = savedMessage
        save = NSButton(title: saveTitle, target: nil, action: nil)
        let scroll: NSScrollView
        (scroll, text) = makeTextView(editable: true)
        view = makePage(content: scroll, bar: [status, revert, save])
        if let title { window = makeWindow(title: title, autosave: autosave, page: view) }
        super.init()
        followTheme(window, textViews: [text]) { [weak self] in
            self?.text.textColor = Theme.editorText
            self?.update()
        }
        text.delegate = self
        if let window {
            window.delegate = self
            present = { [weak self, weak window] in
                self?.willShow()
                NSApp.activate(ignoringOtherApps: true)
                window?.makeKeyAndOrderFront(nil)
            }
        }
        save.target = self
        save.action = #selector(saveDocument)
        save.keyEquivalent = "s"
        save.keyEquivalentModifierMask = .command
        revert.target = self
        revert.action = #selector(reload)
    }

    func show() { present() }

    func willShow() {
        if !isDirty { reload() }
    }

    /// The host can rewrite its config, so pick that up unless there are edits to lose.
    func windowDidBecomeKey() {
        if !isDirty, let disk = try? String(contentsOf: url, encoding: .utf8), disk != loaded { reload() }
    }

    func windowDidBecomeKey(_ notification: Notification) { windowDidBecomeKey() }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { undoManager }

    /// Only for a window of its own: a tab keeps its edits when the window closes, and only quitting asks.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard confirmDiscard() else { return false }
        reload()
        return true
    }

    func textDidChange(_ notification: Notification) { update() }

    func confirmDiscard() -> Bool {
        guard isDirty else { return true }
        present()
        return ask("Discard unsaved configuration changes?", "Discard")
    }

    @objc func reload() {
        do {
            loaded = try String(contentsOf: url, encoding: .utf8)
            readable = true
            text.string = loaded
        } catch {
            loaded = ""
            readable = false
            text.string = ""
            status.stringValue = error.localizedDescription
        }
        text.isEditable = readable
        text.undoManager?.removeAllActions()
        update()
    }

    @objc func saveDocument() {
        guard isDirty else { return }
        if let problem = problem(text.string) {
            status.stringValue = problem
            return
        }
        do {
            let disk = try String(contentsOf: url, encoding: .utf8)
            if disk != loaded, !ask("The file changed on disk since you opened it. Overwrite it?", "Overwrite") { return }
            try Data(disk.utf8).write(to: URL(fileURLWithPath: url.path + ".bak"))
            // In place, not atomic, to keep the file's permissions and attributes.
            let contents = text.string
            try Data(contents.utf8).write(to: url)
            loaded = contents
            update()
            status.stringValue = savedMessage
            restart()
        } catch {
            status.stringValue = "Not saved: \(error.localizedDescription)"
        }
    }

    private func update() {
        save.isEnabled = isDirty
        revert.isEnabled = isDirty
        window?.isDocumentEdited = isDirty
        dirtyChanged()
        guard readable else { return }
        let problem = self.problem(text.string)
        status.stringValue = problem ?? (isDirty ? "Unsaved changes" : "")
        status.textColor = problem == nil ? Theme.secondaryText : Theme.problem
    }

    private func ask(_ message: String, _ button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
