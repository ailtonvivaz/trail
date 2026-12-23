import Crypto
import Foundation
import TrailClient
import TrailLogging
import NIOCore
import NIOPosix
import NIOSSL
import SwiftASN1
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import X509
@testable import TrailDaemon

@Suite("Remote request policy")
struct RemoteRequestSecurityPolicyTests {
    private let policy = RemoteRequestSecurityPolicy()
    private let paired = DaemonRemoteRequest.Caller(client: RemoteAccessTestSupport.record(), sourceAddress: "192.168.1.9")
    private let pairing = DaemonRemoteRequest.Caller(client: nil, sourceAddress: "192.168.1.9")

    @Test("A paired client runs the allowed operations and streams")
    func pairedAllowed() throws {
        for operation in RemoteRequestSecurityPolicy.pairedOperations {
            try policy.validate(origin: nil, operationID: operation, path: nil, caller: paired)
        }
        try policy.validate(origin: nil, operationID: nil, path: "/v0/screen-streams", caller: paired)
        try policy.validate(origin: nil, operationID: nil, path: "/v0/observations?x=1", caller: paired)
        // The per-topic routes are gone for everyone.
        #expect(Self.code {
            try policy.validate(origin: nil, operationID: nil, path: "/v0/device-observations", caller: paired)
        } == .forbidden)
    }

    @Test("Paired mirrors observe screen reader state without cursor or speech")
    func remoteObservationTopics() {
        #expect(
            RemoteRequestSecurityPolicy.pairedObservationTopics
                == ["devices", "fold", "rotationLock", "deviceArt", "deviceDrivers", "physicalDevicePreferences", "scenarioRun", "screenReader"]
        )
        let registry = ObservationTopicRegistry(
            ["devices", "sessions", "fold", "rotationLock", "deviceArt", "deviceDrivers", "physicalDevicePreferences", "scenarioRun", "screenReader", "screenReaderCursor", "screenReaderSpeech", "perception", "applications"].map { name in
                ObservationTopicDescriptor(
                    name: name,
                    topicClass: .state,
                    scope: .global
                ) { _, _ in throw TrailError(code: .internal, message: "Not opened in this test.") }
            }
        )
        let remote = registry.restricted(to: RemoteRequestSecurityPolicy.pairedObservationTopics)
        #expect(remote.all.map(\.name) == ["devices", "fold", "rotationLock", "deviceArt", "deviceDrivers", "physicalDevicePreferences", "scenarioRun", "screenReader"])
        #expect(remote.descriptor(named: "perception") == nil)
        #expect(remote.descriptor(named: "sessions") == nil)
        #expect(registry.descriptor(named: "perception") != nil)
    }

    @Test("A physical device is used, released and rotation-locked from a paired client; forgetting it stays on the Mac")
    func physicalDeviceUseAllowed() throws {
        for operation in ["useDevice", "releaseDevice", "useDeviceOverWifi", "restartADBServer", "getDeviceRotationLock", "setDeviceRotationLock"] {
            try policy.validate(origin: nil, operationID: operation, path: nil, caller: paired)
            #expect(Self.code { try policy.validate(origin: nil, operationID: operation, path: nil, caller: pairing) } == .unauthenticated)
        }
        for operation in ["forgetDevice", "deleteDevice"] {
            #expect(Self.code { try policy.validate(origin: nil, operationID: operation, path: nil, caller: paired) } == .forbidden)
        }
    }

    @Test("A paired client ends a Scenario; starting, checking and reading one stay on the Mac")
    func scenarioRunStopAllowed() throws {
        try policy.validate(origin: nil, operationID: "cancelScenarioRun", path: nil, caller: paired)
        for operation in ["startScenarioRun", "validateScenario", "readScenarioRun"] {
            #expect(Self.code { try policy.validate(origin: nil, operationID: operation, path: nil, caller: paired) } == .forbidden)
        }
    }

    @Test("The 3D mirror's reads are allowed: screen geometry, fold, and the content-addressed model")
    func foldMirrorReadsAllowed() throws {
        for operation in ["getScreenInfo", "getDeviceFold", "changeDeviceFold", "resolveDeviceModel", "readDeviceModelAsset"] {
            #expect(RemoteRequestSecurityPolicy.pairedOperations.contains(operation))
            try policy.validate(origin: nil, operationID: operation, path: nil, caller: paired)
            // Never without a paired certificate.
            #expect(Self.code { try policy.validate(origin: nil, operationID: operation, path: nil, caller: pairing) } == .unauthenticated)
        }
        // Neighbouring reads stay closed: screenshots, perception, clipboard.
        for operation in ["captureScreenImage", "capturePerceptionSnapshot", "readClipboard"] {
            #expect(Self.code { try policy.validate(origin: nil, operationID: operation, path: nil, caller: paired) } == .forbidden)
        }
    }

    @Test("Anything outside the allowlist is forbidden, even for a paired client")
    func outsideAllowlistForbidden() {
        for operation in ["getRemoteAccess", "changeRemoteAccess", "decideRemotePairing", "shutdownDaemon", "tap"] {
            #expect(Self.code { try policy.validate(origin: nil, operationID: operation, path: nil, caller: paired) } == .forbidden)
        }
        #expect(Self.code { try policy.validate(origin: nil, operationID: nil, path: "/v0/session-holds", caller: paired) } == .forbidden)
    }

    @Test("Without a paired certificate only pairing is open")
    func pairingOnly() throws {
        try policy.validate(origin: nil, operationID: "submitRemotePairing", path: nil, caller: pairing)
        try policy.validate(origin: nil, operationID: "readRemotePairing", path: nil, caller: pairing)
        #expect(Self.code { try policy.validate(origin: nil, operationID: "listDevices", path: nil, caller: pairing) } == .unauthenticated)
        #expect(Self.code { try policy.validate(origin: nil, operationID: nil, path: "/v0/screen-streams", caller: pairing) } == .unauthenticated)
    }

    @Test("A browser Origin is refused on every route")
    func originForbidden() {
        #expect(Self.code { try policy.validate(origin: "https://evil.example", operationID: "listDevices", path: nil, caller: paired) } == .forbidden)
        #expect(Self.code { try policy.validate(origin: "null", operationID: "submitRemotePairing", path: nil, caller: pairing) } == .forbidden)
    }

    @Test("A request the remote listener did not resolve is refused")
    func missingCallerForbidden() {
        #expect(Self.code { try policy.validate(origin: nil, operationID: "listDevices", path: nil, caller: nil) } == .forbidden)
    }

    static func code(_ body: () throws -> Void) -> TrailErrorCode? {
        do { try body(); return nil } catch let error as TrailError { return error.code } catch { return nil }
    }
}

