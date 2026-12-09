import Foundation
import Network
import TrailRuntime

/// Time as the setup service sees it: the date, and a sleep that answers false when cancelled.
/// Tests drive it by hand.
protocol PlatformSetupClock: Sendable {
    func now() -> Date
    /// True when the time passed; false when the sleeping task was cancelled.
    func sleep(seconds: Double) async -> Bool
}

struct SystemPlatformSetupClock: PlatformSetupClock {
    func now() -> Date { Date() }

    func sleep(seconds: Double) async -> Bool {
        do {
            try await Task.sleep(for: .seconds(max(seconds, 0)))
            return true
        } catch {
            // The only error is cancellation, which the caller reads from this answer.
            return false
        }
    }
}

/// Whether the Mac has a usable network path. The stream yields the current state first, then
/// each change.
protocol PlatformSetupNetworkMonitoring: Sendable {
    func reachability() -> AsyncStream<Bool>
}

struct NWPathPlatformSetupNetworkMonitor: PlatformSetupNetworkMonitoring {
    func reachability() -> AsyncStream<Bool> {
        AsyncStream(Bool.self, bufferingPolicy: .bufferingNewest(1)) { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                continuation.yield(path.status == .satisfied)
            }
            continuation.onTermination = { @Sendable _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "app.vivaz.trail.platform-setup-network"))
        }
    }
}

/// The watchdog's thresholds, the same for every platform. Seconds throughout.
struct PlatformSetupTimings: Sendable, Hashable {
    var watchdogTick: Double = 1
    /// No bytes for this long, with network: `stalled`.
    var stallAfter: Double = 30
    /// Stalled for this long: cancel and fail as `timeout`.
    var stallTimeout: Double = 5 * 60
    /// No network for this long: cancel and fail as `network`.
    var networkTimeout: Double = 10 * 60
    /// `bytesPerSecond` is reported only after this long of steady progress.
    var rateWindow: Double = 10
    /// Progress-only changes reach observers at most this often.
    var progressInterval: Double = 0.25

    static let standard = PlatformSetupTimings()
}

enum PlatformSetupDiskSpace {
    private static let logger = TrailLogger(.daemon, "platform-setup")

    /// Free space on the system volume, as Finder shows it (purgeable space counts as free).
    static func read() -> HostDiskSpace? {
        do {
            let values = try URL(fileURLWithPath: "/")
                .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            guard let free = values.volumeAvailableCapacityForImportantUsage else {
                logger.debug("Free disk space is not reported for the system volume")
                return nil
            }
            return HostDiskSpace(freeBytes: free, volume: "/")
        } catch {
            logger.debug("Could not read free disk space", ["reason": .error(error)])
            return nil
        }
    }
}
