import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOTLS
import Security
import Synchronization
import Testing
import TrailTools
@testable import TrailDaemon

// Not serialized: every test owns its proxy (in-memory authority, ephemeral port), fixture and curl.
// Curl runs on a dispatch thread (`CurlRunner`), never blocking the cooperative pool the proxy's
// event sink needs.
@Suite("Network proxy producer", .timeLimit(.minutes(2)))
struct NetworkProxyServerTests {
    @Test("start, probe, and stop are idempotent")
    func idempotentLifecycle() async throws {
        let events = NetworkEventCollector()
        let proxy = try NetworkProxyServer { event in await events.append(event) }

        let first = try await proxy.start()
        let second = try await proxy.start()
        #expect(first == second)
        #expect(first.host == "127.0.0.1")
        #expect(first.port > 0)
        #expect(first.certificateAuthorityPEM.contains("BEGIN CERTIFICATE"))

        let running = await proxy.probe()
        #expect(running.running)
        #expect(running.port == first.port)

        await proxy.stop()
        await proxy.stop()
        #expect(!(await proxy.probe()).running)
    }

    @Test("offline condition closes a captured flow and readback is authoritative")
    func offlineCondition() async throws {
        let events = NetworkEventCollector()
        let proxy = try NetworkProxyServer { event in await events.append(event) }
        let endpoint = try await proxy.start()
        let offline = try NetworkCondition.preset(.offline)
        let applied = try await proxy.applyNetworkCondition(offline)
        #expect(applied.condition == offline)
        #expect(applied.generation == 1)
        #expect(try await proxy.currentNetworkCondition() == applied)
        #expect(try await proxy.reconcileNetworkCondition() == applied)

        do {
            _ = try await request(
                url: try #require(URL(string: "http://127.0.0.1:1/offline")),
                proxy: endpoint,
                body: Data()
            )
            Issue.record("Offline condition must close the flow")
        } catch is RawProxyRequestError {
            // curl reports the intentional connection close. The captured error below is the
            // authoritative product diagnostic.
        }

        let captured = await events.waitForKinds([.request, .error])
        #expect(captured.map(\.kind) == [.request, .error])
        #expect(captured.last?.failureStage == .proxy)
        #expect(captured.last?.failureKind == .proxy)
        #expect(captured.last?.errorCode == "NETWORK_OFFLINE")

        let cleared = try await proxy.clearNetworkCondition()
        #expect(cleared.condition == .unlimited)
        #expect(cleared.generation == 2)
        await proxy.stop()
    }

