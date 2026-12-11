// Remote access (pinned TLS, client identity) is a Mac and iPhone feature.
#if canImport(Security)
import Crypto
import Foundation
import Security
import Testing
import TrailClient
@testable import TrailDaemon

@Suite("Trail Remote client against the remote listener")
struct RemoteClientEndToEndTests {
    @Test("TrailClient(remote:) pairs by the copied link through the pinned listener and reads its certificate once allowed")
    func pairsThroughTrailClient() async throws {
        let port = Int.random(in: 42_000 ..< 52_000)
        let fixture = try await RemoteAccessTestSupport.Fixture.make(port: port)
        defer { await fixture.shutDown() }
        _ = try await fixture.service.setEnabled(true)
        let snapshot = try await fixture.service.snapshot()
        // The link secret waits for the code and the person; the QR's would pair directly.
        let opened = try await fixture.service.openPairingSession(kind: .link)
        let link = try #require(URL(string: opened.url).flatMap(TrailPairingLinkFormat.items(from:)))
        func item(_ name: String) throws -> String { try #require(link.first { $0.name == name }?.value) }

        let client = TrailClient(remote: TrailRemoteEndpoint(
            host: "127.0.0.1", port: port, authorityFingerprint: snapshot.fingerprint, clientIdentity: nil
        ))
        // A Security-framework key, as the Secure Enclave one is on the device.
        var error: Unmanaged<CFError>?
        let key = try #require(SecKeyCreateRandomKey([
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
        ] as CFDictionary, &error))
        let csr = try TrailRemotePairingRequestBuilder.signingRequest(privateKey: key, commonName: "Test iPhone")
        let ticket = try await client.submitRemotePairing(
            sessionID: try item("s"),
            secret: try item("k"),
            deviceName: "Test iPhone",
            deviceModel: "iPhone18,1",
            signingRequestDER: csr
        )
        // The device computes the same code the Mac shows.
        #expect(ticket.confirmationCode == TrailRemotePairingRequestBuilder.confirmationCode(
            secret: try item("k"),
            subjectPublicKeyInfoDER: try TrailRemotePairingRequestBuilder.subjectPublicKeyInfo(privateKey: key)
        ))
        #expect(ticket.kind == .link)
        #expect(try await client.readRemotePairing(requestID: ticket.requestID).state == .pending)

        _ = try await fixture.service.decide(requestID: ticket.requestID, allow: true, code: ticket.confirmationCode)
        let outcome = try await client.readRemotePairing(requestID: ticket.requestID)
        #expect(outcome.state == .allowed)
        #expect(outcome.clientID != nil)
        #expect(outcome.certificateDER?.isEmpty == false)

        // Unpaired, nothing else answers.
        await #expect(throws: TrailClientError.self) { _ = try await client.devices() }
    }

    @Test("A device that scans the QR is paired at once, with no code and no approval")
    func qrPairsDirectly() async throws {
        let port = Int.random(in: 42_000 ..< 52_000)
        let fixture = try await RemoteAccessTestSupport.Fixture.make(port: port)
        defer { await fixture.shutDown() }
        _ = try await fixture.service.setEnabled(true)
        let snapshot = try await fixture.service.startPairing()
        let link = try #require(snapshot.pairingURL.flatMap(URL.init(string:)).flatMap(TrailPairingLinkFormat.items(from:)))
        func item(_ name: String) throws -> String { try #require(link.first { $0.name == name }?.value) }
        let client = TrailClient(remote: TrailRemoteEndpoint(
            host: "127.0.0.1", port: port, authorityFingerprint: snapshot.fingerprint, clientIdentity: nil
        ))
        let key = try Self.makeKey()
        let ticket = try await client.submitRemotePairing(
            sessionID: try item("s"), secret: try item("k"), deviceName: "Scanner", deviceModel: "iPhone18,1",
            signingRequestDER: try TrailRemotePairingRequestBuilder.signingRequest(privateKey: key, commonName: "Scanner")
        )
        #expect(ticket.kind == .qr)
        let outcome = try await client.readRemotePairing(requestID: ticket.requestID)
        #expect(outcome.state == .allowed)
        #expect(outcome.certificateDER?.isEmpty == false)
        // The issued certificate certifies this device's key and no other.
        let certificate = try #require(outcome.certificateDER)
        let spki = try TrailRemotePairingRequestBuilder.subjectPublicKeyInfo(privateKey: key)
        #expect(TrailRemotePairingRequestBuilder.certificate(certificate, certifies: spki))
        let other = try TrailRemotePairingRequestBuilder.subjectPublicKeyInfo(privateKey: try Self.makeKey())
        #expect(!TrailRemotePairingRequestBuilder.certificate(certificate, certifies: other))
        #expect(!TrailRemotePairingRequestBuilder.certificate(Data([1, 2, 3]), certifies: spki))
        let status = try await fixture.service.snapshot()
        #expect(status.recentDirectPairings.map(\.deviceName) == ["Scanner"])
        #expect(status.pendingRequests.isEmpty)
    }

    @Test("Nearby pairing through TrailClient over TLS: commit, reveal, the same code on both sides, then allowed")
    func nearbyThroughTrailClient() async throws {
        let port = Int.random(in: 42_000 ..< 52_000)
        let fixture = try await RemoteAccessTestSupport.Fixture.make(port: port)
        defer { await fixture.shutDown() }
        _ = try await fixture.service.setEnabled(true)
        let fingerprint = try await fixture.service.snapshot().fingerprint
        let client = TrailClient(remote: TrailRemoteEndpoint(
            host: "127.0.0.1", port: port, authorityFingerprint: fingerprint, clientIdentity: nil
        ))
        let key = try Self.makeKey()

        // No approver: the device is told so.
        await #expect(throws: TrailClientError.self) {
            _ = try await client.submitNearbyPairing(
                deviceName: "Nearby", deviceModel: "iPhone18,1",
                signingRequestDER: try TrailRemotePairingRequestBuilder.signingRequest(privateKey: key, commonName: "Nearby")
            )
        }

        await fixture.service.noteApprover()
        let ticket = try await client.submitNearbyPairing(
            deviceName: "Nearby", deviceModel: "iPhone18,1",
            signingRequestDER: try TrailRemotePairingRequestBuilder.signingRequest(privateKey: key, commonName: "Nearby")
        )
        #expect(ticket.macName == "Test Mac")
        #expect(try await client.readRemotePairing(requestID: ticket.requestID).state == .awaitingReveal)

        let deviceNonce = TrailRemotePairingSAS.makeNonce()
        let macNonce = Array(try await client.revealNearbyPairing(requestID: ticket.requestID, deviceNonce: Data(deviceNonce)))
        let fp = try #require(TrailRemotePairingSAS.bytes(hex: fingerprint))
        let kh = TrailRemotePairingSAS.keyHash(
            subjectPublicKeyInfoDER: try TrailRemotePairingRequestBuilder.subjectPublicKeyInfo(privateKey: key)
        )
        #expect(TrailRemotePairingSAS.verify(
            commitment: Array(ticket.commitment), authorityFingerprint: fp, keyHash: kh, macNonce: macNonce
        ))
        let deviceCode = try TrailRemotePairingSAS.code(
            authorityFingerprint: fp, keyHash: kh, deviceNonce: deviceNonce, macNonce: macNonce
        )
        let waiting = try #require(try await fixture.service.snapshot().pendingRequests.first)
        #expect(waiting.kind == .nearby)
        #expect(waiting.confirmationCode == deviceCode)
        #expect(try await client.readRemotePairing(requestID: ticket.requestID).state == .pending)

        _ = try await fixture.service.decide(requestID: ticket.requestID, allow: true, code: deviceCode)
        let outcome = try await client.readRemotePairing(requestID: ticket.requestID)
        #expect(outcome.state == .allowed)
        #expect(outcome.certificateDER?.isEmpty == false)

        // One reveal per request.
        await #expect(throws: TrailClientError.self) {
            _ = try await client.revealNearbyPairing(requestID: ticket.requestID, deviceNonce: Data(deviceNonce))
        }
    }

    private static func makeKey() throws -> SecKey {
        var error: Unmanaged<CFError>?
        return try #require(SecKeyCreateRandomKey([
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
        ] as CFDictionary, &error))
    }

    @Test("A daemon whose authority does not match the pinned fingerprint is never talked to")
    func refusesOtherAuthority() async throws {
        let port = Int.random(in: 42_000 ..< 52_000)
        let fixture = try await RemoteAccessTestSupport.Fixture.make(port: port)
        defer { await fixture.shutDown() }
        _ = try await fixture.service.setEnabled(true)
        let client = TrailClient(remote: TrailRemoteEndpoint(
            host: "127.0.0.1", port: port, authorityFingerprint: String(repeating: "0", count: 64), clientIdentity: nil
        ))
        await #expect(throws: (any Error).self) {
            _ = try await client.readRemotePairing(requestID: "req-x")
        }
    }
}
#endif
