import Crypto
import Foundation
import Testing
import TrailClient
import TrailRuntime
import X509
import TrailAPITypes
@testable import TrailDaemon

private let authorityFingerprint = Array(repeating: UInt8(7), count: 32)

private func reason(of error: any Error) -> String? {
    (error as? TrailError)?.details.first { $0.key == "reason" }?.value
}

/// The reason a throwing call refused with, nil when it did not throw a refusal.
private func refusal(_ body: () async throws -> Void) async -> String? {
    do { try await body(); return nil } catch { return reason(of: error) }
}

private func csr() throws -> [UInt8] {
    try RemoteAccessTestSupport.signingRequest(for: P256.Signing.PrivateKey())
}

@Suite("Nearby pairing: the commit-then-reveal protocol")
struct RemoteNearbyPairingCoordinatorTests {
    private func submit(
        _ coordinator: RemotePairingCoordinator,
        origin: String? = "192.168.1.20",
        key: P256.Signing.PrivateKey = P256.Signing.PrivateKey(),
        now: Date
    ) async throws -> RemotePairingCoordinator.Request {
        try await coordinator.submitNearby(
            deviceName: "iPhone de Ada",
            deviceModel: "iPhone18,1",
            signingRequestDER: RemoteAccessTestSupport.signingRequest(for: key),
            authorityFingerprint: authorityFingerprint,
            origin: origin,
            now: now
        )
    }

    private func reveal(
        _ coordinator: RemotePairingCoordinator,
        _ request: RemotePairingCoordinator.Request,
        nonce: [UInt8] = TrailRemotePairingSAS.makeNonce(),
        now: Date
    ) async throws -> RemotePairingCoordinator.Request {
        try await coordinator.reveal(
            requestID: request.requestID,
            deviceNonce: nonce,
            authorityFingerprint: authorityFingerprint,
            now: now
        )
    }

    private func ready(at now: Date) async -> RemotePairingCoordinator {
        let coordinator = RemotePairingCoordinator()
        await coordinator.markApproverPresent(now: now)
        return coordinator
    }

