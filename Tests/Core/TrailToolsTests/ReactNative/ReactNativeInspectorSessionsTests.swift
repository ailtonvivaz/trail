import Foundation
import Testing
import TrailRuntime
@testable import TrailTools
import TrailRuntimeTestSupport

/// A target socket: replays `replay` console calls on `Runtime.enable`, answers everything else,
/// and can close like React Native does when another debugger opens.
private actor TargetSocket: CDPTransport {
    private let replay: [String]
    private var inbox: [String] = []
    private var waiter: CheckedContinuation<String, any Error>?
    private var closeError: (any Error)?
    private(set) var methods: [String] = []

    init(replay: [String] = []) { self.replay = replay }

    func send(_ text: String) async throws {
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
        let method = object["method"] as! String
        methods.append(method)
        if method == "Runtime.enable" {
            for value in replay { console(value) }
        }
        push(#"{"id":\#(object["id"] as! Int),"result":{}}"#)
    }

    func console(_ value: String) {
        push(#"{"method":"Runtime.consoleAPICalled","params":{"type":"log","timestamp":1793470019866.0,"args":[{"type":"string","value":"\#(value)"}]}}"#)
    }

    func network() {
        push(#"{"method":"Network.requestWillBeSent","params":{}}"#)
    }

    func receive() async throws -> String {
        if !inbox.isEmpty { return inbox.removeFirst() }
        if let closeError { throw closeError }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func end(_ error: any Error = URLError(.networkConnectionLost)) {
        closeError = error
        waiter?.resume(throwing: error)
        waiter = nil
    }

    func close() async { end() }

    private func push(_ frame: String) {
        if let waiter { self.waiter = nil; waiter.resume(returning: frame) } else { inbox.append(frame) }
    }
}

/// Counts and hands out the sockets the registry opens.
private final class Sockets: @unchecked Sendable {
    private let lock = NSLock()
    private var opened: [TargetSocket] = []
    private let replay: [String]

    init(replay: [String] = []) { self.replay = replay }

    var count: Int { lock.withLock { opened.count } }
    var last: TargetSocket? { lock.withLock { opened.last } }

    func open(_ target: MetroTarget, _ endpoint: MetroEndpoint) -> CDPConnection {
        let socket = TargetSocket(replay: replay)
        lock.withLock { opened.append(socket) }
        return CDPConnection(transport: socket)
    }
}

private func target(id: String = "d25db2ae-1", app: String = "com.example.SampleApp.xc27") -> MetroTarget {
    MetroTarget(
        id: id, title: "\(app) (iPhone 17 Pro (rn-devtools))", description: "React Native Bridgeless [C++ connection]",
        appID: app, deviceName: "iPhone 17 Pro (rn-devtools)", logicalDeviceID: "d25db2ae",
        webSocketDebuggerURL: "ws://127.0.0.1:8082/inspector/debug?device=d25db2ae&page=1",
        capabilities: ReactNativeTargetCapabilities(supportsMultipleDebuggers: false, nativePageReloads: true)
    )
}

private let metro = MetroEndpoint(port: 8082)
private let newDebugger = "[NEW_DEBUGGER_OPENED] New debugger opened for the same app instance"

private func waitUntil(_ condition: @escaping @Sendable () async -> Bool) async {
    for _ in 0 ..< 200 {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@Suite("One inspector session per app")
struct ReactNativeInspectorSessionsTests {
    @Test(
        "Logs, Network and Components share one socket; it closes a grace after the last lease",
        .timeLimit(.minutes(1))
    )
    func sharedThenIdleClose() async throws {
        let sockets = Sockets()
        let clock = FakeRuntimeClock()
        let sessions = ReactNativeInspectorSessions(open: sockets.open, idleGrace: .seconds(30), clock: clock)
        let logs = try await sessions.lease(target: target(), endpoint: metro)
        let components = try await sessions.lease(target: target(), endpoint: metro)
        #expect(sockets.count == 1)

        await components.close()
        await logs.close()
        await clock.waitForPendingSleeps(1)
        #expect(await sessions.openSessionCount == 1)
        clock.advance(by: 30_000_000_000)
        await waitUntil { await sessions.openSessionCount == 0 }
        #expect(await sessions.openSessionCount == 0)

        _ = try await sessions.lease(target: target(), endpoint: metro)
        #expect(sockets.count == 2)
    }

    @Test("A lease taken within the grace keeps the same socket")
    func leaseWithinGrace() async throws {
        let sockets = Sockets()
        let sessions = ReactNativeInspectorSessions(open: sockets.open, idleGrace: .seconds(30))
        await (try await sessions.lease(target: target(), endpoint: metro)).close()
        _ = try await sessions.lease(target: target(), endpoint: metro)
        #expect(sockets.count == 1)
    }

    @Test("Every lease sees the console so far as its own replay, then the live console")
    func historyIsTheReplay() async throws {
        let sockets = Sockets(replay: ["first", "second"])
        let sessions = ReactNativeInspectorSessions(open: sockets.open)
        let follow = try await sessions.lease(target: target(), endpoint: metro)
        let followEvents = await follow.subscribe()
        let followReplay = try await follow.callMarkingEvents("Runtime.enable").eventsBefore
        #expect(followReplay == 2)

        await sockets.last?.console("live")
        await sockets.last?.network()

        // A backfill that comes later reads all three as history, like a new session would.
        let backfill = try await sessions.lease(target: target(), endpoint: metro)
        await waitUntil { (try? await backfill.callMarkingEvents("Runtime.enable").eventsBefore) == 3 }
        let backfillEvents = await backfill.subscribe()
        #expect(try await backfill.callMarkingEvents("Runtime.enable").eventsBefore == 3)
        var history: [Int] = []
        for await event in backfillEvents {
            history.append(event.sequence)
            if history.count == 3 { break }
        }
        #expect(history == [1, 2, 3])

        // The follower got its history, then the live events numbered after it.
        var followed: [(String, Int)] = []
        for await event in followEvents {
            followed.append((event.method, event.sequence))
            if followed.count == 4 { break }
        }
        #expect(followed.map(\.1) == [1, 2, 3, 4])
        #expect(followed.last?.0 == "Network.requestWillBeSent")
        // Runtime.enable went to the app once, however many leases asked.
        #expect(await sockets.last?.methods.filter { $0 == "Runtime.enable" }.count == 1)
    }

    @Test("Another debugger taking the app displaces it until Reconnect; Trail never takes it back alone")
    func displacedUntilReconnect() async throws {
        let sockets = Sockets()
        let sessions = ReactNativeInspectorSessions(open: sockets.open)
        let logs = try await sessions.lease(target: target(), endpoint: metro)
        let events = await logs.subscribe()

        await sockets.last?.end(CDPTransportClosed(code: 1000, reason: newDebugger))
        for await _ in events {}
        await waitUntil { await sessions.displacement(of: target()) != nil }
        #expect(await sessions.displacement(of: target()) == newDebugger)

        do {
            _ = try await sessions.lease(target: target(), endpoint: metro)
            Issue.record("a displaced app gives no lease")
        } catch let error as TrailError {
            #expect(error.details.contains(.init(key: "reason", value: "inspector_displaced")))
        }
        #expect(sockets.count == 1)

        await sessions.clearDisplacement(of: target())
        _ = try await sessions.lease(target: target(), endpoint: metro)
        #expect(sockets.count == 2)
    }

    @Test("Displacement and Reconnect each signal the observers of the inspector status")
    func displacementSignals() async throws {
        let sockets = Sockets()
        let sessions = ReactNativeInspectorSessions(open: sockets.open)
        var changes = sessions.displacementChanges().makeAsyncIterator()
        let logs = try await sessions.lease(target: target(), endpoint: metro)
        let events = await logs.subscribe()

        await sockets.last?.end(CDPTransportClosed(code: 1000, reason: newDebugger))
        for await _ in events {}
        #expect(await changes.next() != nil)
        #expect(await sessions.displacement(of: target()) == newDebugger)

        await sessions.clearDisplacement(of: target())
        #expect(await changes.next() != nil)
        #expect(await sessions.displacement(of: target()) == nil)
    }

    @Test("An app that relaunched gets a new session; a socket that just ended is not a displacement")
    func relaunchReplaces() async throws {
        let sockets = Sockets()
        let sessions = ReactNativeInspectorSessions(open: sockets.open)
        _ = try await sessions.lease(target: target(id: "d25db2ae-1"), endpoint: metro)
        await sockets.last?.end()
        await waitUntil { await sessions.openSessionCount == 0 }
        #expect(await sessions.displacement(of: target()) == nil)

        _ = try await sessions.lease(target: target(id: "d25db2ae-2"), endpoint: metro)
        #expect(sockets.count == 2)
    }

    @Test("A released lease reads nothing more")
    func releasedLease() async throws {
        let sessions = ReactNativeInspectorSessions(open: Sockets().open)
        let lease = try await sessions.lease(target: target(), endpoint: metro)
        await lease.close()
        await #expect(throws: CDPError.self) { try await lease.call("Runtime.evaluate") }
    }
}
