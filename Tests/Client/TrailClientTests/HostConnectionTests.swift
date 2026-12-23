import Foundation
import Testing
@testable import TrailClient

@Suite("HostConnection")
struct HostConnectionTests {
    private let current = TrailProtocolVersion.current

    @Test("A local host brings the daemon up through the lifecycle and reaches connected")
    func localHostEnsuresDaemon() async throws {
        let lifecycle = FakeHostLifecycle(protocolVersion: current)
        let client = hostTestClient(lifecycle: lifecycle)
        let connection = HostConnection(
            host: .local(name: "Mac"),
            client: client,
            transport: HostTransport(
                ensure: { try await client.ensureDaemon().protocolVersion },
                liveness: { AsyncThrowingStream { $0.yield(.live) } }
            )
        )
        await connection.start()
        try await waitFor(.connected(protocolVersion: current), on: connection)
        #expect(await lifecycle.ensureCount == 1)
        await connection.stop()
    }

    @Test("A remote host builds the pinned-TLS client with the fingerprint and identity it was given")
    func remoteHostUsesPinnedEndpoint() {
        let endpoint = TrailRemoteEndpoint(
            host: "192.168.0.7", port: 7777, authorityFingerprint: "ABCDEF", clientIdentity: nil
        )
        let host = TrailHost.remote(id: "mac-b", name: "Mac B", endpoint: endpoint)
        let client = HostConnection.makeClient(for: host, clientKind: .desktop, clientInstanceID: "c1")
        #expect(client.remoteEndpoint == endpoint)
        #expect(client.remoteEndpoint?.authorityFingerprint == "abcdef")
        #expect(client.clientInstanceID == "c1")
        #expect(HostConnection.makeClient(for: .local(name: "Mac"), clientKind: .desktop, clientInstanceID: "c2")
            .remoteEndpoint == nil)
    }

    @Test("A daemon with another protocol major is incompatible and is not retried")
    func incompatibleMajor() async throws {
        let probe = ScriptedTransport(ensures: [.version(TrailProtocolVersion(major: 2, minor: 0))])
        let connection = makeConnection(probe)
        await connection.start()
        try await waitFor(.incompatible(daemon: TrailProtocolVersion(major: 2, minor: 0)), on: connection)
        #expect(await probe.ensureCount == 1)
    }

    @Test("A daemon of another protocol minor is incompatible")
    func incompatibleMinor() async throws {
        let other = TrailProtocolVersion(major: TrailProtocolVersion.current.major, minor: TrailProtocolVersion.current.minor + 1)
        let connection = makeConnection(ScriptedTransport(ensures: [.version(other)]))
        await connection.start()
        try await waitFor(.incompatible(daemon: other), on: connection)
    }

    @Test("An older Mac this client still speaks to is connected, in the Mac's version")
    func olderMacConnects() async throws {
        let connection = makeConnection(ScriptedTransport(ensures: [.version(.minimum)]))
        await connection.start()
        try await waitFor(.connected(protocolVersion: .minimum), on: connection)
        await connection.stop()
    }

    @Test("A protocol mismatch error while connecting is incompatible")
    func incompatibleFromError() async throws {
        let connection = makeConnection(ScriptedTransport(ensures: [
            .fail(TrailClientError(code: .protocolMismatch, message: "too old")),
        ]))
        await connection.start()
        try await waitFor(.incompatible(daemon: nil), on: connection)
    }

    @Test("Transport errors are unreachable, back off, and recover to connected without polling")
    func unreachableRecovers() async throws {
        let down = TrailClientError(code: .daemonUnavailable, message: "down", retryable: true)
        let transport = ScriptedTransport(ensures: [.fail(down), .fail(down), .fail(down), .version(current)])
        let delays = DelayLog()
        let connection = makeConnection(transport, sleep: { await delays.record($0) })
        let seen = StateRecorder(connection)
        await seen.begin()
        await connection.start()
        try await waitFor(.connected(protocolVersion: current), on: connection)
        #expect(await transport.ensureCount == 4)
        let recorded = await delays.values
        #expect(recorded.count == 3)
        #expect(recorded == recorded.sorted() && recorded.first! < recorded.last!)
        #expect(await seen.states.contains(.unreachable(down)))
        await connection.stop()
    }

    @Test("A live link that drops goes unreachable and returns to connected on its own signal")
    func liveLinkDropsAndReturns() async throws {
        let down = TrailClientError(code: .daemonUnavailable, message: "link lost", retryable: true)
        // The test drives the link one signal at a time: the states stream keeps only the newest
        // value, so a burst would let a slow reader skip the drop.
        let (link, signal) = AsyncThrowingStream.makeStream(of: HostLiveness.self)
        let transport = ScriptedTransport(ensures: [.version(current)], link: link)
        let connection = makeConnection(transport)
        await connection.start()
        signal.yield(.live)
        try await waitFor(.connected(protocolVersion: current), on: connection)
        signal.yield(.stale(down))
        try await waitFor(.unreachable(down), on: connection)
        signal.yield(.live)
        try await waitFor(.connected(protocolVersion: current), on: connection)
        #expect(await transport.ensureCount == 1)
        await connection.stop()
        signal.finish()
    }

    @Test("Reaching the daemon is not connected yet: a link that fails first never shows connected")
    func connectedOnlyWhenTheLinkAnswers() async throws {
        let down = TrailClientError(code: .daemonUnavailable, message: "link lost", retryable: true)
        let transport = ScriptedTransport(ensures: [.version(current)], liveness: [.stale(down)])
        let connection = makeConnection(transport)
        let recorder = StateRecorder(connection)
        await recorder.begin()
        await connection.start()
        try await waitFor(.unreachable(down), on: connection)
        #expect(await !recorder.states.contains(.connected(protocolVersion: current)))
        await connection.stop()
    }

    @Test("A paired Mac that answers unauthenticated while connecting has revoked this device: terminal")
    func revokedWhileConnecting() async throws {
        let transport = ScriptedTransport(ensures: [.fail(TrailClientError(code: .unauthenticated, message: "no"))])
        let connection = makeConnection(transport, host: Self.pairedMac)
        await connection.start()
        try await waitFor(.revoked, on: connection)
        #expect(await transport.ensureCount == 1)
    }

    @Test("A paired Mac that answers unauthenticated on the live link stops everything")
    func revokedOnLiveLink() async throws {
        let transport = ScriptedTransport(
            ensures: [.version(current)],
            liveness: [.live, .stale(TrailClientError(code: .unauthenticated, message: "revoked"))]
        )
        let connection = makeConnection(transport, host: Self.pairedMac)
        await connection.start()
        try await waitFor(.revoked, on: connection)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await transport.ensureCount == 1)
        #expect(await connection.state == .revoked)
    }

    @Test("reconnect leaves a terminal state and tries again")
    func reconnectAfterTerminal() async throws {
        let transport = ScriptedTransport(ensures: [
            .fail(TrailClientError(code: .unauthenticated, message: "no")), .version(current),
        ])
        let connection = makeConnection(transport, host: Self.pairedMac)
        await connection.start()
        try await waitFor(.revoked, on: connection)
        await connection.reconnect()
        try await waitFor(.connected(protocolVersion: current), on: connection)
        await connection.stop()
    }

    @Test("The local daemon answering unauthenticated is a token rotation, not a revocation: it retries")
    func localUnauthenticatedRetries() async throws {
        let transport = ScriptedTransport(ensures: [
            .fail(TrailClientError(code: .unauthenticated, message: "token rotated")), .version(current),
        ])
        let connection = makeConnection(transport)
        await connection.start()
        try await waitFor(.connected(protocolVersion: current), on: connection)
        #expect(await transport.ensureCount == 2)
        await connection.stop()
    }

    @Test("states yields the current value first")
    func statesStartsWithCurrent() async {
        let connection = makeConnection(ScriptedTransport(ensures: []))
        var iterator = await connection.states().makeAsyncIterator()
        #expect(await iterator.next() == .connecting)
    }

    // MARK: - Helpers

    private static let pairedMac = TrailHost.remote(
        id: "daemon-remote",
        name: "Other Mac",
        endpoint: TrailRemoteEndpoint(host: "192.168.0.7", port: 7411, authorityFingerprint: "abcdef", clientIdentity: nil)
    )

    private func makeConnection(
        _ transport: ScriptedTransport,
        host: TrailHost = .local(name: "Mac"),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }
    ) -> HostConnection {
        HostConnection(
            host: host,
            client: hostTestClient(lifecycle: FakeHostLifecycle(protocolVersion: current)),
            transport: transport.transport,
            sleep: sleep
        )
    }

    private func waitFor(_ expected: HostConnectionState, on connection: HostConnection) async throws {
        try await waitUntil { await connection.state == expected }
    }

    /// Bounded wait on a condition checked as events arrive; the tests never rely on wall-clock timing
    /// for correctness, only to fail instead of hanging.
    private func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
        for _ in 0..<2000 {
            if await condition() { return }
            await Task.yield()
            try await Task.sleep(for: .milliseconds(2))
        }
        Issue.record("Condition not reached in time.")
    }
}

