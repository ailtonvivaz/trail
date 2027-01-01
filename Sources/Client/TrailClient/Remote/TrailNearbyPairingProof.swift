import Foundation

/// The cryptography of a nearby pairing code, which the app brings: this package has no protocol of its own.
/// Both sides use one implementation, `trail-pairing-proof` in `rust/crates`.
public protocol TrailNearbyPairingProver: Sendable {
    /// Named to the Mac before a request: a Mac that speaks another proof, or none, is not asked for a code.
    var name: String { get }

    /// Commits to `code`, the six digits the person entered. The message tells nothing about them.
    func begin(code: String) throws -> (attempt: any TrailNearbyPairingProof, message: Data)
}

/// One attempt at the code.
public protocol TrailNearbyPairingProof: Sendable {
    /// The device's proof, once the Mac's `answer` proves that it knows the same digits; nil when it does not.
    /// Used once.
    func check(_ answer: Data, for binding: TrailNearbyPairingBinding) throws -> Data?
}

/// What a proof is good for, all of it known first hand by this device, except the attempt's number.
public struct TrailNearbyPairingBinding: Hashable, Sendable {
    /// SHA-256 of the authority this device's TLS connection met.
    public let authorityFingerprint: [UInt8]
    /// SHA-256 of this device key's SubjectPublicKeyInfo.
    public let deviceKeyHash: [UInt8]
    public let requestID: String
    public let attempt: Int

    public init(authorityFingerprint: [UInt8], deviceKeyHash: [UInt8], requestID: String, attempt: Int) {
        self.authorityFingerprint = authorityFingerprint
        self.deviceKeyHash = deviceKeyHash
        self.requestID = requestID
        self.attempt = attempt
    }
}
