import Foundation
import Testing
import TrailAndroidShared
@testable import TrailAndroidToolsShared
import TrailRuntime

@Suite("Android screen reader restore store")
struct AndroidScreenReaderRestoreStoreTests {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/87
    @Test("A record left without a volume gets the one read before Trail raises it")
    func olderRecordGainsVolume() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("screen-reader-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = AndroidTalkBackRestoreFiles(dataDirectory: directory)
        let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Restore_AVD")
        var original = AndroidTalkBackSettings(
            enabledAccessibilityServices: "com.example/.Service",
            accessibilityEnabled: "1",
            defaultSpeechEngine: "com.google.android.tts"
        )
        try files.save(AndroidTalkBackRestoreRecord(settings: original, owner: "dead-daemon"), for: deviceID)
        let store = AndroidScreenReaderRestoreStore(persistence: AndroidScreenReaderRestoreFiles(files: files))

        try await store.preserveIfAbsent(
            AndroidTalkBackSettings(
                enabledAccessibilityServices: nil,
                accessibilityEnabled: "0",
                defaultSpeechEngine: nil,
                speechVolume: .original("7")
            ),
            for: deviceID
        )

        original.speechVolume = .original("7")
        #expect(try files.load(deviceID)?.settings == original)
        #expect(try await store.take(for: deviceID) == original)
    }
}