// MARK: - Fakes

private actor FakeHostLifecycle: TrailClientDaemonLifecycle {
    let protocolVersion: TrailProtocolVersion
    private(set) var ensureCount = 0

    init(protocolVersion: TrailProtocolVersion) { self.protocolVersion = protocolVersion }

    func status() async -> DaemonStatus { .stopped }
    func existingEndpoint() async throws -> LoadedDaemonState? { nil }
    func ensure() async throws -> LoadedDaemonState {
        ensureCount += 1
        let url = URL(string: "http://127.0.0.1:1")!
        return LoadedDaemonState(
            registry: ClientDaemonRegistry(
                schemaVersion: ClientDaemonRegistry.currentSchemaVersion,
                protocolVersion: protocolVersion, pid: 1, processStartIdentity: "", daemonBootID: "boot",
                baseURL: url, canonicalHost: "127.0.0.1", tokenRelativePath: "",
                createdAt: Date(), readyAt: Date(), buildIdentity: nil
            ),
            endpoint: DaemonEndpoint(
                baseURL: url, canonicalHost: "127.0.0.1", bearerToken: "t", daemonBootID: "boot",
                processID: 1, protocolVersion: protocolVersion
            )
        )
    }
}

private struct NoWire: TrailClientWireFactory {
    func makeClient(for endpoint: DaemonEndpoint) -> any TrailClientWire { fatalError("no wire in host tests") }
}

