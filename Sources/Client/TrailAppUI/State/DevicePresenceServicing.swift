import Foundation
import TrailClient

public protocol DevicePresenceServicing: Sendable {
    /// Who uses the device (`deviceDrivers` topic): every CLI, MCP server and Trail
    /// Desktop holding it, this app included, each until 15 s after it lets go. The current list,
    /// then every change; the client below reconnects and resubscribes on its own.
    func observeDeviceDrivers(
        deviceID: String
    ) async -> AsyncThrowingStream<AppObserved<DeviceDrivers>, any Error>
    /// This app's own instance id, to leave itself out of the list.
    var presenceInstanceID: String { get }
}

extension DevicePresenceServicing {
    /// Services without the observation channel (previews, tests) show nobody.
    public func observeDeviceDrivers(
        deviceID _: String
    ) async -> AsyncThrowingStream<AppObserved<DeviceDrivers>, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    public var presenceInstanceID: String { "" }
}