    @Test("The request waits for the reveal; the Mac's nonce opens its commitment and the code matches the device's")
    func commitThenReveal() async throws {
        let now = Date()
        let coordinator = await ready(at: now)
        let key = P256.Signing.PrivateKey()
        let request = try await submit(coordinator, key: key, now: now)

        #expect(request.kind == .nearby)
        #expect(request.state == .awaitingReveal)
        #expect(request.confirmationCode.isEmpty)
        #expect(request.commitment.count == 32)
        // Nothing to ask the person before the reveal.
        #expect(await coordinator.pendingRequests(now: now).isEmpty)
        // The code needs the device's nonce: allowing before the reveal finds nothing waiting.
        await #expect(throws: TrailError.self) { _ = try await coordinator.beginAllowing(request.requestID, now: now) }

        let deviceNonce = TrailRemotePairingSAS.makeNonce()
        let revealed = try await reveal(coordinator, request, nonce: deviceNonce, now: now)
        #expect(revealed.state == .pending)
        let keyHash = TrailRemotePairingSAS.keyHash(subjectPublicKeyInfoDER: key.publicKey.derRepresentation)
        #expect(TrailRemotePairingSAS.verify(
            commitment: request.commitment,
            authorityFingerprint: authorityFingerprint,
            keyHash: keyHash,
            macNonce: revealed.macNonce
        ))
        #expect(revealed.confirmationCode == (try TrailRemotePairingSAS.code(
            authorityFingerprint: authorityFingerprint,
            keyHash: keyHash,
            deviceNonce: deviceNonce,
            macNonce: revealed.macNonce
        )))
        #expect(await coordinator.pendingRequests(now: now).map(\.requestID) == [request.requestID])
    }

    @Test("A second reveal is refused, and so is one after the 30 seconds")
    func oneReveal() async throws {
        let now = Date()
        let coordinator = await ready(at: now)
        let request = try await submit(coordinator, now: now)
        _ = try await reveal(coordinator, request, now: now)
        #expect(await refusal { _ = try await reveal(coordinator, request, now: now) } == "pairing_reveal_repeated")

        await coordinator.markApproverPresent(now: now.addingTimeInterval(200))
        let late = try await submit(coordinator, origin: "192.168.1.21", now: now.addingTimeInterval(200))
        let after = now.addingTimeInterval(200 + RemotePairingCoordinator.nearbyRevealLifetime + 1)
        #expect(await refusal { _ = try await reveal(coordinator, late, now: after) } == "pairing_reveal_expired")
        #expect(await coordinator.request(late.requestID, now: after)?.state == .expired)
    }

    @Test("A nonce that is not 32 bytes is invalid and leaves the request waiting for a good one")
    func nonceLength() async throws {
        let now = Date()
        let coordinator = await ready(at: now)
        let request = try await submit(coordinator, now: now)
        await #expect(throws: TrailError.self) { _ = try await reveal(coordinator, request, nonce: [1, 2, 3], now: now) }
        #expect(try await reveal(coordinator, request, now: now).state == .pending)
    }

    @Test("A revealed request waits 120 seconds for the person, then expires")
    func approvalLifetime() async throws {
        let now = Date()
        let coordinator = await ready(at: now)
        let request = try await submit(coordinator, now: now)
        _ = try await reveal(coordinator, request, now: now)
        #expect(await coordinator.request(request.requestID, now: now.addingTimeInterval(119))?.state == .pending)
        #expect(await coordinator.request(request.requestID, now: now.addingTimeInterval(121))?.state == .expired)
    }

    @Test("Only one nearby request at a time; the QR is independent of the slot")
    func busySlot() async throws {
        let now = Date()
        let coordinator = await ready(at: now)
        let first = try await submit(coordinator, origin: "192.168.1.20", now: now)
        #expect(await refusal { _ = try await submit(coordinator, origin: "192.168.1.21", now: now) } == "pairing_nearby_busy")
        _ = try await reveal(coordinator, first, now: now)
        #expect(await refusal { _ = try await submit(coordinator, origin: "192.168.1.21", now: now) } == "pairing_nearby_busy")

        let window = await coordinator.startSession(kind: .qr, now: now)
        let qr = try await coordinator.submit(
            sessionID: window.sessionID, secret: window.secret, deviceName: "iPad", deviceModel: "iPad1,1",
            signingRequestDER: csr(), origin: "192.168.1.22", now: now
        )
        #expect(qr.kind == .qr)

        // The slot frees when the request ends.
        _ = try await coordinator.decide(requestID: first.requestID, allowed: false, now: now)
        _ = try await submit(coordinator, origin: "192.168.1.21", now: now)
    }

    @Test("Three nearby requests per source address every ten minutes")
    func perAddressLimit() async throws {
        let now = Date()
        let coordinator = await ready(at: now)
        for index in 0 ..< RemotePairingCoordinator.maximumNearbyRequestsPerAddress {
            let request = try await submit(coordinator, origin: "192.168.1.20", now: now)
            _ = try await reveal(coordinator, request, now: now)
            // Allowed ones clear the strikes, so only the address budget is under test.
            _ = try await coordinator.beginAllowing(request.requestID, now: now)
            _ = try await coordinator.decide(requestID: request.requestID, allowed: true, clientID: "c\(index)", now: now)
        }
        #expect(await refusal { _ = try await submit(coordinator, origin: "192.168.1.20", now: now) } == "pairing_rate_limited")
        // Another address is not affected.
        _ = try await submit(coordinator, origin: "192.168.1.21", now: now)

        // The window slides: ten minutes later the first address is accepted again.
        let later = now.addingTimeInterval(RemotePairingCoordinator.nearbyAddressWindow + 1)
        await coordinator.markApproverPresent(now: later)
        _ = try await submit(coordinator, origin: "192.168.1.20", now: later)
    }

    @Test("Nearby attempts have their own per-minute budget and never spend the QR's")
    func nearbyMinuteBudget() async throws {
        let now = Date()
        let coordinator = await ready(at: now)
        var last: String?
        for index in 0 ... RemotePairingCoordinator.maximumAttemptsPerMinute {
            // Malformed requests are refused, but each one is an attempt.
            last = await refusal {
                _ = try await coordinator.submitNearby(
                    deviceName: "x", deviceModel: "y", signingRequestDER: [1],
                    authorityFingerprint: authorityFingerprint, origin: "10.0.0.\(index)", now: now
                )
            }
        }
        #expect(last == "pairing_rate_limited")
        let window = await coordinator.startSession(kind: .qr, now: now)
        _ = try await coordinator.submit(
            sessionID: window.sessionID, secret: window.secret, deviceName: "iPad", deviceModel: "iPad1,1",
            signingRequestDER: csr(), now: now
        )
    }

    @Test("Three refusals or expirations in a row pause nearby pairing; the QR goes on and Resume lifts it")
    func pauseAfterRefusals() async throws {
        let now = Date()
        let coordinator = await ready(at: now)
        for index in 0 ..< RemotePairingCoordinator.nearbyFailuresBeforePause {
            let request = try await submit(coordinator, origin: "192.168.1.\(index + 30)", now: now)
            _ = try await reveal(coordinator, request, now: now)
            _ = try await coordinator.decide(requestID: request.requestID, allowed: false, now: now)
        }
        #expect(await refusal { _ = try await submit(coordinator, origin: "192.168.1.99", now: now) } == "pairing_nearby_paused")
        let state = await coordinator.nearbyState(now: now)
        #expect(!state.accepting)
        #expect(state.pausedUntil == now.addingTimeInterval(RemotePairingCoordinator.nearbyPauseDuration))

        let window = await coordinator.startSession(kind: .qr, now: now)
        _ = try await coordinator.submit(
            sessionID: window.sessionID, secret: window.secret, deviceName: "iPad", deviceModel: "iPad1,1",
            signingRequestDER: csr(), now: now
        )

        await coordinator.resumeNearby(now: now)
        #expect(await coordinator.nearbyState(now: now).accepting)
        _ = try await submit(coordinator, origin: "192.168.1.99", now: now)
    }

    @Test("Requests the person saw and let expire count as strikes; an allowed one clears them")
    func expirationsAndSuccess() async throws {
        let now = Date()
        let coordinator = await ready(at: now)
        // Two ignored prompts, then an allowed request, then two more: no pause.
        var clock = now
        func ignore(_ origin: String) async throws {
            let request = try await submit(coordinator, origin: origin, now: clock)
            _ = try await reveal(coordinator, request, now: clock)
            try await coordinator.markShown(requestID: request.requestID, now: clock)
            clock = clock.addingTimeInterval(RemotePairingCoordinator.nearbyApprovalLifetime + 1)
            await coordinator.markApproverPresent(now: clock)
        }
        try await ignore("10.0.0.1")
        try await ignore("10.0.0.2")
        let good = try await submit(coordinator, origin: "10.0.0.3", now: clock)
        _ = try await reveal(coordinator, good, now: clock)
        _ = try await coordinator.beginAllowing(good.requestID, now: clock)
        _ = try await coordinator.decide(requestID: good.requestID, allowed: true, clientID: "c", now: clock)
        try await ignore("10.0.0.4")
        try await ignore("10.0.0.5")
        #expect(await coordinator.nearbyState(now: clock).pausedUntil == nil)
        // The third in a row pauses.
        try await ignore("10.0.0.6")
        #expect(await coordinator.nearbyState(now: clock).pausedUntil != nil)
    }

    @Test("Revealed but never shown requests are no strike; marking shown is idempotent and only for waiting requests")
    func shownGatesStrikes() async throws {
        let now = Date()
        let coordinator = await ready(at: now)
        var clock = now
        // No approver put the prompt up: the person never saw it, so expiring is no strike.
        for round in 0 ..< 6 {
            let request = try await submit(coordinator, origin: "10.1.0.\(round + 1)", now: clock)
            _ = try await reveal(coordinator, request, now: clock)
            #expect(await coordinator.request(request.requestID, now: clock)?.isShown == false)
            clock = clock.addingTimeInterval(RemotePairingCoordinator.nearbyApprovalLifetime + 1)
            await coordinator.markApproverPresent(now: clock)
            #expect(await coordinator.nearbyState(now: clock).pausedUntil == nil)
        }
        // Marking shown keeps the first time, and an unrevealed or unknown request is refused.
        let request = try await submit(coordinator, origin: "10.1.1.1", now: clock)
        await #expect(throws: TrailError.self) { try await coordinator.markShown(requestID: request.requestID, now: clock) }
        _ = try await reveal(coordinator, request, now: clock)
        let first = try await coordinator.markShown(requestID: request.requestID, now: clock)
        let later = clock.addingTimeInterval(5)
        let second = try await coordinator.markShown(requestID: request.requestID, now: later)
        #expect(first.shownAt == clock && second.shownAt == clock)
        await #expect(throws: TrailError.self) { try await coordinator.markShown(requestID: "req-unknown", now: later) }
    }

    @Test("Requests that expire unrevealed are no strike: one host cannot keep nearby paused")
    func unrevealedRequestsNeverPause() async throws {
        let now = Date()
        let coordinator = await ready(at: now)
        var clock = now
        // Many rounds from fresh addresses: submit, never reveal, expire. No prompt was ever shown.
        for round in 0 ..< 12 {
            let origin = round.isMultiple(of: 2) ? "fd00:1:\(round)::1" : "192.168.1.\(round + 40)"
            _ = try await submit(coordinator, origin: origin, now: clock)
            clock = clock.addingTimeInterval(RemotePairingCoordinator.nearbyRevealLifetime + 1)
            await coordinator.markApproverPresent(now: clock)
            #expect(await coordinator.nearbyState(now: clock).pausedUntil == nil)
        }
        // And a request is still accepted from a fresh address.
        _ = try await submit(coordinator, origin: "192.168.1.200", now: clock)
    }

    @Test("A busy request does not spend the minute budget")
    func busyDoesNotSpendBudget() async throws {
        let now = Date()
        let coordinator = await ready(at: now)
        _ = try await submit(coordinator, origin: "192.168.1.1", now: now)
        for index in 0 ..< RemotePairingCoordinator.maximumAttemptsPerMinute * 2 {
            #expect(await refusal { _ = try await submit(coordinator, origin: "10.1.0.\(index)", now: now) } == "pairing_nearby_busy")
        }
        let later = now.addingTimeInterval(RemotePairingCoordinator.nearbyRevealLifetime + 1)
        await coordinator.markApproverPresent(now: later)
        _ = try await submit(coordinator, origin: "192.168.1.9", now: later)
    }

    @Test("IPv6 addresses share a budget per /64, IPv4-mapped ones count as IPv4")
    func ipv6Buckets() async throws {
        #expect(RemotePairingCoordinator.originBucket("fd00:1:2:3::1") == RemotePairingCoordinator.originBucket("fd00:1:2:3:aaaa:bbbb:cccc:dddd%en0"))
        #expect(RemotePairingCoordinator.originBucket("fd00:1:2:3::1") != RemotePairingCoordinator.originBucket("fd00:1:2:4::1"))
        #expect(RemotePairingCoordinator.originBucket("::ffff:192.168.1.5") == "192.168.1.5")
        #expect(RemotePairingCoordinator.originBucket(nil) == "unknown")
        let now = Date()
        let coordinator = await ready(at: now)
        for index in 0 ..< RemotePairingCoordinator.maximumNearbyRequestsPerAddress {
            let request = try await submit(coordinator, origin: "fd00:1:2:3::\(index + 1)", now: now)
            _ = try await reveal(coordinator, request, now: now)
            _ = try await coordinator.beginAllowing(request.requestID, now: now)
            _ = try await coordinator.decide(requestID: request.requestID, allowed: true, clientID: "c\(index)", now: now)
        }
        #expect(await refusal { _ = try await submit(coordinator, origin: "fd00:1:2:3::99", now: now) } == "pairing_rate_limited")
    }

    @Test("Availability timers leave the table once they ran")
    func timersAreCleaned() async throws {
        let coordinator = RemotePairingCoordinator()
        await coordinator.setAvailabilityObserver { _ in }
        await coordinator.markApproverPresent(now: Date())
        #expect(await coordinator.availabilityTimerCount == 1)
        await coordinator.reset()
        #expect(await coordinator.availabilityTimerCount == 0)
    }

    @Test("Without an approver there is no nearby pairing, and presence lasts ten seconds")
    func approverPresence() async throws {
        let now = Date()
        let coordinator = RemotePairingCoordinator()
        #expect(await refusal { _ = try await submit(coordinator, now: now) } == "pairing_no_approver")
        await coordinator.markApproverPresent(now: now)
        #expect(await coordinator.nearbyState(now: now.addingTimeInterval(9)).accepting)
        let stale = now.addingTimeInterval(RemotePairingCoordinator.approverPresenceWindow + 1)
        #expect(!(await coordinator.nearbyState(now: stale).accepting))
        #expect(await refusal { _ = try await submit(coordinator, now: stale) } == "pairing_no_approver")
    }

    @Test("Turning remote access off expires waiting nearby requests and forgets the approver")
    func resetExpiresRequests() async throws {
        let now = Date()
        let coordinator = await ready(at: now)
        let waiting = try await submit(coordinator, origin: "192.168.1.20", now: now)
        await coordinator.reset()
        #expect(await coordinator.request(waiting.requestID, now: now)?.state == .expired)

        await coordinator.markApproverPresent(now: now)
        let revealed = try await submit(coordinator, origin: "192.168.1.21", now: now)
        _ = try await reveal(coordinator, revealed, now: now)
        await coordinator.reset()
        #expect(await coordinator.request(revealed.requestID, now: now)?.state == .expired)
        #expect(await coordinator.pendingRequests(now: now).isEmpty)
        #expect(await refusal { _ = try await submit(coordinator, origin: "192.168.1.22", now: now) } == "pairing_no_approver")
        // Switching off is not the person ignoring requests: no pause.
        #expect(await coordinator.nearbyState(now: now).pausedUntil == nil)
    }

    @Test("The observer hears when nearby pairing becomes available")
    func availabilityObserver() async throws {
        let heard = HeardValues()
        let coordinator = RemotePairingCoordinator()
        await coordinator.setAvailabilityObserver { await heard.add($0) }
        await coordinator.markApproverPresent(now: Date())
        await coordinator.markApproverPresent(now: Date())
        #expect(await heard.values == [true])
    }
}