private struct NoHold: TrailClientSessionHoldOpening {
    func open(endpoint: DaemonEndpoint, deviceID: String, clientKind: TrailClientKind, clientInstanceID: String) async throws -> SessionHold {
        fatalError("no hold in host tests")
    }
}

private func hostTestClient(lifecycle: any TrailClientDaemonLifecycle) -> TrailClient {
    TrailClient(
        configuration: TrailClientConfiguration(dataDirectory: FileManager.default.temporaryDirectory),
        clientKind: .test,
        clientInstanceID: "host-test",
        lifecycle: lifecycle,
        wireFactory: NoWire(),
        sessionHoldOpener: NoHold()
    )
}

private actor ScriptedTransport {
    enum Ensure: Sendable {
        case version(TrailProtocolVersion)
        case fail(TrailClientError)
    }

    private var ensures: [Ensure]
    private let liveness: [HostLiveness]
    private let link: AsyncThrowingStream<HostLiveness, any Error>?
    private(set) var ensureCount = 0

    init(ensures: [Ensure], liveness: [HostLiveness] = [.live]) {
        self.ensures = ensures
        self.liveness = liveness
        link = nil
    }

    /// A link the test drives by hand, one signal at a time.
    init(ensures: [Ensure], link: AsyncThrowingStream<HostLiveness, any Error>) {
        self.ensures = ensures
        liveness = []
        self.link = link
    }

    private func nextEnsure() throws -> TrailProtocolVersion {
        ensureCount += 1
        guard !ensures.isEmpty else { throw TrailClientError(code: .daemonUnavailable, message: "script exhausted") }
        switch ensures.removeFirst() {
        case let .version(version): return version
        case let .fail(error): throw error
        }
    }

    nonisolated var transport: HostTransport {
        let liveness = liveness
        let link = link
        return HostTransport(
            ensure: { try await self.nextEnsure() },
            // The stream stays open after its script, as the real link does.
            liveness: {
                if let link { return link }
                return AsyncThrowingStream { continuation in
                    for item in liveness { continuation.yield(item) }
                }
            }
        )
    }
}

private actor DelayLog {
    private(set) var values: [Duration] = []
    func record(_ delay: Duration) { values.append(delay) }
}

private actor StateRecorder {
    private let connection: HostConnection
    private(set) var states: [HostConnectionState] = []
    private var task: Task<Void, Never>?

    init(_ connection: HostConnection) { self.connection = connection }

    func begin() async {
        let stream = await connection.states()
        task = Task { for await state in stream { self.append(state) } }
    }

    private func append(_ state: HostConnectionState) { states.append(state) }
}
