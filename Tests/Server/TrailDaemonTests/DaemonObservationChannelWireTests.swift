import Foundation
import TrailLogging
import Synchronization
import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Observation channel wire")
struct DaemonObservationChannelWireTests {
    @Test("The welcome goes first and lists every topic with its class, scope and limits")
    func welcomeListsTopics() async throws {
        let harness = try Harness()
        await harness.session.start()

        let welcome = try await harness.next()
        #expect(welcome["type"] as? String == "observe.welcome")
        #expect(welcome["daemonBootId"] as? String == Harness.bootID)
        let topics = try #require(welcome["topics"] as? [[String: Any]])
        #expect(topics.compactMap { $0["name"] as? String } == ["alpha", "beta"])
        #expect(topics.allSatisfy { $0["class"] as? String == "state" })
        #expect(topics.allSatisfy { $0["scope"] as? String == "global" })
        #expect(topics.allSatisfy { $0["since"] == nil })
        let limits = try #require(welcome["limits"] as? [String: Any])
        #expect(limits["maximumSubscriptions"] as? Int == 64)
        #expect(limits["maximumMessageBytes"] as? Int == Harness.maximumMessageBytes)
        #expect(
            limits["maximumServerMessageBytes"] as? Int
                == DaemonObservationChannelProtocol.maximumServerMessageBytes
        )
        await harness.close()
    }

    @Test("Several subscriptions share one connection and each gets its own values")
    func severalSubscriptions() async throws {
        let harness = try await Harness.started()
        harness.alpha.set(1)
        harness.beta.set(10)

        await harness.send(#"{"type":"observe.subscribe","id":"s1","topic":"alpha"}"#)
        await harness.send(#"{"type":"observe.subscribe","id":"s2","topic":"beta"}"#)
        let opened = try await harness.next(count: 2)
        let byID = Dictionary(uniqueKeysWithValues: opened.map { ($0["id"] as? String ?? "", $0) })
        let first = try #require(byID["s1"])
        let second = try #require(byID["s2"])
        #expect(first["type"] as? String == "observe.subscribed")
        #expect(first["topic"] as? String == "alpha")
        #expect(first["class"] as? String == "state")
        #expect(Harness.counter(first["value"]) == 1)
        #expect(Harness.counter(second["value"]) == 10)
        let openedRevision = try #require(first["revision"] as? Int)

        harness.alpha.set(2)
        let state = try await harness.next()
        #expect(state["type"] as? String == "observe.state")
        #expect(state["id"] as? String == "s1")
        #expect(Harness.counter(state["value"]) == 2)
        #expect(try #require(state["revision"] as? Int) > openedRevision)
        #expect(state["observedAtMonotonicNanoseconds"] is Int)
        await harness.close()
    }

    @Test("An unknown topic ends only that subscription; the others keep flowing")
    func unknownTopic() async throws {
        let harness = try await Harness.started()
        await harness.send(#"{"type":"observe.subscribe","id":"s1","topic":"alpha"}"#)
        #expect(try await harness.next()["type"] as? String == "observe.subscribed")

        await harness.send(#"{"type":"observe.subscribe","id":"s2","topic":"nope"}"#)
        let rejected = try await harness.next()
        #expect(rejected["type"] as? String == "observe.unsubscribed")
        #expect(rejected["id"] as? String == "s2")
        #expect(rejected["reason"] as? String == "error")
        #expect(rejected["error"] is [String: Any])

        harness.alpha.set(5)
        let state = try await harness.next()
        #expect(state["type"] as? String == "observe.state")
        #expect(state["id"] as? String == "s1")
        #expect(Harness.counter(state["value"]) == 5)
        await harness.close()
    }

    @Test("A repeated id is refused with a non-fatal error and the live subscription goes on")
    func duplicateID() async throws {
        let harness = try await Harness.started()
        await harness.send(#"{"type":"observe.subscribe","id":"s1","topic":"alpha"}"#)
        #expect(try await harness.next()["type"] as? String == "observe.subscribed")

        await harness.send(#"{"type":"observe.subscribe","id":"s1","topic":"beta"}"#)
        let refused = try #require(try await harness.nextOutbound())
        #expect(!refused.terminal)
        let rejected = try Harness.object(refused.text)
        #expect(rejected["type"] as? String == "observe.error")
        #expect(rejected["id"] as? String == "s1")
        #expect(rejected["reason"] == nil)
        #expect(rejected["error"] is [String: Any])

        harness.alpha.set(7)
        let state = try await harness.next()
        #expect(state["type"] as? String == "observe.state")
        #expect(state["id"] as? String == "s1")
        #expect(Harness.counter(state["value"]) == 7)
        await harness.close()
    }

    @Test("Unsubscribe acknowledges with reason client and nothing more arrives for that id")
    func unsubscribe() async throws {
        let harness = try await Harness.started()
        await harness.send(#"{"type":"observe.subscribe","id":"s1","topic":"alpha"}"#)
        #expect(try await harness.next()["type"] as? String == "observe.subscribed")

        await harness.send(#"{"type":"observe.unsubscribe","id":"s1"}"#)
        let closed = try await harness.next()
        #expect(closed["type"] as? String == "observe.unsubscribed")
        #expect(closed["id"] as? String == "s1")
        #expect(closed["reason"] as? String == "client")
        #expect(closed["error"] == nil)

        harness.alpha.set(9)
        await harness.send(#"{"type":"observe.ping","id":"after"}"#)
        let pong = try await harness.next()
        #expect(pong["type"] as? String == "observe.pong")
        #expect(pong["id"] as? String == "after")
        await harness.close()
    }

    @Test("Unsubscribing an unknown id is refused with a non-fatal error; the connection goes on")
    func unsubscribeUnknownID() async throws {
        let harness = try await Harness.started()
        await harness.send(#"{"type":"observe.unsubscribe","id":"ghost"}"#)
        let refused = try #require(try await harness.nextOutbound())
        #expect(!refused.terminal)
        let error = try Harness.object(refused.text)
        #expect(error["type"] as? String == "observe.error")
        #expect(error["id"] as? String == "ghost")

        await harness.send(#"{"type":"observe.ping","id":"p1"}"#)
        let pong = try await harness.next()
        #expect(pong["type"] as? String == "observe.pong")
        #expect(pong["id"] as? String == "p1")
        await harness.close()
    }

    @Test("Ping is answered with a pong carrying the same id")
    func pingPong() async throws {
        let harness = try await Harness.started()
        await harness.send(#"{"type":"observe.ping","id":"p1"}"#)
        let pong = try await harness.next()
        #expect(pong["type"] as? String == "observe.pong")
        #expect(pong["id"] as? String == "p1")
        await harness.close()
    }

    @Test("A binary frame is a fatal protocol error that closes the connection")
    func binaryIsFatal() async throws {
        let harness = try await Harness.started()
        await harness.send(#"{"type":"observe.subscribe","id":"s1","topic":"alpha"}"#)
        #expect(try await harness.next()["type"] as? String == "observe.subscribed")

        await harness.session.receiveBinary()
        let failure = try await harness.nextOutbound()
        let terminal = try #require(failure)
        #expect(terminal.terminal)
        let error = try Harness.object(terminal.text)
        #expect(error["type"] as? String == "observe.error")
        #expect(error["id"] == nil)
        #expect(error["error"] is [String: Any])

        // Nothing is read after a fatal error.
        await harness.send(#"{"type":"observe.ping","id":"p1"}"#)
        await harness.session.disconnect()
        #expect(try await harness.nextOutbound() == nil)
        await harness.hub.shutdown()
    }

    @Test("A hello after the first message is a fatal protocol error")
    func lateHelloIsFatal() async throws {
        let harness = try await Harness.started()
        await harness.send(#"{"type":"observe.ping","id":"p1"}"#)
        #expect(try await harness.next()["type"] as? String == "observe.pong")
        await harness.send(#"{"type":"observe.hello","version":{"major":0,"minor":1}}"#)
        let failure = try #require(try await harness.nextOutbound())
        #expect(failure.terminal)
        #expect(try Harness.object(failure.text)["type"] as? String == "observe.error")
        await harness.close()
    }

    @Test("An older remote connection is welcomed in its own version, and its hello must repeat it")
    func olderVersionIsWelcomedAsItself() async throws {
        let harness = try Harness(selectedVersion: .minimum)
        await harness.session.start()
        let welcome = try await harness.next()
        #expect(welcome["version"] as? [String: Int] == ["major": 0, "minor": 5])

        await harness.send(#"{"type":"observe.hello","version":{"major":0,"minor":5}}"#)
        await harness.send(#"{"type":"observe.ping","id":"p1"}"#)
        #expect(try await harness.next()["type"] as? String == "observe.pong")
        await harness.close()

        let other = try Harness(selectedVersion: .minimum)
        await other.session.start()
        _ = try await other.next()
        await other.send(#"{"type":"observe.hello","version":{"major":0,"minor":6}}"#)
        let failure = try #require(try await other.nextOutbound())
        #expect(failure.terminal)
        let error = try Harness.object(failure.text)["error"] as? [String: Any]
        #expect(error?["code"] as? String == "protocol_mismatch")
        await other.close()
    }

    @Test("Resuming at the current epoch and revision answers unchanged, without the value")
    func resumeUnchanged() async throws {
        let harness = try await Harness.started()
        harness.alpha.set(3)
        await harness.send(#"{"type":"observe.subscribe","id":"s1","topic":"alpha"}"#)
        let opened = try await harness.next()
        let epoch = try #require(opened["epoch"] as? String)
        let revision = try #require(opened["revision"] as? Int)

        await harness.send(
            #"{"type":"observe.subscribe","id":"s2","topic":"alpha","resume":{"epoch":"\#(epoch)","revision":\#(revision)}}"#
        )
        let resumed = try await harness.next()
        #expect(resumed["type"] as? String == "observe.subscribed")
        #expect(resumed["id"] as? String == "s2")
        #expect(resumed["unchanged"] as? Bool == true)
        #expect(resumed["epoch"] as? String == epoch)
        #expect(resumed["revision"] as? Int == revision)
        #expect(resumed["value"] == nil)
        await harness.close()
    }

    @Test("Device selectors resolve before the key: two spellings share one observation, a bad one fails")
    func deviceSelectorsShareOneObservation() async throws {
        let canonical = try DeviceID(validating: "ios-simulator:7639d677-0000-4000-8000-000000000001")
        let starts = FeedStarts()
        let gamma = ScriptedStateSource()
        gamma.set(4)
        let harness = try await Harness.started(
            resolveDevice: { selector in
                switch selector {
                case "@started", "iPhone 17 Pro", canonical.rawValue: return canonical
                default:
                    throw TrailError(code: .deviceNotFound, message: "No device matches the selector.")
                }
            },
            extraTopics: [
                ObservationTopicDescriptor(
                    name: "gamma",
                    topicClass: .state,
                    scope: .device
                ) { key, _ in
                    #expect(key.deviceID == canonical)
                    starts.increment()
                    return StateObservationFeed<Counter> { gamma.stream() }
                },
            ]
        )

        await harness.send(#"{"type":"observe.subscribe","id":"s1","topic":"gamma","deviceId":"@started"}"#)
        let first = try await harness.next()
        #expect(first["type"] as? String == "observe.subscribed")
        #expect(first["id"] as? String == "s1")
        #expect(Harness.counter(first["value"]) == 4)

        await harness.send(#"{"type":"observe.subscribe","id":"s2","topic":"gamma","deviceId":"iPhone 17 Pro"}"#)
        let second = try await harness.next()
        #expect(second["type"] as? String == "observe.subscribed")
        #expect(second["id"] as? String == "s2")
        #expect(second["epoch"] as? String == first["epoch"] as? String)

        let inventory = await harness.hub.inventory()
        #expect(inventory.count == 1)
        #expect(inventory.first?.key.deviceID == canonical)
        #expect(inventory.first?.subscribers == 2)
        #expect(starts.count == 1)

        await harness.send(#"{"type":"observe.subscribe","id":"s3","topic":"gamma","deviceId":"ghost"}"#)
        let rejected = try await harness.next()
        #expect(rejected["type"] as? String == "observe.unsubscribed")
        #expect(rejected["id"] as? String == "s3")
        #expect(rejected["reason"] as? String == "error")
        let error = try #require(rejected["error"] as? [String: Any])
        #expect(error["code"] as? String == "device_not_found")
        #expect(await harness.hub.inventory().first?.subscribers == 2)
        await harness.close()
    }

    @Test("A state value above the client's 1 MiB inbound limit still goes out whole")
    func largeValueGoesOut() async throws {
        let large = String(repeating: "x", count: 2 * Harness.maximumMessageBytes)
        let harness = try await Harness.started(extraTopics: [Harness.blobTopic(large)])

        await harness.send(#"{"type":"observe.subscribe","id":"s1","topic":"blob"}"#)
        let opened = try await harness.next()
        #expect(opened["type"] as? String == "observe.subscribed")
        #expect((opened["value"] as? [String: Any])?["text"] as? String == large)
        await harness.close()
    }

    @Test("A state value above the outbound limit ends only that subscription")
    func valueAboveOutboundLimitEndsSubscription() async throws {
        let harness = try await Harness.started(
            maximumServerMessageBytes: 64 * 1_024,
            extraTopics: [Harness.blobTopic(String(repeating: "x", count: 128 * 1_024))]
        )

        await harness.send(#"{"type":"observe.subscribe","id":"s1","topic":"blob"}"#)
        let ended = try await harness.next()
        #expect(ended["type"] as? String == "observe.unsubscribed")
        #expect(ended["id"] as? String == "s1")
        #expect(ended["reason"] as? String == "error")

        await harness.send(#"{"type":"observe.ping","id":"p1"}"#)
        #expect(try await harness.next()["type"] as? String == "observe.pong")
        await harness.close()
    }

    @Test("The composed message keeps the encoded body bytes untouched")
    func composeKeepsBody() throws {
        let body = Data(#"{"b":1,"a":[true,null]}"#.utf8)
        let text = DaemonObservationChannelWireSession.compose(
            head: #"{"type":"observe.state","id":"#
                + DaemonObservationChannelWireSession.jsonString("q\"\n") + #","value":"#,
            body: body
        )
        #expect(text == #"{"type":"observe.state","id":"q\"\n","value":{"b":1,"a":[true,null]}}"#)
        let object = try Harness.object(text)
        #expect(object["id"] as? String == "q\"\n")
    }
}

// MARK: - Harness

private struct Counter: Codable, Hashable, Sendable {
    let value: Int
}

private struct Blob: Codable, Hashable, Sendable {
    let text: String
}

private struct HarnessTimeout: Error {}

/// How many times a topic started its feed.
private final class FeedStarts: Sendable {
    private let value = Mutex(0)

    var count: Int { value.withLock { $0 } }

    func increment() {
        value.withLock { $0 += 1 }
    }
}

/// A state source the test drives: every stream starts with the current value and then gets
/// each value the test sets.
private final class ScriptedStateSource: Sendable {
    private struct State {
        var current = 0
        var continuations: [AsyncThrowingStream<Counter, any Error>.Continuation] = []
    }

    private let state = Mutex(State())

    func stream() -> AsyncThrowingStream<Counter, any Error> {
        let (stream, continuation) = AsyncThrowingStream<Counter, any Error>.makeStream()
        let current = state.withLock { state in
            state.continuations.append(continuation)
            return state.current
        }
        continuation.yield(Counter(value: current))
        return stream
    }

    func set(_ value: Int) {
        let continuations = state.withLock { state in
            state.current = value
            return state.continuations
        }
        for continuation in continuations { continuation.yield(Counter(value: value)) }
    }
}

private struct Harness {
    static let bootID = "boot-test"
    static let maximumMessageBytes = 1_048_576

    let hub: ObservationHub
    let alpha: ScriptedStateSource
    let beta: ScriptedStateSource
    let session: DaemonObservationChannelWireSession

    init(
        selectedVersion: ProtocolVersion = .current,
        resolveDevice: @escaping DaemonObservationChannelWireSession.DeviceResolver = {
            try DeviceID(validating: $0)
        },
        maximumServerMessageBytes: Int = DaemonObservationChannelProtocol.maximumServerMessageBytes,
        extraTopics: [ObservationTopicDescriptor] = []
    ) throws {
        let hub = ObservationHub(daemonBootID: Self.bootID)
        let alpha = ScriptedStateSource()
        let beta = ScriptedStateSource()
        self.alpha = alpha
        self.beta = beta
        let registry = ObservationTopicRegistry([
            ObservationTopicDescriptor(
                name: "alpha",
                topicClass: .state,
                scope: .global
            ) { _, _ in StateObservationFeed<Counter> { alpha.stream() } },
            ObservationTopicDescriptor(
                name: "beta",
                topicClass: .state,
                scope: .global
            ) { _, _ in StateObservationFeed<Counter> { beta.stream() } },
        ] + extraTopics)
        self.hub = hub
        session = try DaemonObservationChannelWireSession(
            context: DaemonObservationChannelContext(hub: hub, registry: registry, daemonBootID: Self.bootID),
            selectedVersion: selectedVersion,
            maximumMessageBytes: Self.maximumMessageBytes,
            maximumServerMessageBytes: maximumServerMessageBytes,
            connectionID: "test-connection",
            resolveDevice: resolveDevice,
            logger: TrailLogger(.daemon, "observations")
        )
    }

    /// A harness whose welcome was already read.
    static func started(
        resolveDevice: @escaping DaemonObservationChannelWireSession.DeviceResolver = {
            try DeviceID(validating: $0)
        },
        maximumServerMessageBytes: Int = DaemonObservationChannelProtocol.maximumServerMessageBytes,
        extraTopics: [ObservationTopicDescriptor] = []
    ) async throws -> Harness {
        let harness = try Harness(
            resolveDevice: resolveDevice,
            maximumServerMessageBytes: maximumServerMessageBytes,
            extraTopics: extraTopics
        )
        await harness.session.start()
        let welcome = try await harness.next()
        #expect(welcome["type"] as? String == "observe.welcome")
        return harness
    }

    func send(_ text: String) async {
        await session.receiveText(text)
    }

    /// A global state topic named `blob` whose only value carries `text`.
    static func blobTopic(_ text: String) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "blob",
            topicClass: .state,
            scope: .global
        ) { _, _ in
            StateObservationFeed<Blob> {
                let (stream, continuation) = AsyncThrowingStream<Blob, any Error>.makeStream()
                continuation.yield(Blob(text: text))
                return stream
            }
        }
    }

    func nextOutbound(timeout: Duration = .seconds(5)) async throws -> DaemonObservationChannelOutbound? {
        let outbox = session.outbox
        return try await withThrowingTaskGroup(of: DaemonObservationChannelOutbound?.self) { group in
            group.addTask { await outbox.next() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw HarnessTimeout()
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    func next() async throws -> [String: Any] {
        let message = try #require(try await nextOutbound())
        return try Self.object(message.text)
    }

    func next(count: Int) async throws -> [[String: Any]] {
        var messages: [[String: Any]] = []
        for _ in 0..<count { messages.append(try await next()) }
        return messages
    }

    func close() async {
        await session.disconnect()
        await hub.shutdown()
    }

    static func object(_ text: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    static func counter(_ value: Any?) -> Int? {
        (value as? [String: Any])?["value"] as? Int
    }
}
