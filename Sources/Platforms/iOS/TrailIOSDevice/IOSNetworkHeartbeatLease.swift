import Foundation

/// One acquired hold on an iPhone's Wi-Fi heartbeat, released once the heartbeat ends or is surrendered.
public protocol IOSNetworkHeartbeatHold: Sendable {
    func release()
}

/// Cross-daemon lease for opening a Wi-Fi heartbeat with a physical iOS device.
///
/// Bonjour browsing is passive and every Trail on this Mac can listen at once. Opening a lockdown
/// heartbeat is exclusive: a second daemon opening one causes the iPhone to close the first daemon's
/// socket, so the two daemons knock each other off every ~5 s. Only the daemon that holds this lease
/// opens the heartbeat; every other daemon stays on Bonjour and reports the device as held by
/// another Trail until the holder lets go or is asked to surrender (Take Over).
public protocol IOSNetworkHeartbeatLease: Sendable {
    /// Acquires the heartbeat lease for `udid`, or returns `nil` when another Trail holds the device
    /// (Session or Wi-Fi heartbeat) or has a standing release request for it.
    func acquire(udid: String) -> (any IOSNetworkHeartbeatHold)?

    /// Signals whenever another Trail may have taken or released a device, waking deferred
    /// advertisements without polling.
    func changes() -> AsyncStream<Void>

    /// Registers a handler invoked when another Trail asks this daemon to surrender `udid`.
    func watchReleaseRequests(_ release: @escaping @Sendable (_ udid: String) async -> Void)
}

/// Lease for a single-daemon or test environment with no other Trail to coordinate with.
public struct UnsharedIOSNetworkHeartbeatLease: IOSNetworkHeartbeatLease {
    public init() {}

    public func acquire(udid _: String) -> (any IOSNetworkHeartbeatHold)? {
        Hold()
    }

    public func changes() -> AsyncStream<Void> {
        AsyncStream { $0.finish() }
    }

    public func watchReleaseRequests(_: @escaping @Sendable (_ udid: String) async -> Void) {}

    private struct Hold: IOSNetworkHeartbeatHold {
        func release() {}
    }
}
