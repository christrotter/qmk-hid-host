import Foundation

/// Settings' Clear Temp Files and Logs: what it removes, found fresh each time.
/// - every `qmk-*` file in the logs folder (~/Library/Logs): the host's log and Build & Flash's are emptied, as the app
///   has them open, the rest (the scans, the rolled-over files, the meeting doctor's reports) removed;
/// - the tests' temp folders in the temp directory (`cargo test`'s `qmk-hid-host-test-*` and the rest, the render's);
/// - `.tmp` files left in the config folder by a write that didn't finish (they're written beside and renamed over).
/// Kept: everything else in the config folder: the config, profiles, layers, the state files the host rewrites, the
/// backups (`.bak`, `settings-backups/`, `sync/`), the shortcuts cache and `issue-logs/` (evidence for open issues).
enum Cleanup {
    struct Item {
        let url: URL
        let bytes: Int64
        let files: Int
    }

    /// The temp directory the tests leave their folders in (the render sets an empty one).
    static var tempFolder = URL(fileURLWithPath: NSTemporaryDirectory())
    static let tempPrefixes = ["qmk-hid-host-test-", "qmk-scans-test-", "qmk-firmware-test-", "qmk-flash-run-", "render-board-empty"]

    static func found(logFolder: URL, configDir: URL) -> [Item] {
        let fm = FileManager.default
        func children(_ dir: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        }
        var urls = children(logFolder).filter { $0.lastPathComponent.hasPrefix("qmk-") }
        urls += children(tempFolder).filter { url in
            tempPrefixes.contains { url.lastPathComponent.hasPrefix($0) }
        }
        if let walk = fm.enumerator(at: configDir, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let url as URL in walk where url.pathExtension == "tmp" { urls.append(url) }
        }
        return urls.map { url in
            let (bytes, files) = size(url)
            return Item(url: url, bytes: bytes, files: files)
        }
    }

    /// A file's size, or a folder's in all, and how many files.
    private static func size(_ url: URL) -> (Int64, Int) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isDirectoryKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return (0, 1) }
        guard values.isDirectory == true else { return (Int64(values.fileSize ?? 0), 1) }
        var bytes: Int64 = 0, files = 0
        for case let child as URL in FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) ?? .init() {
            guard let v = try? child.resourceValues(forKeys: keys), v.isDirectory != true else { continue }
            bytes += Int64(v.fileSize ?? 0)
            files += 1
        }
        return (bytes, files)
    }

    /// Removes them, emptying the logs the app has open instead. Returns what went, and what couldn't.
    static func remove(_ items: [Item], openLogs: [LogStore]) -> (removed: [Item], failed: [(Item, String)]) {
        var removed: [Item] = [], failed: [(Item, String)] = []
        for item in items {
            if let log = openLogs.first(where: { $0.file.standardizedFileURL == item.url.standardizedFileURL }) {
                log.emptyFile()
                removed.append(item)
                continue
            }
            do {
                try FileManager.default.removeItem(at: item.url)
                removed.append(item)
            } catch {
                failed.append((item, error.localizedDescription))
            }
        }
        return (removed, failed)
    }

    static func summary(_ items: [Item]) -> String {
        let bytes = items.reduce(0) { $0 + $1.bytes }, files = items.reduce(0) { $0 + $1.files }
        return "\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) in \(files) file\(files == 1 ? "" : "s")"
    }
}
