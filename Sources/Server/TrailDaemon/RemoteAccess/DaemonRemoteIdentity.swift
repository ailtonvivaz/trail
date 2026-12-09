import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NIOSSL
import SwiftASN1
import X509

/// Who this daemon is to a paired iPhone or iPad (Trail Remote): a private certificate authority
/// that stays the same across restarts and builds, the server certificate the remote listener
/// presents, and the client certificates it issues at pairing. A client pins the authority by
/// `fingerprint` (from the pairing QR) and authenticates with a certificate this authority
/// issued for its Secure Enclave key (mTLS).
///
/// Kept as user-only files under `<data>/runtime/remote-access/identity/`, not in the Mac's
/// Keychain: `traild` runs headless and its binary changes with every build, and a Keychain ACL
/// tied to the signature would prompt on boot.
struct DaemonRemoteIdentity: @unchecked Sendable {
    /// Stable identifier of this daemon's remote identity, advertised by Bonjour and the QR.
    let daemonID: String
    let authorityCertificate: Certificate
    let serverCertificate: Certificate
    private let authorityKey: Certificate.PrivateKey
    private let serverKey: Certificate.PrivateKey

    /// SHA-256 of the authority certificate's DER, lowercase hex: what a client pins.
    var fingerprint: String {
        get throws { try Self.fingerprint(of: authorityCertificate) }
    }

    static let directoryName = "identity"
    private static let maximumFileBytes = 64 * 1024
    private enum File: String {
        case daemonID = "daemon-id"
        case authorityKey = "authority-key.pem"
        case authorityCertificate = "authority-cert.pem"
        case serverKey = "server-key.pem"
        case serverCertificate = "server-cert.pem"
    }

