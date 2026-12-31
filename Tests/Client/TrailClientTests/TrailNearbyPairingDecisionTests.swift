import Foundation
import Testing
@testable import TrailClient

@Suite("Nearby pairing identity and local approval")
struct TrailNearbyPairingDecisionTests {
    private typealias Decision = TrailNearbyPairingDecision
    private let opening = Data(64..<96)
    private let entry = "844038"

    private func decision() throws -> Decision {
        let commitment = try #require(TrailRemotePairingSAS.bytes(
            hex: "d86f5f22682d1abae997c3513956c460d2c078d11dc3921d1ee570e955fe0160"
        ))
        let ticket = TrailNearbyPairingTicket(
            requestID: "r", daemonID: "mac", macName: "Studio", commitment: Data(commitment),
            expiresAt: Date(timeIntervalSinceReferenceDate: 30)
        )
        return Decision(
            ticket: ticket, fingerprint: Array(0..<32), keyHash: Array(32..<64), deviceNonce: Array(96..<128)
        )
    }

    private func outcome(
        _ state: TrailRemotePairingOutcome.State = .pending, id: String = "r", shown: Bool = true,
        nonce: Data? = nil, exhausted: Bool = false
    ) -> TrailRemotePairingOutcome {
        .init(
            requestID: id, state: state, clientID: state == .allowed ? "c" : nil,
            certificateDER: state == .allowed ? Data([1]) : nil, shown: shown,
            codeVerified: nonce != nil, attemptsExhausted: exhausted, macNonce: nonce
        )
    }

    @Test("Presentation precedes entry and verification still waits for a local decision")
    func stages() throws {
        var flow = try decision()
        let unshown = try flow.receive(outcome(shown: false))
        #expect(unshown == .contacting)
        let shown = try flow.receive(outcome())
        #expect(shown == .entering)
        let verified = try flow.receive(outcome(nonce: opening), entry: entry)
        #expect(verified == .waiting)
        let allowed = try flow.receive(outcome(.allowed, nonce: opening))
        #expect(allowed == .allowed(.init(certificateDER: Data([1]), clientID: "c")))
        #expect(throws: Decision.Failure.unexpectedResponse) {
            _ = try flow.receive(outcome(.allowed, nonce: opening))
        }
    }

    @Test("A final reply recovered after Verify must still match the original entry")
    func recoveredGrant() throws {
        var flow = try decision()
        _ = try flow.receive(outcome())
        let grant = try flow.receive(outcome(.allowed, nonce: opening), entry: entry)
        #expect(grant == .allowed(.init(certificateDER: Data([1]), clientID: "c")))
    }

    @Test("A grant without presentation, for a different request or without verification is refused")
    func prematureGrant() throws {
        var flow = try decision()
        #expect(throws: Decision.Failure.unexpectedResponse) {
            _ = try flow.receive(outcome(.allowed, nonce: opening), entry: entry)
        }
        #expect(throws: Decision.Failure.unexpectedResponse) { _ = try flow.receive(outcome(id: "other")) }
        _ = try flow.receive(outcome())
        #expect(throws: Decision.Failure.unexpectedResponse) { _ = try flow.receive(outcome(.allowed)) }
        #expect(throws: Decision.Failure.identityChanged) { _ = try flow.receive(outcome(.allowed, nonce: opening)) }
    }

    @Test("A success flag cannot replace the commitment or the digits the person entered")
    func mismatchedIdentity() throws {
        var flow = try decision()
        _ = try flow.receive(outcome())
        #expect(throws: Decision.Failure.identityChanged) {
            _ = try flow.receive(outcome(nonce: Data(repeating: 1, count: 32)), entry: entry)
        }
        #expect(throws: Decision.Failure.identityChanged) {
            _ = try flow.receive(outcome(nonce: opening), entry: "000000")
        }
        _ = try flow.receive(outcome(nonce: opening), entry: entry)
        #expect(throws: Decision.Failure.identityChanged) {
            _ = try flow.receive(outcome(.allowed, nonce: Data(repeating: 1, count: 32)))
        }
    }

    @Test("An expiry or refusal after verification retires the request")
    func ends() throws {
        for state in [TrailRemotePairingOutcome.State.refused, .expired] {
            var flow = try decision()
            _ = try flow.receive(outcome())
            _ = try flow.receive(outcome(nonce: opening), entry: entry)
            let result = try flow.receive(outcome(state))
            #expect(result == (state == .expired ? .expired : .refused))
            #expect(throws: Decision.Failure.unexpectedResponse) {
                _ = try flow.receive(outcome(.allowed, nonce: opening))
            }
        }
        var exhausted = try decision()
        let result = try exhausted.receive(outcome(.refused, exhausted: true))
        #expect(result == .exhausted)
    }
}
