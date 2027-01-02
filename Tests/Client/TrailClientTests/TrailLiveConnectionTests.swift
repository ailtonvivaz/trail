import Foundation
import Synchronization
import Testing
@testable import TrailClient

private struct ProbePayload: Decodable, Sendable {
    let n: Int
}

private func probeTopic(_ name: String) -> TrailObservationTopic<Int> {
    TrailObservationTopic(name: name, wire: ProbePayload.self) { $0.n }
}

private actor FakeLiveSocket: ObservationSocket {
    private var sentTexts: [String] = []
    private var inbox: [Result<ObservationSocketMessage, any Error>] = []
    private var waiter: CheckedContinuation<ObservationSocketMessage, any Error>?
    private(set) var closed = false

    func send(text: String) async throws {
        sentTexts.append(text)
    }

    func receive() async throws -> ObservationSocketMessage {
        if !inbox.isEmpty { return try inbox.removeFirst().get() }
        if closed { throw TrailClientError(code: .cancelled, message: "closed") }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func close() async {
        closed = true
        if let waiter {
            self.waiter = nil
            waiter.resume(throwing: TrailClientError(code: .cancelled, message: "closed"))
        }
    }

    func push(_ text: String) {
        deliver(.success(.text(text)))
    }

    func refuseProtocol() {
        deliver(.failure(TrailClientError(code: .protocolMismatch, message: "refused")))
    }

    func fail() {
        deliver(.failure(TrailClientError(code: .daemonUnavailable, message: "drop", retryable: true)))
    }

    func sent() -> [String] { sentTexts }

    private func deliver(_ result: Result<ObservationSocketMessage, any Error>) {
        if let waiter {
            self.waiter = nil
            waiter.resume(with: result)
        } else {
            inbox.append(result)
        }
    }
}

private actor FakeConnector {
    private var sockets: [FakeLiveSocket]
    private(set) var connects = 0
    private(set) var paths: [String] = []
    private let clientName: String?
    private var protocolVersion: TrailProtocolVersion

    init(_ sockets: [FakeLiveSocket], clientName: String? = nil, protocolVersion: TrailProtocolVersion = .current) {
        self.sockets = sockets
        self.clientName = clientName
        self.protocolVersion = protocolVersion
    }

    func speak(_ version: TrailProtocolVersion) { protocolVersion = version }

    func next(path: String) throws -> TrailLiveConnection.Opening {
        connects += 1
        paths.append(path)
        guard !sockets.isEmpty else {
            throw TrailClientError(code: .daemonUnavailable, message: "no daemon", retryable: true)
        }
        return .init(
            socket: sockets.removeFirst(),
            endpoint: DaemonEndpoint(
                baseURL: URL(string: "http://127.0.0.1:43123")!,
                canonicalHost: "127.0.0.1:43123",
                bearerToken: "live-token",
                daemonBootID: "daemon-live-test",
                processID: 60,
                protocolVersion: protocolVersion
            ).naming(clientName)
        )
    }
}

private func welcome(_ version: TrailProtocolVersion) -> String {
    """
    {"type":"observe.welcome","version":{"major":\(version.major),"minor":\(version.minor)},"daemonBootId":"boot","topics":[],\
    "limits":{"maximumSubscriptions":1024,"maximumMessageBytes":1048576,"maximumServerMessageBytes":16777216}}
    """
}

private func makeSocket(_ version: TrailProtocolVersion = .current) async -> FakeLiveSocket {
    let socket = FakeLiveSocket()
    await socket.push(welcome(version))
    return socket
}

private func makeConnection(
    _ connector: FakeConnector,
    renegotiate: @escaping TrailLiveConnection.Renegotiator = { _ in false }
) -> TrailLiveConnection {
    TrailLiveConnection(
        clientKind: "cli",
        clientInstanceID: "cli-live-test",
        sleep: { _ in try await Task.sleep(for: .milliseconds(1)) },
        jitter: { $0 },
        renegotiate: renegotiate,
        connector: { _, path in try await connector.next(path: path) }
    )
}

private func subscribed(
    _ id: String,
    topic: String = "probe",
    epoch: String = "e1",
    revision: Int,
    n: Int
) -> String {
    """
    {"type":"observe.subscribed","id":"\(id)","topic":"\(topic)","class":"state","epoch":"\(epoch)",\
    "revision":\(revision),"value":{"n":\(n)}}
    """
}

private func state(_ id: String, revision: Int, n: Int) -> String {
    """
    {"type":"observe.state","id":"\(id)","revision":\(revision),"observedAtMonotonicNanoseconds":1,"value":{"n":\(n)}}
    """
}

private func waitUntil(_ what: String, _ condition: () async -> Bool) async throws {
    for _ in 0 ..< 10_000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("Timed out waiting for \(what)")
}

private func waitForSent(_ socket: FakeLiveSocket, containing fragment: String) async throws {
    try await waitUntil("sent \(fragment)") { await socket.sent().contains { $0.contains(fragment) } }
}

private actor DelayLog {
    private(set) var delays: [Duration] = []

    func record(_ delay: Duration) { delays.append(delay) }
}

private func subscribeCount(_ socket: FakeLiveSocket) async -> Int {
    await socket.sent().filter { $0.contains("\"observe.subscribe\"") }.count
}

/// The wire id the connection gave each topic, read from its first `observe.subscribe`. Each
/// `stream(_:)` attaches from its own task, so ids follow the order those tasks reach the
/// connection, not the order the streams were created: the tests must not assume `s1`/`s2`.
private func wireIDs(_ socket: FakeLiveSocket) async throws -> [String: String] {
    struct Subscribe: Decodable {
        let type: String
        let id: String
        let topic: String
    }
    var ids: [String: String] = [:]
    for text in await socket.sent() {
        guard let message = try? JSONDecoder().decode(Subscribe.self, from: Data(text.utf8)),
              message.type == "observe.subscribe", ids[message.topic] == nil
        else { continue }
        ids[message.topic] = message.id
    }
    return ids
}

private let retryableErrorJSON = """
{"code":"daemon_unavailable","message":"The daemon is shutting down.","retryable":true,"correlationId":"corr",\
"details":[],"causes":[]}
"""

private let errorJSON = """
{"code":"invalid_argument","message":"Rejected.","retryable":false,"correlationId":"corr","details":[],"causes":[]}
"""

@Suite("TrailLiveConnection", .timeLimit(.minutes(1)))
struct TrailLiveConnectionTests {
    @Test("Process exit closes the shared socket and rejects late subscriptions without reconnecting")
    func finishForExit() async throws {
        let socket = await makeSocket()
        let connector = FakeConnector([socket])
        let connection = makeConnection(connector)
        var first = connection.stream(probeTopic("probe")).makeAsyncIterator()
        var second = connection.stream(probeTopic("other")).makeAsyncIterator()
        try await waitUntil("both subscriptions") { await subscribeCount(socket) == 2 }

        await connection.finishForExit()

        #expect(await socket.closed)
        let firstEnd = try await first.next()
        let secondEnd = try await second.next()
        #expect(firstEnd == nil)
        #expect(secondEnd == nil)
        var late = connection.stream(probeTopic("late")).makeAsyncIterator()
        let lateEnd = try await late.next()
        #expect(lateEnd == nil)
        #expect(await connector.connects == 1)
    }

    @Test("Backoff doubles from 100 ms and stops at 5 s")
    func backoff() {
        #expect(TrailLiveConnection.backoff(attempt: 0) == .milliseconds(100))
        #expect(TrailLiveConnection.backoff(attempt: 1) == .milliseconds(200))
        #expect(TrailLiveConnection.backoff(attempt: 5) == .milliseconds(3_200))
        #expect(TrailLiveConnection.backoff(attempt: 6) == .seconds(5))
        #expect(TrailLiveConnection.backoff(attempt: 40) == .seconds(5))
    }

    @Test("The hello carries the client's name only when it has one")
    func helloCarriesTheClientName() async throws {
        let named = await makeSocket()
        let namedConnection = makeConnection(FakeConnector([named], clientName: "Claude Code"))
        var namedIterator = namedConnection.stream(probeTopic("probe")).makeAsyncIterator()
        try await waitForSent(named, containing: "\"observe.subscribe\"")
        let hello = await named.sent().first ?? ""
        #expect(hello.contains("\"name\":\"Claude Code\""))
        #expect(hello.contains("\"instanceId\":\"cli-live-test\""))
        await named.push(subscribed("s1", revision: 1, n: 1))
        _ = try await namedIterator.next()

        let anonymous = await makeSocket()
        let anonymousConnection = makeConnection(FakeConnector([anonymous]))
        var anonymousIterator = anonymousConnection.stream(probeTopic("probe")).makeAsyncIterator()
        try await waitForSent(anonymous, containing: "\"observe.subscribe\"")
        #expect(await anonymous.sent().first?.contains("\"name\"") == false)
        await anonymous.push(subscribed("s1", revision: 1, n: 1))
        _ = try await anonymousIterator.next()
    }

    @Test("A connection to an older Mac greets and is welcomed in the Mac's version")
    func olderMacIsGreetedInItsVersion() async throws {
        let socket = await makeSocket(.minimum)
        let connection = makeConnection(FakeConnector([socket], protocolVersion: .minimum))
        var iterator = connection.stream(probeTopic("probe")).makeAsyncIterator()
        try await waitForSent(socket, containing: "\"observe.subscribe\"")
        #expect(await socket.sent().first?.contains("\"minor\":\(TrailProtocolVersion.minimum.minor)") == true)
        await socket.push(subscribed("s1", revision: 1, n: 1))
        #expect(try await iterator.next() == .value(1, revision: 1))
    }

    @Test("A Mac updated meanwhile refuses the old version: stale, then the same stream goes on in the new one")
    func updatedMacIsSpokenToInItsNewVersion() async throws {
        let refused = FakeLiveSocket()
        await refused.refuseProtocol()
        let second = await makeSocket()
        let connector = FakeConnector([refused, second], protocolVersion: .minimum)
        let connection = makeConnection(connector) { endpoint in
            await connector.speak(.current)
            return endpoint.protocolVersion != .current
        }
        var iterator = connection.stream(probeTopic("probe")).makeAsyncIterator()
        // Retryable: a protocol mismatch here would end the host as incompatible.
        guard case let .stale(error)? = try await iterator.next() else {
            Issue.record("Expected .stale after the refusal")
            return
        }
        #expect(error.code == .daemonUnavailable)
        #expect(error.retryable)
        try await waitForSent(second, containing: "\"observe.subscribe\"")
        await second.push(subscribed("s1", revision: 1, n: 2))
        #expect(try await iterator.next() == .value(2, revision: 1))
    }

    @Test("A Mac that forgot this device drops the connection, refuses the next, and ends the stream as unauthenticated")
    func forgottenDeviceEndsTheStream() async throws {
        let dropped = await makeSocket()
        let refused = FakeLiveSocket()
        await refused.refuseProtocol()
        let connection = makeConnection(FakeConnector([dropped, refused])) { _ in
            throw TrailClientError(code: .unauthenticated, message: "forgotten")
        }
        var iterator = connection.stream(probeTopic("probe")).makeAsyncIterator()
        try await waitForSent(dropped, containing: "\"observe.subscribe\"")
        await dropped.push(subscribed("s1", revision: 1, n: 1))
        #expect(try await iterator.next() == .value(1, revision: 1))
        await dropped.fail()
        guard case .stale? = try await iterator.next() else {
            Issue.record("Expected .stale after the drop")
            return
        }
        await #expect(throws: TrailClientError(code: .unauthenticated, message: "forgotten")) {
            _ = try await iterator.next()
        }
    }

    @Test("A Mac that refuses the version and then cannot be asked is retried, not given up")
    func refusalThenUnreachableIsRetried() async throws {
        let refused = FakeLiveSocket()
        await refused.refuseProtocol()
        let second = await makeSocket()
        let connection = makeConnection(FakeConnector([refused, second])) { _ in
            throw TrailClientError(code: .daemonUnavailable, message: "restarting", retryable: true)
        }
        var iterator = connection.stream(probeTopic("probe")).makeAsyncIterator()
        guard case let .stale(error)? = try await iterator.next() else {
            Issue.record("Expected .stale after the refusal")
            return
        }
        #expect(error.message == "restarting")
        try await waitForSent(second, containing: "\"observe.subscribe\"")
        await second.push(subscribed("s1", revision: 1, n: 2))
        #expect(try await iterator.next() == .value(2, revision: 1))
    }

    @Test("A snapshot arrives first, then each change with its revision")
    func snapshotThenChange() async throws {
        let socket = await makeSocket()
        let connector = FakeConnector([socket])
        let connection = makeConnection(connector)
        var iterator = connection.stream(probeTopic("probe")).makeAsyncIterator()

        try await waitForSent(socket, containing: "\"observe.subscribe\"")
        let sent = await socket.sent()
        #expect(sent.first?.contains("\"observe.hello\"") == true)
        #expect(sent.contains { $0.contains("\"topic\":\"probe\"") && !$0.contains("resume") })
        await socket.push(subscribed("s1", revision: 1, n: 10))
        let e0 = try await iterator.next()
        #expect(e0 == .value(10, revision: 1))
        await socket.push(state("s1", revision: 2, n: 11))
        let e1 = try await iterator.next()
        #expect(e1 == .value(11, revision: 2))
        #expect(await connector.paths == ["/v0/observations"])
    }

    @Test("Two topics share one socket")
    func twoTopicsOneSocket() async throws {
        let socket = await makeSocket()
        let connector = FakeConnector([socket])
        let connection = makeConnection(connector)
        var first = connection.stream(probeTopic("a")).makeAsyncIterator()
        var second = connection.stream(probeTopic("b")).makeAsyncIterator()

        try await waitUntil("two subscribes") {
            await socket.sent().filter { $0.contains("\"observe.subscribe\"") }.count == 2
        }
        let ids = try await wireIDs(socket)
        let a = try #require(ids["a"]), b = try #require(ids["b"])
        await socket.push(subscribed(a, topic: "a", revision: 1, n: 1))
        await socket.push(subscribed(b, topic: "b", revision: 1, n: 2))
        let e2 = try await first.next()
        #expect(e2 == .value(1, revision: 1))
        let e3 = try await second.next()
        #expect(e3 == .value(2, revision: 1))
        #expect(await connector.connects == 1)
    }

    @Test("A dropped socket yields stale, then the resubscribe resumes from the cursor")
    func dropThenResume() async throws {
        let first = await makeSocket()
        let second = await makeSocket()
        let connector = FakeConnector([first, second])
        let connection = makeConnection(connector)
        var iterator = connection.stream(probeTopic("probe")).makeAsyncIterator()

        try await waitForSent(first, containing: "\"observe.subscribe\"")
        await first.push(subscribed("s1", revision: 3, n: 1))
        let e4 = try await iterator.next()
        #expect(e4 == .value(1, revision: 3))

        await first.fail()
        guard case .stale? = try await iterator.next() else {
            Issue.record("Expected .stale after the socket failed")
            return
        }
        try await waitForSent(second, containing: "\"observe.subscribe\"")
        let resubscribe = try #require(await second.sent().first { $0.contains("\"observe.subscribe\"") })
        #expect(resubscribe.contains("\"epoch\":\"e1\""))
        #expect(resubscribe.contains("\"revision\":3"))
        await second.push(subscribed("s1", epoch: "e1", revision: 4, n: 2))
        let e5 = try await iterator.next()
        #expect(e5 == .value(2, revision: 4))
        #expect(await connector.connects == 2)
    }

    @Test("A reconnect resubscribes in creation order, s2 before s10")
    func reconnectResubscribesInCreationOrder() async throws {
        let first = await makeSocket()
        let second = await makeSocket()
        let connection = makeConnection(FakeConnector([first, second]))
        let iterators = (0 ..< 10).map { connection.stream(probeTopic("t\($0)")).makeAsyncIterator() }

        try await waitUntil("ten subscribes") { await subscribeCount(first) == 10 }
        await first.fail()
        try await waitUntil("ten resubscribes") { await subscribeCount(second) == 10 }
        struct Subscribe: Decodable {
            let type: String
            let id: String
        }
        let resent = await second.sent().compactMap { text -> String? in
            guard let message = try? JSONDecoder().decode(Subscribe.self, from: Data(text.utf8)),
                  message.type == "observe.subscribe"
            else { return nil }
            return message.id
        }
        #expect(resent == (1 ... 10).map { "s\($0)" })
        withExtendedLifetime(iterators) {}
    }

    @Test("An unchanged resubscribe after stale yields .current once; the next change follows")
    func unchangedYieldsNothing() async throws {
        let first = await makeSocket()
        let second = await makeSocket()
        let connection = makeConnection(FakeConnector([first, second]))
        var iterator = connection.stream(probeTopic("probe")).makeAsyncIterator()

        try await waitForSent(first, containing: "\"observe.subscribe\"")
        await first.push(subscribed("s1", revision: 3, n: 1))
        let e6 = try await iterator.next()
        #expect(e6 == .value(1, revision: 3))
        await first.fail()
        guard case .stale? = try await iterator.next() else {
            Issue.record("Expected .stale after the socket failed")
            return
        }
        try await waitForSent(second, containing: "\"observe.subscribe\"")
        await second.push("""
        {"type":"observe.subscribed","id":"s1","topic":"probe","class":"state","epoch":"e1","revision":3,"unchanged":true}
        """)
        let current = try await iterator.next()
        #expect(current == .current)
        await second.push(state("s1", revision: 4, n: 2))
        let e7 = try await iterator.next()
        #expect(e7 == .value(2, revision: 4))
    }

    @Test("A per-subscription error finishes only that stream")
    func perSubscriptionError() async throws {
        let socket = await makeSocket()
        let connection = makeConnection(FakeConnector([socket]))
        var failing = connection.stream(probeTopic("a")).makeAsyncIterator()
        var healthy = connection.stream(probeTopic("b")).makeAsyncIterator()

        try await waitUntil("two subscribes") {
            await socket.sent().filter { $0.contains("\"observe.subscribe\"") }.count == 2
        }
        let ids = try await wireIDs(socket)
        let a = try #require(ids["a"]), b = try #require(ids["b"])
        await socket.push("""
        {"type":"observe.unsubscribed","id":"\(a)","reason":"error","error":{"code":"device_not_found",\
        "message":"No such device.","retryable":false,"correlationId":"corr","details":[],"causes":[]}}
        """)
        await socket.push(subscribed(b, topic: "b", revision: 1, n: 5))
        do {
            _ = try await failing.next()
            Issue.record("Expected the failing stream to throw")
        } catch let error as TrailClientError {
            #expect(error.code == .deviceNotFound)
        }
        let e8 = try await healthy.next()
        #expect(e8 == .value(5, revision: 1))
        await socket.push(state(b, revision: 2, n: 6))
        let e9 = try await healthy.next()
        #expect(e9 == .value(6, revision: 2))
    }

    @Test("A subscription the daemon ends for a gone device finishes normally")
    func deviceGoneFinishesNormally() async throws {
        let socket = await makeSocket()
        let connection = makeConnection(FakeConnector([socket]))
        var iterator = connection.stream(probeTopic("probe")).makeAsyncIterator()

        try await waitForSent(socket, containing: "\"observe.subscribe\"")
        await socket.push("""
        {"type":"observe.unsubscribed","id":"s1","reason":"deviceGone"}
        """)
        let e10 = try await iterator.next()
        #expect(e10 == nil)
    }

    @Test("A client whose build was replaced on disk stops for good instead of reconnecting")
    func replacedClientBuildIsFatal() async throws {
        let attempts = Mutex(0)
        let connection = TrailLiveConnection(
            clientKind: "cli",
            clientInstanceID: "cli-live-test",
            sleep: { _ in try await Task.sleep(for: .milliseconds(1)) },
            jitter: { $0 },
            connector: { _, _ in
                attempts.withLock { $0 += 1 }
                throw TrailClientError(
                    code: .daemonUnavailable,
                    message: "rebuilt",
                    retryable: false,
                    details: [.init(key: "reason", value: DaemonLifecycle.clientBuildReplacedReason)]
                )
            }
        )
        var iterator = connection.stream(probeTopic("probe")).makeAsyncIterator()

        let error = await #expect(throws: TrailClientError.self) { _ = try await iterator.next() }

        #expect(error?.details.contains(.init(key: "reason", value: "client_build_replaced")) == true)
        #expect(attempts.withLock { $0 } == 1)
    }

    @Test("The last subscriber leaving unsubscribes and closes the socket")
    func lastSubscriberClosesSocket() async throws {
        let socket = await makeSocket()
        let connection = makeConnection(FakeConnector([socket]))
        let consumer = Task {
            for try await _ in connection.stream(probeTopic("probe")) {}
        }

        try await waitForSent(socket, containing: "\"observe.subscribe\"")
        await socket.push(subscribed("s1", revision: 1, n: 1))
        consumer.cancel()
        try await waitUntil("socket closed") { await socket.closed }
        #expect(await socket.sent().contains { $0.contains("\"observe.unsubscribe\"") })
    }

    @Test("A flow reports dropped events, resync and ordered events")
    func flowDroppedAndResync() async throws {
        let socket = await makeSocket()
        let connection = makeConnection(FakeConnector([socket]))
        var iterator = connection.stream(probeTopic("crashes")).makeAsyncIterator()

        try await waitForSent(socket, containing: "\"observe.subscribe\"")
        await socket.push("""
        {"type":"observe.subscribed","id":"s1","topic":"crashes","class":"flow","epoch":"e1","offset":40,"resync":true}
        """)
        let e11 = try await iterator.next()
        #expect(e11 == .resynchronized)
        await socket.push("""
        {"type":"observe.event","id":"s1","offset":41,"event":{"n":7}}
        """)
        let e12 = try await iterator.next()
        #expect(e12 == .event(7, offset: 41))
        await socket.push("""
        {"type":"observe.dropped","id":"s1","count":3,"reason":"subscriberBuffer"}
        """)
        let e13 = try await iterator.next()
        #expect(e13 == .dropped(count: 3))
    }

    @Test("An observe.error with an id rejects a pending subscribe and finishes only that stream")
    func errorWithIDRejectsPendingSubscribe() async throws {
        let socket = await makeSocket()
        let connection = makeConnection(FakeConnector([socket]))
        var rejected = connection.stream(probeTopic("a")).makeAsyncIterator()
        var healthy = connection.stream(probeTopic("b")).makeAsyncIterator()

        try await waitUntil("two subscribes") {
            await socket.sent().filter { $0.contains("\"observe.subscribe\"") }.count == 2
        }
        let ids = try await wireIDs(socket)
        let a = try #require(ids["a"]), b = try #require(ids["b"])
        await socket.push("""
        {"type":"observe.error","id":"\(a)","error":\(errorJSON)}
        """)
        await socket.push(subscribed(b, topic: "b", revision: 1, n: 5))
        do {
            _ = try await rejected.next()
            Issue.record("Expected the rejected stream to throw")
        } catch let error as TrailClientError {
            #expect(error.code == .invalidArgument)
        }
        let element = try await healthy.next()
        #expect(element == .value(5, revision: 1))
    }

    @Test("An observe.error with an id that matches nothing pending is not fatal")
    func errorWithIDOtherwiseIgnored() async throws {
        let first = await makeSocket()
        let connector = FakeConnector([first])
        let connection = makeConnection(connector)
        var iterator = connection.stream(probeTopic("probe")).makeAsyncIterator()

        try await waitForSent(first, containing: "\"observe.subscribe\"")
        await first.push(subscribed("s1", revision: 1, n: 1))
        let initial = try await iterator.next()
        #expect(initial == .value(1, revision: 1))
        await first.push("""
        {"type":"observe.error","id":"s1","error":\(errorJSON)}
        """)
        await first.push("""
        {"type":"observe.error","id":"unknown","error":\(errorJSON)}
        """)
        await first.push(state("s1", revision: 2, n: 2))
        let next = try await iterator.next()
        #expect(next == .value(2, revision: 2))
        #expect(await connector.connects == 1)
    }

    @Test("An observe.error without an id is fatal for the connection: stale, then reconnect")
    func errorWithoutIDIsFatal() async throws {
        let first = await makeSocket()
        let second = await makeSocket()
        let connection = makeConnection(FakeConnector([first, second]))
        var iterator = connection.stream(probeTopic("probe")).makeAsyncIterator()

        try await waitForSent(first, containing: "\"observe.subscribe\"")
        await first.push("""
        {"type":"observe.error","error":\(errorJSON)}
        """)
        guard case .stale? = try await iterator.next() else {
            Issue.record("Expected .stale after a fatal observe.error")
            return
        }
        try await waitForSent(second, containing: "\"observe.subscribe\"")
    }

    @Test("sourceEnded is not the end: one .stale, a resubscribe on the same socket, then the new value")
    func sourceEndedResubscribes() async throws {
        let socket = await makeSocket()
        let connector = FakeConnector([socket])
        let connection = makeConnection(connector)
        var iterator = connection.stream(probeTopic("probe")).makeAsyncIterator()

        try await waitForSent(socket, containing: "\"observe.subscribe\"")
        await socket.push(subscribed("s1", revision: 3, n: 1))
        let iteratorElement1 = try await iterator.next()
        #expect(iteratorElement1 == .value(1, revision: 3))

        await socket.push("""
        {"type":"observe.unsubscribed","id":"s1","reason":"sourceEnded"}
        """)
        guard case let .stale(error)? = try await iterator.next() else {
            Issue.record("Expected .stale after the source ended")
            return
        }
        #expect(error.retryable)
        try await waitUntil("the resubscribe") { await subscribeCount(socket) == 2 }
        let resubscribe = try #require(await socket.sent().last { $0.contains("\"observe.subscribe\"") })
        #expect(resubscribe.contains("\"id\":\"s1\""))
        #expect(resubscribe.contains("\"revision\":3"))
        await socket.push(subscribed("s1", epoch: "e2", revision: 9, n: 2))
        let iteratorElement2 = try await iterator.next()
        #expect(iteratorElement2 == .value(2, revision: 9))
        #expect(await connector.connects == 1)
    }

    @Test("A retryable error resubscribes that stream only; the healthy one keeps flowing")
    func retryableErrorResubscribes() async throws {
        let socket = await makeSocket()
        let connector = FakeConnector([socket])
        let connection = makeConnection(connector)
        var retried = connection.stream(probeTopic("a")).makeAsyncIterator()
        var healthy = connection.stream(probeTopic("b")).makeAsyncIterator()

        try await waitUntil("two subscribes") { await subscribeCount(socket) == 2 }
        let ids = try await wireIDs(socket)
        let a = try #require(ids["a"]), b = try #require(ids["b"])
        await socket.push(subscribed(a, topic: "a", revision: 1, n: 1))
        await socket.push(subscribed(b, topic: "b", revision: 1, n: 5))
        let retriedElement3 = try await retried.next()
        #expect(retriedElement3 == .value(1, revision: 1))
        let healthyElement4 = try await healthy.next()
        #expect(healthyElement4 == .value(5, revision: 1))

        await socket.push("""
        {"type":"observe.unsubscribed","id":"\(a)","reason":"error","error":\(retryableErrorJSON)}
        """)
        guard case let .stale(error)? = try await retried.next() else {
            Issue.record("Expected .stale after a retryable error")
            return
        }
        #expect(error.code == .daemonUnavailable)
        try await waitUntil("the resubscribe") { await subscribeCount(socket) == 3 }
        await socket.push(state(b, revision: 2, n: 6))
        let healthyElement5 = try await healthy.next()
        #expect(healthyElement5 == .value(6, revision: 2))
        await socket.push(subscribed(a, topic: "a", epoch: "e2", revision: 7, n: 2))
        let retriedElement6 = try await retried.next()
        #expect(retriedElement6 == .value(2, revision: 7))
        #expect(await connector.connects == 1)
    }

    @Test("State values the consumer has not read coalesce to the newest, never across .stale")
    func stateValuesCoalesce() async throws {
        let socket = await makeSocket()
        let connection = makeConnection(FakeConnector([socket]))
        var slow = connection.stream(probeTopic("a")).makeAsyncIterator()
        var marker = connection.stream(probeTopic("b")).makeAsyncIterator()

        try await waitUntil("two subscribes") { await subscribeCount(socket) == 2 }
        let ids = try await wireIDs(socket)
        let a = try #require(ids["a"]), b = try #require(ids["b"])
        await socket.push(subscribed(a, topic: "a", revision: 1, n: 1))
        await socket.push(state(a, revision: 2, n: 2))
        await socket.push(state(a, revision: 3, n: 3))
        await socket.push("""
        {"type":"observe.unsubscribed","id":"\(a)","reason":"sourceEnded"}
        """)
        try await waitUntil("the resubscribe") { await subscribeCount(socket) == 3 }
        await socket.push(subscribed(a, topic: "a", epoch: "e2", revision: 8, n: 8))
        await socket.push(state(a, revision: 9, n: 9))
        // The connection handles messages in order: once `b` has its value, `a` has everything.
        await socket.push(subscribed(b, topic: "b", revision: 1, n: 100))
        let markerElement7 = try await marker.next()
        #expect(markerElement7 == .value(100, revision: 1))

        let slowElement8 = try await slow.next()
        #expect(slowElement8 == .value(3, revision: 3))
        guard case .stale? = try await slow.next() else {
            Issue.record("Expected .stale between the coalesced values")
            return
        }
        let slowElement9 = try await slow.next()
        #expect(slowElement9 == .value(9, revision: 9))
    }

    @Test("The mailbox keeps flow elements and markers in order and replaces only a trailing value")
    func mailboxOrdering() async throws {
        let mailbox = TrailObservedMailbox<Int>()
        let lost = TrailClientError(code: .daemonUnavailable, message: "drop", retryable: true)
        mailbox.push(.value(1, revision: 1))
        mailbox.push(.value(2, revision: 2))
        mailbox.push(.stale(lost))
        mailbox.push(.current)
        mailbox.push(.value(3, revision: 3))
        mailbox.push(.event(7, offset: 1))
        mailbox.push(.event(8, offset: 2))
        mailbox.push(.dropped(count: 2))
        mailbox.finish(throwing: nil)
        mailbox.push(.value(4, revision: 4))

        var drained: [TrailObserved<Int>] = []
        while let element = try await mailbox.next() { drained.append(element) }
        #expect(drained == [
            .value(2, revision: 2),
            .stale(lost),
            .current,
            .value(3, revision: 3),
            .event(7, offset: 1),
            .event(8, offset: 2),
            .dropped(count: 2),
        ])
    }

    @Test("The retry counter resets only after a connection proved stable")
    func retryCounterResetsOnlyAfterStableConnection() async throws {
        // Welcome then an immediate drop twice: the backoff keeps doubling. A connection that
        // delivered a subscription message before dropping starts over at 100 ms.
        var sockets: [FakeLiveSocket] = []
        for index in 0 ..< 3 {
            let socket = await makeSocket()
            if index == 2 { await socket.push(subscribed("s1", revision: 1, n: 1)) }
            await socket.fail()
            sockets.append(socket)
        }
        let queued = FakeConnector(sockets)
        let log = DelayLog()
        let connection = TrailLiveConnection(
            clientKind: "cli",
            clientInstanceID: "cli-live-test",
            sleep: { delay in
                await log.record(delay)
                try await Task.sleep(for: .milliseconds(1))
            },
            jitter: { $0 },
            connector: { _, path in try await queued.next(path: path) }
        )
        let iterator = connection.stream(probeTopic("probe")).makeAsyncIterator()

        try await waitUntil("three backoff waits") { await log.delays.count >= 3 }
        let delays = await log.delays
        #expect(Array(delays.prefix(3)) == [.milliseconds(100), .milliseconds(200), .milliseconds(100)])
        withExtendedLifetime(iterator) {}
    }
}
