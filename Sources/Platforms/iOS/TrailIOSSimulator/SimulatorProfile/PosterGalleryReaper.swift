import Darwin
import Foundation
import SQLite3

/// Wallpaper extensions that run only to fill the wallpaper picker's gallery.
///
/// PosterBoard starts every poster provider it knows so the gallery has a preview of each — on
/// iOS 27.2 a warm Simulator carries 17 of them, about 1.4 GB — while the lock screen shows one.
/// Terminating the ones the lock screen does not use writes nothing to the device, the home screen
/// stays drawn, and they do not come back until someone opens the gallery (measured:
/// 1.36 GB down to 277 MB).
///
/// PosterBoard's own database says which poster is on the lock screen. When it cannot be read,
/// nothing is touched: without it, any termination could be the poster on screen.
struct PosterGalleryReaper: Sendable {
    static let extensionPoint = "com.apple.posterkit.provider"
    static let lockScreenRole = "PRPosterRoleLockScreen"

    private let deviceDataDirectory: @Sendable (String) -> URL
    private let processes: @Sendable (String) -> [LaunchdSimGuestProcess]?
    private let terminate: @Sendable (LaunchdSimGuestProcess) -> Bool

    init(
        deviceDataDirectory: @escaping @Sendable (String) -> URL = Self.coreSimulatorDataDirectory,
        processes: @escaping @Sendable (String) -> [LaunchdSimGuestProcess]? = {
            LaunchdSimProcessSampler().guestProcesses(udid: $0)
        },
        terminate: @escaping @Sendable (LaunchdSimGuestProcess) -> Bool = Self.terminateIfStillTheSame
    ) {
        self.deviceDataDirectory = deviceDataDirectory
        self.processes = processes
        self.terminate = terminate
    }

    /// Terminates the gallery-only providers of one booted Simulator; returns their bundle IDs.
    func reap(udid: String) -> [String] {
        let dataDirectory = deviceDataDirectory(udid)
        guard let keep = Self.lockScreenProviders(dataDirectory: dataDirectory), !keep.isEmpty else {
            IOSSimulatorLog.runtime.debug(
                "No lock screen poster could be read for \(udid, privacy: .id); leaving every wallpaper extension running."
            )
            return []
        }
        guard let running = processes(udid) else { return [] }

        var reaped: [String] = []
        for victim in Self.victims(running, keep: keep, provider: Self.posterProvider) {
            if terminate(victim.process) {
                reaped.append(victim.bundleID)
            }
        }
        return reaped
    }

    // MARK: - Decisions, kept pure for tests

    /// The poster processes whose provider the lock screen does not use. Anything that is not a
    /// poster provider — widgets, apps, daemons — is never a victim.
    static func victims(
        _ processes: [LaunchdSimGuestProcess],
        keep: Set<String>,
        provider: (String) -> String?
    ) -> [(process: LaunchdSimGuestProcess, bundleID: String)] {
        processes.compactMap { process in
            guard let bundleID = provider(process.executablePath), !keep.contains(bundleID) else {
                return nil
            }
            return (process, bundleID)
        }
    }

    /// The bundle ID of the poster provider an executable belongs to, read from its `.appex`
    /// Info.plist; `nil` for anything that is not a poster provider.
    static func posterProvider(executablePath: String) -> String? {
        guard let identity = extensionIdentity(executablePath: executablePath),
              identity.point == extensionPoint
        else { return nil }
        return identity.bundleID
    }

    /// The extension point and bundle ID of the `.appex` an executable belongs to; `nil` for
    /// anything that is not an extension. Reads both the ExtensionKit and the older key.
    static func extensionIdentity(executablePath: String) -> (point: String, bundleID: String)? {
        guard let range = executablePath.range(of: ".appex/", options: .backwards) else { return nil }
        let appex = URL(fileURLWithPath: String(executablePath[..<range.lowerBound]) + ".appex")
        let infoURL = appex.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: infoURL) else { return nil }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let info = plist as? [String: Any]
        else {
            IOSSimulatorLog.runtime.debug(
                "An extension's Info.plist did not parse; treating it as not an extension. path=\(infoURL.path, privacy: .private)"
            )
            return nil
        }
        let point = (info["EXAppExtensionAttributes"] as? [String: Any])?["EXExtensionPointIdentifier"] as? String
            ?? (info["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String
        guard let point, let bundleID = info["CFBundleIdentifier"] as? String else { return nil }
        return (point, bundleID)
    }

    /// The providers of every poster PosterBoard has on the lock screen, or `nil` when its
    /// database cannot be read.
    static func lockScreenProviders(dataDirectory: URL) -> Set<String>? {
        let store = dataDirectory
            .appendingPathComponent("Library/Application Support/PRBPosterExtensionDataStore", isDirectory: true)
        guard let versions = try? FileManager.default.contentsOfDirectory(atPath: store.path) else {
            return nil
        }
        var providers: Set<String> = []
        var readAny = false
        for version in versions {
            let database = store
                .appendingPathComponent(version, isDirectory: true)
                .appendingPathComponent("PBFPosterExtensionDataStoreSQLiteDatabase.sqlite3")
            guard FileManager.default.fileExists(atPath: database.path) else { continue }
            guard let found = readLockScreenProviders(in: database) else { continue }
            readAny = true
            providers.formUnion(found)
        }
        return readAny ? providers : nil
    }

    private static func readLockScreenProviders(in database: URL) -> Set<String>? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            IOSSimulatorLog.runtime.debug(
                "Could not open PosterBoard's database; cause=\(String(cString: sqlite3_errmsg(handle)), privacy: .private)"
            )
            sqlite3_close(handle)
            return nil
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 1_000)

        let query = """
        SELECT p.providerId FROM poster p
        JOIN posterRoleMembership m ON m.posterUUID = p.UUID
        WHERE m.roleId = ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, query, -1, &statement, nil) == SQLITE_OK else {
            IOSSimulatorLog.runtime.debug(
                "PosterBoard's database has an unexpected shape; cause=\(String(cString: sqlite3_errmsg(handle)), privacy: .private)"
            )
            return nil
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, lockScreenRole, -1, transient)

        var providers: Set<String> = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                IOSSimulatorLog.runtime.debug(
                    "Reading PosterBoard's database stopped early; cause=\(String(cString: sqlite3_errmsg(handle)), privacy: .private)"
                )
                return nil
            }
            if let text = sqlite3_column_text(statement, 0) {
                providers.insert(String(cString: text))
            }
        }
        return providers
    }

    // MARK: - The host side

    static let coreSimulatorDataDirectory: @Sendable (String) -> URL = { udid in
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Developer/CoreSimulator/Devices", isDirectory: true)
            .appendingPathComponent(udid, isDirectory: true)
            .appendingPathComponent("data", isDirectory: true)
    }

    /// A pid can be reused between the walk and the signal; the executable is read again first.
    static let terminateIfStillTheSame: @Sendable (LaunchdSimGuestProcess) -> Bool = { process in
        guard DarwinLaunchdSimProcessLocator.arguments(of: process.pid)?.first == process.executablePath else {
            return false
        }
        guard kill(process.pid, SIGTERM) == 0 else {
            IOSSimulatorLog.runtime.debug(
                "Could not terminate wallpaper extension pid=\(process.pid, privacy: .public); errno=\(errno, privacy: .public)"
            )
            return false
        }
        return true
    }
}
