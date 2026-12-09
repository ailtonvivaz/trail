import Foundation
import Synchronization
import Testing

@testable import TrailAndroidShared

@Suite("adb device tracker", .timeLimit(.minutes(1)))
struct AndroidAdbDeviceTrackerTests {
    @Test("The request is adb's smart-socket frame: four hex digits of length, then the command")
    func requestFrame() {
        #expect(AndroidAdbDeviceTracker.request("host:track-devices-l") == Data("0014host:track-devices-l".utf8))
    }

    @Test("The server port follows ANDROID_ADB_SERVER_PORT when valid")
    func serverPort() {
        #expect(AndroidAdbDeviceTracker.serverPort(environment: [:]) == 5037)
        #expect(AndroidAdbDeviceTracker.serverPort(environment: ["ANDROID_ADB_SERVER_PORT": "5038"]) == 5038)
        #expect(AndroidAdbDeviceTracker.serverPort(environment: ["ANDROID_ADB_SERVER_PORT": "nope"]) == 5037)
        #expect(AndroidAdbDeviceTracker.serverPort(environment: ["ANDROID_ADB_SERVER_PORT": "70000"]) == 5037)
    }

    @Test("Each changed list signals once; a repeated list does not; a lost server is reconnected")
    func signalsChangesAndReconnects() async throws {
        let first = ScriptedAndroidRunnerSocket(initialInbound: [
            Data("OKAY".utf8), Self.block("emulator-5554\toffline\n"),
        ])
        let second = ScriptedAndroidRunnerSocket(initialInbound: [
            Data("OKAY".utf8), Self.block("emulator-5554\tdevice\n"),
        ])
        let connector = ScriptedAdbConnector(sockets: [first, second])
        let logs = TrackerLogLines()
        let tracker = AndroidAdbDeviceTracker(
            host: "127.0.0.1",
            port: 5037,
            connector: connector,
            backoff: .init(initialNanoseconds: 1_000_000, maximumNanoseconds: 2_000_000),
            log: { logs.append($0) }
        )
        let changes = tracker.changes()
        let received = TrackerSignalCount()
        let consumer = Task {
            for await _ in changes { received.increment() }
        }
        defer { consumer.cancel() }

        // The first list of the first connection.
        try await Self.waitUntil { received.count == 1 }
        #expect(await first.writes == [AndroidAdbDeviceTracker.request("host:track-devices-l")])

        // The same list again is no change.
        await first.enqueue(Self.block("emulator-5554\toffline\n"))
        try await Task.sleep(for: .milliseconds(100))
        #expect(received.count == 1)

        // The adb server goes away: one signal for the lost list (it is stale now), then one for
        // the next server's first list.
        try await first.close()
        try await Self.waitUntil { received.count >= 3 }
        #expect(await connector.connects == 2)
        #expect(logs.lines.contains { $0.contains("closed the connection") })

        // A change on the new connection.
        await second.enqueue(Self.block("emulator-5554\tdevice\nemulator-5556\toffline\n"))
        try await Self.waitUntil { received.count >= 4 }
        #expect(received.count == 4)
    }

    @Test("A refused request is logged with adb's reason and retried")
    func refusedIsLogged() async throws {
        let refused = ScriptedAndroidRunnerSocket(initialInbound: [
            Data("FAIL".utf8), Self.block("unknown host service"),
        ])
        let connector = ScriptedAdbConnector(sockets: [refused])
        let logs = TrackerLogLines()
        let tracker = AndroidAdbDeviceTracker(
            host: "127.0.0.1",
            port: 5037,
            connector: connector,
            backoff: .init(initialNanoseconds: 1_000_000, maximumNanoseconds: 2_000_000),
            log: { logs.append($0) }
        )
        let changes = tracker.changes()
        let consumer = Task {
            for await _ in changes {}
        }
        defer { consumer.cancel() }

        try await Self.waitUntil { logs.lines.contains { $0.contains("unknown host service") } }
        // No server afterwards: the tracker keeps trying, it does not give up.
        try await Self.waitUntil { await connector.connects >= 3 }
        #expect(await refused.closeCount == 1)
    }

    private static func block(_ text: String) -> Data {
        AndroidAdbDeviceTracker.request(text)
    }

    private static func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
        while !(await condition()) {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor ScriptedAdbConnector: AndroidRunnerSocketConnecting {
    private var sockets: [ScriptedAndroidRunnerSocket]
    private(set) var connects = 0

    init(sockets: [ScriptedAndroidRunnerSocket]) {
        self.sockets = sockets
    }

    func connect(host _: String, port _: Int) async throws -> any AndroidRunnerSocket {
        connects += 1
        guard !sockets.isEmpty else { throw AndroidRunnerTransportError.connectionFailed }
        return sockets.removeFirst()
    }
}

private final class TrackerLogLines: Sendable {
    private let storage = Mutex<[String]>([])

    var lines: [String] { storage.withLock { $0 } }

    func append(_ line: String) {
        storage.withLock { $0.append(line) }
    }
}

private final class TrackerSignalCount: Sendable {
    private let storage = Mutex(0)

    var count: Int { storage.withLock { $0 } }

    func increment() {
        storage.withLock { $0 += 1 }
    }
}
