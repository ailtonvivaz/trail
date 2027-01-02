import Foundation

/// The device's half of a nearby request. What the Mac reports never establishes its identity: a
/// verification or a grant counts only after this device checked the Mac's own proof that it knows
/// the digits the person entered, over the connection and for the key of this request.
public struct TrailNearbyPairingDecision: Sendable {
    public enum Step: Equatable, Sendable {
        case contacting
        case entering
        case waiting
        case allowed(TrailRemotePairingDecision.Allowed)
        case refused
        case expired
        case exhausted
    }

    public enum Failure: Error, Equatable, Sendable {
        case identityChanged
        case unexpectedResponse
    }

    /// The entries one request takes, as on the Mac. Counted here too: each one lets whoever answers
    /// guess the code once, and only the real Mac would stop on its own.
    static let maximumAttempts = 3

    private let ticket: TrailNearbyPairingTicket
    private let fingerprint: [UInt8]
    private let keyHash: [UInt8]
    private let prover: any TrailNearbyPairingProver
    /// The attempt whose answer has not come. Taken by `answer`, so its state is never used twice.
    private var open: (any TrailNearbyPairingProof)?
    private var lastAttempt = 0
    private var started = 0
    private var macProved = false
    private var verified = false
    private var shown = false
    private var finished = false

    public init(
        ticket: TrailNearbyPairingTicket, fingerprint: [UInt8], keyHash: [UInt8], prover: any TrailNearbyPairingProver
    ) {
        self.ticket = ticket
        self.fingerprint = fingerprint
        self.keyHash = keyHash
        self.prover = prover
    }

    /// The person entered `code`. An earlier attempt whose answer never came is forgotten.
    public mutating func begin(code: String) throws -> TrailNearbyPairingOperation {
        guard shown, !finished, !macProved, started < Self.maximumAttempts else { throw Failure.unexpectedResponse }
        let (attempt, message) = try prover.begin(code: code)
        started += 1
        open = attempt
        return .begin(message: message)
    }

    /// Checks the Mac's answer to `begin`. The device's proof leaves only when the Mac's is good.
    public mutating func answer(_ outcome: TrailRemotePairingOutcome) throws -> TrailNearbyPairingOperation {
        guard let attempt = open else { throw Failure.unexpectedResponse }
        open = nil
        guard !finished, outcome.requestID == ticket.requestID, outcome.state == .pending, outcome.shown,
              outcome.codeVerified == false, let answer = outcome.attempt, answer.number > lastAttempt
        else { throw Failure.unexpectedResponse }
        lastAttempt = answer.number
        let binding = TrailNearbyPairingBinding(
            authorityFingerprint: fingerprint, deviceKeyHash: keyHash, requestID: ticket.requestID, attempt: answer.number
        )
        guard let proof = try attempt.check(answer.proof, for: binding) else { return .reject(attempt: answer.number) }
        macProved = true
        return .finish(attempt: answer.number, proof: proof)
    }

    /// Where the request stands, from any answer but the one to `begin`.
    public mutating func receive(_ outcome: TrailRemotePairingOutcome) throws -> Step {
        guard !finished, outcome.requestID == ticket.requestID, let codeVerified = outcome.codeVerified else {
            throw Failure.unexpectedResponse
        }
        switch outcome.state {
        case .refused:
            finished = true
            return outcome.attemptsExhausted ? .exhausted : .refused
        case .expired:
            finished = true
            return .expired
        case .pending, .allowed:
            break
        }
        guard !outcome.attemptsExhausted, !shown || outcome.shown else { throw Failure.unexpectedResponse }
        if !codeVerified {
            guard !verified, outcome.state == .pending, outcome.clientID == nil, outcome.certificateDER == nil
            else { throw Failure.unexpectedResponse }
            shown = outcome.shown
            return shown ? .entering : .contacting
        }
        guard shown else { throw Failure.unexpectedResponse }
        guard macProved else { throw Failure.identityChanged }
        verified = true
        if outcome.state == .pending {
            guard outcome.clientID == nil, outcome.certificateDER == nil else { throw Failure.unexpectedResponse }
            return .waiting
        }
        guard let certificate = outcome.certificateDER, !certificate.isEmpty,
              let clientID = outcome.clientID, !clientID.isEmpty else { throw Failure.unexpectedResponse }
        finished = true
        return .allowed(.init(certificateDER: certificate, clientID: clientID))
    }
}
