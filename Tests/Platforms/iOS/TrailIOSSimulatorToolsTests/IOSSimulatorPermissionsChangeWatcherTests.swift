import Foundation
import Synchronization
import Testing
@testable import TrailIOSSimulatorTools

@Suite("iOS permission change watcher", .serialized, .timeLimit(.minutes(1)))
struct IOSSimulatorPermissionsChangeWatcherTests {
    @Test("The watched paths are the simulator's TCC, locationd and BulletinBoard files")
    func targets() {
        let data = URL(fileURLWithPath: "/tmp/device/data", isDirectory: true)
        let targets = IOSSimulatorPermissionsChangeWatcher.permissionTargets(simulatorDataDirectory: data)
        #expect(targets.map(\.directory.path) == [
            "/tmp/device/data/Library/TCC",
            "/tmp/device/data/Library/Caches/locationd",
            "/tmp/device/data/Library/BulletinBoard",
        ])
        #expect(targets.map(\.files) == [["TCC.db", "TCC.db-wal"], ["clients.plist"], ["VersionedSectionInfo.plist"]])
    }

    @Test("Appending to a watched file, replacing it atomically and creating a missing folder each signal")
    func signalsOnChanges() async throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let tcc = root.appendingPathComponent("Library/TCC", isDirectory: true)
        try FileManager.default.createDirectory(at: tcc, withIntermediateDirectories: true)
        let wal = tcc.appendingPathComponent("TCC.db-wal")
        try Data("page".utf8).write(to: wal)
        let late = root.appendingPathComponent("Library/BulletinBoard", isDirectory: true)
        let (changes, watcher) = IOSSimulatorPermissionsChangeWatcher.start(
            targets: [
                .init(directory: tcc, files: ["TCC.db", "TCC.db-wal"]),
                .init(directory: late, files: ["VersionedSectionInfo.plist"]),
            ],
            boundary: root,
            label: "test"
        )
        var signals = changes.makeAsyncIterator()

        // SQLite appends to the existing WAL: no entry of the folder changes.
        let handle = try FileHandle(forWritingTo: wal)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("more".utf8))
        try handle.close()
        #expect(await signals.next() != nil)

        // A plist written to a temporary file and renamed over the old one.
        let database = tcc.appendingPathComponent("TCC.db")
        try Data("one".utf8).write(to: database, options: .atomic)
        #expect(await signals.next() != nil)

        // A folder that did not exist when the watch began, then its file.
        try FileManager.default.createDirectory(at: late, withIntermediateDirectories: true)
        try Data("sections".utf8).write(to: late.appendingPathComponent("VersionedSectionInfo.plist"))
        #expect(await signals.next() != nil)

        #expect(watcher.openSourceCount > 0)
        watcher.stop()
        #expect(watcher.openSourceCount == 0)
    }

    @Test("An empty write-ahead log that comes and goes (a reader's own open) is no signal")
    func ignoresEmptyLog() async throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let tcc = root.appendingPathComponent("Library/TCC", isDirectory: true)
        try FileManager.default.createDirectory(at: tcc, withIntermediateDirectories: true)
        try Data("db".utf8).write(to: tcc.appendingPathComponent("TCC.db"))
        let (changes, watcher) = IOSSimulatorPermissionsChangeWatcher.start(
            targets: [.init(directory: tcc, files: ["TCC.db", "TCC.db-wal"])],
            boundary: root,
            label: "test"
        )
        defer { watcher.stop() }
        let received = ReceivedFlag()
        let signal = Task {
            var signals = changes.makeAsyncIterator()
            let next: Void? = await signals.next()
            received.set()
            return next
        }

        let wal = tcc.appendingPathComponent("TCC.db-wal")
        FileManager.default.createFile(atPath: wal.path, contents: Data())
        try FileManager.default.removeItem(at: wal)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!received.isSet)

        // The real write is the first signal.
        try Data("written".utf8).write(to: tcc.appendingPathComponent("TCC.db"), options: .atomic)
        #expect(await signal.value != nil)
    }

    @Test("Cancelling the consumer closes every descriptor")
    func cancellingStops() async throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let tcc = root.appendingPathComponent("Library/TCC", isDirectory: true)
        try FileManager.default.createDirectory(at: tcc, withIntermediateDirectories: true)
        try Data("db".utf8).write(to: tcc.appendingPathComponent("TCC.db"))
        let (changes, watcher) = IOSSimulatorPermissionsChangeWatcher.start(
            targets: [.init(directory: tcc, files: ["TCC.db", "TCC.db-wal"])],
            boundary: root,
            label: "test"
        )
        // The folder and the database (the log does not exist).
        #expect(watcher.openSourceCount == 2)
        let consumer = Task {
            for await _ in changes {}
        }
        consumer.cancel()
        await consumer.value
        #expect(watcher.openSourceCount == 0)
    }

    @Test("The accessibility settings watch the preference files they persist to, and a write signals")
    func accessibilitySettingsPreferences() async throws {
        let data = URL(fileURLWithPath: "/tmp/device/data", isDirectory: true)
        let targets = IOSSimulatorToolsProvider.accessibilitySettingsTargets(simulatorDataDirectory: data)
        #expect(targets.map(\.directory.path) == ["/tmp/device/data/Library/Preferences"])
        #expect(targets.first?.files.contains("com.apple.Accessibility.plist") == true)

        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = root.appendingPathComponent("Library/Preferences", isDirectory: true)
        try FileManager.default.createDirectory(at: preferences, withIntermediateDirectories: true)
        let plist = preferences.appendingPathComponent("com.apple.Accessibility.plist")
        try Data("one".utf8).write(to: plist)
        let (changes, _) = IOSSimulatorPermissionsChangeWatcher.start(
            targets: IOSSimulatorToolsProvider.accessibilitySettingsTargets(simulatorDataDirectory: root),
            boundary: root,
            label: "ax-test"
        )
        var signals = changes.makeAsyncIterator()

        // cfprefsd writes a temporary file and renames it over the old one.
        try Data("two-longer".utf8).write(to: plist, options: .atomic)
        #expect(await signals.next() != nil)
    }

    private static func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-permissions-watch-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

private final class ReceivedFlag: Sendable {
    private let flag = Mutex(false)

    func set() {
        flag.withLock { $0 = true }
    }

    var isSet: Bool {
        flag.withLock { $0 }
    }
}
