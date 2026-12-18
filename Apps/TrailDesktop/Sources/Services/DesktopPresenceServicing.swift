import Foundation
import TrailAppUI
import TrailClient

extension TrailDesktopService: DevicePresenceServicing {
    func observeMirrorReader(deviceID: String) async -> AsyncThrowingStream<AppObserved<Bool?>, any Error> {
        AppObservation.mirrorReader(client, deviceID: deviceID)
    }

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
