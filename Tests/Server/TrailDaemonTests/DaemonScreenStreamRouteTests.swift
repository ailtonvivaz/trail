#if !os(Windows)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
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
    "Hummingbird screen stream route",
    .timeLimit(.minutes(1)),
    .enabled(if: urlSessionOpensWebSockets, "URLSessionWebSocketTask does not open on Linux")
)
struct DaemonScreenStreamRouteTests {
    @Test("real route enforces bearer, Origin, and protocol negotiation")
    func securityAndVersion() async throws {
        let fixture = try Self.makeFixture(subscription: RouteScreenStreamSubscription())
        let host = try await Self.startHost(fixture: fixture)
        defer { host.task.cancel() }

        try await Self.expectUpgradeRejected(
            port: host.port,
            token: nil,
            protocolVersion: DaemonWireProtocol.currentText
        )
        try await Self.expectUpgradeRejected(
            port: host.port,
            token: host.token,
            protocolVersion: DaemonWireProtocol.currentText,
            origin: "http://127.0.0.1:\(host.port)"
        )
        try await Self.expectUpgradeRejected(
            port: host.port,
            token: host.token,
            protocolVersion: "0.2"
        )
        try await Self.expectUpgradeRejected(
            port: host.port,
            token: host.token,
            protocolVersion: "2.0"
        )

        let socket = Self.socket(
            port: host.port,
            token: host.token,
            protocolVersion: DaemonWireProtocol.currentText
        )
        socket.resume()
        try await socket.send(.string(Self.openText(deviceID: fixture.device.deviceID.rawValue)))
        let opened = try await socket.receive()
        #expect(Self.messageType(opened) == "stream.opened")
        socket.cancel(with: .goingAway, reason: nil)
        await fixture.subscription.waitUntilCancelled()
        await Self.stop(host)
    }

    @Test(
        "real route emits opened before segmented TRS1 media and terminal text before close",
        // The touch writer must neither end the stream early nor race the terminal.
        arguments: [DaemonWireProtocol.currentText]
    )
    func openedMediaAndCloseOrdering(protocolVersion: String) async throws {
        let configuration = try Self.chunk(
            kind: .configuration,
            sequence: 1,
            payload: Data([0x01, 0x02])
        )
        let keyframe = try Self.chunk(
            kind: .keyframe,
            sequence: 2,
            payload: Data([0x03, 0x04])
        )
        let subscription = RouteScreenStreamSubscription(
            events: [.chunk(configuration), .chunk(keyframe)]
        )
        let fixture = try Self.makeFixture(subscription: subscription)
        let host = try await Self.startHost(fixture: fixture)
        defer { host.task.cancel() }
        let socket = Self.socket(port: host.port, token: host.token, protocolVersion: protocolVersion)
        socket.resume()

        try await socket.send(.string(Self.openText(deviceID: fixture.device.deviceID.rawValue)))
        let first = try await socket.receive()
        #expect(Self.messageType(first) == "stream.opened")

        let second = try await socket.receive()
        guard case let .data(binary) = second else {
            Issue.record("Expected TRS1 binary media after stream.opened")
            return
        }
        #expect(binary.count == ScreenStreamWireCodec.headerLength + configuration.payload.count)
        let decoded = try ScreenStreamWireCodec.decode(binary)
        #expect(decoded.kind == configuration.kind)
        #expect(decoded.codec == configuration.codec)
        #expect(decoded.format == configuration.format)
        #expect(decoded.epoch == configuration.epoch)
        #expect(decoded.sequence == configuration.sequence)
        #expect(
            decoded.capturedAtMonotonicNanoseconds
                == configuration.capturedAtMonotonicNanoseconds
        )
        #expect(decoded.geometry.pixelSize == configuration.geometry.pixelSize)
        #expect(decoded.payload == configuration.payload)

        let third = try await socket.receive()
        guard case let .data(keyframeBinary) = third else {
            Issue.record("Expected the paired IDR immediately after its decoder configuration")
            return
        }
        let decodedKeyframe = try ScreenStreamWireCodec.decode(keyframeBinary)
        #expect(decodedKeyframe.kind == .keyframe)
        #expect(decodedKeyframe.epoch == configuration.epoch)
        #expect(decodedKeyframe.sequence == configuration.sequence + 1)
        #expect(decodedKeyframe.payload == keyframe.payload)

