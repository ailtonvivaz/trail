import Foundation
import Testing
import TrailRuntime
import TrailTools
@testable import TrailDaemon

@Suite("Saved microphone sources")
struct DaemonMicrophonePresetStoreTests {
    @Test("A saved source survives reopening and stays scoped to its app")
    func persistence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = "com.example.app"
        let store = DaemonMicrophonePresetStore(dataDirectory: directory)
        let speech = MicrophoneSelection(source: "speech", applicationID: app, text: "Hello", language: "en-US")
        let saved = try await store.save(id: "", name: "Greeting", selection: speech)
        let id = try #require(saved.presets.first?.id)
        let reopened = DaemonMicrophonePresetStore(dataDirectory: directory)
        #expect(try await reopened.list(applicationID: app) == saved)
        #expect(try await reopened.list(applicationID: "com.example.other").presets == [])
        let file = MicrophoneSelection(source: "file", applicationID: app, path: "/tmp/example.wav", loop: true)
        let updated = try await reopened.save(id: id, name: "Sound", selection: file)
        #expect(updated.presets == [.init(id: id, name: "Sound", selection: file)])
        #expect(try await store.delete(applicationID: app, id: id).presets == [])
        try FileManager.default.removeItem(at: directory)
    }
}