    @Test("HTTP absolute forwarding emits request, response, and honest timing")
    func forwardsHTTP() async throws {
        let fixture = try await LocalHTTPFixture.start(useTLS: false)
        let events = NetworkEventCollector()
        let artifactRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-network-proxy-artifacts-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: artifactRoot) }
        let artifactRegistry = NetworkTrafficArtifactRegistry(directory: artifactRoot)
        let artifactStore = try await artifactRegistry.openTraffic("traffic-proxy-http")
        let proxy = try NetworkProxyServer(
            artifactStore: artifactStore,
            eventSink: { event in await events.append(event) }
        )
        let endpoint = try await proxy.start()

        do {
            let response = try await request(
                url: try #require(URL(string: "http://127.0.0.1:\(fixture.port)/plain?q=1")),
                proxy: endpoint,
                body: Data("trail-body".utf8)
            )
            #expect(response.status == 200)
            #expect(String(decoding: response.data, as: UTF8.self) == "POST /plain?q=1 10")

            let captured = await events.waitForKinds([.request, .response, .timing])
            #expect(captured.map(\.kind).contains(.request))
            #expect(captured.map(\.kind).contains(.response))
            #expect(captured.map(\.kind).contains(.timing))
            let requestEvent = try #require(captured.first(where: { $0.kind == .request }))
            #expect(requestEvent.body?.byteCount == 10)
            let bodyReference = try #require(requestEvent.body?.reference)
            #expect(try await artifactStore.readBody(bodyReference) == Data("trail-body".utf8))
            let backfill = try await artifactStore.backfill(limit: 10)
            #expect(backfill.map(\.kind) == [.request, .response, .timing])
            #expect(backfill.first?.body?.reference == bodyReference)
        } catch {
            await proxy.stop()
            await fixture.stop()
            throw error
        }
        await proxy.stop()
        await fixture.stop()
    }

    @Test("upload, RTT, and download waits use the injected scheduler")
    func conditionPacingPipeline() async throws {
        let fixture = try await LocalHTTPFixture.start(useTLS: false)
        let waits = NetworkConditionWaitRecorder()
        let events = NetworkEventCollector()
        let scheduler = NetworkConditionWaitScheduler { nanoseconds, eventLoop in
            waits.append(nanoseconds)
            return NetworkConditionWait(
                future: eventLoop.makeSucceededVoidFuture(),
                cancellation: {}
            )
        }
        let proxy = try NetworkProxyServer(
            conditionWaitScheduler: scheduler,
            eventSink: { event in await events.append(event) }
        )
        let endpoint = try await proxy.start()
        let condition = try NetworkCondition(
            profile: .custom,
            downKbps: 8,
            upKbps: 8,
            latencyMilliseconds: 25
        )
        _ = try await proxy.applyNetworkCondition(condition)

        do {
            let response = try await request(
                url: try #require(URL(string: "http://127.0.0.1:\(fixture.port)/paced")),
                proxy: endpoint,
                body: Data("0123456789".utf8)
            )
            #expect(response.status == 200)
            let recorded = waits.values
            #expect(recorded.contains(25_000_000))
            #expect(recorded.count >= 3)
            #expect(recorded.allSatisfy { $0 > 0 })
            let captured = await events.waitForKinds([.timing])
            let timing = try #require(captured.first(where: { $0.kind == .timing })?.timing)
            #expect(Set(timing.phases.map(\.kind)) == [.upload, .wait, .download])
            #expect(timing.phases.first(where: { $0.kind == .wait })?.durationMilliseconds == 25)
        } catch {
            await proxy.stop()
            await fixture.stop()
            throw error
        }
        await proxy.stop()
        await fixture.stop()
    }

    @Test("HTTPS CONNECT is intercepted with a cached leaf and forwards decrypted HTTP")
    func interceptsHTTPS() async throws {
        let fixture = try await LocalHTTPFixture.start(useTLS: true)
        let events = NetworkEventCollector()
        var upstreamTLS = TLSConfiguration.makeClientConfiguration()
        upstreamTLS.certificateVerification = .none
        // Keep TLS shutdown teardown bounded against local test fixtures (e.g. `/hold` never replies).
        upstreamTLS.shutdownTimeout = .milliseconds(50)
        let proxy = try NetworkProxyServer(
            upstreamTLSConfiguration: upstreamTLS,
            eventSink: { event in await events.append(event) }
        )
        let endpoint = try await proxy.start()

        do {
            let response = try await request(
                url: try #require(URL(string: "https://127.0.0.1:\(fixture.port)/secure")),
                proxy: endpoint,
                body: Data()
            )
            #expect(response.status == 200)
            #expect(String(decoding: response.data, as: UTF8.self) == "GET /secure 0")
            let captured = await events.waitForKinds([.request, .response, .timing])
            #expect(captured.first(where: { $0.kind == .request })?.url?.hasPrefix("https://") == true)
            #expect(captured.first(where: { $0.kind == .response })?.status == 200)
        } catch {
            await proxy.stop()
            await fixture.stop()
            throw error
        }
        await proxy.stop()
        await fixture.stop()
    }

    @Test("Large HTTPS responses always reach the app whole")
    func largeHTTPSResponsesArriveWhole() async throws {
        let fixture = try await LocalHTTPFixture.start(useTLS: true)
        var upstreamTLS = TLSConfiguration.makeClientConfiguration()
        upstreamTLS.certificateVerification = .none
        // Keep TLS shutdown teardown bounded against local test fixtures (e.g. `/hold` never replies).
        upstreamTLS.shutdownTimeout = .milliseconds(50)
        let proxy = try NetworkProxyServer(
            upstreamTLSConfiguration: upstreamTLS,
            eventSink: { _ in }
        )
        let endpoint = try await proxy.start()
        let size = 1_539_956
        do {
            let url = try #require(URL(string: "https://127.0.0.1:\(fixture.port)/large/\(size)"))
            try await wholeResponses(count: 20, url: url, proxy: endpoint, size: size)
        } catch {
            await proxy.stop()
            await fixture.stop()
            throw error
        }
        await proxy.stop()
        await fixture.stop()
    }

    @Test("Paced large HTTPS responses always reach the app whole")
    func pacedHTTPSResponsesArriveWhole() async throws {
        let fixture = try await LocalHTTPFixture.start(useTLS: true)
        var upstreamTLS = TLSConfiguration.makeClientConfiguration()
        upstreamTLS.certificateVerification = .none
        // Keep TLS shutdown teardown bounded against local test fixtures (e.g. `/hold` never replies).
        upstreamTLS.shutdownTimeout = .milliseconds(50)
        let proxy = try NetworkProxyServer(
            upstreamTLSConfiguration: upstreamTLS,
            eventSink: { _ in }
        )
        let endpoint = try await proxy.start()
        let size = 1_539_956
        do {
            let url = try #require(URL(string: "https://127.0.0.1:\(fixture.port)/paced/\(size)"))
            try await wholeResponses(count: 40, url: url, proxy: endpoint, size: size)
        } catch {
            await proxy.stop()
            await fixture.stop()
            throw error
        }
        await proxy.stop()
        await fixture.stop()
    }

    @Test("A body paced by a network condition reaches the app whole, the end after it")
    func pacedBodyKeepsItsEnd() async throws {
        let fixture = try await LocalHTTPFixture.start(useTLS: true)
        var upstreamTLS = TLSConfiguration.makeClientConfiguration()
        upstreamTLS.certificateVerification = .none
        // Keep TLS shutdown teardown bounded against local test fixtures (e.g. `/hold` never replies).
        upstreamTLS.shutdownTimeout = .milliseconds(50)
        let proxy = try NetworkProxyServer(
            upstreamTLSConfiguration: upstreamTLS,
            eventSink: { _ in }
        )
        let endpoint = try await proxy.start()
        _ = try await proxy.applyNetworkCondition(
            try NetworkCondition(profile: .custom, downKbps: 8_000, upKbps: 8_000, latencyMilliseconds: 20)
        )
        let size = 300_000
        do {
            let response = try await request(
                url: try #require(URL(string: "https://127.0.0.1:\(fixture.port)/large/\(size)")),
                proxy: endpoint,
                body: Data()
            )
            #expect(response.status == 200)
            #expect(response.data.count == size)
        } catch {
            await proxy.stop()
            await fixture.stop()
            throw error
        }
        await proxy.stop()
        await fixture.stop()
    }

    @Test("An app hanging up before the response arrives cancels the request")
    func appHangUpCancels() async throws {
        let fixture = try await LocalHTTPFixture.start(useTLS: true)
        let events = NetworkEventCollector()
        var upstreamTLS = TLSConfiguration.makeClientConfiguration()
        upstreamTLS.certificateVerification = .none
        // Keep TLS shutdown teardown bounded against local test fixtures (e.g. `/hold` never replies).
        upstreamTLS.shutdownTimeout = .milliseconds(50)
        let proxy = try NetworkProxyServer(
            upstreamTLSConfiguration: upstreamTLS,
            eventSink: { event in await events.append(event) }
        )
        let endpoint = try await proxy.start()
        // The app gives up on a response the origin never sends: its connection closes with a
        // plain FIN (no close_notify), once the proxy has the request.
        try await AbruptTLSClient.getThenHangUp(proxy: endpoint, originPort: fixture.port, path: "/hold") {
            _ = await events.waitUntil { $0.contains { $0.kind == .request && $0.method == "GET" } }
        }
        let captured = await events.waitForKinds([.request, .error])
        let failure = captured.first { $0.kind == .error }
        #expect(failure?.failureKind == .cancelled)
        // Close the held origin connection first so the proxy's upstream finishes TLS shutdown
        // before the proxy tears down its event loop.
        await fixture.stop()
        await proxy.stop()
    }

    @Test("An app resetting its connection after a complete HTTPS response is not a flow failure")
    func clientResetAfterResponseIsNotFailure() async throws {
        let fixture = try await LocalHTTPFixture.start(useTLS: true)
        let events = NetworkEventCollector()
        var upstreamTLS = TLSConfiguration.makeClientConfiguration()
        upstreamTLS.certificateVerification = .none
        // Keep TLS shutdown teardown bounded against local test fixtures (e.g. `/hold` never replies).
        upstreamTLS.shutdownTimeout = .milliseconds(50)
        let proxy = try NetworkProxyServer(
            upstreamTLSConfiguration: upstreamTLS,
            eventSink: { event in await events.append(event) }
        )
        let endpoint = try await proxy.start()

        do {
            // Many iOS clients drop the socket once the response is read, never answering the
            // proxy's close_notify: the proxy sees an unclean TLS shutdown on a finished flow.
            let body = try await AbruptTLSClient.get(
                proxy: endpoint,
                originPort: fixture.port,
                path: "/reset"
            )
            #expect(body.hasSuffix("GET /reset 0"))
            _ = await events.waitForKinds([.request, .response, .timing])
            // Without the fix the reset and the unclean TLS shutdown arrive as two `error` events
            // as soon as the proxy sees the client's reset, which is behind us. The marker: a whole
            // request through the same proxy after the reset (a round trip, so the proxy handled
            // the reset first); its completion is the point where those errors would already be in.
            _ = try await request(
                url: try #require(URL(string: "https://127.0.0.1:\(fixture.port)/marker")),
                proxy: endpoint,
                body: Data()
            )
            let afterClose = await events.waitForCount(.timing, atLeast: 2)
            let kinds = afterClose.map(\.kind)
            #expect(kinds.contains(.response))
            #expect(!kinds.contains(.error))
        } catch {
            await proxy.stop()
            await fixture.stop()
            throw error
        }
        await proxy.stop()
        await fixture.stop()
    }

    @Test("An app refusing the interception certificate shows as its CONNECT with a TLS failure")
    func refusedTunnelShowsHost() async throws {
        let fixture = try await LocalHTTPFixture.start(useTLS: true)
        let events = NetworkEventCollector()
        let proxy = try NetworkProxyServer(eventSink: { event in await events.append(event) })
        let endpoint = try await proxy.start()
        // curl without --insecure rejects the proxy's leaf: a client pinning its certificates.
        _ = try await CurlRunner.run([
            "--silent", "--max-time", "5", "--noproxy", "",
            "--proxy", "http://\(endpoint.host):\(endpoint.port)",
            "https://127.0.0.1:\(fixture.port)/pinned",
        ])
        let captured = await events.waitForKinds([.request, .error])
        let request = captured.first { $0.kind == .request }
        let failure = captured.first { $0.kind == .error }
        #expect(request?.method == "CONNECT")
        #expect(request?.url == "https://127.0.0.1:\(fixture.port)")
        #expect(failure?.flowID == request?.flowID)
        #expect(failure?.failureKind == .tls)
        await proxy.stop()
        await fixture.stop()
    }

    @Test("An app closing in the middle of the TLS handshake shows as a cancelled CONNECT")
    func abandonedHandshakeIsCancelled() async throws {
        let fixture = try await LocalHTTPFixture.start(useTLS: true)
        let events = NetworkEventCollector()
        let proxy = try NetworkProxyServer(eventSink: { event in await events.append(event) })
        let endpoint = try await proxy.start()
        try await AbruptTLSClient.openAndDrop(proxy: endpoint, originPort: fixture.port, duringHandshake: true)
        let captured = await events.waitForKinds([.request, .error])
        #expect(captured.first { $0.kind == .request }?.method == "CONNECT")
        #expect(captured.first { $0.kind == .error }?.failureKind == .cancelled)
        await proxy.stop()
        await fixture.stop()
    }

    @Test("A tunnel the app opens and drops without a request emits nothing")
    func idleTunnelIsNotARequest() async throws {
        let fixture = try await LocalHTTPFixture.start(useTLS: true)
        let events = NetworkEventCollector()
        var upstreamTLS = TLSConfiguration.makeClientConfiguration()
        upstreamTLS.certificateVerification = .none
        // Keep TLS shutdown teardown bounded against local test fixtures (e.g. `/hold` never replies).
        upstreamTLS.shutdownTimeout = .milliseconds(50)
        let proxy = try NetworkProxyServer(
            upstreamTLSConfiguration: upstreamTLS,
            eventSink: { event in await events.append(event) }
        )
        let endpoint = try await proxy.start()
        try await AbruptTLSClient.openAndDrop(proxy: endpoint, originPort: fixture.port)
        // The marker: a whole request through the same proxy after the drop (see the reset test).
        // Nothing but its own flow may have been emitted by the time it completes.
        _ = try await request(
            url: try #require(URL(string: "https://127.0.0.1:\(fixture.port)/marker")),
            proxy: endpoint,
            body: Data()
        )
        let captured = await events.waitForCount(.timing, atLeast: 1)
        #expect(Set(captured.map(\.flowID)).count == 1)
        #expect(!captured.map(\.kind).contains(.error))
        await proxy.stop()
        await fixture.stop()
    }

    @Test("HTTP 101 removes both HTTP pipelines and relays early WebSocket bytes")
    func forwardsWebSocketUpgrade() async throws {
        let fixture = try await LocalRawUpgradeFixture.start()
        let proxy = try NetworkProxyServer { _ in }
        let endpoint = try await proxy.start()

        do {
            let response = try await RawUpgradeProbe.run(
                proxy: endpoint,
                upstreamPort: fixture.port
            )
            #expect(response.contains("101 Switching Protocols"))
            #expect(response.contains("server-ready"))
            #expect(response.contains("client-after-upgrade"))
        } catch {
            await proxy.stop()
            await fixture.stop()
            throw error
        }
        await proxy.stop()
        await fixture.stop()
    }

    @Test("body observation keeps a 10 MB prefix without truncating forwarded accounting")
    func boundedBodyCapture() throws {
        let limit = NetworkProxyServer.maximumCapturedBodyBytes
        var traffic = NetworkBodyCapture()
        var buffer = ByteBufferAllocator().buffer(capacity: limit + 257)
        buffer.writeRepeatingByte(0x41, count: limit + 257)

        traffic.observe(buffer)
        let summary = try #require(try traffic.summary(contentType: "application/octet-stream"))
        #expect(summary.byteCount == limit + 257)
        #expect(summary.capturedByteCount == limit)
        #expect(summary.truncated)
        #expect(traffic.prefix.count == limit)
        #expect(buffer.readableBytes == limit + 257)
    }

    @Test("body metadata is normalized and falls back to the request URL filename")
    func bodyMetadata() throws {
        var traffic = NetworkBodyCapture()
        var buffer = ByteBufferAllocator().buffer(capacity: 1)
        buffer.writeInteger(UInt8(0x41))
        traffic.observe(buffer)

        let fromURL = try #require(traffic.capturedBody(
            contentType: "Application/JSON; Charset=\"UTF-8\"",
            contentEncoding: " gzip ",
            url: "https://example.test/assets/report%20final.json"
        ))
        #expect(fromURL.mediaType == "application/json")
        #expect(fromURL.charset == "utf-8")
        #expect(fromURL.contentEncoding == "gzip")
        #expect(fromURL.filename == "report final.json")

        let fromDisposition = try #require(traffic.capturedBody(
            contentType: "text/plain",
            contentDisposition: "attachment; filename*=UTF-8''preferred%20name.txt",
            url: "https://example.test/fallback.txt"
        ))
        #expect(fromDisposition.filename == "preferred name.txt")

        let hostile = try #require(traffic.capturedBody(
            contentType: String(repeating: "x", count: 1_025),
            contentEncoding: "gzip\nforged",
            contentDisposition: "attachment; filename=bad\nname.txt"
        ))
        #expect(hostile.contentType == nil)
        #expect(hostile.contentEncoding == nil)
        #expect(hostile.filename == nil)
    }

    private func request(
        url: URL,
        proxy: NetworkProxyServerEndpoint,
        body: Data
    ) async throws -> (data: Data, status: Int) {
        var arguments = [
            "--silent",
            "--show-error",
            "--max-time", "5",
            "--noproxy", "",
            "--proxy", "http://\(proxy.host):\(proxy.port)",
            "--insecure",
            "--header", "content-type: application/octet-stream",
            "--write-out", "\ntrail-status:%{http_code}",
        ]
        if body.isEmpty {
            arguments.append(contentsOf: ["--request", "GET"])
        } else {
            arguments.append(contentsOf: ["--request", "POST", "--data-binary", "@-"])
        }
        arguments.append(url.absoluteString)
        let result = try await CurlRunner.run(arguments, input: body.isEmpty ? nil : body)
        guard result.status == 0 else {
            throw RawProxyRequestError.curl(
                status: result.status,
                message: String(decoding: result.errors, as: UTF8.self)
            )
        }
        let marker = Data("\ntrail-status:".utf8)
        guard let range = result.output.range(of: marker, options: .backwards),
              let status = Int(String(decoding: result.output[range.upperBound...], as: UTF8.self))
        else {
            throw RawProxyRequestError.missingStatus
        }
        return (Data(result.output[..<range.lowerBound]), status)
    }

    /// `count` GETs of a `size`-byte body, in flight together (the same race, hit harder, and the
    /// whole set costs the slowest request instead of their sum).
    private func wholeResponses(
        count: Int,
        url: URL,
        proxy: NetworkProxyServerEndpoint,
        size: Int
    ) async throws {
        try await withThrowingTaskGroup(of: (status: Int, count: Int).self) { group in
            for _ in 0 ..< count {
                group.addTask {
                    let response = try await self.request(url: url, proxy: proxy, body: Data())
                    return (response.status, response.data.count)
                }
            }
            for try await response in group {
                #expect(response.status == 200)
                #expect(response.count == size)
            }
        }
    }
}

