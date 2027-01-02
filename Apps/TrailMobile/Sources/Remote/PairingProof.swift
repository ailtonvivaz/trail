import CTrailPairingProof
import Foundation
import Synchronization
import TrailClient

/// The proof of a nearby pairing code, made by the same Rust code the computer runs
/// (`rust/crates/trail-pairing-proof`, built by `scripts/build-pairing-proof.sh`).
struct PairingProver: TrailNearbyPairingProver {
    let name = String(cString: trail_pairing_proof_name())

    func begin(code: String) throws -> (attempt: any TrailNearbyPairingProof, message: Data) {
        let digits = Array(code.utf8)
        var message = [UInt8](repeating: 0, count: Int(TRAIL_PAIRING_PROOF_START_LENGTH))
        var attempt: OpaquePointer?
        let result = trail_pairing_proof_start(digits, digits.count, &message, &attempt)
        guard result == TRAIL_PAIRING_PROOF_OK, let attempt else { throw PairingProofError(result: result) }
        return (PairingProof(attempt), Data(message))
    }
}

/// An attempt was not started or checked: a malformed answer, or no random bytes.
struct PairingProofError: Error {
    let result: Int32

    /// This device could not run the proof, whatever the computer answered.
    var isLocal: Bool { result == TRAIL_PAIRING_PROOF_FAILED }
}

/// Owns the attempt until it is checked, once, or let go.
private final class PairingProof: TrailNearbyPairingProof {
    private let attempt: Mutex<OpaquePointer?>

    init(_ attempt: sending OpaquePointer) {
        self.attempt = Mutex(attempt)
    }

    deinit {
        attempt.withLock { trail_pairing_proof_free($0) }
    }

    func check(_ answer: Data, for binding: TrailNearbyPairingBinding) throws -> Data? {
        guard binding.authorityFingerprint.count == TrailRemotePairingKey.length,
              binding.deviceKeyHash.count == TrailRemotePairingKey.length, binding.attempt > 0
        else { throw PairingProofError(result: TRAIL_PAIRING_PROOF_MALFORMED) }
        let request = Array(binding.requestID.utf8), received = Array(answer)
        var proof = [UInt8](repeating: 0, count: Int(TRAIL_PAIRING_PROOF_LENGTH))
        let result = attempt.withLock { attempt in
            // The call takes the attempt back whatever its result.
            defer { attempt = nil }
            return trail_pairing_proof_check(
                attempt, binding.authorityFingerprint, binding.deviceKeyHash, request, request.count,
                UInt64(binding.attempt), received, received.count, &proof
            )
        }
        switch result {
        case TRAIL_PAIRING_PROOF_OK: return Data(proof)
        case TRAIL_PAIRING_PROOF_MISMATCH: return nil
        default: throw PairingProofError(result: result)
        }
    }
}