@Suite("Remote pairing")
struct RemotePairingCoordinatorTests {
    @Test("The open window's secret files a pending request with a six-digit code")
    func submitsPendingRequest() async throws {
        let coordinator = RemotePairingCoordinator()
        // A link request waits for the person (a QR one is allowed by the service as it comes in).
        let session = await coordinator.startSession(kind: .link)
        let key = P256.Signing.PrivateKey()
        let request = try await coordinator.submit(
            sessionID: session.sessionID,
            secret: session.secret,
            deviceName: "iPhone",
            deviceModel: "iPhone18,1",
            signingRequestDER: RemoteAccessTestSupport.signingRequest(for: key)
        )

        #expect(request.state == .pending)
        #expect(request.kind == .link)
        #expect(request.confirmationCode.count == 6)
        #expect(request.confirmationCode == RemotePairingCoordinator.confirmationCode(
            secret: session.secret,
            subjectPublicKeyInfoDER: Array(key.publicKey.derRepresentation)
        ))
        #expect(await coordinator.pendingRequests().map(\.requestID) == [request.requestID])
        // One device per window.
        await #expect(throws: TrailError.self) {
            _ = try await coordinator.submit(
                sessionID: session.sessionID, secret: session.secret, deviceName: "Other", deviceModel: "x",
                signingRequestDER: RemoteAccessTestSupport.signingRequest(for: P256.Signing.PrivateKey())
            )
        }
    }

    @Test("Device names lose control and format characters; a name of nothing else is refused")
    func printableNames() async throws {
        #expect(RemotePairingCoordinator.printable("Ana\u{1B}[2J\u{202E}'s iPhone\n", maximumLength: 128) == "Ana[2J's iPhone")
        #expect(RemotePairingCoordinator.printable("\u{1B}\u{7}", maximumLength: 128) == nil)
        #expect(RemotePairingCoordinator.printable(String(repeating: "a", count: 65), maximumLength: 64) == nil)

        let coordinator = RemotePairingCoordinator()
        let session = await coordinator.startSession()
        await #expect(throws: TrailError.self) {
            _ = try await coordinator.submit(
                sessionID: session.sessionID, secret: session.secret, deviceName: "\u{1B}", deviceModel: "x",
                signingRequestDER: RemoteAccessTestSupport.signingRequest(for: P256.Signing.PrivateKey())
            )
        }
        let request = try await coordinator.submit(
            sessionID: session.sessionID, secret: session.secret, deviceName: "Ana\u{1B}]0;x\u{7}", deviceModel: "iPhone18,1",
            signingRequestDER: RemoteAccessTestSupport.signingRequest(for: P256.Signing.PrivateKey())
        )
        #expect(request.deviceName == "Ana]0;x")
    }

    @Test("Five wrong secrets close the window")
    func wrongSecretsLock() async throws {
        let coordinator = RemotePairingCoordinator()
        let session = await coordinator.startSession()
        let csr = try RemoteAccessTestSupport.signingRequest(for: P256.Signing.PrivateKey())
        for _ in 0 ..< RemotePairingCoordinator.maximumFailedAttempts {
            await #expect(throws: TrailError.self) {
                _ = try await coordinator.submit(sessionID: session.sessionID, secret: "wrong", deviceName: "a", deviceModel: "b", signingRequestDER: csr)
            }
        }
        await #expect(throws: TrailError.self) {
            _ = try await coordinator.submit(sessionID: session.sessionID, secret: session.secret, deviceName: "a", deviceModel: "b", signingRequestDER: csr)
        }
        #expect(await coordinator.activeSession() == nil)
    }

    @Test("An expired window refuses its secret")
    func expiredWindow() async throws {
        let coordinator = RemotePairingCoordinator()
        let start = Date()
        let session = await coordinator.startSession(now: start)
        let csr = try RemoteAccessTestSupport.signingRequest(for: P256.Signing.PrivateKey())
        await #expect(throws: TrailError.self) {
            _ = try await coordinator.submit(
                sessionID: session.sessionID, secret: session.secret, deviceName: "a", deviceModel: "b",
                signingRequestDER: csr, now: start.addingTimeInterval(RemotePairingCoordinator.sessionLifetime + 1)
            )
        }
    }

    @Test("Guessing is rate limited across windows")
    func rateLimited() async throws {
        let coordinator = RemotePairingCoordinator()
        let csr = try RemoteAccessTestSupport.signingRequest(for: P256.Signing.PrivateKey())
        var reasons: [String] = []
        // Unknown sessions spend no budget.
        for _ in 0 ..< 50 {
            _ = try? await coordinator.submit(sessionID: "pair-unknown", secret: "x", deviceName: "a", deviceModel: "b", signingRequestDER: csr)
        }
        for _ in 0 ... RemotePairingCoordinator.maximumAttemptsPerMinute {
            let session = await coordinator.startSession()
            do {
                _ = try await coordinator.submit(sessionID: session.sessionID, secret: "wrong", deviceName: "a", deviceModel: "b", signingRequestDER: csr)
            } catch let error as TrailError {
                reasons.append(error.details.first { $0.key == "reason" }?.value ?? "")
            }
        }
        #expect(reasons.last == "pairing_rate_limited")
    }
}

