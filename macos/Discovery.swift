import AppKit
import ApplicationServices

// Finds an app's keyboard shortcuts by reading its menu bar through the Accessibility API. Needs this app to be
// trusted under System Settings > Privacy & Security > Accessibility.

/// Whether Accessibility is granted; with prompt, macOS shows its dialog (once) when it isn't.
func accessibilityTrusted(prompt: Bool) -> Bool {
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
    return AXIsProcessTrustedWithOptions(options)
}

private func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

private func children(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, kAXChildrenAttribute as String) as? [AXUIElement] ?? []
}

// AXMenuItemCmdModifiers: shift 1, option 2, control 4, and 8 means there's no command key
private func modifiers(_ ax: Int) -> Modifiers {
    var m: Modifiers = []
    if ax & 1 != 0 { m.insert(.shift) }
    if ax & 2 != 0 { m.insert(.option) }
    if ax & 4 != 0 { m.insert(.control) }
    if ax & 8 == 0 { m.insert(.command) }
    return m
}

private func shortcut(of item: AXUIElement) -> Keystroke? {
    let mods = modifiers((attribute(item, "AXMenuItemCmdModifiers") as? Int) ?? 0)
    if let char = attribute(item, "AXMenuItemCmdChar") as? String, !char.isEmpty,
       let k = keystroke(character: char, modifiers: mods) {
        return k
    }
    if let vk = attribute(item, "AXMenuItemCmdVirtualKey") as? Int, let k = keystroke(virtualKey: vk, modifiers: mods) {
        return k
    }
    if let glyph = attribute(item, "AXMenuItemCmdGlyph") as? Int, glyph != 0, let k = keystroke(menuGlyph: glyph, modifiers: mods) {
        return k
    }
    return nil
}

/// Every menu item with a shortcut, in menu order; nil when Accessibility isn't granted. Slow for big menus, so call
/// it off the main thread.
func discoverShortcuts(pid: pid_t) -> [MenuShortcut]? {
    guard accessibilityTrusted(prompt: false) else { return nil }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 1.0)
    guard let barValue = attribute(app, kAXMenuBarAttribute as String) else { return [] }
    let bar = barValue as! AXUIElement
    var found: [MenuShortcut] = []
    var seen = 0

    func walk(_ menu: AXUIElement, top: String, path: [String], depth: Int) {
        for item in children(menu) {
            seen += 1
            guard seen < 3000, depth < 5 else { return }
            let title = (attribute(item, kAXTitleAttribute as String) as? String) ?? ""
            let submenus = children(item)
            if !submenus.isEmpty {
                for submenu in submenus { walk(submenu, top: top, path: title.isEmpty ? path : path + [title], depth: depth + 1) }
            } else if !title.isEmpty, let k = shortcut(of: item) {
                found.append(MenuShortcut(menu: top, title: (path + [title]).joined(separator: " > "), keystroke: k))
            }
        }
    }

    // the first menu is the Apple menu, which every app shares
    for top in children(bar).dropFirst() {
        let name = (attribute(top, kAXTitleAttribute as String) as? String) ?? ""
        for menu in children(top) { walk(menu, top: name, path: [], depth: 0) }
    }
    return found
}