    /// Loads the identity kept in `directory`, or creates it the first time. A partly written
    /// identity is an error, never silently replaced: paired clients would stop trusting it.
    static func loadOrCreate(directory: URL, now: Date = Date()) throws -> DaemonRemoteIdentity {
        try DaemonSecureFile.prepareDirectory(directory)
        let all: [File] = [.daemonID, .authorityKey, .authorityCertificate, .serverKey, .serverCertificate]
        let present = all.filter {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.rawValue).path)
        }
        if !present.isEmpty {
            guard present.count == all.count else {
                throw DaemonRemoteIdentityError.incompletePersistedIdentity
            }
            return try load(directory: directory)
        }
        let identity = try create(now: now)
        try identity.persist(directory: directory)
        return identity
    }

    /// Issues the client certificate for a paired device from its certificate signing request,
    /// which proves the device holds the key (a Secure Enclave P-256 key).
    func issueClientCertificate(
        csrDER: [UInt8],
        clientID: String,
        now: Date = Date()
    ) throws -> Certificate {
        let request: CertificateSigningRequest
        do {
            request = try CertificateSigningRequest(derEncoded: csrDER)
        } catch {
            throw DaemonRemoteIdentityError.malformedSigningRequest
        }
        guard P256.Signing.PublicKey(request.publicKey) != nil else {
            throw DaemonRemoteIdentityError.unsupportedClientKey
        }
        guard request.publicKey.isValidSignature(request.signature, for: request) else {
            throw DaemonRemoteIdentityError.invalidSigningRequestSignature
        }
        return try clientCertificate(publicKey: request.publicKey, clientID: clientID, now: now)
    }

    /// Issues a fresh certificate for the key of a certificate this authority issued before. The
    /// caller already proved it holds that key: the TLS connection it asks on authenticated with
    /// it. Nothing but the validity changes.
    func renewClientCertificate(
        currentDER: Data,
        clientID: String,
        now: Date = Date()
    ) throws -> Certificate {
        let current: Certificate
        do {
            current = try Certificate(derEncoded: Array(currentDER))
        } catch {
            throw DaemonRemoteIdentityError.malformedClientCertificate
        }
        guard P256.Signing.PublicKey(current.publicKey) != nil else {
            throw DaemonRemoteIdentityError.unsupportedClientKey
        }
        return try clientCertificate(publicKey: current.publicKey, clientID: clientID, now: now)
    }

    /// How long a client certificate lasts. Short on purpose: a copied certificate (its key
    /// cannot be copied out of the Secure Enclave, but a device can be lost) stops working on
    /// its own, and a paired device in use renews long before (`renewClientCertificate`).
    static let clientLifetime: TimeInterval = 90 * 24 * 3_600
    /// A certificate is issued valid from a little before now, so a device whose clock runs
    /// slightly behind accepts it.
    static let issueBackdate: TimeInterval = 3_600

    /// Whether a presented client certificate's validity span is one this daemon issues. A
    /// certificate valid for longer (issued before certificates were short) is not accepted even
    /// though the authority signed it: that device pairs again.
    static func acceptsClientValidity(notBefore: Date, notAfter: Date) -> Bool {
        notAfter.timeIntervalSince(notBefore) <= clientLifetime + issueBackdate + 60
    }

    private func clientCertificate(
        publicKey: Certificate.PublicKey,
        clientID: String,
        now: Date
    ) throws -> Certificate {
        try Certificate(
            version: .v3,
            serialNumber: .init(),
            publicKey: publicKey,
            notValidBefore: now.addingTimeInterval(-Self.issueBackdate),
            notValidAfter: now.addingTimeInterval(Self.clientLifetime),
            issuer: authorityCertificate.subject,
            subject: try DistinguishedName { CommonName(clientID) },
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.clientAuth])
            },
            issuerPrivateKey: authorityKey
        )
    }

    /// The remote listener's TLS: it presents the server certificate and asks every client for
    /// one, accepting a connection without (pairing) but validating any certificate presented
    /// against this authority. Which client it is, and whether it is still paired, is decided
    /// per request (`RemoteRequestGuard`).
    func serverTLSConfiguration() throws -> TLSConfiguration {
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: [
                .certificate(try Self.nioCertificate(serverCertificate)),
                .certificate(try Self.nioCertificate(authorityCertificate)),
            ],
            privateKey: .privateKey(try NIOSSLPrivateKey(
                bytes: Array(serverKey.serializeAsPEM().pemString.utf8),
                format: .pem
            ))
        )
        configuration.certificateVerification = .optionalVerification
        configuration.trustRoots = .certificates([try Self.nioCertificate(authorityCertificate)])
        configuration.sendCANameList = true
        // TLS 1.3 only: 1.2 sends the client certificate in the clear (iOS 13+ speaks 1.3).
        configuration.minimumTLSVersion = .tlsv13
        // Closing a connection waits this long for the client's own TLS close. URLSession often
        // never sends one, and the default (5 s) held every stop of the listener, and so of the
        // daemon, while a device was connected. The server reads nothing after closing, so the
        // wait protects nothing on this side.
        configuration.shutdownTimeout = .seconds(1)
        return configuration
    }

    static func fingerprint(of certificate: Certificate) throws -> String {
        var serializer = DER.Serializer()
        try serializer.serialize(certificate)
        return SHA256.hash(data: serializer.serializedBytes).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Private

    private static let authorityLifetime: TimeInterval = 20 * 365 * 24 * 3_600
    private static let serverLifetime: TimeInterval = 10 * 365 * 24 * 3_600

    private static func create(now: Date) throws -> DaemonRemoteIdentity {
        let daemonID = UUID().uuidString.lowercased()
        let authorityKey = Certificate.PrivateKey(P256.Signing.PrivateKey())
        let authorityName = try DistinguishedName { CommonName("Trail Remote CA \(daemonID.prefix(8))") }
        let authority = try Certificate(
            version: .v3,
            serialNumber: .init(),
            publicKey: authorityKey.publicKey,
            notValidBefore: now.addingTimeInterval(-3_600),
            notValidAfter: now.addingTimeInterval(authorityLifetime),
            issuer: authorityName,
            subject: authorityName,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                Critical(KeyUsage(keyCertSign: true, cRLSign: true))
            },
            issuerPrivateKey: authorityKey
        )
        let serverKey = Certificate.PrivateKey(P256.Signing.PrivateKey())
        let server = try Certificate(
            version: .v3,
            serialNumber: .init(),
            publicKey: serverKey.publicKey,
            notValidBefore: now.addingTimeInterval(-3_600),
            notValidAfter: now.addingTimeInterval(serverLifetime),
            issuer: authorityName,
            subject: try DistinguishedName { CommonName("Trail \(daemonID.prefix(8))") },
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.serverAuth])
            },
            issuerPrivateKey: authorityKey
        )
        return DaemonRemoteIdentity(
            daemonID: daemonID,
            authorityCertificate: authority,
            serverCertificate: server,
            authorityKey: authorityKey,
            serverKey: serverKey
        )
    }

    private static func load(directory: URL) throws -> DaemonRemoteIdentity {
        func text(_ file: File) throws -> String {
            let data = try DaemonSecureFile.readUserOnly(
                directory.appendingPathComponent(file.rawValue),
                maximumByteCount: maximumFileBytes
            )
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let daemonID = try text(.daemonID)
        let authorityKey = try Certificate.PrivateKey(pemEncoded: text(.authorityKey))
        let authority = try Certificate(pemEncoded: text(.authorityCertificate))
        let serverKey = try Certificate.PrivateKey(pemEncoded: text(.serverKey))
        let server = try Certificate(pemEncoded: text(.serverCertificate))
        guard !daemonID.isEmpty,
              authority.publicKey == authorityKey.publicKey,
              server.publicKey == serverKey.publicKey,
              server.issuer == authority.subject
        else { throw DaemonRemoteIdentityError.persistedIdentityMismatch }
        return DaemonRemoteIdentity(
            daemonID: daemonID,
            authorityCertificate: authority,
            serverCertificate: server,
            authorityKey: authorityKey,
            serverKey: serverKey
        )
    }

    private func persist(directory: URL) throws {
        func write(_ text: String, _ file: File) throws {
            try DaemonSecureFile.writeAtomically(Data(text.utf8), to: directory.appendingPathComponent(file.rawValue))
        }
        // Certificates first and the daemon ID last: an interrupted first run leaves an
        // incomplete identity, which `loadOrCreate` reports instead of half-trusting.
        try write(authorityKey.serializeAsPEM().pemString, .authorityKey)
        try write(authorityCertificate.serializeAsPEM().pemString, .authorityCertificate)
        try write(serverKey.serializeAsPEM().pemString, .serverKey)
        try write(serverCertificate.serializeAsPEM().pemString, .serverCertificate)
        try write(daemonID, .daemonID)
    }

    private static func nioCertificate(_ certificate: Certificate) throws -> NIOSSLCertificate {
        try NIOSSLCertificate(bytes: Array(certificate.serializeAsPEM().pemString.utf8), format: .pem)
    }
}

enum DaemonRemoteIdentityError: Error, Equatable {
    case incompletePersistedIdentity
    case persistedIdentityMismatch
    case malformedSigningRequest
    case unsupportedClientKey
    case invalidSigningRequestSignature
    case malformedClientCertificate
}
