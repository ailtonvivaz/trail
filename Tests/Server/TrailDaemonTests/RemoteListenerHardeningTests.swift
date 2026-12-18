import Crypto
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOEmbedded
import NIOPosix
import NIOSSL
import NIOTLS
import SwiftASN1
import Testing
import TrailClient
import TrailRemotePairing
import TrailRuntime
import X509
@testable import TrailDaemon

@Suite("Remote listener addresses")
struct RemoteListenAddressesTests {
    @Test("Only RFC 1918 addresses count as the local network", arguments: [
        ("10.0.0.7", true), ("172.16.4.1", true), ("172.31.255.254", true), ("192.168.1.20", true),
        ("172.15.0.1", false), ("172.32.0.1", false), ("192.169.1.1", false), ("169.254.3.4", false),
        ("100.64.0.9", false), ("8.8.8.8", false), ("127.0.0.1", false), ("0.0.0.0", false),
        ("10.0.0", false), ("10.0.0.256", false), ("fe80::1", false), ("", false),
    ])
    func privateRanges(address: String, expected: Bool) {
        #expect(RemoteListenAddresses.isPrivate(address) == expected)
    }

    @Test("What the Mac offers is never every interface; only a public-range address is subnet-bound")
    func currentAddresses() {
        let addresses = RemoteListenAddresses.current()
        #expect(addresses.allSatisfy { TrailRemoteLocalNetwork.isEligible($0.address) })
        #expect(addresses.allSatisfy { ($0.allowedSources == nil) == RemoteListenAddresses.isPrivate($0.address) })
        #expect(!addresses.contains { $0.address == "0.0.0.0" })
    }

    @Test("A private address takes any source; a public-range one only its own subnet")
    func resolvePolicy() throws {
        let office = try #require(TrailRemoteLocalNetwork.Subnet(address: "20.0.6.180", netmask: "255.255.255.0"))
        let home = try #require(TrailRemoteLocalNetwork.Subnet(address: "192.168.1.20", netmask: "255.255.255.0"))
        let wide = try #require(TrailRemoteLocalNetwork.Subnet(address: "30.1.2.3", netmask: "255.255.0.0"))
        let resolved = RemoteListenAddresses.resolve([
            .init(interface: "en0", address: "20.0.6.180", subnet: office),
            .init(interface: "en7", address: "192.168.1.20", subnet: home),
            // A public range on a /16 is too wide to stand for "this building": not listened on.
            .init(interface: "en8", address: "30.1.2.3", subnet: wide),
        ])
        #expect(resolved.map(\.address) == ["192.168.1.20", "20.0.6.180"])
        let open = try #require(resolved.first { $0.address == "192.168.1.20" })
        #expect(open.allowedSources == nil)
        #expect(open.admits(source: "10.9.9.9"))
        let bound = try #require(resolved.first { $0.address == "20.0.6.180" })
        #expect(bound.allowedSources == office)
        #expect(bound.admits(source: "20.0.6.78"))
        #expect(!bound.admits(source: "20.0.7.78"))
        #expect(!bound.admits(source: "8.8.8.8"))
        #expect(!bound.admits(source: "unknown"))
    }
}

@Suite("Remote connection admission")
struct RemoteConnectionAdmissionTests {
    @Test("One source and the listener each have a ceiling, given back on release")
    func limiterCaps() {
        var limits = RemoteConnectionLimits()
        limits.maximumConnections = 3
        limits.maximumConnectionsPerSource = 2
        let limiter = RemoteConnectionLimiter(limits: limits)
        #expect(limiter.admit(source: "192.168.1.9"))
        #expect(limiter.admit(source: "192.168.1.9"))
        #expect(!limiter.admit(source: "192.168.1.9"))
        #expect(limiter.admit(source: "192.168.1.10"))
        // The listener is full, whoever asks.
        #expect(!limiter.admit(source: "192.168.1.11"))
        limiter.release(source: "192.168.1.9")
        #expect(limiter.admit(source: "192.168.1.11"))
        #expect(limiter.openConnectionCount == 3)
        // Releasing a source that holds nothing changes nothing.
        limiter.release(source: "192.168.1.99")
        #expect(limiter.openConnectionCount == 3)
    }