@Suite("Paired remote clients")
struct RemoteClientStoreTests {
    @Test("Clients survive a restart and revoking forgets them")
    func persistAndRevoke() async throws {
        let directory = RemoteAccessTestSupport.temporaryDirectory()
        let record = RemoteAccessTestSupport.record()
        try await RemoteClientStore(directory: directory).add(record)

        let reloaded = RemoteClientStore(directory: directory)
        #expect(try await reloaded.client(keyFingerprint: record.keyFingerprint)?.clientID == record.clientID)
        #expect(try await reloaded.revoke(clientID: record.clientID))
        #expect(try await RemoteClientStore(directory: directory).list().isEmpty)
    }

    @Test("A key paired again replaces its older record, so revoking one ID leaves nothing")
    func oneRecordPerKey() async throws {
        let directory = RemoteAccessTestSupport.temporaryDirectory()
        let store = RemoteClientStore(directory: directory)
        let first = RemoteAccessTestSupport.record()
        let second = RemoteClientRecord(
            clientID: "client-again", deviceName: first.deviceName, deviceModel: first.deviceModel,
            keyFingerprint: first.keyFingerprint, certificateDER: first.certificateDER, pairedAt: Date(), lastSeenAt: nil
        )
        #expect(try await store.add(first).isEmpty)
        #expect(try await store.add(second) == [first.clientID])
        #expect(try await RemoteClientStore(directory: directory).list().map(\.clientID) == ["client-again"])
        #expect(try await store.revoke(clientID: "client-again"))
        #expect(try await store.client(keyFingerprint: first.keyFingerprint) == nil)
    }