        try await socket.send(.string(Self.closeText()))
        var closedType: String?
        for _ in 0..<3 where closedType == nil {
            let message = try await socket.receive()
            if case .string = message {
                closedType = Self.messageType(message)
            }
        }
        #expect(closedType == "stream.closed")
        do {
            _ = try await socket.receive()
            Issue.record("Expected the route to close after its terminal text event")
        } catch {
            #expect(socket.closeCode == .normalClosure)
        }
        #expect(subscription.cancelCount == 1)
        await Self.stop(host)
    }

    @Test("real route closes oversized controls with WebSocket message-too-large")
    func oversizedControl() async throws {
        let fixture = try Self.makeFixture(subscription: RouteScreenStreamSubscription())
        let host = try await Self.startHost(
            fixture: fixture,
            maximumWebSocketMessageBytes: 512
        )
        defer { host.task.cancel() }
        let socket = Self.socket(port: host.port, token: host.token, protocolVersion: DaemonWireProtocol.currentText)
        socket.resume()
        try await socket.send(.string(Self.openText(deviceID: fixture.device.deviceID.rawValue)))
        #expect(Self.messageType(try await socket.receive()) == "stream.opened")

        do {
            try await socket.send(.string(String(repeating: "x", count: 513)))
            while true { _ = try await socket.receive() }
        } catch {
            #expect(socket.closeCode == .messageTooBig)
        }
        await fixture.subscription.waitUntilCancelled()
        await Self.stop(host)
    }

    @Test("real route releases late bootstrap after peer EOF")
    func eofDuringBootstrap() async throws {
        let subscription = RouteScreenStreamSubscription()
        let fixture = try Self.makeFixture(subscription: subscription)
        let streamBarrier = await fixture.adapter.barrier(for: .stream)
        await streamBarrier.close()
        let host = try await Self.startHost(fixture: fixture)
        defer { host.task.cancel() }
        let socket = Self.socket(port: host.port, token: host.token, protocolVersion: DaemonWireProtocol.currentText)
        socket.resume()
        try await socket.send(.string(Self.openText(deviceID: fixture.device.deviceID.rawValue)))
        await streamBarrier.waitForArrivals(1)

        socket.cancel(with: .goingAway, reason: nil)
        await streamBarrier.open()
        await subscription.waitUntilCancelled()
        #expect(subscription.cancelCount == 1)
        // Peer EOF releases the stream owner while preserving Runtime's warm physical Session.
        #expect((await fixture.adapter.activeSessionCount()) == 1)
        let snapshot = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(snapshot.refcount == 0)
        #expect(snapshot.owners.isEmpty)
        await Self.stop(host)
        #expect((await fixture.adapter.activeSessionCount()) == 0)
    }

    @Test("abrupt peer close while media is writable leaves no writer, owner, or Session")
    func writerFailureCleanup() async throws {
        let subscription = RouteScreenStreamSubscription()
        let fixture = try Self.makeFixture(subscription: subscription)
        let host = try await Self.startHost(fixture: fixture)
        defer { host.task.cancel() }
        let socket = Self.socket(port: host.port, token: host.token, protocolVersion: DaemonWireProtocol.currentText)
        socket.resume()
        try await socket.send(.string(Self.openText(deviceID: fixture.device.deviceID.rawValue)))
        #expect(Self.messageType(try await socket.receive()) == "stream.opened")

        socket.cancel(with: .invalid, reason: nil)
        subscription.push(.chunk(try Self.chunk(
            sequence: 1,
            payload: Data(repeating: 0xab, count: 4_096)
        )))
        await subscription.waitUntilCancelled()
        #expect(subscription.cancelCount == 1)
        #expect((await fixture.adapter.activeSessionCount()) == 1)
        await Self.stop(host)
        #expect((await fixture.adapter.activeSessionCount()) == 0)
    }

    @Test("authenticated daemon shutdown releases an active route exactly once")
    func activeShutdown() async throws {
        let subscription = RouteScreenStreamSubscription()
        let fixture = try Self.makeFixture(subscription: subscription)
        let host = try await Self.startHost(fixture: fixture)
        let socket = Self.socket(port: host.port, token: host.token, protocolVersion: DaemonWireProtocol.currentText)
        socket.resume()
        try await socket.send(.string(Self.openText(deviceID: fixture.device.deviceID.rawValue)))
        #expect(Self.messageType(try await socket.receive()) == "stream.opened")

        let response = try await Self.requestShutdown(host)
        #expect(response.statusCode == 202)
        await subscription.waitUntilCancelled()
        #expect(subscription.cancelCount == 1)
        _ = try? await host.task.value
        #expect(await fixture.application.lifecyclePhase() == .stopped)
        #expect((await fixture.adapter.activeSessionCount()) == 0)
    }

    @Test("real route sends another owner's tap as stream.touch")
    func touchFromAnotherOwner() async throws {
        let subscription = RouteScreenStreamSubscription()
        let fixture = try Self.makeFixture(subscription: subscription)
        let host = try await Self.startHost(fixture: fixture)
        defer { host.task.cancel() }
        let socket = Self.socket(port: host.port, token: host.token, protocolVersion: DaemonWireProtocol.currentText)
        socket.resume()
        try await socket.send(.string(Self.openText(deviceID: fixture.device.deviceID.rawValue)))
        #expect(Self.messageType(try await socket.receive()) == "stream.opened")

        _ = try await fixture.application.performInput(
            deviceID: fixture.device.deviceID,
            owner: SessionOwnerRequest(
                clientKind: .cli,
                clientInstanceID: "route-cli",
                operation: "input.tap",
                correlationID: "route-cli-tap"
            ),
            request: InputActionRequest(
                actionID: "00000000-0000-0000-0000-000000000001",
                action: .physical(.tap(point: NormalizedPoint(x: 0.5, y: 0.5)))
            )
        )
        var touchType: String?
        for _ in 0..<4 where touchType == nil {
            let message = try await socket.receive()
            if Self.messageType(message) == "stream.touch" { touchType = "stream.touch" }
        }
        #expect(touchType == "stream.touch")
        socket.cancel(with: .goingAway, reason: nil)
        await subscription.waitUntilCancelled()
        await Self.stop(host)
    }

    private struct Fixture: Sendable {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let application: DaemonApplication
        let subscription: RouteScreenStreamSubscription
    }

    @Test("a process signal drains open streams before the listener stops")
    func terminationSignalDrainsRuntimeFirst() async throws {
        let subscription = RouteScreenStreamSubscription()
        let fixture = try Self.makeFixture(subscription: subscription)
        let (requests, requester) = AsyncStream<DaemonTerminationRequest>.makeStream()
        let shutdownReported = Mutex(false)
        let host = try await Self.startHost(
            fixture: fixture,
            terminationRequests: requests,
            onShutdownRequested: { shutdownReported.withLock { $0 = true } }
        )
        defer { host.task.cancel() }
        let socket = Self.socket(port: host.port, token: host.token, protocolVersion: DaemonWireProtocol.currentText)
        socket.resume()
        try await socket.send(.string(Self.openText(deviceID: fixture.device.deviceID.rawValue)))
        #expect(Self.messageType(try await socket.receive()) == "stream.opened")

        requester.yield(DaemonTerminationRequest(signal: "SIGTERM"))

        // The open stream must not hold the daemon alive: the transport returns on its own.
        try await host.task.value
        #expect(shutdownReported.withLock { $0 })
        await subscription.waitUntilCancelled()
        socket.cancel(with: .goingAway, reason: nil)
    }

    private struct RunningHost: Sendable {
        let port: Int
        let token: DaemonBearerToken
        let task: Task<Void, any Error>
    }

    private static func makeFixture(
        subscription: RouteScreenStreamSubscription
    ) throws -> Fixture {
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
        let geometry = try Self.geometry()
        let screenshot = try PlatformScreenshot(
            png: Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82,
                       0, 0, 0, 200, 0, 0, 1, 144]),
            geometry: geometry,
            sha256: String(repeating: "a", count: 64)
        )
        let adapter = FakeSessionAdapter(
            devices: [device],
            outputFixture: .init(
                screen: geometry,
                screenshot: screenshot,
                perceptionByApplicationID: [:],
                screenStreamSubscription: subscription
            ),
            inputFixture: FakeInputFixture(
                result: PlatformActionResult(
                    resolution: InputResolution(
                        method: .explicitPoint,
                        point: try NormalizedPoint(x: 0.5, y: 0.5),
                        geometry: geometry
                    ),
                    resolutionNanoseconds: 10,
                    dispatchNanoseconds: 20
                )
            )
        )
        let clock = FakeRuntimeClock(now: 1_000)
        let service = try DaemonRuntimeService(
            daemonBootID: UUID().uuidString,
            adapters: [adapter],
            clock: clock,
            idGenerator: FakeIDGenerator()
        )
        return .init(
            device: device,
            adapter: adapter,
            application: DaemonApplication(
                runtimeService: service,
                screenStreamClock: clock
            ),
            subscription: subscription
        )
    }

    private static func startHost(
        fixture: Fixture,
        maximumWebSocketMessageBytes: Int = 1_048_576,
        terminationRequests: AsyncStream<DaemonTerminationRequest>? = nil,
        onShutdownRequested: @escaping @Sendable () async -> Void = {}
    ) async throws -> RunningHost {
        let token = DaemonBearerToken.generate()
        let (ports, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            try await DaemonHostTransport.run(
                application: fixture.application,
                token: token,
                port: 0,
                maximumWebSocketMessageBytes: maximumWebSocketMessageBytes,
                logger: TrailLogger(.daemon, "tests"),
                terminationRequests: terminationRequests,
                onListening: { port in
                    continuation.yield(port)
                    continuation.finish()
                },
                onShutdownRequested: onShutdownRequested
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
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/v0/screen-streams")!)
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
        let socket = socket(
            port: port,
            token: token,
            protocolVersion: protocolVersion,
            origin: origin
        )
        socket.resume()
        do {
            try await socket.send(.string(#"{"type":"stream.close","requestId":"rejected"}"#))
            _ = try await socket.receive()
            Issue.record("Expected the real WebSocket upgrade to be rejected")
        } catch {
            #expect(socket.closeCode != .normalClosure)
        }
        socket.cancel(with: .goingAway, reason: nil)
    }

    private static func requestShutdown(_ host: RunningHost) async throws -> HTTPURLResponse {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(host.port)/v0/daemon/shutdown")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(host.token.rawValue)", forHTTPHeaderField: "Authorization")
        request.setValue(DaemonWireProtocol.currentText, forHTTPHeaderField: "X-Trail-Protocol-Version")
        let (_, response) = try await URLSession.shared.data(for: request)
        return try #require(response as? HTTPURLResponse)
    }

    private static func openText(deviceID: String) -> String {
        #"{"type":"stream.open","requestId":"route-open","deviceId":"\#(deviceID)","clientKind":"test","clientInstanceId":"route-tests"}"#
    }

    private static func closeText() -> String {
        #"{"type":"stream.close","requestId":"route-close"}"#
    }

    private static func messageType(_ message: URLSessionWebSocketTask.Message) -> String? {
        guard case let .string(text) = message,
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["type"] as? String
    }

    private static func geometry() throws -> ScreenGeometry {
        try .init(
            viewportInScreenPoints: .init(x: 0, y: 0, width: 100, height: 200),
            pixelSize: .init(width: 200, height: 400),
            scale: 2,
            devicePhysicalOrientation: .portrait
        )
    }

    private static func chunk(
        kind: ScreenStreamChunkKind = .keyframe,
        sequence: UInt64,
        payload: Data
    ) throws -> EncodedScreenChunk {
        try .init(
            kind: kind,
            codec: .h264,
            format: .avcc,
            epoch: .init(rawValue: 1),
            sequence: sequence,
            capturedAtMonotonicNanoseconds: 1_000,
            geometry: geometry(),
            payload: payload
        )
    }
}

private final class RouteScreenStreamSubscription: PlatformScreenStreamSubscription, Sendable {
    private struct State {
        var events: [ScreenStreamEvent]
        var waiter: CheckedContinuation<Result<ScreenStreamEvent?, ScreenStreamTerminal>, Never>?
        var cancelled = false
        var cancelCount = 0
        var cancellationWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state: Mutex<State>

    init(events: [ScreenStreamEvent] = []) {
        state = Mutex(State(events: events))
    }

    var cancelCount: Int { state.withLock { $0.cancelCount } }

    func next() async throws(ScreenStreamTerminal) -> ScreenStreamEvent? {
        let result: Result<ScreenStreamEvent?, ScreenStreamTerminal> = await withCheckedContinuation {
            continuation in
            let immediate = state.withLock { state -> Result<ScreenStreamEvent?, ScreenStreamTerminal>? in
                if state.cancelled { return .success(nil) }
                if !state.events.isEmpty { return .success(state.events.removeFirst()) }
                precondition(state.waiter == nil)
                state.waiter = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
        return try result.get()
    }

    func requestKeyframe() {}

    func cancel() {
        let result = state.withLock { state -> (
            CheckedContinuation<Result<ScreenStreamEvent?, ScreenStreamTerminal>, Never>?,
            [CheckedContinuation<Void, Never>]
        ) in
            guard !state.cancelled else { return (nil, []) }
            state.cancelled = true
            state.cancelCount += 1
            let waiter = state.waiter
            state.waiter = nil
            let cancellationWaiters = state.cancellationWaiters
            state.cancellationWaiters.removeAll()
            return (waiter, cancellationWaiters)
        }
        result.0?.resume(returning: .success(nil))
        for waiter in result.1 { waiter.resume() }
    }

    func push(_ event: ScreenStreamEvent) {
        let waiter = state.withLock { state ->
            CheckedContinuation<Result<ScreenStreamEvent?, ScreenStreamTerminal>, Never>? in
            guard !state.cancelled else { return nil }
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.events.append(event)
            return nil
        }
        waiter?.resume(returning: .success(event))
    }

    func waitUntilCancelled() async {
        if state.withLock({ $0.cancelled }) { return }
        await withCheckedContinuation { continuation in
            let resumeImmediately = state.withLock { state -> Bool in
                guard !state.cancelled else { return true }
                state.cancellationWaiters.append(continuation)
                return false
            }
            if resumeImmediately { continuation.resume() }
        }
    }
}
#endif