    private func channel(
        _ limits: RemoteConnectionLimits,
        limiter: RemoteConnectionLimiter
    ) throws -> EmbeddedChannel {
        #expect(limiter.admit(source: "192.168.1.9"))
        let channel = EmbeddedChannel()
        try channel.pipeline.syncOperations.addHandler(
            RemoteConnectionAdmissionHandler(limiter: limiter, limits: limits, source: "192.168.1.9")
        )
        try channel.connect(to: SocketAddress(ipAddress: "192.168.1.9", port: 50_000)).wait()
        return channel
    }

    @Test("A connection that never finishes the handshake is closed and gives its place back")
    func handshakeDeadline() throws {
        let limits = RemoteConnectionLimits()
        let limiter = RemoteConnectionLimiter(limits: limits)
        let channel = try channel(limits, limiter: limiter)
        channel.embeddedEventLoop.advanceTime(by: limits.handshakeDeadline - .milliseconds(1))
        #expect(channel.isActive)
        channel.embeddedEventLoop.advanceTime(by: .milliseconds(2))
        #expect(!channel.isActive)
        #expect(limiter.openConnectionCount == 0)
    }

    @Test("After the handshake a silent connection is closed too; one that talks stays")
    func firstRequestDeadline() throws {
        let limits = RemoteConnectionLimits()
        let limiter = RemoteConnectionLimiter(limits: limits)

        let silent = try channel(limits, limiter: limiter)
        silent.pipeline.fireUserInboundEventTriggered(TLSUserEvent.handshakeCompleted(negotiatedProtocol: nil))
        // The handshake deadline no longer applies; the first-request one does.
        silent.embeddedEventLoop.advanceTime(by: limits.firstRequestDeadline - .milliseconds(1))
        #expect(silent.isActive)
        silent.embeddedEventLoop.advanceTime(by: .milliseconds(2))
        #expect(!silent.isActive)
        #expect(limiter.openConnectionCount == 0)

        // Only the HTTP layer saying it decoded a request ends the deadline.
        let talking = try channel(limits, limiter: limiter)
        talking.pipeline.fireUserInboundEventTriggered(TLSUserEvent.handshakeCompleted(negotiatedProtocol: nil))
        try talking.writeInbound(ByteBuffer(string: "GET /v0/health HTTP/1.1\r\nHost: x\r\n\r\n"))
        talking.pipeline.fireUserInboundEventTriggered(RemoteRequestReceived())
        talking.embeddedEventLoop.advanceTime(by: limits.firstRequestDeadline + limits.handshakeDeadline)
        #expect(talking.isActive)
        #expect(limiter.openConnectionCount == 1)
        _ = try talking.finish()
        #expect(limiter.openConnectionCount == 0)
    }

    @Test("Bytes never extend the deadline: blank lines first, then a head trickled in, still closes")
    func bytesDoNotExtend() throws {
        let limits = RemoteConnectionLimits()
        let limiter = RemoteConnectionLimiter(limits: limits)
        let slow = try channel(limits, limiter: limiter)
        slow.pipeline.fireUserInboundEventTriggered(TLSUserEvent.handshakeCompleted(negotiatedProtocol: nil))
        // An HTTP parser skips leading blank lines; they must not count as a finished request.
        try slow.writeInbound(ByteBuffer(string: "\r\n\r\n"))
        let step = TimeAmount.seconds(1)
        var elapsed = TimeAmount.zero
        while elapsed < limits.firstRequestDeadline + step, slow.isActive {
            try slow.writeInbound(ByteBuffer(string: "G"))
            slow.embeddedEventLoop.advanceTime(by: step)
            elapsed = elapsed + step
        }
        #expect(!slow.isActive)
        #expect(limiter.openConnectionCount == 0)
    }
}

