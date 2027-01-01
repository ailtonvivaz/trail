import Foundation
import Testing
@testable import TrailClient

@Suite("Nearby pairing identity and local approval")
struct TrailNearbyPairingDecisionTests {
    private typealias Decision = TrailNearbyPairingDecision
    private static let entry = "012345"

    private func decision() -> Decision {
        let ticket = TrailNearbyPairingTicket(
            requestID: "r", daemonID: "mac", macName: "Studio", expiresAt: Date(timeIntervalSinceReferenceDate: 120)
        )
        return Decision(ticket: ticket, fingerprint: [1, 2], keyHash: [3, 4], prover: FakeProver())
    }

    private func outcome(
        _ state: TrailRemotePairingOutcome.State = .pending, id: String = "r", shown: Bool = true,
        verified: Bool = false, exhausted: Bool = false, attempt: TrailNearbyPairingAnswer? = nil
    ) -> TrailRemotePairingOutcome {
        .init(
            requestID: id, state: state, clientID: state == .allowed ? "c" : nil,
            certificateDER: state == .allowed ? Data([1]) : nil, shown: shown,
            codeVerified: verified, attemptsExhausted: exhausted, attempt: attempt
        )
    }

    /// The answer of a Mac that knows `code` and sees what `binding` names.
    private func answer(
        _ number: Int, code: String = entry, fingerprint: [UInt8] = [1, 2], keyHash: [UInt8] = [3, 4], request: String = "r"
    ) -> TrailRemotePairingOutcome {
        outcome(attempt: .init(number: number, proof: FakeProof.answer(code: code, binding: .init(
            authorityFingerprint: fingerprint, deviceKeyHash: keyHash, requestID: request, attempt: number
        ))))
    }

    /// The Mac proved the entry and this device's proof went out.
    private func proved() throws -> Decision {
        var flow = decision()
        _ = try flow.receive(outcome())
        _ = try flow.begin(code: Self.entry)
        _ = try flow.answer(answer(1))
        return flow
    }