    @Test("A request being allowed takes no second decision; refusing gives it back")
    func oneDecisionAtATime() async throws {
        let coordinator = RemotePairingCoordinator()
        let session = await coordinator.startSession()
        let request = try await coordinator.submit(
            sessionID: session.sessionID, secret: session.secret, deviceName: "iPhone", deviceModel: "iPhone18,1",
            signingRequestDER: RemoteAccessTestSupport.signingRequest(for: P256.Signing.PrivateKey())
        )
        _ = try await coordinator.beginAllowing(request.requestID)
        await #expect(throws: TrailError.self) { _ = try await coordinator.beginAllowing(request.requestID) }
        await #expect(throws: TrailError.self) {
            _ = try await coordinator.decide(requestID: request.requestID, allowed: false)
        }
        await coordinator.abandonDecision(request.requestID)
        #expect(try await coordinator.decide(requestID: request.requestID, allowed: false).state == .refused)
    }

    @Test("Turning access off ends the pairing window and the waiting requests")
    func resetOnDisable() async throws {
        let coordinator = RemotePairingCoordinator()
        let session = await coordinator.startSession()
        _ = try await coordinator.submit(
            sessionID: session.sessionID, secret: session.secret, deviceName: "iPhone", deviceModel: "iPhone18,1",
            signingRequestDER: RemoteAccessTestSupport.signingRequest(for: P256.Signing.PrivateKey())
        )
        await coordinator.reset()
        #expect(await coordinator.activeSession() == nil)
        #expect(await coordinator.pendingRequests().isEmpty)
    }

    @Test("A damaged record is ignored, not fatal")
    func damagedRecordIgnored() async throws {
        let directory = RemoteAccessTestSupport.temporaryDirectory()
        try DaemonSecureFile.prepareDirectory(directory)
        try DaemonSecureFile.writeAtomically(Data("{".utf8), to: directory.appendingPathComponent("client-bad.json"))
        #expect(try await RemoteClientStore(directory: directory).list().isEmpty)
    }
}