@Suite("Remote listener hardening", .serialized, .timeLimit(.minutes(1)))
struct RemoteListenerHardeningTests {
    @Test("It listens on the chosen addresses only and follows them as the network changes")
    func listensOnChosenAddresses() async throws {
        let port = RemoteAccessTestSupport.listenPort()
        let chosen = NIOLockedValueBox(["127.0.0.1"])
        let fixture = try await RemoteAccessTestSupport.Fixture.make(port: port) {
            chosen.withLockedValue { $0.map { RemoteListenAddress(address: $0) } }
        }
        defer { await fixture.shutDown() }
        let listener = try #require(fixture.listener)
        let enabled = try await fixture.service.setEnabled(true)
        #expect(enabled.listening)
        #expect(enabled.addresses == ["127.0.0.1"])
        #expect(await listener.boundAddresses == ["127.0.0.1"])
        #expect(try await Self.connects(host: "127.0.0.1", port: port))
        // Not every interface: the Mac's own network address does not answer on that port.
        if let lan = RemoteListenAddresses.current().first?.address {
            #expect(try await Self.connects(host: lan, port: port) == false)
        }

        // The network goes: remote access stays on, listening nowhere.
        chosen.withLockedValue { $0 = [] }
        await listener.reconcile()
        #expect(await listener.isListening == false)
        #expect(try await Self.connects(host: "127.0.0.1", port: port) == false)
        let waiting = try await fixture.service.snapshot()
        #expect(waiting.enabled)
        #expect(waiting.listening == false)
        #expect(waiting.addresses.isEmpty)

        // And comes back.
        chosen.withLockedValue { $0 = ["127.0.0.1"] }
        await listener.reconcile()
        #expect(await listener.boundAddresses == ["127.0.0.1"])
        #expect(try await Self.connects(host: "127.0.0.1", port: port))
    }

    @Test("Turning remote access on with no local network waits instead of failing")
    func startsWithoutNetwork() async throws {
        let fixture = try await RemoteAccessTestSupport.Fixture.make(port: RemoteAccessTestSupport.listenPort()) { [] }
        defer { await fixture.shutDown() }
        let snapshot = try await fixture.service.setEnabled(true)
        #expect(snapshot.enabled)
        #expect(snapshot.listening == false)
    }

    @Test("Connections beyond one source's ceiling are closed, and a place comes back when one closes")
    func capsPerSource() async throws {
        let port = RemoteAccessTestSupport.listenPort()
        var limits = RemoteConnectionLimits()
        limits.maximumConnectionsPerSource = 2
        // Far longer than the test: on a busy Mac the two below must not leave by themselves.
        limits.handshakeDeadline = .minutes(5)
        let fixture = try await RemoteAccessTestSupport.Fixture.make(port: port, limits: limits)
        defer { await fixture.shutDown() }
        let listener = try #require(fixture.listener)
        _ = try await fixture.service.setEnabled(true)

        // Two connections that never start TLS hold the source's two places.
        let first = try await Self.open(port: port)
        let second = try await Self.open(port: port)
        #expect(await Self.eventually { await listener.openConnectionCount == 2 })
        // The third is accepted by the kernel and closed by the listener before it reads a byte.
        let third = try await Self.open(port: port)
        try await third.closeFuture.get()
        #expect(await listener.openConnectionCount == 2)

        // One leaves and its place comes back.
        try await first.close()
        #expect(await Self.eventually { await listener.openConnectionCount == 1 })
        let fourth = try await Self.open(port: port)
        #expect(await Self.eventually { await listener.openConnectionCount == 2 })
        for channel in [second, fourth] { try await channel.close() }
    }

