import Foundation
import Testing
import TrailInstallation
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailDaemon

/// The `commandLink` topic (protocol 1.108): the terminal command link's state, pushed when its
/// folder changes. Every test runs in a temporary folder through `TRAIL_COMMAND_LINK_DIR`; the
/// real `~/.local/bin` is never touched.
@Suite("commandLink observation topic", .timeLimit(.minutes(1)))
struct CommandLinkObservationTopicTests {
    @Test("The topic is global, state and starts")
    func registered() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let registry = ObservationTopicRegistry.standard(application: try scratch.application())
        let descriptor = try #require(registry.descriptor(named: "commandLink"))
        #expect(descriptor.topicClass == .state)
        #expect(descriptor.scope == .global)
    }

    @Test("The snapshot is the link now, then every change in the folder arrives without a poll")
    func snapshotThenFileEvents() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try FileManager.default.createDirectory(at: scratch.linkFolder, withIntermediateDirectories: true)
        let application = try scratch.application()
        var iterator = try await Self.bodies(of: application)

        #expect(try Self.state(await iterator.next()) == "absent")
        try await Self.letWatcherStart()

        // `trail cli install` from a terminal: a link appears in the watched folder.
        try FileManager.default.createSymbolicLink(
            atPath: scratch.linkPath.path,
            withDestinationPath: scratch.executable.path
        )
        let installed = try Self.object(await iterator.next())
        #expect(installed["state"] as? String == "points_here")
        #expect(installed["target"] as? String == scratch.executable.resolvingSymlinksInPath().path)
        #expect(installed["targetExists"] as? Bool == true)
        #expect(installed["location"] as? String == scratch.linkPath.standardizedFileURL.path)

        // `trail cli remove`: it goes away.
        try FileManager.default.removeItem(at: scratch.linkPath)
        #expect(try Self.state(await iterator.next()) == "absent")
    }

    @Test("A folder that does not exist yet is watched through its parent and picked up once created")
    func folderCreatedLater() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let application = try scratch.application()
        #expect(!FileManager.default.fileExists(atPath: scratch.linkFolder.path))
        var iterator = try await Self.bodies(of: application)
        #expect(try Self.state(await iterator.next()) == "absent")
        try await Self.letWatcherStart()

        // The install creates the folder and the link in it.
        try application.commandLink.install()
        #expect(try Self.state(await iterator.next()) == "points_here")
    }

    @Test("A link to a Trail that is gone reports the missing target")
    func brokenLink() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try FileManager.default.createDirectory(at: scratch.linkFolder, withIntermediateDirectories: true)
        let gone = scratch.root.appendingPathComponent("Old/Trail.app/Contents/MacOS/\(TrailProduct.commandName)")
        try FileManager.default.createSymbolicLink(atPath: scratch.linkPath.path, withDestinationPath: gone.path)
        let application = try scratch.application()
        var iterator = try await Self.bodies(of: application)
        let first = try Self.object(await iterator.next())
        #expect(first["state"] as? String == "points_to_another_trail")
        #expect(first["targetExists"] as? Bool == false)
    }

    @Test("A target deleted elsewhere makes the link broken, pushed by a folder event with no timer")
    func targetRemovedElsewhere() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try FileManager.default.createDirectory(at: scratch.linkFolder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: scratch.linkPath.path,
            withDestinationPath: scratch.executable.path
        )
        let application = try scratch.application()
        var iterator = try await Self.bodies(of: application)
        #expect(try Self.state(await iterator.next()) == "points_here")
        try await Self.letWatcherStart()

        // The Trail the link points to is removed; the link's own folder did not change.
        try FileManager.default.removeItem(at: scratch.executable)
        let broken = try Self.object(await iterator.next())
        #expect(broken["state"] as? String == "points_to_another_trail")
        #expect(broken["targetExists"] as? Bool == false)
    }

    @Test("The target's whole folder removed is seen through its nearest existing parent")
    func targetFolderRemoved() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try FileManager.default.createDirectory(at: scratch.linkFolder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: scratch.linkPath.path,
            withDestinationPath: scratch.executable.path
        )
        let application = try scratch.application()
        var iterator = try await Self.bodies(of: application)
        #expect(try Self.state(await iterator.next()) == "points_here")
        try await Self.letWatcherStart()

        try FileManager.default.removeItem(at: scratch.root.appendingPathComponent("Trail.app"))
        let broken = try Self.object(await iterator.next())
        #expect(broken["targetExists"] as? Bool == false)
    }

    // MARK: Helpers

    private static func bodies(
        of application: DaemonApplication
    ) async throws -> AsyncStream<Data>.Iterator {
        let registry = ObservationTopicRegistry.standard(application: application)
        let descriptor = try #require(registry.descriptor(named: "commandLink"))
        let feed = try await descriptor.makeFeed(
            ObservationKey(topic: "commandLink"),
            ObservationClientIdentity(kind: "test", instanceID: "command-link")
        )
        let (bodies, continuation) = AsyncStream<Data>.makeStream()
        let task = Task {
            try await feed.run { continuation.yield($0) }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return bodies.makeAsyncIterator()
    }

    /// An FSEvents stream starts on its own queue and only reports what happens after it started.
    private static func letWatcherStart() async throws {
        try await Task.sleep(for: .milliseconds(500))
    }

    private static func object(_ body: Data?) throws -> [String: Any] {
        let body = try #require(body)
        return try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    private static func state(_ body: Data?) throws -> String? {
        try object(body)["state"] as? String
    }

    private struct Scratch {
        let root: URL
        let executable: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-command-link-\(UUID().uuidString)", isDirectory: true)
            let macOS = root.appendingPathComponent("Trail.app/Contents/MacOS", isDirectory: true)
            try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
            executable = macOS.appendingPathComponent(TrailProduct.commandName)
            try Data("#!/bin/sh\n".utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }

        var linkFolder: URL { root.appendingPathComponent(".local/bin", isDirectory: true) }
        var linkPath: URL { linkFolder.appendingPathComponent(TrailProduct.commandName, isDirectory: false) }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func application() throws -> DaemonApplication {
            let service = try DaemonRuntimeService(
                daemonBootID: UUID().uuidString,
                adapters: [],
                clock: FakeRuntimeClock(now: 1_000),
                idGenerator: FakeIDGenerator()
            )
            let link = TrailCommandLink(
                home: root,
                environment: [TrailCommandLink.directoryEnvironmentKey: linkFolder.path],
                development: false,
                executable: executable
            )
            return DaemonApplication(
                runtimeService: service,
                productDataDirectory: root.appendingPathComponent("data", isDirectory: true),
                commandLink: link
            )
        }
    }
}