@Suite("Remote access through the API", .serialized)
struct RemoteAccessFlowTests {
    @Test("Pair by QR (allowed at once), read the certificate and revoke")
    func pairingFlow() async throws {
        let fixture = try await RemoteAccessTestSupport.Fixture.make(withListener: false)
        defer { await fixture.shutDown() }
        let handler = fixture.handler

        guard case let .ok(enabled) = try await handler.changeRemoteAccess(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText), body: .json(.init(enabled: true))
        )) else { Issue.record("Expected remote access to turn on."); return }
        #expect(try enabled.body.json.enabled)

        guard case let .ok(started) = try await handler.startRemotePairingSession(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText)
        )) else { Issue.record("Expected a pairing window."); return }
        let session = try started.body.json
        // The link is a universal link whose fields all sit in the fragment: nothing a server could read.
        let pairingURL = try #require(URL(string: session.pairingURL))
        #expect(pairingURL.scheme == "https" && pairingURL.host == "gettrail.dev" && pairingURL.path == "/pair")
        #expect(pairingURL.query == nil)
        let query = Dictionary(uniqueKeysWithValues: (TrailPairingLinkFormat.items(from: pairingURL) ?? []).map { ($0.name, $0.value ?? "") })
        #expect(query["s"] == session.sessionId)
        #expect(query["fp"]?.count == 64)
        let secret = try #require(query["k"])

        let key = P256.Signing.PrivateKey()
        let csr = try RemoteAccessTestSupport.signingRequest(for: key)
        let remote = DaemonRemoteRequest.Caller(client: nil, sourceAddress: "192.168.1.9")
        let ticket = try await DaemonRemoteRequest.$caller.withValue(remote) {
            try await handler.submitRemotePairing(.init(
                headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
                body: .json(.init(sessionId: session.sessionId, secret: secret, deviceName: "iPhone de Ada",
                                  deviceModel: "iPhone18,1", signingRequest: Data(csr).base64EncodedString()))
            ))
        }
        guard case let .ok(ticketResponse) = ticket else { Issue.record("Expected the pairing request in."); return }
        let requestID = try ticketResponse.body.json.requestId

        // The QR's secret is the person's act of presence: nothing waits for an answer.
        guard case let .ok(listed) = try await handler.getRemoteAccess(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText)
        )) else { Issue.record("Expected the status."); return }
        let status = try listed.body.json
        #expect(status.clients.map(\.deviceName) == ["iPhone de Ada"])
        #expect(status.pendingRequests.isEmpty)

        let outcome = try await DaemonRemoteRequest.$caller.withValue(remote) {
            try await handler.readRemotePairing(.init(
                headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText), body: .json(.init(requestId: requestID))
            ))
        }
        guard case let .ok(read) = outcome else { Issue.record("Expected the outcome."); return }
        let body = try read.body.json
        #expect(body.state == .allowed)
        let encoded = try #require(body.certificate)
        let der = try #require(Data(base64Encoded: encoded))
        let certificate = try Certificate(derEncoded: Array(der))
        #expect(certificate.publicKey == Certificate.PublicKey(key.publicKey))

        let clientID = try #require(body.clientId)
        guard case let .ok(revoked) = try await handler.revokeRemoteClient(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText), body: .json(.init(clientId: clientID))
        )) else { Issue.record("Expected the revocation."); return }
        #expect(try revoked.body.json.clients.isEmpty)
    }

    @Test("Local operations refuse remote callers; pairing refuses local ones")
    func listenerSeparation() async throws {
        let fixture = try await RemoteAccessTestSupport.Fixture.make(withListener: false)
        defer { await fixture.shutDown() }
        let remote = DaemonRemoteRequest.Caller(client: RemoteAccessTestSupport.record(), sourceAddress: nil)
        let local = try await DaemonRemoteRequest.$caller.withValue(remote) {
            try await fixture.handler.getRemoteAccess(.init(headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText)))
        }
        guard case let .default(statusCode, _) = local else { Issue.record("Expected a refusal."); return }
        #expect(statusCode == 403)

        let pairing = try await fixture.handler.readRemotePairing(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText), body: .json(.init(requestId: "req-x"))
        ))
        guard case let .default(pairingStatus, _) = pairing else { Issue.record("Expected a refusal."); return }
        #expect(pairingStatus == 403)
    }
}

@Suite("Remote listener over TLS", .serialized)
struct RemoteListenerTLSTests {
    @Test("A port another process holds moves remote access to the next free one, and the move is kept")
    func busyPortMovesToTheNextFreeOne() async throws {
        let port = RemoteAccessTestSupport.listenPort()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let holder = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: port).get()
        let fixture = try await RemoteAccessTestSupport.Fixture.make(port: port)