private actor HeardValues {
    private(set) var values: [Bool] = []
    func add(_ value: Bool) { values.append(value) }
}

@Suite("Pairing code vectors")
struct RemotePairingVectorsTests {
    private struct Vector: Decodable {
        let name: String
        let fp: String
        let kh: String
        let np: String
        let nm: String
        let commitment: String
        let code: String
    }

    private struct VectorFile: Decodable { let vectors: [Vector] }

    @Test("The daemon computes the same commitments and codes as the shared vectors the device is tested with")
    func sharedVectors() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Support/pairing-sas-vectors.json")
        let vectors = try JSONDecoder().decode(VectorFile.self, from: Data(contentsOf: url)).vectors
        #expect(vectors.count >= 2)
        for vector in vectors {
            let fp = try #require(TrailRemotePairingSAS.bytes(hex: vector.fp))
            let kh = try #require(TrailRemotePairingSAS.bytes(hex: vector.kh))
            let np = try #require(TrailRemotePairingSAS.bytes(hex: vector.np))
            let nm = try #require(TrailRemotePairingSAS.bytes(hex: vector.nm))
            let commitment = try TrailRemotePairingSAS.commitment(authorityFingerprint: fp, keyHash: kh, macNonce: nm)
            #expect(commitment.map { String(format: "%02x", $0) }.joined() == vector.commitment, "\(vector.name)")
            #expect(
                try TrailRemotePairingSAS.code(authorityFingerprint: fp, keyHash: kh, deviceNonce: np, macNonce: nm)
                    == vector.code,
                "\(vector.name)"
            )
        }
    }
}

