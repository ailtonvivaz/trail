import Foundation

/// What Apple's widget extensions hold in a running Simulator, so the offer to clear them can say
/// how much it saves.
///
/// One extension process serves every widget of its app — two Maps widgets are one process — so
/// this is a sum per process, never per widget, and a snapshot: the system starts an extension to
/// refresh its timeline and may stop it after.
struct AppleWidgetMeter: Sendable {
    static let extensionPoint = "com.apple.widgetkit-extension"

    private let processes: @Sendable (String) -> [LaunchdSimGuestProcess]?
    private let footprint: @Sendable (Int32) -> UInt64
    private let identity: @Sendable (String) -> (point: String, bundleID: String)?

    init(
        processes: @escaping @Sendable (String) -> [LaunchdSimGuestProcess]? = {
            LaunchdSimProcessSampler().guestProcesses(udid: $0)
        },
        footprint: @escaping @Sendable (Int32) -> UInt64 = LaunchdSimProcessSampler.physicalFootprint,
        identity: @escaping @Sendable (String) -> (point: String, bundleID: String)? = {
            PosterGalleryReaper.extensionIdentity(executablePath: $0)
        }
    ) {
        self.processes = processes
        self.footprint = footprint
        self.identity = identity
    }

    /// `nil` when the device is not running.
    func appleWidgetsFootprint(udid: String) -> UInt64? {
        guard let running = processes(udid) else { return nil }
        return running.reduce(UInt64(0)) { total, process in
            guard let extensionIdentity = identity(process.executablePath),
                  extensionIdentity.point == Self.extensionPoint,
                  extensionIdentity.bundleID.hasPrefix("com.apple.")
            else { return total }
            return total &+ footprint(process.pid)
        }
    }
}
