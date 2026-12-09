import Foundation

/// What the heartbeat of a phone on the network reports (`trail_idevice_presence_*`).
public enum IOSPresenceEvent: Sendable, Equatable {
    /// The first Marco was answered: the phone serves this host.
    case alive(intervalSeconds: Int)
    /// The phone stopped answering (at most once per handle): `reason` is `timeout`, `sleepy`, `connection` or `refused`.
    case lost(reason: String, message: String)
}

/// One open heartbeat. `close()` ends it and returns once it stopped; never call it from the `onEvent` callback.
public protocol IOSPresenceHandle: Sendable {
    func close()
}

public struct IOSDirectNetworkFailure: Error, Sendable, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}

/// The Rust side of the direct Wi-Fi path (one runtime path). The library keeps where each phone is
/// (`setEndpoint`) and reaches it from there for every network call; `openPresence` keeps the phone's heartbeat alive
/// and is the signal that it is still there.
public protocol IOSDirectNetworkTransport: Sendable {
    /// Registers (or replaces) where `udid` is on the network, with the pair record (the plist usbmuxd keeps).
    func setEndpoint(udid: String, ip: String, pairRecord: Data) throws
    func clearEndpoint(udid: String)
    /// Starts the heartbeat over the registered endpoint. `onEvent` runs off the library's thread, in order, and must
    /// not block. Throws when `udid` has no endpoint.
    func openPresence(
        udid: String,
        onEvent: @escaping @Sendable (IOSPresenceEvent) -> Void
    ) throws -> any IOSPresenceHandle
}