/// curl on a dispatch thread: the test's task suspends instead of blocking a cooperative thread
/// (the proxy's event sink needs those to make progress), and a body larger than the pipe buffer
/// is written while the output drains.
private enum CurlRunner {
    struct Result {
        let output: Data
        let errors: Data
        let status: Int32
    }

    static func run(_ arguments: [String], input: Data? = nil) async throws -> Result {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                do {
                    continuation.resume(returning: try runBlocking(arguments, input: input))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func runBlocking(_ arguments: [String], input: Data?) throws -> Result {
        let output = Pipe()
        let errors = Pipe()
        let stdin = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = errors
        if input != nil { process.standardInput = stdin }
        try process.run()
        if let input {
            try stdin.fileHandleForWriting.write(contentsOf: input)
            try stdin.fileHandleForWriting.close()
        }
        // Drain before waiting: a body larger than the pipe buffer blocks curl until it is read.
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        let errorData = try errors.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return Result(output: data, errors: errorData, status: process.terminationStatus)
    }
}

private actor NetworkEventCollector {
    private var values: [NetworkEvent] = []
    private var waiters: [(
        isSatisfied: @Sendable ([NetworkEvent]) -> Bool,
        continuation: CheckedContinuation<[NetworkEvent], Never>
    )] = []

    func append(_ event: NetworkEvent) {
        values.append(event)
        var pending: [(
            isSatisfied: @Sendable ([NetworkEvent]) -> Bool,
            continuation: CheckedContinuation<[NetworkEvent], Never>
        )] = []
        for waiter in waiters {
            if waiter.isSatisfied(values) {
                waiter.continuation.resume(returning: values)
            } else {
                pending.append(waiter)
            }
        }
        waiters = pending
    }

    func snapshot() -> [NetworkEvent] { values }

    /// Every event so far, once `isSatisfied` holds for them (the suite's time limit is the net).
    func waitUntil(_ isSatisfied: @escaping @Sendable ([NetworkEvent]) -> Bool) async -> [NetworkEvent] {
        if isSatisfied(values) { return values }
        return await withCheckedContinuation { waiters.append((isSatisfied, $0)) }
    }

    func waitForKinds(_ kinds: Set<NetworkEventKind>) async -> [NetworkEvent] {
        await waitUntil { kinds.isSubset(of: Set($0.map(\.kind))) }
    }

    func waitForCount(_ kind: NetworkEventKind, atLeast count: Int) async -> [NetworkEvent] {
        await waitUntil { $0.filter { $0.kind == kind }.count >= count }
    }
}

private final class NetworkConditionWaitRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UInt64] = []

