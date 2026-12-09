import Crypto
import Foundation
import NIOCore
import NIOSSL
import SwiftASN1
import X509

struct NetworkProxyTLSIdentity: @unchecked Sendable {
    let certificate: NIOSSLCertificate
    let privateKey: NIOSSLPrivateKey
}

/// Loads or creates one private Trail root and lazily signs per-host leaves. The cache is
/// bounded because a traffic can encounter arbitrary hosts supplied by the inspected app.
final class NetworkProxyCertificateAuthority: @unchecked Sendable {
    static let maximumCachedLeafCount = 512

    private struct Leaf {
        let identity: NetworkProxyTLSIdentity
        let lastAccess: UInt64
    }

    private let lock = NSLock()
    private let rootKey: Certificate.PrivateKey
    private let rootName: DistinguishedName
    private let rootCertificate: Certificate
    private var leaves: [String: Leaf] = [:]
    private var accessCounter: UInt64 = 0

    init(storageDirectory: URL? = nil, now: Date = Date()) throws {
        if let storageDirectory {
            let keyURL = storageDirectory.appendingPathComponent("root-key.pem")
            let certificateURL = storageDirectory.appendingPathComponent("root-cert.pem")
            let keyExists = FileManager.default.fileExists(atPath: keyURL.path)
            let certificateExists = FileManager.default.fileExists(atPath: certificateURL.path)
            if keyExists || certificateExists {
                guard keyExists && certificateExists else {
                    throw NetworkProxyCertificateAuthorityError.incompletePersistedIdentity
                }
                let key = try Certificate.PrivateKey(
                    pemEncoded: String(contentsOf: keyURL, encoding: .utf8)
                )
                let certificate = try Certificate(
                    pemEncoded: String(contentsOf: certificateURL, encoding: .utf8)
                )
                guard certificate.publicKey == key.publicKey else {
                    throw NetworkProxyCertificateAuthorityError.persistedIdentityMismatch
                }
                rootKey = key
                rootName = certificate.subject
                rootCertificate = certificate
                return
            }
        }

        let key = Certificate.PrivateKey(P256.Signing.PrivateKey())
        let name = try DistinguishedName { CommonName("Trail Local Capture CA") }
        let certificate = try Certificate(
            version: .v3,
            serialNumber: .init(),
            publicKey: key.publicKey,
            notValidBefore: now.addingTimeInterval(-3_600),
            notValidAfter: now.addingTimeInterval(10 * 365 * 24 * 3_600),
            issuer: name,
            subject: name,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                Critical(KeyUsage(keyCertSign: true, cRLSign: true))
            },
            issuerPrivateKey: key
        )
        rootKey = key
        rootName = name
        rootCertificate = certificate
        if let storageDirectory {
            try Self.persist(
                key: key,
                certificate: certificate,
                directory: storageDirectory
            )
        }
    }

    func rootCertificatePEM() throws -> String {
        try rootCertificate.serializeAsPEM().pemString
    }

    func identity(for rawHost: String, now: Date = Date()) throws -> NetworkProxyTLSIdentity {
        let host = rawHost.lowercased()
        return try lock.withLock {
            accessCounter &+= 1
            if let existing = leaves[host] {
                leaves[host] = Leaf(identity: existing.identity, lastAccess: accessCounter)
                return existing.identity
            }

            let leafKey = Certificate.PrivateKey(P256.Signing.PrivateKey())
            let leafName = try DistinguishedName { CommonName(host) }
            let subjectAlternativeName: GeneralName
            if let address = Self.ipAddressBytes(host) {
                subjectAlternativeName = .ipAddress(ASN1OctetString(contentBytes: address[...]))
            } else {
                subjectAlternativeName = .dnsName(host)
            }
            let leafCertificate = try Certificate(
                version: .v3,
                serialNumber: .init(),
                publicKey: leafKey.publicKey,
                notValidBefore: now.addingTimeInterval(-300),
                notValidAfter: now.addingTimeInterval(30 * 24 * 3_600),
                issuer: rootName,
                subject: leafName,
                signatureAlgorithm: .ecdsaWithSHA256,
                extensions: try Certificate.Extensions {
                    Critical(BasicConstraints.notCertificateAuthority)
                    Critical(KeyUsage(digitalSignature: true, keyEncipherment: true))
                    try ExtendedKeyUsage([.serverAuth])
                    SubjectAlternativeNames([subjectAlternativeName])
                },
                issuerPrivateKey: rootKey
            )
            let identity = NetworkProxyTLSIdentity(
                certificate: try NIOSSLCertificate(
                    bytes: Array(leafCertificate.serializeAsPEM().pemString.utf8),
                    format: .pem
                ),
                privateKey: try NIOSSLPrivateKey(
                    bytes: Array(leafKey.serializeAsPEM().pemString.utf8),
                    format: .pem
                )
            )
            leaves[host] = Leaf(identity: identity, lastAccess: accessCounter)
            evictLeastRecentlyUsedLeafIfNeeded()
            return identity
        }
    }

    private func evictLeastRecentlyUsedLeafIfNeeded() {
        guard leaves.count > Self.maximumCachedLeafCount,
              let oldest = leaves.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key
        else { return }
        leaves.removeValue(forKey: oldest)
    }

    private static func ipAddressBytes(_ host: String) -> [UInt8]? {
        guard let address = try? SocketAddress(ipAddress: host, port: 0) else { return nil }
        switch address {
        case let .v4(value):
            var raw = value.address.sin_addr
            return withUnsafeBytes(of: &raw) { Array($0) }
        case let .v6(value):
            var raw = value.address.sin6_addr
            return withUnsafeBytes(of: &raw) { Array($0) }
        case .unixDomainSocket:
            return nil
        }
    }

    private static func persist(
        key: Certificate.PrivateKey,
        certificate: Certificate,
        directory: URL
    ) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let keyURL = directory.appendingPathComponent("root-key.pem")
        let certificateURL = directory.appendingPathComponent("root-cert.pem")
        try Data(try key.serializeAsPEM().pemString.utf8).write(to: keyURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: keyURL.path
        )
        try Data(try certificate.serializeAsPEM().pemString.utf8).write(
            to: certificateURL,
            options: .atomic
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: certificateURL.path
        )
    }
}

enum NetworkProxyCertificateAuthorityError: Error, Equatable {
    case incompletePersistedIdentity
    case persistedIdentityMismatch
}

final class NetworkProxyCertificateAuthorityStore: @unchecked Sendable {
    private let lock = NSLock()
    private let storageDirectory: URL
    private var authority: NetworkProxyCertificateAuthority?

    init(storageDirectory: URL) {
        self.storageDirectory = storageDirectory
    }

    func load() throws -> NetworkProxyCertificateAuthority {
        try lock.withLock {
            if let authority { return authority }
            let created = try NetworkProxyCertificateAuthority(
                storageDirectory: storageDirectory
            )
            authority = created
            return created
        }
    }
}
