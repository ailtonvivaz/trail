import Foundation
import Synchronization
import Testing
@testable import TrailIOSSimulator

@Suite("iOS device set watcher", .timeLimit(.minutes(1)))
struct IOSSimulatorDeviceSetWatcherTests {
    @Test("A device's plist replaced, a device created and one deleted each signal")
    func signalsOnDeviceChanges() async throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let set = root.appendingPathComponent("Devices", isDirectory: true)
        let udid = UUID().uuidString
        let device = set.appendingPathComponent(udid, isDirectory: true)
        try FileManager.default.createDirectory(at: device, withIntermediateDirectories: true)
        try Data("state=1".utf8).write(to: device.appendingPathComponent("device.plist"))
        let (changes, watcher) = IOSSimulatorDeviceSetWatcher.start(deviceSet: set, boundary: root)
        var signals = changes.makeAsyncIterator()

        // Boot: CoreSimulator rewrites the device's plist (atomically, by rename).
        try Data("state=3".utf8).write(to: device.appendingPathComponent("device.plist"), options: .atomic)
        #expect(await signals.next() != nil)

        // `simctl create`: a new device folder with its plist.
        let created = set.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
        try Data("state=1".utf8).write(to: created.appendingPathComponent("device.plist"))
        #expect(await signals.next() != nil)

        // `simctl delete`.
        try FileManager.default.removeItem(at: created)
        #expect(await signals.next() != nil)

        #expect(watcher.openSourceCount > 0)
        watcher.stop()
        #expect(watcher.openSourceCount == 0)
    }

    @Test("A write under a device's data folder or a stray file is no signal")
    func ignoresUnrelatedWrites() async throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let set = root.appendingPathComponent("Devices", isDirectory: true)
        let device = set.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let data = device.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data("state=1".utf8).write(to: device.appendingPathComponent("device.plist"))
        let (changes, watcher) = IOSSimulatorDeviceSetWatcher.start(deviceSet: set, boundary: root)
        defer { watcher.stop() }
        let received = DeviceSetSignalFlag()
        let signal = Task {
            var signals = changes.makeAsyncIterator()
            let next: Void? = await signals.next()
            received.set()
            return next
        }

        try Data("cache".utf8).write(to: data.appendingPathComponent("cache.db"))
        try Data("finder".utf8).write(to: set.appendingPathComponent(".DS_Store"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(!received.isSet)

        // The real change is the first signal.
        try Data("state=3".utf8).write(to: device.appendingPathComponent("device.plist"), options: .atomic)
        #expect(await signal.value != nil)
    }

    @Test("A device set created after the watch began is followed")
    func followsLateDeviceSet() async throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let set = root.appendingPathComponent("CoreSimulator/Devices", isDirectory: true)
        let (changes, watcher) = IOSSimulatorDeviceSetWatcher.start(deviceSet: set, boundary: root)
        defer { watcher.stop() }
        var signals = changes.makeAsyncIterator()

        let device = set.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: device, withIntermediateDirectories: true)
        try Data("state=1".utf8).write(to: device.appendingPathComponent("device.plist"))
        #expect(await signals.next() != nil)
    }

    private static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-device-set-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    private static func remove(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            Issue.record("Could not remove the test folder: \(error)")
        }
    }
}

private final class DeviceSetSignalFlag: Sendable {
    private let state = Mutex(false)

    var isSet: Bool { state.withLock { $0 } }

    func set() {
        state.withLock { $0 = true }
    }
}