    var values: [UInt64] {
        lock.withLock { storage }
    }

    func append(_ value: UInt64) {
        lock.withLock { storage.append(value) }
    }
}

private enum RawProxyRequestError: Error {
    case curl(status: Int32, message: String)
    case missingStatus
}

private final class FixtureChannelSet: Sendable {
    private let channels = Mutex<[ObjectIdentifier: Channel]>([:])

    func insert(_ channel: Channel) {
        let id = ObjectIdentifier(channel)
        channels.withLock { $0[id] = channel }
        channel.closeFuture.whenComplete { _ in
            _ = self.channels.withLock { $0.removeValue(forKey: id) }
        }
    }

    func removeAll() -> [Channel] {
        channels.withLock { map in
            defer { map.removeAll() }
            return Array(map.values)
        }
    }
}

private actor LocalHTTPFixture {
    let port: Int
    private let group: MultiThreadedEventLoopGroup
    private let listener: Channel
    private let children: FixtureChannelSet

    private init(port: Int, group: MultiThreadedEventLoopGroup, listener: Channel, children: FixtureChannelSet) {
        self.port = port
        self.group = group
        self.listener = listener
        self.children = children
    }

    static func start(useTLS: Bool) async throws -> LocalHTTPFixture {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let tlsContext: NIOSSLContext?
        if useTLS {
            let authority = try NetworkProxyCertificateAuthority()
            let identity = try authority.identity(for: "127.0.0.1")
            var configuration = TLSConfiguration.makeServerConfiguration(
                certificateChain: [.certificate(identity.certificate)],
                privateKey: .privateKey(identity.privateKey)
            )
            configuration.applicationProtocols = ["http/1.1"]
            configuration.shutdownTimeout = .milliseconds(50)
            tlsContext = try NIOSSLContext(configuration: configuration)
        } else {
            tlsContext = nil
        }

        let children = FixtureChannelSet()
        do {
            let listener = try await ServerBootstrap(group: group)
                .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { channel in
                    children.insert(channel)
                    let tlsFuture: EventLoopFuture<Void>
                    if let tlsContext {
                        tlsFuture = channel.pipeline.addHandler(NIOSSLServerHandler(context: tlsContext))
                    } else {
                        tlsFuture = channel.eventLoop.makeSucceededFuture(())
                    }
                    return tlsFuture.flatMap {
                        channel.pipeline.configureHTTPServerPipeline()
                    }.flatMap {
                        channel.pipeline.addHandler(LocalHTTPFixtureHandler())
                    }
                }
                .bind(host: "127.0.0.1", port: 0)
                .get()
            guard let port = listener.localAddress?.port else {
                try await listener.close()
                try await group.shutdownGracefully()
                throw NetworkProxyServerError.missingBoundPort
            }
            return LocalHTTPFixture(port: port, group: group, listener: listener, children: children)
        } catch {
            try await group.shutdownGracefully()
            throw error
        }
    }

    func stop() async {
        do {
            try await listener.close()
        } catch {
            Issue.record("Local fixture listener close failed: \(error)")
        }
        for channel in children.removeAll() where channel.isActive {
            try? await channel.close()
        }
        do {
            try await group.shutdownGracefully()
        } catch {
            Issue.record("Local fixture shutdown failed: \(error)")
        }
    }
}

