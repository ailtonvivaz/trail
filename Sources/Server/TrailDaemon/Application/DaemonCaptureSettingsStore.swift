import Foundation
import TrailRuntime
import TrailTools

/// What the person chose for Captures, one document for the Desktop, the CLI and the MCP.
struct CaptureSettings: Codable, Equatable, Sendable {
    /// Whether a screen video records the device's sound. Off by default: turning it on is the gesture that
    /// lets Trail ask macOS for System Audio Recording.
    var recordsDeviceSound: Bool
    /// The Desktop's "Don't ask again" of the reminder that a video is about to record without sound.
    var soundReminderSuppressed: Bool

    static let `default` = CaptureSettings(recordsDeviceSound: false, soundReminderSuppressed: false)
}

/// The settings plus the permission the daemon last saw (derived, never persisted: macOS owns it).
struct CaptureSettingsState: Equatable, Sendable {
    var settings: CaptureSettings
    var systemAudioPermission: SystemAudioPermission
}

/// Where the daemon keeps `CaptureSettings`: `capture-settings.json` in its data folder.
///
/// Same contract as `DaemonQuitSettingsStore`: the actor owns the read-modify-write, each change is written
/// atomically before the cached copy advances, then `changes()` wakes the `captureSettings` topic. The topic
/// also wakes when the System Audio permission outcome changes. A file Trail cannot read is logged and
/// replaced by the defaults.
///
/// Turning `recordsDeviceSound` on from off is the gesture: it runs `SystemAudioRecordingIntent.grant()`
/// (the macOS prompt). The permission is never asked from anywhere else.
actor DaemonCaptureSettingsStore {
    private let fileURL: URL
    private let logger: TrailLogger
    private let systemAudio: SystemAudioRecordingIntent
    private let signal = ChangeSignal<Int>()
    private var cached: CaptureSettings?

    init(
        dataDirectory: URL,
        systemAudio: SystemAudioRecordingIntent,
        logger: TrailLogger = TrailLogger(.daemon, "capture-settings")
    ) {
        fileURL = dataDirectory.appendingPathComponent("capture-settings.json", isDirectory: false)
        self.systemAudio = systemAudio
        self.logger = logger
        // The gate opens once, when the daemon starts: a user whose setting is already on keeps it open across
        // restarts, with no probe, so no prompt without a gesture. Never lazily from a read.
        let loaded = Self.load(from: fileURL, logger: logger) ?? .default
        cached = loaded
        systemAudio.restore(isAllowed: loaded.recordsDeviceSound)
    }

    func settings() -> CaptureSettings {
        if let cached { return cached }
        let loaded = Self.load(from: fileURL, logger: logger) ?? .default
        cached = loaded
        return loaded
    }

    func state() -> CaptureSettingsState {
        CaptureSettingsState(settings: settings(), systemAudioPermission: systemAudio.permission)
    }

    /// The sound a recording gets: the per-recording override, else the setting.
    func effectiveSound(override: Bool?) -> Bool {
        override ?? settings().recordsDeviceSound
    }

    /// Changes the fields given; nil leaves a field as it is.
    @discardableResult
    func change(recordsDeviceSound: Bool?, soundReminderSuppressed: Bool?) async throws -> CaptureSettingsState {
        guard recordsDeviceSound != nil || soundReminderSuppressed != nil else {
            throw TrailError(
                code: .invalidArgument,
                message: "A capture settings change needs recordsDeviceSound or soundReminderSuppressed."
            )
        }
        let before = settings()
        var updated = before
        if let recordsDeviceSound { updated.recordsDeviceSound = recordsDeviceSound }
        if let soundReminderSuppressed { updated.soundReminderSuppressed = soundReminderSuppressed }
        guard updated != before else { return state() }
        try persist(updated)
        logger.info(
            "Capture settings changed",
            [
                "recordsDeviceSound": .public(updated.recordsDeviceSound),
                "soundReminderSuppressed": .public(updated.soundReminderSuppressed),
            ]
        )
        signal.notifyAll()
        if before.recordsDeviceSound != updated.recordsDeviceSound {
            if updated.recordsDeviceSound {
                // The gesture: the prompt appears now. The outcome lands in the permission state, which wakes
                // the topic again; a refusal keeps the setting on (recordings say `permission_denied`).
                let outcome = await systemAudio.grant()
                let outcomeText: StaticString = switch outcome {
                case .granted: "granted"
                case .denied: "denied"
                case .notDetermined: "notDetermined"
                }
                logger.info("System Audio Recording asked", ["outcome": .public(outcomeText)])
            } else {
                systemAudio.revoke()
            }
        }
        return state()
    }

    /// Yields after each change of the settings or of the permission outcome (latest-only per observer).
    nonisolated func changes() -> AsyncStream<Void> {
        let own = signal.changes()
        let permission = systemAudio.changes()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let ownTask = Task { for await _ in own { continuation.yield() } }
            let permissionTask = Task { for await _ in permission { continuation.yield() } }
            continuation.onTermination = { _ in
                ownTask.cancel()
                permissionTask.cancel()
            }
        }
    }

    private static func load(from fileURL: URL, logger: TrailLogger) -> CaptureSettings? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            return try JSONDecoder().decode(CaptureSettings.self, from: Data(contentsOf: fileURL))
        } catch {
            logger.warning(
                "Capture settings could not be read; using the defaults",
                [
                    "path": .private(fileURL.path),
                    "reason": .error(error),
                ]
            )
            return nil
        }
    }

    private func persist(_ settings: CaptureSettings) throws {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(settings).write(to: fileURL, options: .atomic)
            cached = settings
        } catch {
            throw TrailError(
                code: .internal,
                message: "Could not save the capture settings.",
                details: [
                    .init(key: "path", value: fileURL.path),
                    .init(key: "cause", value: String(describing: error)),
                ]
            )
        }
    }
}
