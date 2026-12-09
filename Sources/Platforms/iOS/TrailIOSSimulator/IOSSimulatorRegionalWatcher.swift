import Foundation

/// "Language or region changed" on a Simulator (its Settings app), from the host file cfprefsd
/// rewrites for the global preferences (`AppleLanguages`, `AppleLocale`):
/// `data/Library/Preferences/.GlobalPreferences.plist`. cfprefsd replaces the file by rename, so a
/// watch on the file itself would go stale: the folder is watched and an event counts only when the
/// plist's modification date moved (other preference files share the folder). The time zone changes
/// only through Trail (`launchctl`), which the daemon signals itself.
enum IOSSimulatorRegionalWatcher {
    static func changes(udid: String) -> AsyncStream<Void> {
        let device = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Developer/CoreSimulator/Devices", isDirectory: true)
            .appendingPathComponent(udid, isDirectory: true)
        let preferences = device.appendingPathComponent("data/Library/Preferences", isDirectory: true)
        let plist = preferences.appendingPathComponent(".GlobalPreferences.plist", isDirectory: false)
        let stamp = PreferencesStamp(file: plist)
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let watch = IOSSimulatorFolderWatch(
            target: preferences,
            boundary: device,
            queueLabel: "app.vivaz.trail.ios-regional",
            isRelevant: { stamp.moved() }
        ) { continuation.yield() }
        continuation.onTermination = { _ in watch.stop() }
        watch.start()
        return stream
    }
}

/// The plist's last seen modification date; `moved()` is true once per change.
private final class PreferencesStamp: @unchecked Sendable {
    private let file: URL
    private let lock = NSLock()
    private var seen: Date?

    init(file: URL) {
        self.file = file
        seen = Self.modified(file)
    }

    func moved() -> Bool {
        let now = Self.modified(file)
        lock.lock()
        defer { lock.unlock() }
        guard now != seen else { return false }
        seen = now
        return true
    }

    private static func modified(_ file: URL) -> Date? {
        do {
            // Not `URL.resourceValues`: a URL caches them, so the date would never move.
            return try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        } catch {
            // Missing until the first preference is written: no date, the next write is a change.
            IOSSimulatorLog.runtime.debug(
                "Global preferences plist not readable error=\(String(describing: error), privacy: .private)"
            )
            return nil
        }
    }
}