        let snapshot = try await fixture.service.setEnabled(true)
        let directory = fixture.identityDirectory.deletingLastPathComponent()
        let reloaded = RemoteAccessService(directory: directory, port: port, listener: nil, nameResolver: { _, _ in nil })
        let savedPort = try await reloaded.snapshot().port
        await fixture.shutDown()
        try await holder.close().get()
        try await group.shutdownGracefully()

        #expect(snapshot.listening)
        #expect(snapshot.port == port + 1)
        #expect(savedPort == port + 1)
    }

    @Test("Off by default; on, it needs a paired certificate, refuses Origin and revoked clients")
    func endToEnd() async throws {
        let port = RemoteAccessTestSupport.listenPort()
        let fixture = try await RemoteAccessTestSupport.Fixture.make(port: port)
        defer { await fixture.shutDown() }
        let listener = try #require(fixture.listener)
        #expect(await listener.isListening == false)

        _ = try await fixture.service.setEnabled(true)
        #expect(await listener.isListening)

        let identity = try DaemonRemoteIdentity.loadOrCreate(directory: fixture.identityDirectory)
        let key = P256.Signing.PrivateKey()
        let issued = try identity.issueClientCertificate(
            csrDER: RemoteAccessTestSupport.signingRequest(for: key), clientID: "client-tls"
        )
        var serializer = DER.Serializer()
        try serializer.serialize(issued)
        try await fixture.service.clients.add(RemoteClientRecord(
            clientID: "client-tls", deviceName: "iPhone", deviceModel: "iPhone18,1",
            keyFingerprint: RemoteClientStore.keyFingerprint(subjectPublicKeyInfoDER: key.publicKey.derRepresentation),
            certificateDER: Data(serializer.serializedBytes), pairedAt: Date(), lastSeenAt: nil
        ))

        let anonymous = try RemoteAccessTestSupport.TLSClient(port: port, authority: identity.authorityCertificate, certificate: nil, key: nil)
        let paired = try RemoteAccessTestSupport.TLSClient(port: port, authority: identity.authorityCertificate, certificate: issued, key: key)

        #expect(try await anonymous.status("GET", "/v0/health") == 401)
        #expect(try await paired.status("GET", "/v0/health") == 200)
        #expect(try await paired.status("GET", "/v0/health", origin: "https://evil.example") == 403)
        #expect(try await paired.status("GET", "/v0/remote-access") == 403)

        // Unpaired bodies are capped before the OpenAPI layer reads them.
        let oversized = "{\"sessionId\":\"" + String(repeating: "a", count: 20_000) + "\"}"
        #expect(try await anonymous.status("POST", "/v0/remote-pairings", body: oversized) == 413)
        #expect(try await anonymous.status("POST", "/v0/remote-pairings", body: "{}") != 413)

        // Trail Remote may be older than this Mac: it is answered in the version it asked for.
        for version in ["0.5", "0.6"] {
            #expect(try await paired.answer("GET", "/v0/health", version: version) == .init(status: 200, version: version))
        }
        let refused = try await paired.answer("GET", "/v0/health", version: "0.4")
        #expect(refused.status != 200)
        #expect(refused.version == DaemonWireProtocol.currentText)

        _ = try await fixture.service.revoke(clientID: "client-tls")
        #expect(try await paired.status("GET", "/v0/health") == 401)
        // It reads the version before the error: in any other it would say "update" instead of "forgotten".
        #expect(try await paired.answer("GET", "/v0/health", version: "0.5") == .init(status: 401, version: "0.5"))

        _ = try await fixture.service.setEnabled(false)
        #expect(await listener.isListening == false)
        await #expect(throws: (any Error).self) { _ = try await paired.status("GET", "/v0/health") }
    }
}

