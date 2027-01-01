import Foundation
import TrailAPITypes

// Capture settings: what Captures do (the device's sound in a video), one document in the daemon read and
// changed the same way by the Desktop, the CLI and the MCP; changes arrive on the `captureSettings` topic.

/// The macOS System Audio Recording permission as the daemon last saw it.
public enum TrailSystemAudioPermission: String, Codable, CaseIterable, Sendable {
    case granted
    case denied
    case notDetermined
}

/// Platform versions named by texts about a video's sound, shown by interpolation; this is the one place the
/// numbers live. An Android device records sound from the major version of its release. The iOS version
/// explains `ios_26_or_earlier` on videos saved with that reason: iPhone and iPad below it record sound over USB.
public enum TrailDeviceSoundRequirement {
    public static let minimumIOSMajorVersion = 27
    public static let minimumAndroidMajorVersion = 13
}

/// What Captures do.
public struct TrailCaptureSettings: Codable, Equatable, Sendable {
    /// True: a screen video records the device's sound next to the picture.
    public var recordsDeviceSound: Bool
    /// True once the person chose "Don't ask again" on the Desktop's reminder about a video without sound.
    public var soundReminderSuppressed: Bool
    /// Derived by the daemon, never set by a client.
    public var systemAudioPermission: TrailSystemAudioPermission

    public init(
        recordsDeviceSound: Bool,
        soundReminderSuppressed: Bool,
        systemAudioPermission: TrailSystemAudioPermission
    ) {
        self.recordsDeviceSound = recordsDeviceSound
        self.soundReminderSuppressed = soundReminderSuppressed
        self.systemAudioPermission = systemAudioPermission
    }

    /// The daemon's defaults, also what a client assumes before its first reading.
    public static let `default` = TrailCaptureSettings(
        recordsDeviceSound: false,
        soundReminderSuppressed: false,
        systemAudioPermission: .notDetermined
    )
}

extension TrailClient {
    public func captureSettings() async throws -> TrailCaptureSettings {
        try await withEnsuredHostWire {
            try await $0.captureSettings()
        }
    }

    /// Changes the fields given (nil leaves a field as it is) and returns the settings after it. Turning
    /// `recordsDeviceSound` on from off is the gesture that makes macOS ask for System Audio Recording.
    @discardableResult
    public func changeCaptureSettings(
        recordsDeviceSound: Bool? = nil,
        soundReminderSuppressed: Bool? = nil
    ) async throws -> TrailCaptureSettings {
        try await withEnsuredHostWire {
            try await $0.changeCaptureSettings(
                recordsDeviceSound: recordsDeviceSound,
                soundReminderSuppressed: soundReminderSuppressed
            )
        }
    }
}

extension TrailObservationTopic where Value == TrailCaptureSettings {
    /// The capture settings: the snapshot on subscribe and every change, from any surface, with the permission.
    public static var captureSettings: TrailObservationTopic<TrailCaptureSettings> {
        TrailObservationTopic(name: "captureSettings", wire: Components.Schemas.CaptureSettings.self) {
            CaptureSettingsWireMapper.settings($0)
        }
    }
}

enum CaptureSettingsWireMapper {
    static func settings(_ source: Components.Schemas.CaptureSettings) -> TrailCaptureSettings {
        TrailCaptureSettings(
            recordsDeviceSound: source.recordsDeviceSound,
            soundReminderSuppressed: source.soundReminderSuppressed,
            systemAudioPermission: permission(source.systemAudioPermission)
        )
    }

    static func permission(_ source: Components.Schemas.SystemAudioPermission) -> TrailSystemAudioPermission {
        switch source {
        case .granted: .granted
        case .denied: .denied
        case .notDetermined: .notDetermined
        }
    }
}