private final class LocalHTTPFixtureHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private var head: HTTPRequestHead?
    private var byteCount = 0

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed = event {
            context.close(promise: nil)
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            self.head = head
        case .body(let body):
            byteCount += body.readableBytes
        case .end:
            guard let head else {
                context.close(promise: nil)
                return
            }
            if head.uri.hasPrefix("/large/"), let size = Int(head.uri.dropFirst("/large/".count)) {
                writeLarge(size: size, context: context)
                return
            }
            if head.uri == "/hold" { return }
            if head.uri.hasPrefix("/paced/"), let size = Int(head.uri.dropFirst("/paced/".count)) {
                writePaced(size: size, context: context)
                return
            }
            let payload = "\(head.method.rawValue) \(head.uri) \(byteCount)"
            var responseHead = HTTPResponseHead(version: .http1_1, status: .ok)
            responseHead.headers.add(name: "content-length", value: "\(payload.utf8.count)")
            responseHead.headers.add(name: "content-type", value: "text/plain")
            context.write(wrapOutboundOut(.head(responseHead)), promise: nil)
            var buffer = context.channel.allocator.buffer(capacity: payload.utf8.count)
            buffer.writeString(payload)
            context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
                context.close(promise: nil)
            }
        }
    }
}

extension LocalHTTPFixtureHandler {
    /// A body of `size` bytes in 16 KiB writes, like a CDN image, then the server closes.
    fileprivate func writeLarge(size: Int, context: ChannelHandlerContext) {
        var responseHead = HTTPResponseHead(version: .http1_1, status: .ok)
        responseHead.headers.add(name: "content-length", value: "\(size)")
        responseHead.headers.add(name: "content-type", value: "image/png")
        context.write(wrapOutboundOut(.head(responseHead)), promise: nil)
        var remaining = size
        while remaining > 0 {
            let count = min(remaining, 16_384)
            var buffer = context.channel.allocator.buffer(capacity: count)
            buffer.writeRepeatingByte(0x5A, count: count)
            context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            remaining -= count
        }
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
            context.close(promise: nil)
        }
    }
}

