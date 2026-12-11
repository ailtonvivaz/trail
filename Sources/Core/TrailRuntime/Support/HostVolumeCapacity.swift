import Foundation

/// Free space of the volume a path lives on, read the same way on every host: on the Mac the
/// "important usage" figure (purgeable space counts as free, as Finder shows it); elsewhere the
/// plain available capacity (statfs on Linux).
public enum HostVolumeCapacity {
    /// Free bytes of the volume holding `url`; nil when the host does not report it.
    public static func availableBytes(at url: URL) throws -> Int64? {
        #if os(macOS)
            return try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage
        #else
            return try url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
                .volumeAvailableCapacity.map(Int64.init)
        #endif
    }
}
