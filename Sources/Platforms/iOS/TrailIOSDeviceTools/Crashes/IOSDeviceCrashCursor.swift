import Foundation
import Synchronization
import TrailIOSDevice
import TrailLogging

/// Where the history cursor of each iPhone is kept between daemon runs: the stamp of the newest crash-log file name
/// already read, so `history` lists names and pulls only the newer ones (the device keeps 1,600+ files).
public protocol IOSDeviceCrashCursorStore: Sendable {
    func cursor(udid: String) -> String?
    func save(_ cursor: String, udid: String)
}

/// One small text file per device under `directory` (TRAIL_HOME in the daemon). A failed read or write is logged
/// and only costs a re-read of the newest reports; nothing else depends on it.
public struct FileIOSDeviceCrashCursorStore: IOSDeviceCrashCursorStore {
    private let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func cursor(udid: String) -> String? {
        guard let file = file(udid) else { return nil }
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            let text = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        } catch {
            IOSDeviceToolsLog.crashes.debug(
                "crash cursor unreadable",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
            return nil
        }
    }

    public func save(_ cursor: String, udid: String) {
        guard let file = file(udid) else { return }
        do {
            let manager = FileManager.default
            try manager.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try cursor.write(to: file, atomically: true, encoding: .utf8)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            IOSDeviceToolsLog.crashes.debug(
                "crash cursor not saved",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
        }
    }

    /// nil (logged) when `udid` is not a safe path component: the identifier comes from outside the process.
    private func file(_ udid: String) -> URL? {
        guard IOSDeviceUDID.isPathSafe(udid) else {
            IOSDeviceToolsLog.crashes.debug(
                "crash cursor skipped: identifier is not a safe path component",
                ["device": .id(udid)]
            )
            return nil
        }
        return directory.appendingPathComponent("\(udid).crash-cursor", isDirectory: false)
    }
}

/// In memory, for tests and for a provider built without a data directory.
public final class MemoryIOSDeviceCrashCursorStore: IOSDeviceCrashCursorStore {
    private let values = Mutex<[String: String]>([:])

    public init() {}

    public func cursor(udid: String) -> String? { values.withLock { $0[udid] } }
    public func save(_ cursor: String, udid: String) { values.withLock { $0[udid] = cursor } }
}

/// Where the iPhone's crash evidence is stored on the Mac and how it is paced.
public struct IOSDeviceCrashConfiguration: Sendable {
    /// Pulled `.ips` files stay here: the crash collection copies them when it takes the report in.
    public let reportsDirectory: URL
    public let cursors: any IOSDeviceCrashCursorStore
    /// With no cursor yet, how many of the newest reports `history` reads.
    public let firstHistoryLimit: Int
    /// After a process exit: when the report is looked for (2-20 s, backing off), not polled.
    public let reportReadDelays: [Duration]
    /// How long an event that asks for a process-list re-reading (Trail acted, a process ended) waits to coalesce
    /// with the ones that follow it. Not an interval: with no event nothing is read.
    public let discoveryDebounce: Duration
    /// The shortest time between two re-readings of the process list (trailing edge: a cue inside it waits for its
    /// end). A launch with its pid needs no reading.
    public let minimumRescanInterval: Duration
    /// The most processes whose termination is watched at once (one service connection each): the app under
    /// test and the apps Trail opened.
    public let maximumMonitoredProcesses: Int

    public init(
        reportsDirectory: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-ios-device-crashes", isDirectory: true),
        cursors: (any IOSDeviceCrashCursorStore)? = nil,
        firstHistoryLimit: Int = 50,
        reportReadDelays: [Duration] = [.seconds(2), .seconds(4), .seconds(8), .seconds(16)],
        discoveryDebounce: Duration = .seconds(1),
        minimumRescanInterval: Duration = .seconds(15),
        maximumMonitoredProcesses: Int = 4
    ) {
        self.reportsDirectory = reportsDirectory
        self.cursors = cursors ?? FileIOSDeviceCrashCursorStore(directory: reportsDirectory)
        self.firstHistoryLimit = firstHistoryLimit
        self.reportReadDelays = reportReadDelays
        self.discoveryDebounce = discoveryDebounce
        self.minimumRescanInterval = minimumRescanInterval
        self.maximumMonitoredProcesses = maximumMonitoredProcesses
    }
}
