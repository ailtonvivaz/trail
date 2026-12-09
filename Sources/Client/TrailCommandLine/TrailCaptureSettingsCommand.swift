import ArgumentParser
import Foundation
import TrailClient

/// `trail capture settings`: reads, or with options changes, what Captures do. The same document as
/// Trail Desktop's Settings and the MCP's `get_capture_settings`/`set_capture_settings`.
struct CaptureSettingsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "settings",
        abstract: "Read or change what Captures do.",
        discussion: """
            With no option, prints the settings. --device-sound on makes a screen video record the \
            device's sound next to the picture: on the iOS Simulator (turning it on asks macOS for \
            System Audio Recording), the Android Emulator, Android \(TrailDeviceSoundRequirement.minimumAndroidMajorVersion)+ devices and iPhone/iPad on iOS \(TrailDeviceSoundRequirement.minimumIOSMajorVersion)+. off records no sound. One video can differ: \
            trail capture video start --device-sound on|off. --sound-reminder-suppressed on stops \
            Trail Desktop's reminder that a video has no sound. Trail Desktop shows every change at once.
            """
    )

    @Option(name: .long, help: "on|off: a screen video records the device's sound.")
    var deviceSound: CaptureSwitch?

    @Option(name: .long, help: "on|off: Trail Desktop stops reminding that a video has no sound.")
    var soundReminderSuppressed: CaptureSwitch?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let deviceSound = deviceSound.map { $0 == .on }
        let soundReminderSuppressed = soundReminderSuppressed.map { $0 == .on }
        let json = json
        let changes = deviceSound != nil || soundReminderSuppressed != nil
        let command = changes ? "capture.settings.change" : "capture.settings"
        try await runCommand(command: command, json: json) { environment, printer in
            let settings = changes
                ? try await environment.changeCaptureSettings(deviceSound, soundReminderSuppressed)
                : try await environment.captureSettings()
            try printer.success(
                command: command,
                payload: settings,
                json: json,
                human: captureSettingsLines(settings).joined(separator: "\n")
            )
        }
    }
}

enum CaptureSwitch: String, ExpressibleByArgument, CaseIterable {
    case on
    case off
}

func captureSettingsLines(_ settings: TrailCaptureSettings) -> [String] {
    [
        "Device sound: \(settings.recordsDeviceSound ? "on" : "off")",
        "Sound reminder suppressed: \(settings.soundReminderSuppressed ? "on" : "off")",
        "System Audio Recording: \(settings.systemAudioPermission.rawValue)",
    ]
}