    @Test("Presentation precedes entry, the Mac proves the code first and a local decision still follows")
    func stages() throws {
        var flow = decision()
        #expect(throws: Decision.Failure.unexpectedResponse) { _ = try flow.begin(code: Self.entry) }
        let unshown = try flow.receive(outcome(shown: false))
        #expect(unshown == .contacting)
        let shown = try flow.receive(outcome())
        #expect(shown == .entering)
        let begin = try flow.begin(code: Self.entry)
        #expect(begin == .begin(message: FakeProver.message))
        let finish = try flow.answer(answer(1))
        #expect(finish == .finish(attempt: 1, proof: FakeProof.proof))
        let verified = try flow.receive(outcome(verified: true))
        #expect(verified == .waiting)
        let allowed = try flow.receive(outcome(.allowed, verified: true))
        #expect(allowed == .allowed(.init(certificateDER: Data([1]), clientID: "c")))
        #expect(throws: Decision.Failure.unexpectedResponse) {
            _ = try flow.receive(outcome(.allowed, verified: true))
        }
    }

    @Test("An entry the Mac does not prove is rejected and another one can follow")
    func wrongEntry() throws {
        var flow = decision()
        _ = try flow.receive(outcome())
        _ = try flow.begin(code: "999999")
        let reject = try flow.answer(answer(1))
        #expect(reject == .reject(attempt: 1))
        let again = try flow.receive(outcome())
        #expect(again == .entering)
        _ = try flow.begin(code: Self.entry)
        let finish = try flow.answer(answer(2))
        #expect(finish == .finish(attempt: 2, proof: FakeProof.proof))
    }

    @Test("A Mac that saw another connection, key, request or attempt proves nothing")
    func otherExchange() throws {
        let answers = [
            answer(1, fingerprint: [9, 9]), answer(1, keyHash: [9, 9]), answer(1, request: "other"),
            outcome(attempt: .init(number: 2, proof: try #require(answer(1).attempt).proof)),
        ]
        for other in answers {
            var flow = decision()
            _ = try flow.receive(outcome())
            _ = try flow.begin(code: Self.entry)
            let operation = try flow.answer(other)
            #expect(operation == .reject(attempt: try #require(other.attempt).number))
        }
    }

    @Test("A success flag or a grant without the Mac's own proof is someone else answering")
    func unprovenSuccess() throws {
        for state in [TrailRemotePairingOutcome.State.pending, .allowed] {
            var flow = decision()
            _ = try flow.receive(outcome())
            #expect(throws: Decision.Failure.identityChanged) { _ = try flow.receive(outcome(state, verified: true)) }
            _ = try flow.begin(code: Self.entry)
            #expect(throws: Decision.Failure.identityChanged) { _ = try flow.receive(outcome(state, verified: true)) }
            _ = try flow.answer(answer(1, code: "999999"))
            #expect(throws: Decision.Failure.identityChanged) { _ = try flow.receive(outcome(state, verified: true)) }
        }
    }

    @Test("An answer is taken once, for the attempt in course and only with a proof")
    func answers() throws {
        for malformed in [outcome(), answer(0), outcome(.refused), outcome(id: "other"), outcome(verified: true)] {
            var flow = decision()
            _ = try flow.receive(outcome())
            _ = try flow.begin(code: Self.entry)
            #expect(throws: Decision.Failure.unexpectedResponse) { _ = try flow.answer(malformed) }
        }
        var flow = decision()
        _ = try flow.receive(outcome())
        #expect(throws: Decision.Failure.unexpectedResponse) { _ = try flow.answer(answer(1)) }
        _ = try flow.begin(code: "999999")
        _ = try flow.answer(answer(1))
        // The number of an earlier attempt does not come back.
        _ = try flow.begin(code: Self.entry)
        #expect(throws: Decision.Failure.unexpectedResponse) { _ = try flow.answer(answer(1)) }
        var checked = try proved()
        #expect(throws: Decision.Failure.unexpectedResponse) { _ = try checked.begin(code: Self.entry) }
    }

    @Test("A computer that keeps refusing the code gets three entries, whatever it says")
    func attemptLimit() throws {
        var flow = decision()
        _ = try flow.receive(outcome())
        for number in 1...3 {
            _ = try flow.begin(code: Self.entry)
            _ = try flow.answer(answer(number, code: "999999"))
            let again = try flow.receive(outcome())
            #expect(again == .entering)
        }
        #expect(throws: Decision.Failure.unexpectedResponse) { _ = try flow.begin(code: Self.entry) }
    }

    @Test("A final reply recovered after the proof went out is taken")
    func recoveredGrant() throws {
        var flow = try proved()
        let grant = try flow.receive(outcome(.allowed, verified: true))
        #expect(grant == .allowed(.init(certificateDER: Data([1]), clientID: "c")))
    }

    @Test("A grant without presentation, for a different request or without verification is refused")
    func prematureGrant() throws {
        var flow = decision()
        #expect(throws: Decision.Failure.unexpectedResponse) {
            _ = try flow.receive(outcome(.allowed, verified: true))
        }
        #expect(throws: Decision.Failure.unexpectedResponse) { _ = try flow.receive(outcome(id: "other")) }
        var verified = try proved()
        #expect(throws: Decision.Failure.unexpectedResponse) { _ = try verified.receive(outcome(.allowed)) }
    }

    @Test("An expiry or refusal after verification retires the request")
    func ends() throws {
        for state in [TrailRemotePairingOutcome.State.refused, .expired] {
            var flow = try proved()
            _ = try flow.receive(outcome(verified: true))
            let result = try flow.receive(outcome(state))
            #expect(result == (state == .expired ? .expired : .refused))
            #expect(throws: Decision.Failure.unexpectedResponse) {
                _ = try flow.receive(outcome(.allowed, verified: true))
            }
        }
        var exhausted = decision()
        let result = try exhausted.receive(outcome(.refused, exhausted: true))
        #expect(result == .exhausted)
    }
}

/// The steps of a proof without its cryptography, which `rust/crates/trail-pairing-proof` tests.
private struct FakeProver: TrailNearbyPairingProver {
    static let message = Data("begin".utf8)
    let name = "fake"

    func begin(code: String) -> (attempt: any TrailNearbyPairingProof, message: Data) {
        (FakeProof(code: code), Self.message)
    }
}

private struct FakeProof: TrailNearbyPairingProof {
    static let proof = Data("proof".utf8)
    let code: String

    static func answer(code: String, binding: TrailNearbyPairingBinding) -> Data {
        Data("\(code) \(binding)".utf8)
    }

    func check(_ answer: Data, for binding: TrailNearbyPairingBinding) -> Data? {
        answer == Self.answer(code: code, binding: binding) ? Self.proof : nil
    }
}
