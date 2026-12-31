import Foundation
import TrailRemotePairing

/// The device's half of a nearby request. A positive server response alone cannot
/// establish the Mac's identity. Open the original commitment and check the digits
/// the person submitted against both keys and both nonces before accepting a grant.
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

    private let ticket: TrailNearbyPairingTicket
    private let fingerprint: [UInt8]
    private let keyHash: [UInt8]
    private let deviceNonce: [UInt8]
    private var verifiedNonce: Data?
    private var shown = false
    private var finished = false

    public init(ticket: TrailNearbyPairingTicket, fingerprint: [UInt8], keyHash: [UInt8], deviceNonce: [UInt8]) {
        self.ticket = ticket
        self.fingerprint = fingerprint
        self.keyHash = keyHash
        self.deviceNonce = deviceNonce
    }

    /// The entry is needed only while processing the answer to Verify, including
    /// recovery of that answer. Later updates must open the very same commitment.
    public mutating func receive(_ outcome: TrailRemotePairingOutcome, entry: String? = nil) throws -> Step {
        guard !finished, outcome.requestID == ticket.requestID, let verified = outcome.codeVerified else {
            throw Failure.unexpectedResponse
        }
        switch outcome.state {
        case .refused:
            finished = true
            return outcome.attemptsExhausted ? .exhausted : .refused
        case .expired:
            finished = true
            return .expired
        case .awaitingReveal:
            throw Failure.unexpectedResponse
        case .pending, .allowed:
            break
        }
        guard !outcome.attemptsExhausted, !shown || outcome.shown else { throw Failure.unexpectedResponse }
        if !verified {
            guard verifiedNonce == nil, outcome.state == .pending, outcome.macNonce == nil,
                  outcome.clientID == nil, outcome.certificateDER == nil else { throw Failure.unexpectedResponse }
            shown = outcome.shown
            return shown ? .entering : .contacting
        }
        guard shown, let nonce = outcome.macNonce else { throw Failure.unexpectedResponse }
        if let verifiedNonce {
            guard verifiedNonce == nonce, entry == nil else { throw Failure.identityChanged }
        } else {
            guard let entry, TrailRemotePairingSAS.verify(
                commitment: Array(ticket.commitment), authorityFingerprint: fingerprint,
                keyHash: keyHash, macNonce: Array(nonce)
            ) else { throw Failure.identityChanged }
            let expected = try TrailRemotePairingSAS.code(
                authorityFingerprint: fingerprint, keyHash: keyHash, deviceNonce: deviceNonce, macNonce: Array(nonce)
            )
            guard entry == expected else { throw Failure.identityChanged }
            verifiedNonce = nonce
        }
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