@Suite("Pairing through the API: QR direct, link and nearby", .serialized)
struct RemotePairingKindsTests {
    private let remote = DaemonRemoteRequest.Caller(client: nil, sourceAddress: "192.168.1.9")

    private func enabled() async throws -> RemoteAccessTestSupport.Fixture {
        let fixture = try await RemoteAccessTestSupport.Fixture.make(withListener: false)
        _ = try await fixture.service.setEnabled(true)
        return fixture
    }

    private func secret(of url: String) throws -> (sessionID: String, secret: String) {
        let query = Dictionary(uniqueKeysWithValues: (URL(string: url).flatMap(TrailPairingLinkFormat.items(from:)) ?? []).map { ($0.name, $0.value ?? "") })
        return (try #require(query["s"]), try #require(query["k"]))
    }

    @Test("A QR secret pairs directly and is recorded for the Mac's notice; a link secret waits for the code")
    func qrDirectVersusLinkPending() async throws {
        let fixture = try await enabled()
        defer { await fixture.shutDown() }
        let service = fixture.service

        let qrWindow = try await service.openPairingSession(kind: .qr)
        let linkWindow = try await service.openPairingSession(kind: .link)
        let qr = try secret(of: qrWindow.url)
        let link = try secret(of: linkWindow.url)
        // Distinct secrets and windows; copying the link did not close the QR.
        #expect(qr.secret != link.secret)
        #expect(qr.sessionID != link.sessionID)
        #expect(await service.pairing.activeSession(kind: .qr)?.sessionID == qr.sessionID)
        // The status shows the QR's window only: the link secret never appears in it.
        let status = try await service.snapshot()
        #expect(status.pairingSession?.sessionID == qr.sessionID)
        #expect(status.pairingURL?.contains(link.secret) == false)

        // QR: allowed at once, certificate issued, device saved, notice recorded.
        let direct = try await service.submitPairing(
            sessionID: qr.sessionID, secret: qr.secret, deviceName: "iPhone", deviceModel: "iPhone18,1",
            signingRequestDER: csr(), origin: "192.168.1.9"
        )
        #expect(direct.kind == .qr)
        #expect(direct.state == .allowed)
        #expect(direct.certificateDER != nil)
        let afterQR = try await service.snapshot()
        #expect(afterQR.clients.map(\.deviceName) == ["iPhone"])
        #expect(afterQR.pendingRequests.isEmpty)
        #expect(afterQR.recentDirectPairings.map(\.requestID) == [direct.requestID])
        #expect(afterQR.recentDirectPairings.first?.origin == "192.168.1.9")

        // Link: waits, with its code, until the person answers.
        let waiting = try await service.submitPairing(
            sessionID: link.sessionID, secret: link.secret, deviceName: "iPad", deviceModel: "iPad1,1",
            signingRequestDER: csr(), origin: "192.168.1.10"
        )
        #expect(waiting.kind == .link)
        #expect(waiting.state == .pending)
        let afterLink = try await service.snapshot()
        #expect(afterLink.clients.count == 1)
        #expect(afterLink.pendingRequests.map(\.kind) == [.link])

        let wrong = waiting.confirmationCode == "000000" ? "000001" : "000000"
        #expect(await refusal { _ = try await service.decide(requestID: waiting.requestID, allow: true, code: wrong) }
            == "pairing_code_mismatch")
        #expect(try await service.snapshot().clients.count == 1)
        let allowed = try await service.decide(requestID: waiting.requestID, allow: true, code: waiting.confirmationCode)
        #expect(allowed.clients.count == 2)
    }

