import AppKit
import ApplicationServices

// install.sh writes these paths, so the app also works when opened from Finder.
func setting(_ key: String) -> String {
    guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String else {
        fatalError("\(key) is missing from Info.plist; install with install.sh")
    }
    return value
}

// For meeting-doctor.sh, as a second copy started with `open -n`, so macOS treats this app as responsible and the
// helper gets the app's permissions (one run from Terminal gets Terminal's):
//   --meeting-dump zoom|teams|slack|meet <file>   writes whether Accessibility is granted, then the helper's dump
//   --request-accessibility                       asks macOS to show its Accessibility prompt for this app
//   --accessibility-status <file>                 writes "granted" or "not granted" (install.sh)
let arguments = CommandLine.arguments
if arguments.count == 3, arguments[1] == "--accessibility-status" {
    try? (AXIsProcessTrusted() ? "granted\n" : "not granted\n").write(toFile: arguments[2], atomically: true, encoding: .utf8)
    exit(0)
}
if arguments.count == 4, arguments[1] == "--meeting-dump" {
    var text = "app accessibility: \(AXIsProcessTrusted() ? "granted" : "not granted")\n"
    if let helper = Bundle.main.url(forAuxiliaryExecutable: "qmk-meeting") {
        let child = Process()
        child.executableURL = helper
        child.arguments = ["dump", arguments[2]]
        let pipe = Pipe()
        child.standardOutput = pipe
        child.standardError = pipe
        do {
            try child.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            child.waitUntilExit()
            text += String(decoding: data, as: UTF8.self)
        } catch {
            text += "couldn't run the helper: \(error.localizedDescription)\n"
        }
    } else {
        text += "no qmk-meeting in the app bundle\n"
    }
    try? text.write(toFile: arguments[3], atomically: true, encoding: .utf8)
    exit(0)
}
if arguments.count == 2, arguments[1] == "--request-accessibility" {
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(options)
    sleep(2) // the prompt belongs to the system, but give it time to come up before this copy goes
    exit(0)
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