enum RemoteAccessTestSupport {
    /// A port for a test listener, below the system's ephemeral range (49152 and up on macOS):
    /// there, any outgoing connection of a test running alongside can take it, or the one after it.
    ///
    /// The port and the one after it were free to bind when this returned, and no other call of this
    /// process gets either of them: suites run in parallel, and a listener that finds its port taken
    /// moves to the next one, so two tests must never sit on neighbouring ports.
    static func listenPort() -> Int {
        ports.reserve { port in isFree(port) && isFree(port + 1) }
    }

    private static let ports = PortReservations()

    private static func isFree(_ port: Int) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = INADDR_ANY
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    /// Ports handed out in this process, each with its successor.
    private final class PortReservations: @unchecked Sendable {
        private let lock = NSLock()
        private var taken = Set<Int>()

        func reserve(where isFree: (Int) -> Bool) -> Int {
            lock.lock()
            defer { lock.unlock() }
            for _ in 0 ..< 1_000 {
                let port = Int.random(in: 42_000 ..< 49_000)
                guard !taken.contains(port), !taken.contains(port + 1), !taken.contains(port - 1), isFree(port) else { continue }
                taken.insert(port)
                return port
            }
            fatalError("No free listen port found in 42000..<49000 after 1000 attempts")
        }
    }

    static func record() -> RemoteClientRecord {
        RemoteClientRecord(
            clientID: "client-\(UUID().uuidString.prefix(8).lowercased())",
            deviceName: "iPhone",
            deviceModel: "iPhone18,1",
            keyFingerprint: RemoteClientStore.keyFingerprint(subjectPublicKeyInfoDER: P256.Signing.PrivateKey().publicKey.derRepresentation),
            certificateDER: Data([1]),
            pairedAt: Date(),
            lastSeenAt: nil
        )
    }

    static func signingRequest(for key: P256.Signing.PrivateKey) throws -> [UInt8] {
        let request = try CertificateSigningRequest(
            version: .v1,
            subject: try DistinguishedName { CommonName("iPhone") },
            privateKey: Certificate.PrivateKey(key),
            attributes: CertificateSigningRequest.Attributes(),
            signatureAlgorithm: .ecdsaWithSHA256
        )
        var serializer = DER.Serializer()
        try serializer.serialize(request)
        return serializer.serializedBytes
    }