extension LocalHTTPFixtureHandler {
    /// A body that arrives the way a remote server's does: uneven pieces, a little apart.
    fileprivate func writePaced(size: Int, context: ChannelHandlerContext) {
        var responseHead = HTTPResponseHead(version: .http1_1, status: .ok)
        responseHead.headers.add(name: "content-length", value: "\(size)")
        responseHead.headers.add(name: "content-type", value: "image/png")
        context.writeAndFlush(wrapOutboundOut(.head(responseHead)), promise: nil)
        var generator = SystemRandomNumberGenerator()
        func next(remaining: Int) {
            guard remaining > 0 else {
                context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
                    context.close(promise: nil)
                }
                return
            }
            let count = min(remaining, Int.random(in: 1 ... 40_000, using: &generator))
            var buffer = context.channel.allocator.buffer(capacity: count)
            buffer.writeRepeatingByte(0x5A, count: count)
            context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            let pause = Int64.random(in: 0 ... 300, using: &generator)
            context.eventLoop.scheduleTask(in: .microseconds(pause)) { next(remaining: remaining - count) }
        }
        next(remaining: size)
    }
}

private enum RawUpgradeTestError: Error {
    case connectionClosed
    case messageTooLarge
    case timedOut
}

private actor LocalRawUpgradeFixture {
    let port: Int
    private let group: MultiThreadedEventLoopGroup
    private let listener: Channel

    private init(port: Int, group: MultiThreadedEventLoopGroup, listener: Channel) {
        self.port = port
        self.group = group
        self.listener = listener
    }

    static func start() async throws -> LocalRawUpgradeFixture {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let listener = try await ServerBootstrap(group: group)
                .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(ChannelOptions.autoRead, value: false)
                .childChannelInitializer { channel in
                    channel.pipeline.addHandler(LocalRawUpgradeFixtureHandler())
                }
                .bind(host: "127.0.0.1", port: 0)
                .get()
            guard let port = listener.localAddress?.port else {
                try await listener.close()
                try await group.shutdownGracefully()
                throw NetworkProxyServerError.missingBoundPort
            }
            return LocalRawUpgradeFixture(port: port, group: group, listener: listener)
        } catch {
            try await group.shutdownGracefully()
            throw error
        }
    }

    func stop() async {
        do {
            try await listener.close()
        } catch {
            Issue.record("Raw upgrade fixture listener close failed: \(error)")
        }
        do {
            try await group.shutdownGracefully()
        } catch {
            Issue.record("Raw upgrade fixture shutdown failed: \(error)")
        }
    }
}

private final class LocalRawUpgradeFixtureHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private static let maximumHandshakeBytes = 64 * 1_024
    private var handshake = Data()
    private var upgraded = false

    func handlerAdded(context: ChannelHandlerContext) {
        if context.channel.isActive { context.read() }
    }

    func channelActive(context: ChannelHandlerContext) {
        context.read()
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        if upgraded {
            context.writeAndFlush(wrapOutboundOut(buffer)).whenComplete { result in
                switch result {
                case .success:
                    context.read()
                case .failure:
                    context.close(promise: nil)
                }
            }
            return
        }

        if let bytes = buffer.getBytes(at: buffer.readerIndex, length: buffer.readableBytes) {
            handshake.append(contentsOf: bytes)
        }
        guard handshake.count <= Self.maximumHandshakeBytes else {
            context.fireErrorCaught(RawUpgradeTestError.messageTooLarge)
            context.close(promise: nil)
            return
        }
        guard handshake.range(of: Data("\r\n\r\n".utf8)) != nil else {
            context.read()
            return
        }
        let request = String(decoding: handshake, as: UTF8.self).lowercased()
        guard request.hasPrefix("get /socket http/1.1\r\n"),
              request.contains("\r\nconnection: upgrade\r\n"),
              request.contains("\r\nupgrade: websocket\r\n")
        else {
            context.close(promise: nil)
            return
        }

        upgraded = true
        var response = context.channel.allocator.buffer(capacity: 192)
        response.writeString(
            "HTTP/1.1 101 Switching Protocols\r\n"
                + "Connection: Upgrade\r\n"
                + "Upgrade: websocket\r\n"
                + "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n"
                + "server-ready"
        )
        context.writeAndFlush(wrapOutboundOut(response)).whenComplete { result in
            switch result {
            case .success:
                context.read()
            case .failure:
                context.close(promise: nil)
            }
        }
    }
}

private enum RawUpgradeProbe {
    static func run(
        proxy: NetworkProxyServerEndpoint,
        upstreamPort: Int
    ) async throws -> String {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let completion = group.next().makePromise(of: String.self)
        let timeout = completion.futureResult.eventLoop.scheduleTask(in: .seconds(5)) {
            completion.fail(RawUpgradeTestError.timedOut)
        }
        completion.futureResult.whenComplete { _ in timeout.cancel() }
        var connectedChannel: Channel?
        do {
            let channel = try await ClientBootstrap(group: group)
                .channelOption(ChannelOptions.autoRead, value: false)
                .channelInitializer { channel in
                    channel.pipeline.addHandler(
                        RawUpgradeProbeHandler(
                            upstreamPort: upstreamPort,
                            completion: completion
                        )
                    )
                }
                .connect(host: proxy.host, port: proxy.port)
                .get()
            connectedChannel = channel
            let response = try await completion.futureResult.get()
            try await channel.close()
            try await group.shutdownGracefully()
            return response
        } catch {
            if let connectedChannel { try? await connectedChannel.close() }
            try? await group.shutdownGracefully()
            throw error
        }
    }
}

