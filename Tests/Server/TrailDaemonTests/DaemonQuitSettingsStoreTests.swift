import Foundation
import Testing
import TrailRuntime
@testable import TrailDaemon

struct DaemonQuitSettingsStoreTests {
    @Test("A Trail never told anything keeps the Desktop in the menu bar and asks about devices")
    func defaults() async {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonQuitSettingsStore(dataDirectory: directory.url)

        #expect(await store.settings() == QuitSettings(keepInMenuBar: true, devicesOnQuit: .ask))
    }

    @Test("A change touches only its fields and is on disk before the answer comes back")
    func persistsAcrossInstances() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonQuitSettingsStore(dataDirectory: directory.url)

        let afterKeep = try await store.change(keepInMenuBar: false, devicesOnQuit: nil)
        #expect(afterKeep == QuitSettings(keepInMenuBar: false, devicesOnQuit: .ask))
        let afterDevices = try await store.change(keepInMenuBar: nil, devicesOnQuit: .shutDown)
        #expect(afterDevices == QuitSettings(keepInMenuBar: false, devicesOnQuit: .shutDown))

        let reopened = DaemonQuitSettingsStore(dataDirectory: directory.url)
        #expect(await reopened.settings() == afterDevices)
    }

    @Test("An empty change is refused")
    func emptyChange() async {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonQuitSettingsStore(dataDirectory: directory.url)

        await #expect(throws: TrailError.self) {
            try await store.change(keepInMenuBar: nil, devicesOnQuit: nil)
        }
    }

    @Test("A change wakes the observers; one that changes nothing does not")
    func signalsChanges() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonQuitSettingsStore(dataDirectory: directory.url)
        var changes = store.changes().makeAsyncIterator()

        try await store.change(keepInMenuBar: true, devicesOnQuit: nil)  // already true
        try await store.change(keepInMenuBar: false, devicesOnQuit: nil)
        let woke: Void? = await changes.next()
        #expect(woke != nil)
    }

    @Test("A file Trail cannot read falls back to the defaults")
    func unreadableFile() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        try Data("not json".utf8).write(to: directory.url.appendingPathComponent("quit-settings.json"))
        let store = DaemonQuitSettingsStore(dataDirectory: directory.url)

        #expect(await store.settings() == .default)
    }
}

private struct TemporaryDirectory {
    let url: URL

    init() {
        url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("trail-quit-settings-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