    static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-remote-access-\(UUID().uuidString)", isDirectory: true)
    }

    struct Fixture {
        let application: DaemonApplication
        let service: RemoteAccessService
        let listener: RemoteHostTransport?
        let handler: DaemonOpenAPIHandler
        let identityDirectory: URL

        static func make(
            port: Int = 7_399,
            withListener: Bool = true,
            limits: RemoteConnectionLimits = .init(),
            listenAddresses: @escaping @Sendable () -> [RemoteListenAddress] = { [RemoteListenAddress(address: "127.0.0.1")] }
        ) async throws -> Fixture {
            let device = try DeviceDescriptor(
                deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "remote-device"),
                platform: .iOS,
                environment: .simulator,
                name: "Remote iPhone",
                runtime: "iOS Test",
                observedState: .started,
                bootIdentity: "remote-boot",
                observedMonotonicNanoseconds: 7
            )
            let runtimeService = try DaemonRuntimeService(
                daemonBootID: "daemon-remote-boot",
                adapters: [FakeSessionAdapter(devices: [device])],
                toolProviders: [],
                clock: FakeRuntimeClock(),
                idGenerator: FakeIDGenerator()
            )
            let application = DaemonApplication(runtimeService: runtimeService)
            let directory = temporaryDirectory()
            let transport = withListener
                ? RemoteHostTransport(
                    application: application,
                    maximumWebSocketMessageBytes: 1 << 20,
                    logger: TrailLogger(.daemon, "tests"),
                    limits: limits,
                    // Tests reach the listener on loopback and drive network changes by hand.
                    listenAddresses: listenAddresses,
                    networkChanges: { AsyncStream { _ in } }
                )
                : nil
            let service = RemoteAccessService(
                directory: directory, macName: "Test Mac", port: port, listener: transport,
                // No multicast lookup in tests: a LAN-looking origin would wait out the timeout.
                nameResolver: { _, _ in nil }
            )
            await transport?.attach(service)
            return Fixture(
                application: application,
                service: service,
                listener: transport,
                handler: DaemonOpenAPIHandler(application: application, remoteAccess: service),
                identityDirectory: directory.appendingPathComponent(DaemonRemoteIdentity.directoryName, isDirectory: true)
            )
        }

        /// Awaited, never waited on a semaphore: blocking a test's thread until another task runs
        /// starves the cooperative pool on a runner with few cores, and the whole process hangs.
        func shutDown() async {
            await listener?.stop()
            _ = await (await application.beginShutdown()).value
        }
    }

    /// A bare TLS HTTP/1.1 client: one request per connection, the status code and version back.
    struct TLSClient {
        struct Answer: Equatable {
            let status: Int
            /// `X-Trail-Protocol-Version`, absent when the listener answered before the daemon did.
            let version: String?
        }

        let port: Int
        let host: String
        let context: NIOSSLContext

        init(
            port: Int,
            host: String = "127.0.0.1",
            authority: Certificate,
            certificate: Certificate?,
            key: P256.Signing.PrivateKey?
        ) throws {
            self.port = port
            self.host = host
            var configuration = TLSConfiguration.makeClientConfiguration()
            configuration.trustRoots = .certificates([try NIOSSLCertificate(bytes: Array(authority.serializeAsPEM().pemString.utf8), format: .pem)])
            configuration.certificateVerification = .noHostnameVerification
            if let certificate, let key {
                configuration.certificateChain = [.certificate(try NIOSSLCertificate(bytes: Array(certificate.serializeAsPEM().pemString.utf8), format: .pem))]
                configuration.privateKey = .privateKey(try NIOSSLPrivateKey(bytes: Array(key.pemRepresentation.utf8), format: .pem))
            }
            context = try NIOSSLContext(configuration: configuration)
        }

        func status(_ method: String, _ path: String, origin: String? = nil, body: String? = nil) async throws -> Int {
            try await answer(method, path, origin: origin, body: body).status
        }

        func answer(
            _ method: String,
            _ path: String,
            version: String = DaemonWireProtocol.currentText,
            origin: String? = nil,
            body: String? = nil
        ) async throws -> Answer {
            let collector = ResponseCollector()
            let channel: any Channel
            do {
                channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(NIOSSLClientHandler(context: context, serverHostname: nil))
                        try channel.pipeline.syncOperations.addHandler(collector)
                    }
                }
                .connect(host: host, port: port)
                .get()
            } catch {
                collector.response.fail(error)
                throw error
            }
            var request = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nX-Trail-Protocol-Version: \(version)\r\nConnection: close\r\n"
            if let origin { request += "Origin: \(origin)\r\n" }
            if let body {
                request += "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
            } else {
                request += "\r\n"
            }
            try await channel.writeAndFlush(ByteBuffer(string: request))
            let text = try await collector.response.futureResult.get()
            guard let line = text.split(separator: "\r\n").first,
                  let code = line.split(separator: " ").dropFirst().first.flatMap({ Int($0) })
            else { throw TrailError(code: .internal, message: "No HTTP status in \(text.prefix(80))") }
            let header = "x-trail-protocol-version:"
            let answered = text.split(separator: "\r\n").first { $0.lowercased().hasPrefix(header) }
            return Answer(
                status: code,
                version: answered.map { $0.dropFirst(header.count).trimmingCharacters(in: .whitespaces) }
            )
        }
    }

    final class ResponseCollector: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        let response: EventLoopPromise<String>
        private var text = ""

        init() {
            response = MultiThreadedEventLoopGroup.singleton.next().makePromise()
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buffer = unwrapInboundIn(data)
            text += buffer.readString(length: buffer.readableBytes) ?? ""
        }

        func channelInactive(context: ChannelHandlerContext) {
            response.succeed(text)
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            if text.isEmpty { response.fail(error) } else { response.succeed(text) }
            context.close(promise: nil)
        }
    }
}
