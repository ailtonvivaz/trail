public struct DevicePresentationReceipt: Codable, Sendable, Hashable {
    public let deviceID: DeviceID

    public init(deviceID: DeviceID) {
        self.deviceID = deviceID
    }
}

/// Optional adapter capability: show an already discovered device in the platform's own
/// simulator application.
///
/// This is a host presentation, not a device operation: it creates no Session, starts no Runner
/// and never runs implicitly. Trail never opens the application on its own.
public protocol DevicePresentationProvider: Sendable {
    func presentDevice(_ deviceID: DeviceID) async throws -> DevicePresentationReceipt
}