    @Test("Forgetting a device that paired by QR drops its notice")
    func forgetDropsNotice() async throws {
        let fixture = try await enabled()
        defer { await fixture.shutDown() }
        let window = try await fixture.service.openPairingSession(kind: .qr)
        let qr = try secret(of: window.url)
        let direct = try await fixture.service.submitPairing(
            sessionID: qr.sessionID, secret: qr.secret, deviceName: "iPhone", deviceModel: "iPhone18,1",
            signingRequestDER: csr(), origin: nil
        )
        let clientID = try #require(direct.clientID)
        let afterRevoke = try await fixture.service.revoke(clientID: clientID)
        #expect(afterRevoke.recentDirectPairings.isEmpty)
    }

    @Test("Opening a window needs remote access on")
    func windowNeedsAccess() async throws {
        let fixture = try await RemoteAccessTestSupport.Fixture.make(withListener: false)
        defer { await fixture.shutDown() }
        await #expect(throws: TrailError.self) { _ = try await fixture.service.openPairingSession(kind: .link) }
    }

    @Test("Nearby pairing over the handler agrees with the device's computation, end to end")
    func nearbyEndToEnd() async throws {
        let fixture = try await enabled()
        defer { await fixture.shutDown() }
        let handler = fixture.handler
        let version = DaemonWireProtocol.currentText

        // The Desktop reads the status as an approver.
        guard case let .ok(read) = try await handler.getRemoteAccess(.init(
            query: .init(approver: true), headers: .init(xTrailProtocolVersion: version)
        )) else { Issue.record("Expected the status."); return }
        let status = try read.body.json
        #expect(status.nearbyPairing?.accepting == true)
        let fingerprint = try #require(TrailRemotePairingSAS.bytes(hex: status.fingerprint))

        // Step 1.
        let key = P256.Signing.PrivateKey()
        let signingRequest = try Data(RemoteAccessTestSupport.signingRequest(for: key)).base64EncodedString()
        let ticket: Components.Schemas.RemoteNearbyPairingTicket = try await DaemonRemoteRequest.$caller.withValue(remote) {
            guard case let .ok(response) = try await handler.submitNearbyPairing(.init(
                headers: .init(xTrailProtocolVersion: version),
                body: .json(.init(deviceName: "iPhone de Ada", deviceModel: "iPhone18,1", signingRequest: signingRequest))
            )) else { throw TrailError(code: .internal, message: "Expected the nearby ticket.") }
            return try response.body.json
        }
        #expect(ticket.macName == "Test Mac")
        #expect(ticket.daemonId == status.daemonId)
        let commitment = try #require(Data(base64Encoded: ticket.commitment))
        // Not yet pending for the person: the reveal has not come.
        #expect(try await fixture.service.snapshot().pendingRequests.isEmpty)
        let early = try await DaemonRemoteRequest.$caller.withValue(remote) {
            try await handler.readRemotePairing(.init(
                headers: .init(xTrailProtocolVersion: version), body: .json(.init(requestId: ticket.requestId))
            ))
        }
        guard case let .ok(earlyRead) = early else { Issue.record("Expected a read."); return }
        #expect(try earlyRead.body.json.state == .awaitingReveal)

        // Step 2.
        let deviceNonce = TrailRemotePairingSAS.makeNonce()
        let revealed: Components.Schemas.RemoteNearbyPairingRevealed = try await DaemonRemoteRequest.$caller.withValue(remote) {
            guard case let .ok(response) = try await handler.revealNearbyPairing(.init(
                headers: .init(xTrailProtocolVersion: version),
                body: .json(.init(requestId: ticket.requestId, deviceNonce: Data(deviceNonce).base64EncodedString()))
            )) else { throw TrailError(code: .internal, message: "Expected the Mac's nonce.") }
            return try response.body.json
        }
        let macNonce = Array(try #require(Data(base64Encoded: revealed.macNonce)))
        let keyHash = TrailRemotePairingSAS.keyHash(subjectPublicKeyInfoDER: key.publicKey.derRepresentation)
        // The device's checks.
        #expect(TrailRemotePairingSAS.verify(
            commitment: Array(commitment), authorityFingerprint: fingerprint, keyHash: keyHash, macNonce: macNonce
        ))
        let deviceCode = try TrailRemotePairingSAS.code(
            authorityFingerprint: fingerprint, keyHash: keyHash, deviceNonce: deviceNonce, macNonce: macNonce
        )

