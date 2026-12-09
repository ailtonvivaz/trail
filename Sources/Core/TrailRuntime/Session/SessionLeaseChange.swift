import Foundation

/// A client's lease on a device's Session starting or ending, with who the client is. In process
/// only, for who-uses-the-device (`deviceDrivers`): unlike `RuntimeLifecycleEvent`, which goes to
/// logs and so leaves out the client instance id and name, this is never logged.
///
/// Every lease a Session grants reports `acquired` once and `released` once (released by its
/// owner, or with the Session when it retires), synchronously, in order per device.
public struct SessionLeaseChange: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case acquired
        case released
    }

    public let kind: Kind
    public let deviceID: DeviceID
    public let leaseID: String
    public let owner: SessionOwnerSnapshot
    public let timestampMonotonicNanoseconds: UInt64

    public init(
        kind: Kind,
        deviceID: DeviceID,
        leaseID: String,
        owner: SessionOwnerSnapshot,
        timestampMonotonicNanoseconds: UInt64
    ) {
        self.kind = kind
        self.deviceID = deviceID
        self.leaseID = leaseID
        self.owner = owner
        self.timestampMonotonicNanoseconds = timestampMonotonicNanoseconds
    }
}

/// Receives every `SessionLeaseChange`, synchronously from the Session that made it: it must not
/// block or call back into the Runtime.
public protocol SessionLeaseChangeSink: Sendable {
    func record(_ change: SessionLeaseChange)
}

public struct NoopSessionLeaseChangeSink: SessionLeaseChangeSink {
    public init() {}

    public func record(_: SessionLeaseChange) {}
}