    @Test("A real TLS connection that sent a whole request outlives the first-request deadline")
    func requestSignalCrossesTLS() async throws {
        let port = RemoteAccessTestSupport.listenPort()
        var limits = RemoteConnectionLimits()
        limits.firstRequestDeadline = .milliseconds(400)
        let fixture = try await RemoteAccessTestSupport.Fixture.make(port: port, limits: limits)
        defer { await fixture.shutDown() }
        let listener = try #require(fixture.listener)
        _ = try await fixture.service.setEnabled(true)
        let identity = try DaemonRemoteIdentity.loadOrCreate(directory: fixture.identityDirectory)

        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.trustRoots = .certificates([
            try NIOSSLCertificate(bytes: Array(identity.authorityCertificate.serializeAsPEM().pemString.utf8), format: .pem),
        ])
        configuration.certificateVerification = .noHostnameVerification
        let context = try NIOSSLContext(configuration: configuration)
        func connect() async throws -> any Channel {
            try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(NIOSSLClientHandler(context: context, serverHostname: nil))
                    }
                }
                .connect(host: "127.0.0.1", port: port)
                .get()
        }

        // A pairing read: allowed unpaired, so the HTTP layer decodes it and answers (404 here).
        let talking = try await connect()
        let body = #"{"requestId":"req-x"}"#
        try await talking.writeAndFlush(ByteBuffer(string:
            "POST /v0/remote-pairing-reads HTTP/1.1\r\nHost: x\r\nX-Trail-Protocol-Version: \(DaemonWireProtocol.currentText)\r\n"
                + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        ))
        // Only the TLS handshake, then silence.
        let silent = try await connect()
        // The first-request deadline closes the silent one; the talking one, accepted first, outlived its own.
        try await silent.closeFuture.get()
        #expect(!silent.isActive)
        #expect(talking.isActive, "The request signal did not reach the admission handler through TLS")
        // The silent one's place comes back once its TLS close finishes (up to 1 s).
        #expect(await Self.eventually { await listener.openConnectionCount == 1 })
        #expect(talking.isActive)
        try await talking.close()
    }

    private static func open(port: Int) async throws -> any Channel {
        try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connect(host: "127.0.0.1", port: port)
            .get()
    }

    /// Whether a TCP connection to `host:port` opens. Refused or unanswered is the answer no.
    @Test("On an address bound to a subnet, a source outside it is closed before a byte is read")
    func refusesSourcesOffTheSubnet() async throws {
        let port = RemoteAccessTestSupport.listenPort()
        let office = try #require(TrailRemoteLocalNetwork.Subnet(address: "20.0.6.180", netmask: "255.255.255.0"))
        let loopback = try #require(TrailRemoteLocalNetwork.Subnet(address: "127.0.0.1", netmask: "255.0.0.0"))
        let allowed = NIOLockedValueBox(office)
        let fixture = try await RemoteAccessTestSupport.Fixture.make(port: port) {
            [RemoteListenAddress(address: "127.0.0.1", allowedSources: allowed.withLockedValue { $0 })]
        }
        defer { await fixture.shutDown() }
        let listener = try #require(fixture.listener)
        #expect(try await fixture.service.setEnabled(true).listening)
        // Loopback is not in 20.0.6.0/24: the listener closes the connection on its own.
        #expect(try await Self.closedByListener(host: "127.0.0.1", port: port))
        #expect(await listener.openConnectionCount == 0)

        // The same address bound to a subnet that holds the source keeps the connection.
        allowed.withLockedValue { $0 = loopback }
        await listener.reconcile()
        #expect(try await Self.closedByListener(host: "127.0.0.1", port: port) == false)
    }

    @Test("Subnets parse from address and netmask and hold only their own addresses")
    func subnets() throws {
        let office = try #require(TrailRemoteLocalNetwork.Subnet(address: "20.0.6.180", netmask: "255.255.255.0"))
        #expect(office.description == "20.0.6.0/24")
        #expect(office.contains("20.0.6.1"))
        #expect(!office.contains("20.0.5.255"))
        #expect(!office.contains("fe80::1"))
        #expect(TrailRemoteLocalNetwork.Subnet(address: "20.0.6.180", netmask: "255.0.255.0") == nil)
        #expect(TrailRemoteLocalNetwork.Subnet(address: "20.0.6.180", netmask: "0.0.0.0") == nil)
        let interfaces = [TrailRemoteLocalNetwork.InterfaceAddress(interface: "en0", address: "20.0.6.78", subnet: office)]
        #expect(TrailRemoteLocalNetwork.isLocal("20.0.6.180", interfaces: interfaces))
        #expect(!TrailRemoteLocalNetwork.isLocal("20.0.7.180", interfaces: interfaces))
        #expect(TrailRemoteLocalNetwork.isLocal("192.168.0.4", interfaces: []))
        #expect(!TrailRemoteLocalNetwork.isLocal("169.254.1.1", interfaces: []))
        #expect(!TrailRemoteLocalNetwork.isLocal("127.0.0.1", interfaces: []))
        let wide = try #require(TrailRemoteLocalNetwork.Subnet(address: "20.0.6.78", netmask: "255.255.0.0"))
        let wideInterfaces = [TrailRemoteLocalNetwork.InterfaceAddress(interface: "en0", address: "20.0.6.78", subnet: wide)]
        #expect(!TrailRemoteLocalNetwork.isLocal("20.0.9.1", interfaces: wideInterfaces))
    }

    /// Opens a TCP connection and says whether the listener closed it within a second, with
    /// nothing sent. An admitted connection waits for the TLS handshake (10 s) instead.
    private static func closedByListener(host: String, port: Int) async throws -> Bool {
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.seconds(2))
            .connect(host: host, port: port)
            .get()
        let closed = channel.closeFuture
        let outcome = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { try await closed.get(); return true }
            group.addTask { try await Task.sleep(for: .seconds(1)); return false }
            let first = try await group.next() ?? false
            // Still open: close it here so the task waiting on `closeFuture` ends too.
            if !first { try? await channel.close() }
            group.cancelAll()
            return first
        }
        return outcome
    }

    private static func connects(host: String, port: Int) async throws -> Bool {
        do {
            let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connectTimeout(.seconds(2))
                .connect(host: host, port: port)
                .get()
            try await channel.close()
            return true
        } catch is NIOConnectionError {
            return false
        } catch let error as IOError where error.errnoCode == ECONNREFUSED {
            return false
        } catch ChannelError.connectTimeout {
            // The Mac's firewall drops instead of refusing: nothing answers there either.
            return false
        }
    }

    private static func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0 ..< 100 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }
}