private final class RawUpgradeProbeHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private static let maximumResponseBytes = 64 * 1_024
    private let upstreamPort: Int
    private let completion: EventLoopPromise<String>
    private var response = Data()
    private var completed = false
    private var sentClientPayload = false

    init(upstreamPort: Int, completion: EventLoopPromise<String>) {
        self.upstreamPort = upstreamPort
        self.completion = completion
    }

    func channelActive(context: ChannelHandlerContext) {
        var request = context.channel.allocator.buffer(capacity: 256)
        request.writeString(
            "GET http://127.0.0.1:\(upstreamPort)/socket HTTP/1.1\r\n"
                + "Host: 127.0.0.1:\(upstreamPort)\r\n"
                + "Connection: Upgrade\r\n"
                + "Upgrade: websocket\r\n"
                + "Sec-WebSocket-Version: 13\r\n"
                + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
        )
        context.writeAndFlush(wrapOutboundOut(request)).whenComplete { result in
            switch result {
            case .success:
                context.read()
            case .failure(let error):
                self.fail(error, context: context)
            }
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        if let bytes = buffer.getBytes(at: buffer.readerIndex, length: buffer.readableBytes) {
            response.append(contentsOf: bytes)
        }
        guard response.count <= Self.maximumResponseBytes else {
            fail(RawUpgradeTestError.messageTooLarge, context: context)
            return
        }
        let value = String(decoding: response, as: UTF8.self)
        if value.contains("client-after-upgrade") {
            completed = true
            completion.succeed(value)
        } else if value.contains("101 Switching Protocols"),
                  value.contains("server-ready"),
                  !sentClientPayload
        {
            sentClientPayload = true
            var payload = context.channel.allocator.buffer(capacity: 20)
            payload.writeString("client-after-upgrade")
            context.writeAndFlush(wrapOutboundOut(payload)).whenComplete { result in
                switch result {
                case .success:
                    context.read()
                case .failure(let error):
                    self.fail(error, context: context)
                }
            }
        } else {
            context.read()
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !completed {
            completed = true
            completion.fail(RawUpgradeTestError.connectionClosed)
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        fail(error, context: context)
    }

    private func fail(_ error: any Error, context: ChannelHandlerContext) {
        if !completed {
            completed = true
            completion.fail(error)
        }
        context.close(promise: nil)
    }
}

/// CONNECT through the proxy, TLS to the origin, one GET, then a reset with no close_notify.
private enum AbruptTLSClient {
    static func get(proxy: NetworkProxyServerEndpoint, originPort: Int, path: String) async throws -> String {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let body = try await run(group: group, proxy: proxy, originPort: originPort, path: path)
            try await group.shutdownGracefully()
            return body
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    /// CONNECT, TLS to the origin, one GET the origin never answers; `whenRequestSeen` returns once
    /// the proxy has the request, and the connection then closes with a plain FIN: no close_notify,
    /// no reset (the way an app gives up on a slow response).
    static func getThenHangUp(
        proxy: NetworkProxyServerEndpoint,
        originPort: Int,
        path: String,
        whenRequestSeen: () async -> Void
    ) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let socketGuard = AbruptSocketGuard()
            let collector = AbruptTLSCollector()
            let channel = try await ClientBootstrap(group: group)
                .channelInitializer { $0.pipeline.addHandlers([socketGuard, collector]) }
                .connect(host: proxy.host, port: proxy.port)
                .get()
            var connect = channel.allocator.buffer(capacity: 128)
            connect.writeString("CONNECT 127.0.0.1:\(originPort) HTTP/1.1\r\nHost: 127.0.0.1:\(originPort)\r\n\r\n")
            try await channel.writeAndFlush(connect)
            try await collector.waitFor("\r\n\r\n")
            var tls = TLSConfiguration.makeClientConfiguration()
            tls.certificateVerification = .none
            let handler = try NIOSSLClientHandler(context: NIOSSLContext(configuration: tls), serverHostname: nil)
            try await channel.pipeline.addHandler(handler, position: .after(socketGuard)).get()
            var get = channel.allocator.buffer(capacity: 128)
            get.writeString("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(originPort)\r\n\r\n")
            try await channel.writeAndFlush(get)
            await whenRequestSeen()
            socketGuard.hangUp()
            try? await channel.closeFuture.get()
            try await group.shutdownGracefully()
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    /// CONNECT, finish the TLS handshake, then reset without sending any request.
    static func openAndDrop(
        proxy: NetworkProxyServerEndpoint,
        originPort: Int,
        duringHandshake: Bool = false
    ) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let socketGuard = AbruptSocketGuard()
            let collector = AbruptTLSCollector()
            let channel = try await ClientBootstrap(group: group)
                .channelInitializer { $0.pipeline.addHandlers([socketGuard, collector]) }
                .connect(host: proxy.host, port: proxy.port)
                .get()
            var connect = channel.allocator.buffer(capacity: 128)
            connect.writeString("CONNECT 127.0.0.1:\(originPort) HTTP/1.1\r\nHost: 127.0.0.1:\(originPort)\r\n\r\n")
            try await channel.writeAndFlush(connect)
            try await collector.waitFor("\r\n\r\n")
            var tls = TLSConfiguration.makeClientConfiguration()
            tls.certificateVerification = .none
            let handler = try NIOSSLClientHandler(context: NIOSSLContext(configuration: tls), serverHostname: nil)
            if duringHandshake {
                // Only the ClientHello leaves: the proxy is mid-handshake when the socket resets.
                socketGuard.abortAfterFirstWrite()
                try await channel.pipeline.addHandler(handler, position: .after(socketGuard)).get()
            } else {
                // The watcher joins in the same pipeline change as the TLS handler, which starts the
                // handshake as it is added: added later, it could miss a handshake already over.
                let handshake = channel.eventLoop.makePromise(of: Void.self)
                try await channel.pipeline.addHandlers(
                    [handler, HandshakeWatcher(handshake)],
                    position: .after(socketGuard)
                ).get()
                // The tunnel is up (the handshake ended): only now does the app drop it.
                try await handshake.futureResult.get()
                socketGuard.abort()
            }
            try? await channel.closeFuture.get()
            try await group.shutdownGracefully()
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    private static func run(
        group: MultiThreadedEventLoopGroup,
        proxy: NetworkProxyServerEndpoint,
        originPort: Int,
        path: String
    ) async throws -> String {
        let socketGuard = AbruptSocketGuard()
        let collector = AbruptTLSCollector()
        let channel = try await ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.pipeline.addHandlers([socketGuard, collector])
            }
            .connect(host: proxy.host, port: proxy.port)
            .get()
        var connect = channel.allocator.buffer(capacity: 128)
        connect.writeString("CONNECT 127.0.0.1:\(originPort) HTTP/1.1\r\nHost: 127.0.0.1:\(originPort)\r\n\r\n")
        try await channel.writeAndFlush(connect)
        try await collector.waitFor("\r\n\r\n")
        collector.reset()
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.certificateVerification = .none
        let handler = try NIOSSLClientHandler(context: NIOSSLContext(configuration: tls), serverHostname: nil)
        // Between the socket guard and the collector: the guard sees raw TLS bytes.
        try await channel.pipeline.addHandler(handler, position: .after(socketGuard)).get()
        // The moment the body is read, nothing more leaves (no close_notify answer) and the
        // socket resets from below TLS.
        collector.onMarker("GET \(path) 0") { socketGuard.abort() }
        var get = channel.allocator.buffer(capacity: 128)
        get.writeString("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(originPort)\r\n\r\n")
        try await channel.writeAndFlush(get)
        try await collector.waitFor("GET \(path) 0")
        try? await channel.closeFuture.get()
        return collector.text
    }
}

/// Sits next to the socket. Once aborted it swallows every write (so TLS cannot answer the
/// proxy's close_notify) and closes with SO_LINGER 0 from below TLS: a bare reset.
private final class AbruptSocketGuard: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private var context: ChannelHandlerContext?
    private var aborted = false

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !aborted else { return }
        context.fireChannelRead(data)
    }

    private var abortsAfterFirstWrite = false

    func abortAfterFirstWrite() { abortsAfterFirstWrite = true }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        guard !aborted else {
            promise?.succeed(())
            return
        }
        context.writeAndFlush(data, promise: promise)
        if abortsAfterFirstWrite {
            abortsAfterFirstWrite = false
            abort()
        }
    }

    func errorCaught(context: ChannelHandlerContext, error _: any Error) {
        context.close(promise: nil)
    }

    /// A plain FIN from below TLS, right now: the TLS layer never says close_notify.
    func hangUp() {
        guard let context else { return }
        context.eventLoop.execute {
            self.aborted = true
            context.close(promise: nil)
        }
    }

    /// Stops answering at once, resets a moment later: by then the proxy has the whole response
    /// and waits for a close_notify that never comes.
    func abort() {
        guard !aborted, let context else { return }
        aborted = true
        context.eventLoop.scheduleTask(in: .milliseconds(150)) { self.reset(context) }
    }

    private func reset(_ context: ChannelHandlerContext) {
        if let provider = context.channel as? SocketOptionProvider {
            provider.setSoLinger(linger(l_onoff: 1, l_linger: 0)).whenComplete { _ in
                context.close(promise: nil)
            }
        } else {
            context.close(promise: nil)
        }
    }
}

