#if canImport(CoreServices)
import Foundation
import Synchronization
import Testing
import TrailTools

@Suite("Folder watcher", .timeLimit(.minutes(1)))
struct FileTreeWatcherTests {
    @Test("Entries: an item added or removed in the folder signals")
    func entriesSignalAddAndRemove() async throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let changes = SignalCounter(try #require(FileTreeWatcher.changes(of: folder, depth: .entries, label: "test.entries")))
        let item = folder.appendingPathComponent("one.trailcapture", isDirectory: true)
        #expect(await Self.signals(changes) {
            try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false)
        })
        #expect(await Self.signals(changes) { try FileManager.default.removeItem(at: item) })
    }

    // What a batch of paths means (a write inside an item, an ignored prefix) is decided by
    // `FileTreeWatcher.isRelevant`, proven in `FileTreeWatcherRelevanceTests`. Here only the kernel
    // stream: an event reaches the signal.

    @Test("Files: a write in the folder signals")
    func filesSignalWrite() async throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let changes = SignalCounter(try #require(
            FileTreeWatcher.changes(of: folder, depth: .files(ignoring: ["tmp/"]), label: "test.files")
        ))
        #expect(await Self.signals(changes) {
            try Data("value".utf8).write(to: folder.appendingPathComponent("prefs.plist"))
        })
    }

    // MARK: - Support

    private static func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-folder-watch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.resolvingSymlinksInPath()
    }

    /// Runs `change` once the stream had time to start and tells whether a signal came within
    /// `within`. One consumer counts for the whole stream: cancelling an iteration would end it.
    private static func signals(
        _ changes: SignalCounter,
        within: Duration = .seconds(5),
        after change: () throws -> Void
    ) async -> Bool {
        try? await Task.sleep(for: .milliseconds(300))
        let before = changes.count
        do {
            try change()
        } catch {
            Issue.record("The change failed: \(error)")
        }
        let deadline = ContinuousClock.now + within
        while ContinuousClock.now < deadline {
            if changes.count > before { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}

/// Counts the signals of one stream from a single consumer, stopped when the counter goes.
private final class SignalCounter: Sendable {
    private final class Tally: Sendable {
        let value = Mutex(0)
    }

    private let tally = Tally()
    private let consumer: Task<Void, Never>

    init(_ stream: AsyncStream<Void>) {
        let tally = tally
        consumer = Task {
            for await _ in stream { tally.value.withLock { $0 += 1 } }
        }
    }

    deinit { consumer.cancel() }

    var count: Int { tally.value.withLock { $0 } }
}
#endif
