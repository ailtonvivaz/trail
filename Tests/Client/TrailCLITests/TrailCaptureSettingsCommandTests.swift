import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail capture settings CLI")
struct TrailCaptureSettingsCommandTests {
    @Test("no option reads; options change only what they name")
    func readsAndChanges() async throws {
        let output = Mutex("")
        let changes = Mutex<[String]>([])
        let environment = TrailCommandEnvironment(
            daemonStatus: { .stopped },
            ensureDaemon: { throw unexpected() },
            shutdownDaemon: { throw unexpected() },
            devices: { throw unexpected() },
            sessions: { throw unexpected() },
            probeSession: { _ in throw unexpected() },
            captureSettings: { .default },
            changeCaptureSettings: { sound, reminder in
                changes.withLock { $0.append("\(sound.map(String.init) ?? "nil") \(reminder.map(String.init) ?? "nil")") }
                return TrailCaptureSettings(
                    recordsDeviceSound: sound ?? false,
                    soundReminderSuppressed: reminder ?? false,
                    systemAudioPermission: .granted
                )
            },
            openSessionHold: { _ in throw unexpected() },
            currentDirectory: URL(fileURLWithPath: "/Users/me/work", isDirectory: true),
            waitForInterrupt: {},
            writeStandardOutput: { value in output.withLock { $0 += value } },
            writeStandardError: { _ in }
        )

        try await TrailCommand.execute(arguments: ["capture", "settings"], environment: environment)
        #expect(output.withLock { $0 }.contains("Device sound: off"))
        #expect(changes.withLock { $0 }.isEmpty)

        try await TrailCommand.execute(
            arguments: ["capture", "settings", "--device-sound", "on"],
            environment: environment
        )
        #expect(changes.withLock { $0 } == ["true nil"])
        #expect(output.withLock { $0 }.contains("Device sound: on"))
    }
}

private func unexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "unexpected call")
}
