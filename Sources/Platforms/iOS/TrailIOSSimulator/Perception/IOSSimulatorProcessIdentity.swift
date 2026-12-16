import Darwin
import Foundation
import Synchronization

/// Which application a Simulator guest process runs, from the host.
///
/// Guest processes are host processes: `proc_pidpath` gives the executable inside the app bundle
/// (`…/SpringBoard.app/SpringBoard`, `…/Containers/Bundle/Application/<id>/X.app/X`). Reading the
/// bundle identifier from there is a file read, not the ~1 s `simctl spawn` round trip. Measured
/// With a notification alert up, the frontmost accessibility application is
/// SpringBoard, pid of the host's SpringBoard of that runtime.
package enum IOSSimulatorProcessIdentity {
    static let springBoardBundleIdentifier = "com.apple.springboard"

    private static let cache = Mutex<[String: String]>([:])

    package static func bundleIdentifier(processID: Int32) -> String? {
        guard let bundlePath = applicationBundlePath(processID: processID) else { return nil }
        if let cached = cache.withLock({ $0[bundlePath] }) { return cached }
        guard let identifier = Bundle(path: bundlePath)?.bundleIdentifier else {
            IOSSimulatorLog.runtime.debug(
                "No bundle identifier at \(bundlePath, privacy: .private) for guest pid \(processID, privacy: .id)"
            )
            return nil
        }
        cache.withLock { $0[bundlePath] = identifier }
        return identifier
    }

    /// Whether the process is one of the system's view services: an app bundle tagged as hidden,
    /// with no icon on the Home screen, that draws inside another app.
    package static func isViewService(processID: Int32) -> Bool {
        guard let bundlePath = applicationBundlePath(processID: processID) else { return false }
        return isViewService(infoDictionary: Bundle(path: bundlePath)?.infoDictionary ?? [:])
    }

    static func isViewService(infoDictionary: [String: Any]) -> Bool {
        (infoDictionary["SBAppTags"] as? [String])?.contains("hidden") == true
    }

    private static func applicationBundlePath(processID: Int32) -> String? {
        guard processID > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(processID, &buffer, UInt32(buffer.count))
        guard length > 0 else {
            IOSSimulatorLog.runtime.debug(
                "proc_pidpath failed for guest pid \(processID, privacy: .id): errno \(errno, privacy: .public)"
            )
            return nil
        }
        let executable = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return applicationBundlePath(ofExecutable: executable)
    }

    /// The `.app` an executable is the main binary of: an iOS app's executable sits directly in
    /// its bundle. A process that is no app's main binary runs no application (WebKit's
    /// WebContent service, an `.appex`), even when some folder above it ends in `.app` (a
    /// runtime installed inside `Xcode.app`).
    static func applicationBundlePath(ofExecutable executable: String) -> String? {
        guard let range = executable.range(of: ".app/", options: .backwards),
              !executable[range.upperBound...].isEmpty,
              !executable[range.upperBound...].contains("/")
        else { return nil }
        return String(executable[..<range.lowerBound]) + ".app"
    }

    /// The application each process runs, one resolution per process: the owner of every node
    /// of an accessibility read, for the tree and for Perception alike.
    package static func applicationIDs(
        of processIDs: [Int32?],
        resolving resolve: (Int32) -> String? = bundleIdentifier(processID:)
    ) -> [String?] {
        var known: [Int32: String?] = [:]
        return processIDs.map { processID in
            guard let processID else { return nil }
            if let owner = known[processID] { return owner }
            let owner = resolve(processID)
            known[processID] = owner
            return owner
        }
    }
}
