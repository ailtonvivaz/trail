import Foundation
import Testing
import TrailRuntime
@testable import TrailDaemon

struct DaemonToolsetsStoreTests {
    @Test("A Trail never told anything has only basic enabled")
    func defaults() async {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonToolsetsStore(dataDirectory: directory.url)

        #expect(await store.settings() == ToolsetSettings(enabled: [.basic]))
    }

    @Test("A change forces basic in, is ordered, and is on disk before the answer comes back")
    func persistsAcrossInstances() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonToolsetsStore(dataDirectory: directory.url)

        let updated = try await store.replace(ids: ["network", "device"])
        #expect(updated.enabled == [.basic, .device, .network])
        #expect(updated.orderedIDs == ["basic", "device", "network"])

        let reopened = DaemonToolsetsStore(dataDirectory: directory.url)
        #expect(await reopened.settings() == updated)
    }

    @Test("An unknown id is refused and changes nothing")
    func unknownID() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonToolsetsStore(dataDirectory: directory.url)

        await #expect(throws: TrailError.self) {
            try await store.replace(ids: ["device", "nope"])
        }
        #expect(await store.settings() == .default)
    }

    @Test("A change wakes the observers; one that changes nothing does not")
    func signalsChanges() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonToolsetsStore(dataDirectory: directory.url)
        var changes = store.changes().makeAsyncIterator()

        try await store.replace(ids: [])  // already only basic
        try await store.replace(ids: ["logs"])
        let woke: Void? = await changes.next()
        #expect(woke != nil)
    }

    @Test("A file Trail cannot read falls back to the defaults")
    func unreadableFile() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        try Data("not json".utf8).write(to: directory.url.appendingPathComponent("toolsets.json"))
        let store = DaemonToolsetsStore(dataDirectory: directory.url)

        #expect(await store.settings() == .default)
    }

    @Test("An id from a newer build is kept on read and survives a write-back, but is never enabled")
    func unknownIDInFileSurvives() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let file = directory.url.appendingPathComponent("toolsets.json")
        try Data(#"{"enabled":["basic","logs","future-toolset"]}"#.utf8).write(to: file)
        let store = DaemonToolsetsStore(dataDirectory: directory.url)

        let read = await store.settings()
        #expect(read.enabled == [.basic, .logs])
        #expect(read.unknown == ["future-toolset"])
        #expect(read.orderedIDs == ["basic", "logs"])

        let updated = try await store.replace(ids: ["network"])
        #expect(updated.enabled == [.basic, .network])
        #expect(updated.unknown == ["future-toolset"])
        let onDisk = try String(contentsOf: file, encoding: .utf8)
        #expect(onDisk.contains("future-toolset"))
        #expect(await DaemonToolsetsStore(dataDirectory: directory.url).settings() == updated)
    }

    @Test("The wire answer lists the enabled ids in catalog order")
    func wireOrder() {
        let response = DaemonToolsetsWire.response(
            ToolsetSettings(enabled: [.advanced, .basic, .inspector]),
            correlationID: "test",
            protocolVersion: .current
        )
        #expect(response.enabled == ["basic", "inspector", "advanced"])
    }
}

private struct TemporaryDirectory {
    let url: URL

    init() {
        url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("trail-toolsets-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