/// Succeeds its promise when the TLS handshake of the pipeline completes.
private final class HandshakeWatcher: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let promise: EventLoopPromise<Void>
    private var completed = false

    init(_ promise: EventLoopPromise<Void>) { self.promise = promise }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let tls = event as? TLSUserEvent, case .handshakeCompleted = tls { complete(.success(())) }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        complete(.failure(error))
        context.fireErrorCaught(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        complete(.failure(ChannelError.ioOnClosedChannel))
        context.fireChannelInactive()
    }

    private func complete(_ result: Result<Void, any Error>) {
        guard !completed else { return }
        completed = true
        promise.completeWith(result)
    }
}

private final class AbruptTLSCollector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let lock = NSLock()
    private var buffer = ""

    var text: String { lock.withLock { buffer } }

    private var marker: (String, () -> Void)?
    private var waiters: [(marker: String, continuation: CheckedContinuation<Void, Never>)] = []

    func reset() { lock.withLock { buffer = "" } }

    /// Runs `action` on the event loop, inside the read that completes `text`.
    func onMarker(_ text: String, _ action: @escaping () -> Void) {
        lock.withLock { marker = (text, action) }
    }

    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        let chunk = bytes.readString(length: bytes.readableBytes) ?? ""
        let (fire, ready) = lock.withLock { () -> ((() -> Void)?, [CheckedContinuation<Void, Never>]) in
            buffer += chunk
            let ready = waiters.filter { buffer.contains($0.marker) }.map(\.continuation)
            waiters.removeAll { buffer.contains($0.marker) }
            guard let marker, buffer.contains(marker.0) else { return (nil, ready) }
            self.marker = nil
            return (marker.1, ready)
        }
        for waiter in ready { waiter.resume() }
        fire?()
    }

    /// Returns once the text read so far contains `marker` (the suite's time limit is the net).
    func waitFor(_ marker: String) async throws {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock { () -> Bool in
                if buffer.contains(marker) { return true }
                waiters.append((marker, waiter))
                return false
            }
            if ready { waiter.resume() }
        }
    }
}
