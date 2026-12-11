#if !os(Windows)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import TrailLogging
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailDaemon

// These routes are driven with URLSessionWebSocketTask, which Linux's Foundation cannot open (its
// libcurl has no WebSocket support); the routes are the same code on every host, and the Linux
// client is the NIO one (TrailWebSocket), proven against the live daemon.
#if canImport(FoundationNetworking)
    private let urlSessionOpensWebSockets = false
#else
    private let urlSessionOpensWebSockets = true
#endif

// Live Hummingbird hosts and URLSession WebSockets share process-global networking resources.
@Suite(
    "Hummingbird observation channel route",
    .timeLimit(.minutes(1)),
    .enabled(if: urlSessionOpensWebSockets, "URLSessionWebSocketTask does not open on Linux")
)
struct DaemonObservationChannelRouteTests {
    @Test("The real route refuses the upgrade without a token, of another protocol or with an Origin")
    func upgradeGuard() async throws {
        let application = try Self.makeApplication()
        let host = try await Self.startHost(application: application)
        defer { host.task.cancel() }

        try await Self.expectUpgradeRejected(port: host.port, token: nil, protocolVersion: DaemonWireProtocol.currentText)
        try await Self.expectUpgradeRejected(port: host.port, token: host.token, protocolVersion: "0.2")
        try await Self.expectUpgradeRejected(
            port: host.port,
            token: host.token,
            protocolVersion: DaemonWireProtocol.currentText,
            origin: "http://127.0.0.1:\(host.port)"
        )
        await Self.stop(host)
    }

    @Test("Welcome comes first, sessions subscribes with a value, an unknown topic keeps the connection")
    func welcomeSubscribeAndUnknownTopic() async throws {
        let application = try Self.makeApplication()
        let host = try await Self.startHost(application: application)
        defer { host.task.cancel() }
        let socket = Self.socket(port: host.port, token: host.token, protocolVersion: DaemonWireProtocol.currentText)
        socket.resume()

        let welcome = try Self.object(try await socket.receive())
        #expect(welcome["type"] as? String == "observe.welcome")
        let topics = (welcome["topics"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        // The wave-0 topics lead; every later topic is listed too, each name once.
        #expect(Array(topics.prefix(4)) == ["devices", "sessions", "applicationContext", "crashes"])
        #expect(Set(topics).isSuperset(of: [
            "perception", "accessibilityTree", "screenGate", "biometricEnrollment",
            "fold", "performance", "simulatorServices", "accessibilitySettings", "reactNative",
            "networkTraffic", "permissions",
        ]))
        #expect(Set(topics).count == topics.count)

        try await socket.send(.string(#"{"type":"observe.subscribe","id":"s1","topic":"sessions"}"#))
        let subscribed = try Self.object(try await socket.receive())
        #expect(subscribed["type"] as? String == "observe.subscribed")
        #expect(subscribed["id"] as? String == "s1")
        #expect(subscribed["class"] as? String == "state")
        #expect(subscribed["epoch"] is String)
        let value = try #require(subscribed["value"] as? [String: Any])
        #expect(value["snapshots"] is [Any])

        try await socket.send(.string(#"{"type":"observe.subscribe","id":"s2","topic":"nope"}"#))
        let rejected = try Self.object(try await socket.receive())
        #expect(rejected["type"] as? String == "observe.unsubscribed")
        #expect(rejected["id"] as? String == "s2")
        #expect(rejected["reason"] as? String == "error")

        try await socket.send(.string(#"{"type":"observe.ping","id":"p1"}"#))
        let pong = try Self.object(try await socket.receive())
        #expect(pong["type"] as? String == "observe.pong")
        #expect(pong["id"] as? String == "p1")

        socket.cancel(with: .goingAway, reason: nil)
        await Self.stop(host)
    }

    // MARK: Harness (same shape as DaemonScreenStreamRouteTests)

    private struct RunningHost: Sendable {
        let port: Int
        let token: DaemonBearerToken
        let task: Task<Void, any Error>
    }

    private static func makeApplication() throws -> DaemonApplication {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: UUID().uuidString),
            platform: .iOS,
            environment: .simulator,
            name: "Route iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: UUID().uuidString,
            observedMonotonicNanoseconds: 1
        )
        let clock = FakeRuntimeClock(now: 1_000)
        let service = try DaemonRuntimeService(
            daemonBootID: UUID().uuidString,
            adapters: [FakeSessionAdapter(devices: [device])],
            clock: clock,
            idGenerator: FakeIDGenerator()
        )
        return DaemonApplication(runtimeService: service, screenStreamClock: clock)
    }

    private static func startHost(application: DaemonApplication) async throws -> RunningHost {
        let token = DaemonBearerToken.generate()
        let (ports, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            try await DaemonHostTransport.run(
                application: application,
                token: token,
                port: 0,
                maximumWebSocketMessageBytes: 1_048_576,
                logger: TrailLogger(.daemon, "observations"),
                terminationRequests: nil,
                onListening: { port in
                    continuation.yield(port)
                    continuation.finish()
                },
                onShutdownRequested: {}
            )
        }
        var iterator = ports.makeAsyncIterator()
        guard let port = await iterator.next() else {
            task.cancel()
            _ = try? await task.value
            throw TrailError(code: .internal, message: "The route test host did not listen.")
        }
        return .init(port: port, token: token, task: task)
    }

    private static func stop(_ host: RunningHost) async {
        host.task.cancel()
        _ = try? await host.task.value
    }

    private static func socket(
        port: Int,
        token: DaemonBearerToken?,
        protocolVersion: String,
        origin: String? = nil
    ) -> URLSessionWebSocketTask {
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/v0/observations")!)
        request.setValue(protocolVersion, forHTTPHeaderField: "X-Trail-Protocol-Version")
        if let token {
            request.setValue("Bearer \(token.rawValue)", forHTTPHeaderField: "Authorization")
        }
        if let origin {
            request.setValue(origin, forHTTPHeaderField: "Origin")
        }
        return URLSession.shared.webSocketTask(with: request)
    }

    private static func expectUpgradeRejected(
        port: Int,
        token: DaemonBearerToken?,
        protocolVersion: String,
        origin: String? = nil
    ) async throws {
        let socket = socket(port: port, token: token, protocolVersion: protocolVersion, origin: origin)
        socket.resume()
        do {
            // An accepted upgrade would answer with observe.welcome before anything is sent.
            _ = try await socket.receive()
            Issue.record("Expected the real WebSocket upgrade to be rejected")
        } catch {
            #expect(socket.closeCode != .normalClosure)
        }
        socket.cancel(with: .goingAway, reason: nil)
    }

    private static func object(_ message: URLSessionWebSocketTask.Message) throws -> [String: Any] {
        guard case let .string(text) = message else {
            Issue.record("Expected a text frame from the observation channel")
            return [:]
        }
        return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }
}
#endif
