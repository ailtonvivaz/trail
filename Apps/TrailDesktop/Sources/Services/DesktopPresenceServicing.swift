import Foundation
import TrailAppUI
import TrailClient

extension TrailDesktopService: DevicePresenceServicing {
    func observeDeviceDrivers(
        deviceID: String
    ) async -> AsyncThrowingStream<AppObserved<DeviceDrivers>, any Error> {
        AppObservation.deviceDrivers(client, deviceID: deviceID)
    }

    nonisolated var presenceInstanceID: String { client.clientInstanceID }

    func releaseDeviceControl(deviceID: String) async throws -> DeviceControlReleaseReceipt {
        try await client.releaseDeviceControl(deviceID: deviceID)
    }
}