        // A second reveal is refused.
        let again = try await DaemonRemoteRequest.$caller.withValue(remote) {
            try await handler.revealNearbyPairing(.init(
                headers: .init(xTrailProtocolVersion: version),
                body: .json(.init(requestId: ticket.requestId, deviceNonce: Data(deviceNonce).base64EncodedString()))
            ))
        }
        guard case let .default(statusCode, _) = again else { Issue.record("Expected a refusal."); return }
        #expect(statusCode == 403)

        // What the Desktop sees.
        let pending = try #require(try await fixture.service.snapshot().pendingRequests.first)
        #expect(pending.kind == .nearby)
        #expect(pending.origin == "192.168.1.9")
        #expect(pending.confirmationCode == deviceCode)
        guard case let .ok(listed) = try await handler.getRemoteAccess(.init(
            query: .init(), headers: .init(xTrailProtocolVersion: version)
        )) else { Issue.record("Expected the status."); return }
        let listedRequest = try #require(try listed.body.json.pendingRequests.first)
        #expect(listedRequest.kind == .nearby)
        #expect(listedRequest.origin == "192.168.1.9")
        #expect(listedRequest.confirmationCode == deviceCode)

        // Allowing with a wrong code leaves it waiting; the right one pairs.
        let wrong = deviceCode == "000000" ? "000001" : "000000"
        guard case let .default(wrongStatus, _) = try await handler.decideRemotePairing(.init(
            headers: .init(xTrailProtocolVersion: version),
            body: .json(.init(requestId: ticket.requestId, decision: .allow, code: wrong))
        )) else { Issue.record("Expected a refusal."); return }
        #expect(wrongStatus == 403)
        guard case .ok = try await handler.decideRemotePairing(.init(
            headers: .init(xTrailProtocolVersion: version),
            body: .json(.init(requestId: ticket.requestId, decision: .allow, code: deviceCode))
        )) else { Issue.record("Expected the request allowed."); return }

