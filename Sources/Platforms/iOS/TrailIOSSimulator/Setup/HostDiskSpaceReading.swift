import Foundation
import TrailRuntime

/// Free space where simulator runtimes are installed; behind a protocol so tests set the number.
public protocol HostDiskSpaceReading: Sendable {
    func read() -> HostDiskSpace?
}

/// `volumeAvailableCapacityForImportantUsage` of the system volume: the figure Finder and
/// Storage settings show, which counts purgeable space as available.
public struct SystemHostDiskSpaceReader: HostDiskSpaceReading {
    private let path: String

    public init(path: String = "/") {
        self.path = path
    }

    public func read() -> HostDiskSpace? {
        do {
            let values = try URL(fileURLWithPath: path)
                .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            guard let free = values.volumeAvailableCapacityForImportantUsage else {
                IOSSimulatorLog.runtime.debug("Free disk space is not reported for the system volume.")
                return nil
            }
            return HostDiskSpace(freeBytes: free, volume: path)
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Could not read free disk space: \(error: error)"
            )
            return nil
        }
    }
}
