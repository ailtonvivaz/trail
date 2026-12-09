import Foundation
import TrailLogging

/// The pid of an installed application's process, from the device's process list. The remote accessibility
/// service reads by pid, and asking a pid that is not on screen freezes the phone's `axauditd`: so the
/// pid always comes from this lookup, never from a scan.
///
/// A found pid is kept and checked by the caller (the app root read fails when the process is gone); `forget`
/// drops it so the next lookup reads the list again, which costs ~0.7 s on the phone.
actor IOSDeviceApplicationProcessLookup {
    private static let logger = TrailLogger(.ios, "device-ax-process")

    private let services: any IOSDeviceServices
    private var installed: [IOSDeviceInstalledApp]?
    private var known: [String: UInt32] = [:]

    init(services: any IOSDeviceServices) {
        self.services = services
    }

    /// The pid of the process of `bundleIdentifier`, or `nil` when the app is not installed or not running.
    func processID(of bundleIdentifier: String) async throws -> UInt32? {
        if let pid = known[bundleIdentifier] { return pid }
        let clock = ContinuousClock()
        if installed?.contains(where: { $0.bundleIdentifier == bundleIdentifier }) != true {
            let started = clock.now
            installed = try await services.installedApps(includeHidden: false)
            Self.logger.debug("remote AX lookup read the installed apps", [
                "ms": .public(Self.milliseconds(started.duration(to: clock.now))),
                "apps": .public(installed?.count ?? 0),
            ])
        }
        guard let app = installed?.first(where: { $0.bundleIdentifier == bundleIdentifier }) else { return nil }
        let started = clock.now
        let processes = try await services.foregroundProcesses()
        Self.logger.debug("remote AX lookup read the processes", [
            "ms": .public(Self.milliseconds(started.duration(to: clock.now))),
            "processes": .public(processes.count),
        ])
        guard
            let process = processes.first(where: {
                $0.isApplication && IOSDeviceApplicationMapper.isProcess(executable: $0.realAppName, inBundleAt: app.path)
            })
        else {
            Self.logger.debug("remote AX lookup found no running process for the application")
            return nil
        }
        known[bundleIdentifier] = process.pid
        return process.pid
    }

    /// Classify only the foreign processes perception has an explicit policy for. A WebContent executable
    /// can draw at the hit point, but its name cannot identify the app that hosts it.
    func foreignAccessibilitySurfaces() async throws -> [Int64: ForeignAccessibilitySurface] {
        let processes = try await services.foregroundProcesses()
        var surfaces: [Int64: ForeignAccessibilitySurface] = [:]
        for process in processes {
            if process.realAppName == "/System/Library/CoreServices/SpringBoard.app/SpringBoard" {
                surfaces[Int64(process.pid)] = .springBoard
            } else if process.name == "com.apple.WebKit.WebContent" || process.realAppName.contains("WebKit.WebContent") {
                surfaces[Int64(process.pid)] = .webContent
            }
        }
        return surfaces
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }

    static let springBoard = "com.apple.springboard"

    enum ForeignAccessibilitySurface: Sendable {
        case springBoard
        case webContent
    }

    /// Drops the kept pid of an application (its process ended or the read of it failed).
    func forget(_ bundleIdentifier: String) {
        known.removeValue(forKey: bundleIdentifier)
    }
}
