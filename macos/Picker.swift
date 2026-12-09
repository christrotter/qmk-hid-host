import AppKit

// "Target app to customize": a crosshair over every screen asks "App?", and the window clicked names the app. For
// Chrome it then asks "Tab?": the overlay steps aside so the click reaches Chrome, and the tab that click leaves active
// gives the site. Esc cancels the app step. The window list gives each window's owner without Screen Recording
// permission, since only window titles need that.

private final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

private final class OverlayView: NSView {
    var onClick: (() -> Void)?
    var onCancel: (() -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel?() } // Esc
    }
}

final class Picker {
    private var overlays: [NSWindow] = []
    private var label: NSPanel?
    private var labelText: NSTextField?
    private var monitors: [Any] = []
    private var done: ((Target?) -> Void)?

    var isPicking: Bool { done != nil }

    func start(done: @escaping (Target?) -> Void) {
        guard !isPicking else { return }
        self.done = done
        showLabel("App?  Click the app's window (Esc cancels)")
        for screen in NSScreen.screens {
            let window = OverlayWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.level = .screenSaver
            window.isOpaque = false
            window.backgroundColor = NSColor.black.withAlphaComponent(0.08)
            window.acceptsMouseMovedEvents = true
            window.isReleasedWhenClosed = false
            let view = OverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.onClick = { [weak self] in self?.pickedApp() }
            view.onCancel = { [weak self] in self?.finish(nil) }
            window.contentView = view
            window.setFrame(screen.frame, display: true)
            window.orderFrontRegardless()
            overlays.append(window)
        }
        NSApp.activate(ignoringOtherApps: true)
        overlays.first?.makeKey()
        overlays.first?.makeFirstResponder(overlays.first?.contentView)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            self?.moveLabel()
            return event
        } as Any)
        moveLabel()
    }

    // MARK: label

    private func showLabel(_ text: String) {
        if label == nil {
            let field = NSTextField(labelWithString: text)
            field.font = .boldSystemFont(ofSize: 13)
            field.textColor = .white
            field.drawsBackground = true
            field.backgroundColor = NSColor.black.withAlphaComponent(0.75)
            field.sizeToFit()
            let panel = NSPanel(contentRect: field.frame.insetBy(dx: -6, dy: -4), styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            panel.ignoresMouseEvents = true
            panel.isOpaque = false
            panel.backgroundColor = NSColor.black.withAlphaComponent(0.75)
            panel.hasShadow = true
            field.frame.origin = NSPoint(x: 6, y: 4)
            panel.contentView?.addSubview(field)
            label = panel
            labelText = field
        }
        labelText?.stringValue = text
        labelText?.sizeToFit()
        if let field = labelText { label?.setContentSize(NSSize(width: field.frame.width + 12, height: field.frame.height + 8)) }
        label?.orderFrontRegardless()
    }

    private func moveLabel() {
        let p = NSEvent.mouseLocation
        label?.setFrameOrigin(NSPoint(x: p.x + 18, y: p.y - 34))
    }

    // MARK: picking

    private func pickedApp() {
        let point = NSEvent.mouseLocation
        overlays.forEach { $0.orderOut(nil) }
        guard let pid = windowOwner(at: point), let app = NSRunningApplication(processIdentifier: pid) else {
            finish(nil)
            return
        }
        let target = Target(name: app.localizedName ?? app.bundleIdentifier ?? "App", bundleId: app.bundleIdentifier,
                            pid: pid, domain: nil)
        if app.bundleIdentifier == chromeBundleId {
            pickTab(target)
        } else {
            finish(target)
        }
    }

    /// The app owning the frontmost normal window under a point (AppKit screen coordinates).
    private func windowOwner(at point: NSPoint) -> pid_t? {
        // the window list is in Quartz coordinates: origin at the top left of the primary screen
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let quartz = CGPoint(x: point.x, y: primaryHeight - point.y)
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for window in windows {
            guard (window[kCGWindowLayer as String] as? Int) == 0,
                  let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict), bounds.contains(quartz) else { continue }
            return pid
        }
        return nil
    }

    private func pickTab(_ target: Target) {
        removeMonitors()
        overlays.forEach { $0.close() }
        overlays = []
        showLabel("Tab?  Click the tab to customize")
        moveLabel()
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            self?.moveLabel()
        } as Any)
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            self?.removeMonitors()
            // give Chrome a moment to switch tabs before asking which one is active
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                var picked = target
                picked.domain = activeChromeDomain()
                self?.finish(picked)
            }
        } as Any)
    }

    private func removeMonitors() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors = []
    }

    private func finish(_ target: Target?) {
        removeMonitors()
        overlays.forEach { $0.close() }
        overlays = []
        label?.orderOut(nil)
        let done = self.done
        self.done = nil
        done?(target)
    }
}

/// The host part of the URL in Chrome's front window's active tab, as the host matches it (e.g. cad.onshape.com).
func activeChromeDomain() -> String? {
    let source = "tell application \"Google Chrome\" to if (count of windows) > 0 then return URL of active tab of front window"
    var error: NSDictionary?
    guard let result = NSAppleScript(source: source)?.executeAndReturnError(&error).stringValue,
          let host = URL(string: result)?.host, !host.isEmpty else { return nil }
    return host.lowercased()
}
