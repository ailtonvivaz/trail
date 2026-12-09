import Foundation
import Testing
import TrailAndroidShared
import TrailRuntime

@testable import TrailAndroidDevice

/// Records the shell lines the restore runs and answers like an adb shell: the line succeeds (its
/// marker is echoed) unless the test says the device refused it.
private actor RecordingRestoreShell: AndroidDeviceShellRunning {
    private(set) var commands: [String] = []
    var succeeds = true

    func setSucceeds(_ value: Bool) { succeeds = value }

    func run(adbSerial _: String, command: String, timeoutNanoseconds _: UInt64) async throws -> String {
        commands.append(command)
        guard succeeds, command.contains(" && echo ") else { return "" }
        return String(command.split(separator: " ").last ?? "")
    }
}

@Suite("AndroidDeviceSessionConnection restore ledger entries: clipboard and accessibility")
struct AndroidDeviceRestoreConnectionTests {
    private func entry(_ key: DeviceRestoreKey, _ original: some Encodable) throws -> DeviceRestoreEntry {
        DeviceRestoreEntry(
            key: key,
            original: try JSONEncoder().encode(original),
            lifetime: .session,
            owner: DeviceRestoreProcess.owner,
            sessionID: "s",
            recordedAt: Date()
        )
    }

    @Test("the accessibility key round-trips to its setting and no other key reads as one")
    func accessibilityKeyRoundTrip() {
        let key = DeviceRestoreKey.androidAccessibility("textSize")
        #expect(key.rawValue == "android.accessibility.textSize")
        #expect(key.androidAccessibilitySetting == "textSize")
        #expect(DeviceRestoreKey.clipboardText.androidAccessibilitySetting == nil)
        #expect(DeviceRestoreKey(rawValue: "android.accessibility.").androidAccessibilitySetting == nil)
    }

    @Test("a clipboard entry writes the saved text back through the Runner")
    func restoreClipboardWritesOriginalText() async throws {
        let runner = FakeRunner()
        let connection = try makeConnection(shell: DeviceShell(), runner: runner)
        _ = try await runner.writeClipboard("written by Trail")
        try await connection.restore(entry(.clipboardText, AndroidClipboardRestore(text: "what the person had")))
        #expect(await runner.clipboardText == "what the person had")
    }

    @Test("a clipboard write that fails is an error, so the entry stays in the ledger")
    func restoreClipboardFailureThrows() async throws {
        let runner = FakeRunner()
        await runner.failClipboardWrite(with: TrailError(code: .runnerUnavailable, message: "gone"))
        let connection = try makeConnection(shell: DeviceShell(), runner: runner)
        await #expect(throws: TrailError.self) {
            try await connection.restore(entry(.clipboardText, AndroidClipboardRestore(text: "x")))
        }
    }

    @Test("an accessibility entry runs its saved operations as one line and checks the marker")
    func restoreAccessibilityRunsSavedOperations() async throws {
        let shell = RecordingRestoreShell()
        let connection = try makeConnection(shell: DeviceShell(), shellRunner: shell)
        let original = AndroidAccessibilityRestore(
            setting: "reduceMotion",
            operations: [
                .setting(namespace: "global", name: "window_animation_scale", value: "1.0"),
                .setting(namespace: "global", name: "transition_animation_scale", value: nil),
                .wmDensity(nil),
            ]
        )
        try await connection.restore(entry(.androidAccessibility("reduceMotion"), original))
        let command = try #require(await shell.commands.first)
        #expect(command == "settings put global window_animation_scale '1.0' && "
            + "settings delete global transition_animation_scale && wm density reset && "
            + "echo trail-accessibility-restored")
    }

    @Test("an accessibility restore the device did not confirm is an error, so the entry stays")
    func restoreAccessibilityWithoutMarkerThrows() async throws {
        let shell = RecordingRestoreShell()
        await shell.setSucceeds(false)
        let connection = try makeConnection(shell: DeviceShell(), shellRunner: shell)
        let original = AndroidAccessibilityRestore(setting: "appearance", operations: [.uiModeNight("no")])
        await #expect(throws: TrailError.self) {
            try await connection.restore(entry(.androidAccessibility("appearance"), original))
        }
    }
}