        let outcome = try await DaemonRemoteRequest.$caller.withValue(remote) {
            try await handler.readRemotePairing(.init(
                headers: .init(xTrailProtocolVersion: version), body: .json(.init(requestId: ticket.requestId))
            ))
        }
        guard case let .ok(done) = outcome else { Issue.record("Expected the outcome."); return }
        let body = try done.body.json
        #expect(body.state == .allowed)
        let encoded = try #require(body.certificate)
        let der = try #require(Data(base64Encoded: encoded))
        #expect(try Certificate(derEncoded: Array(der)).publicKey == Certificate.PublicKey(key.publicKey))
    }

    @Test("Nearby routes need the remote listener and an approver")
    func gating() async throws {
        let fixture = try await enabled()
        defer { await fixture.shutDown() }
        let handler = fixture.handler
        let signingRequest = try Data(RemoteAccessTestSupport.signingRequest(for: P256.Signing.PrivateKey())).base64EncodedString()
        func submit(_ version: String, caller: DaemonRemoteRequest.Caller?) async throws -> Int {
            let output = try await DaemonRemoteRequest.$caller.withValue(caller) {
                try await handler.submitNearbyPairing(.init(
                    headers: .init(xTrailProtocolVersion: version),
                    body: .json(.init(deviceName: "iPhone", deviceModel: "iPhone18,1", signingRequest: signingRequest))
                ))
            }
            if case .ok = output { return 200 }
            if case let .default(code, _) = output { return code }
            return 0
        }
        // Local listener: refused.
        #expect(try await submit(DaemonWireProtocol.currentText, caller: nil) == 403)
        // No approver yet.
        #expect(try await submit(DaemonWireProtocol.currentText, caller: remote) == 403)
    }

    @Test("The status never carries a pairing window's URL")
    func statusKeepsNoSecret() async throws {
        let fixture = try await enabled()
        defer { await fixture.shutDown() }
        guard case let .ok(qr) = try await fixture.handler.startRemotePairingSession(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText)
        )) else { Issue.record("Expected a window."); return }
        let secret = try #require(
            URL(string: try qr.body.json.pairingURL).flatMap(TrailPairingLinkFormat.items(from:))?.first { $0.name == "k" }?.value
        )
        guard case let .ok(current) = try await fixture.handler.getRemoteAccess(.init(
            query: .init(approver: true), headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText)
        )) else { Issue.record("Expected the status."); return }
        let status = try current.body.json
        #expect(status.pairingSession == nil)
        #expect(!String(decoding: try JSONEncoder().encode(status), as: UTF8.self).contains(secret))
        // The window itself is open: only its URL stays with whoever opened it.
        #expect(await fixture.service.pairing.activeSession(kind: .qr) != nil)
    }

    @Test("Without a body the pairing window is the QR's; a link window carries its kind")
    func windowKinds() async throws {
        let fixture = try await enabled()
        defer { await fixture.shutDown() }
        guard case let .ok(qr) = try await fixture.handler.startRemotePairingSession(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText)
        )) else { Issue.record("Expected a window."); return }
        #expect(try qr.body.json.kind == .qr)
        guard case let .ok(link) = try await fixture.handler.startRemotePairingSession(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText), body: .json(.init(kind: .link))
        )) else { Issue.record("Expected a window."); return }
        #expect(try link.body.json.kind == .link)
        #expect(try link.body.json.sessionId != qr.body.json.sessionId)
    }
}
