import Foundation
import TrailAppUI
import TrailClient

extension TrailDesktopService: RotationLockServicing {
    func setRotationLock(deviceID: String, automatic: Bool) async throws -> DeviceRotationLockState {
        try await client.setDeviceRotationLock(deviceID: deviceID, automatic: automatic).state
    }

    func observeRotationLock(
        deviceID: String
    ) async -> AsyncThrowingStream<AppObserved<Result<DeviceRotationLockState, any Error>>, any Error> {
        AppObservation.rotationLock(client, deviceID: deviceID)
    }
}
