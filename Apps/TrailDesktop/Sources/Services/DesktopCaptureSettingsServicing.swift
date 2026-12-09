import Foundation
import TrailClient

/// What Captures do (`capture-settings`, topic `captureSettings`): one document in the daemon, the
/// same the CLI and the MCP change. Turning `recordsDeviceSound` on from off is the gesture that makes
/// macOS ask for System Audio Recording.
protocol DesktopCaptureSettingsServicing: Sendable {
    func observeCaptureSettings() async -> AsyncThrowingStream<DesktopObserved<TrailCaptureSettings>, any Error>
    func changeCaptureSettings(
        recordsDeviceSound: Bool?,
        soundReminderSuppressed: Bool?
    ) async throws -> TrailCaptureSettings
}

extension TrailDesktopService: DesktopCaptureSettingsServicing {
    func observeCaptureSettings() async -> AsyncThrowingStream<DesktopObserved<TrailCaptureSettings>, any Error> {
        Self.desktopObservation(client.observe(.captureSettings), topic: "captureSettings") { $0 }
    }

    func changeCaptureSettings(
        recordsDeviceSound: Bool?,
        soundReminderSuppressed: Bool?
    ) async throws -> TrailCaptureSettings {
        try await client.changeCaptureSettings(
            recordsDeviceSound: recordsDeviceSound,
            soundReminderSuppressed: soundReminderSuppressed
        )
    }
}
