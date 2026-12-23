import Foundation
import TrailAppUI
import TrailClient

extension TrailDesktopService: SoundOutputServicing {
    func observeSoundOutput(deviceID: String) async -> AsyncThrowingStream<AppObserved<SoundOutputState>, any Error> {
        AppObservation.soundOutput(client, deviceID: deviceID)
    }

    func changeSoundOutput(_ change: SoundOutputChange, deviceID: String) async throws -> SoundOutputState {
        try await client.changeSoundOutput(change, deviceID: deviceID)
    }
}
