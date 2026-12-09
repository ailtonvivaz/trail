import Foundation

/// A Mac this device paired with: where to reach it and what to pin. Everything here is
/// non-secret; the client key and the certificate live in the Keychain beside it, per host.
public struct PairedHostRecord: Codable, Hashable, Sendable, Identifiable {
    /// The daemon's own identity; the record's key and the `TrailHost.id`.
    public let daemonID: String
    public var name: String
    /// Known addresses, the last that worked first.
    public var addresses: [String]
    public var port: Int
    /// SHA-256 (lowercase hex) of the Mac's authority certificate, from the pairing QR.
    public let fingerprint: String
    public let clientID: String
    /// When this device last received a client certificate from the Mac (pairing counts); nil for
    /// a pairing older than renewal, which renews at the next connection.
    public var certificateRenewedAt: Date?
    /// When the current certificate stops working, once a renewal told it.
    public var certificateExpiresAt: Date?

    public var id: String { daemonID }

    public init(
        daemonID: String,
        name: String,
        addresses: [String],
        port: Int,
        fingerprint: String,
        clientID: String,
        certificateRenewedAt: Date? = nil,
        certificateExpiresAt: Date? = nil
    ) {
        self.daemonID = daemonID
        self.name = name
        self.addresses = addresses
        self.port = port
        self.fingerprint = fingerprint.lowercased()
        self.clientID = clientID
        self.certificateRenewedAt = certificateRenewedAt
        self.certificateExpiresAt = certificateExpiresAt
    }
}
