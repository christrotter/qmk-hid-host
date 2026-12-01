import AppKit

// install.sh writes these paths, so the app also works when opened from Finder.
func setting(_ key: String) -> String {
    guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String else {
        fatalError("\(key) is missing from Info.plist; install with install.sh")
    }
    return value
}

if let id = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != getpid() }) {
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate(host: setting("HostPath"), config: setting("ConfigPath"), logPath: setting("LogPath"))
app.delegate = delegate
app.run()
