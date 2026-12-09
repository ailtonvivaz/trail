import Crypto
import Foundation
import SwiftASN1
import Testing
import X509
@testable import TrailDaemon

@Suite("Daemon remote identity")
struct DaemonRemoteIdentityTests {
    @Test("The identity survives a restart: same daemon ID and fingerprint")
    func survivesRestart() throws {
        let directory = try temporaryDirectory()
        let first = try DaemonRemoteIdentity.loadOrCreate(directory: directory)
        let second = try DaemonRemoteIdentity.loadOrCreate(directory: directory)

        #expect(first.daemonID == second.daemonID)
        #expect(try first.fingerprint == second.fingerprint)
        #expect(try first.fingerprint.count == 64)
        #expect(second.serverCertificate.issuer == second.authorityCertificate.subject)
    }

    @Test("Keys and the folder are user-only")
    func userOnlyPermissions() throws {
        let directory = try temporaryDirectory()
        _ = try DaemonRemoteIdentity.loadOrCreate(directory: directory)

        #expect(try permissions(directory) == 0o700)
        for file in ["authority-key.pem", "server-key.pem", "daemon-id"] {
            #expect(try permissions(directory.appendingPathComponent(file)) == 0o600)
        }
    }

    @Test("A partly written identity is reported, never replaced")
    func incompleteIdentityFails() throws {
        let directory = try temporaryDirectory()
        _ = try DaemonRemoteIdentity.loadOrCreate(directory: directory)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("server-key.pem"))

        #expect(throws: DaemonRemoteIdentityError.incompletePersistedIdentity) {
            _ = try DaemonRemoteIdentity.loadOrCreate(directory: directory)
        }
    }

    @Test("A signing request becomes a client certificate the authority issued")
    func issuesClientCertificate() throws {
        let identity = try DaemonRemoteIdentity.loadOrCreate(directory: temporaryDirectory())
        let clientKey = P256.Signing.PrivateKey()

        let certificate = try identity.issueClientCertificate(
            csrDER: signingRequest(for: clientKey),
            clientID: "client-1"
        )

        #expect(certificate.publicKey == Certificate.PublicKey(clientKey.publicKey))
        #expect(certificate.issuer == identity.authorityCertificate.subject)
        #expect(identity.authorityCertificate.publicKey.isValidSignature(certificate.signature, for: certificate))
        let usage = try #require(try certificate.extensions.extendedKeyUsage)
        #expect(usage.contains(.clientAuth))
        #expect(!usage.contains(.serverAuth))
        #expect(try certificate.extensions.basicConstraints == .notCertificateAuthority)
    }

    @Test("A signing request whose signature does not match its key is refused")
    func refusesForgedSigningRequest() throws {
        let identity = try DaemonRemoteIdentity.loadOrCreate(directory: temporaryDirectory())
        var bytes = try signingRequest(for: P256.Signing.PrivateKey())
        // The signature is the last bytes of the DER: flip one.
        bytes[bytes.count - 2] ^= 0x01

        #expect(throws: DaemonRemoteIdentityError.self) {
            _ = try identity.issueClientCertificate(csrDER: bytes, clientID: "client-2")
        }
    }

    @Test("Garbage is not a signing request")
    func refusesGarbage() throws {
        let identity = try DaemonRemoteIdentity.loadOrCreate(directory: temporaryDirectory())

        #expect(throws: DaemonRemoteIdentityError.malformedSigningRequest) {
            _ = try identity.issueClientCertificate(csrDER: [1, 2, 3], clientID: "client-3")
        }
    }

    @Test("The remote listener's TLS asks for a client certificate without requiring one")
    func serverTLSConfiguration() throws {
        let identity = try DaemonRemoteIdentity.loadOrCreate(directory: temporaryDirectory())
        let configuration = try identity.serverTLSConfiguration()

        #expect(configuration.certificateVerification == .optionalVerification)
        #expect(configuration.sendCANameList)
        #expect(configuration.certificateChain.count == 2)
    }

    private func signingRequest(for key: P256.Signing.PrivateKey) throws -> [UInt8] {
        let request = try CertificateSigningRequest(
            version: .v1,
            subject: try DistinguishedName { CommonName("iPhone") },
            privateKey: Certificate.PrivateKey(key),
            attributes: CertificateSigningRequest.Attributes(),
            signatureAlgorithm: .ecdsaWithSHA256
        )
        var serializer = DER.Serializer()
        try serializer.serialize(request)
        return serializer.serializedBytes
    }

    private func temporaryDirectory() throws -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-remote-identity-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("identity", isDirectory: true)
    }

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }
}