@Suite("Remote client certificate renewal", .serialized)
struct RemoteClientCertificateRenewalTests {
    @Test("A client certificate lasts 90 days; a longer one is not accepted even if the authority signed it")
    func shortLivedCertificates() throws {
        let directory = RemoteAccessTestSupport.temporaryDirectory()
        let identity = try DaemonRemoteIdentity.loadOrCreate(directory: directory)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let certificate = try identity.issueClientCertificate(
            csrDER: RemoteAccessTestSupport.signingRequest(for: P256.Signing.PrivateKey()),
            clientID: "client-short",
            now: now
        )
        #expect(certificate.notValidAfter == now.addingTimeInterval(90 * 24 * 3_600))
        #expect(DaemonRemoteIdentity.acceptsClientValidity(
            notBefore: certificate.notValidBefore, notAfter: certificate.notValidAfter
        ))
        // What this daemon issued before certificates were short.
        #expect(!DaemonRemoteIdentity.acceptsClientValidity(
            notBefore: now.addingTimeInterval(-3_600), notAfter: now.addingTimeInterval(10 * 365 * 24 * 3_600)
        ))
    }

    private struct Paired {
        let fixture: RemoteAccessTestSupport.Fixture
        let clientID: String
        let key: P256.Signing.PrivateKey
        let pairedAt: Date
    }

    private func pair() async throws -> Paired {
        let fixture = try await RemoteAccessTestSupport.Fixture.make(withListener: false)
        let pairedAt = Date()
        _ = try await fixture.service.setEnabled(true)
        let snapshot = try await fixture.service.startPairing(now: pairedAt)
        let session = try #require(snapshot.pairingSession)
        let key = P256.Signing.PrivateKey()
        let request = try await fixture.service.pairing.submit(
            sessionID: session.sessionID,
            secret: session.secret,
            deviceName: "iPhone",
            deviceModel: "iPhone18,1",
            signingRequestDER: RemoteAccessTestSupport.signingRequest(for: key),
            now: pairedAt
        )
        let allowed = try await fixture.service.decide(requestID: request.requestID, allow: true, now: pairedAt)
        return Paired(fixture: fixture, clientID: try #require(allowed.clients.first?.clientID), key: key, pairedAt: pairedAt)
    }

    @Test("A paired device renews without anyone at the Mac: same key, later expiry, kept on disk")
    func renews() async throws {
        let paired = try await pair()
        defer { await paired.fixture.shutDown() }
        let service = paired.fixture.service
        let before = try #require(try await service.clients.list().first)
        // A certificate's dates are whole seconds.
        let firstExpiry = try #require(before.certificateExpiresAt)
        let expected = paired.pairedAt.addingTimeInterval(DaemonRemoteIdentity.clientLifetime)
        #expect(abs(firstExpiry.timeIntervalSince(expected)) < 1)

        let later = paired.pairedAt.addingTimeInterval(30 * 24 * 3_600)
        let renewed = try await service.renewCertificate(clientID: paired.clientID, now: later)
        let certificate = try Certificate(derEncoded: Array(renewed.der))
        #expect(certificate.publicKey == Certificate.PublicKey(paired.key.publicKey))
        #expect(certificate.subject == (try DistinguishedName { CommonName(paired.clientID) }))
        #expect(renewed.expiresAt == certificate.notValidAfter)
        #expect(renewed.expiresAt > firstExpiry)

        let after = try #require(try await service.clients.list().first)
        #expect(after.clientID == before.clientID)
        #expect(after.keyFingerprint == before.keyFingerprint)
        #expect(after.certificateDER == renewed.der)
        #expect(try await service.snapshot().clients.first?.certificateExpiresAt == renewed.expiresAt)
    }

    @Test("A revoked device does not renew")
    func revokedDoesNotRenew() async throws {
        let paired = try await pair()
        defer { await paired.fixture.shutDown() }
        _ = try await paired.fixture.service.revoke(clientID: paired.clientID)
        await #expect(throws: TrailError.self) {
            _ = try await paired.fixture.service.renewCertificate(clientID: paired.clientID)
        }
        #expect(try await paired.fixture.service.clients.list().isEmpty)
    }

    @Test("A paired device never names a Scenario's Run by id; a client on this Mac does")
    func scenarioRunByIDStaysOnTheMac() async throws {
        let paired = try await pair()
        defer { await paired.fixture.shutDown() }
        let handler = paired.fixture.handler
        let record = try #require(try await paired.fixture.service.clients.list().first)
        func status(caller: DaemonRemoteRequest.Caller?) async throws -> Int {
            let output = try await DaemonRemoteRequest.$caller.withValue(caller) {
                try await handler.cancelScenarioRun(.init(
                    headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
                    body: .json(.init(runId: "missing-run"))
                ))
            }
            switch output {
            case .ok: return 200
            case let .default(statusCode, _): return statusCode
            }
        }
        #expect(try await status(caller: .init(client: record, sourceAddress: "192.168.1.9")) == 403)
        // Past the rule: the Run itself is what is missing.
        #expect(try await status(caller: nil) == 400)
    }

    @Test("Only the device itself renews, on the remote listener")
    func renewalThroughTheAPI() async throws {
        let paired = try await pair()
        defer { await paired.fixture.shutDown() }
        let handler = paired.fixture.handler
        let record = try #require(try await paired.fixture.service.clients.list().first)
        func status(_ version: String, caller: DaemonRemoteRequest.Caller?) async throws -> Int {
            let output = try await DaemonRemoteRequest.$caller.withValue(caller) {
                try await handler.renewRemoteClientCertificate(.init(headers: .init(xTrailProtocolVersion: version)))
            }
            switch output {
            case .ok: return 200
            case let .default(statusCode, _): return statusCode
            }
        }
        let device = DaemonRemoteRequest.Caller(client: record, sourceAddress: "192.168.1.9")
        // The local listener (Desktop, CLI, MCP) never renews for a device.
        #expect(try await status(DaemonWireProtocol.currentText, caller: nil) == 403)
        // A device that is not paired has no certificate to renew.
        #expect(try await status(DaemonWireProtocol.currentText, caller: .init(client: nil, sourceAddress: "192.168.1.9")) == 401)

        guard case let .ok(renewed) = try await DaemonRemoteRequest.$caller.withValue(device, operation: {
            try await handler.renewRemoteClientCertificate(.init(headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText)))
        }) else { Issue.record("Expected the renewed certificate."); return }
        let body = try renewed.body.json
        let der = try #require(Data(base64Encoded: body.certificate))
        #expect(try Certificate(derEncoded: Array(der)).notValidAfter == body.expiresAt)

        // Revoked meanwhile: the connection's client is gone and so is its renewal.
        _ = try await paired.fixture.service.revoke(clientID: paired.clientID)
        #expect(try await status(DaemonWireProtocol.currentText, caller: device) == 401)
    }

    @Test("The remote policy lets a paired device renew and nobody else")
    func policy() throws {
        let policy = RemoteRequestSecurityPolicy()
        let paired = DaemonRemoteRequest.Caller(client: RemoteAccessTestSupport.record(), sourceAddress: nil)
        try policy.validate(origin: nil, operationID: "renewRemoteClientCertificate", path: nil, caller: paired)
        #expect(throws: TrailError.self) {
            try policy.validate(
                origin: nil,
                operationID: "renewRemoteClientCertificate",
                path: nil,
                caller: .init(client: nil, sourceAddress: nil)
            )
        }
    }

    @Test("A device renews a week after its last certificate, and whenever it cannot tell")
    func renewalTiming() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(TrailRemoteCertificateRenewal.isDue(renewedAt: nil, now: now))
        #expect(!TrailRemoteCertificateRenewal.isDue(renewedAt: now.addingTimeInterval(-6 * 24 * 3_600), now: now))
        #expect(TrailRemoteCertificateRenewal.isDue(renewedAt: now.addingTimeInterval(-7 * 24 * 3_600), now: now))
        // The clock was set back: renew rather than wait for it to catch up.
        #expect(TrailRemoteCertificateRenewal.isDue(renewedAt: now.addingTimeInterval(3_600), now: now))
    }
}

extension RemoteListenerHardeningTests {
    @Test("A connection that stays silent is closed at the handshake deadline and gives its place back")
    func silentConnectionLeaves() async throws {
        let port = RemoteAccessTestSupport.listenPort()
        var limits = RemoteConnectionLimits()
        limits.handshakeDeadline = .milliseconds(100)
        let fixture = try await RemoteAccessTestSupport.Fixture.make(port: port, limits: limits)
        defer { await fixture.shutDown() }
        let listener = try #require(fixture.listener)
        _ = try await fixture.service.setEnabled(true)

        let silent = try await Self.open(port: port)
        try await silent.closeFuture.get()
        #expect(await Self.eventually { await listener.openConnectionCount == 0 })
    }
}
