#if canImport(Security)
import Crypto
import Foundation
import Security
import SwiftASN1
import Testing
import X509
@testable import TrailClient

@Suite("Remote trust on first use")
struct TrailRemoteTrustOnFirstUseTests {
    private struct Authority {
        let key = Certificate.PrivateKey(P256.Signing.PrivateKey())
        let name: DistinguishedName
        let certificate: Certificate

        init(commonName: String) throws {
            name = try DistinguishedName { CommonName(commonName) }
            certificate = try Certificate(
                version: .v3,
                serialNumber: .init(),
                publicKey: key.publicKey,
                notValidBefore: Date().addingTimeInterval(-3_600),
                notValidAfter: Date().addingTimeInterval(86_400),
                issuer: name,
                subject: name,
                signatureAlgorithm: .ecdsaWithSHA256,
                extensions: try Certificate.Extensions {
                    Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                    Critical(KeyUsage(keyCertSign: true, cRLSign: true))
                },
                issuerPrivateKey: key
            )
        }

        func issueLeaf() throws -> Certificate {
            let leafKey = Certificate.PrivateKey(P256.Signing.PrivateKey())
            return try Certificate(
                version: .v3,
                serialNumber: .init(),
                publicKey: leafKey.publicKey,
                notValidBefore: Date().addingTimeInterval(-3_600),
                notValidAfter: Date().addingTimeInterval(86_400),
                issuer: name,
                subject: try DistinguishedName { CommonName("Trail Remote server") },
                signatureAlgorithm: .ecdsaWithSHA256,
                extensions: try Certificate.Extensions {
                    Critical(BasicConstraints.notCertificateAuthority)
                    Critical(KeyUsage(digitalSignature: true))
                    try ExtendedKeyUsage([.serverAuth])
                },
                issuerPrivateKey: key
            )
        }
    }

    private func secCertificate(_ certificate: Certificate) throws -> SecCertificate {
        var serializer = DER.Serializer()
        try serializer.serialize(certificate)
        return try #require(SecCertificateCreateWithData(nil, Data(serializer.serializedBytes) as CFData))
    }

    private func trust(_ chain: [Certificate]) throws -> SecTrust {
        var trust: SecTrust?
        let status = SecTrustCreateWithCertificates(
            try chain.map(secCertificate) as CFArray, SecPolicyCreateBasicX509(), &trust
        )
        #expect(status == errSecSuccess)
        return try #require(trust)
    }

    @Test("A leaf signed by the presented CA is accepted and the CA's fingerprint is exposed")
    func acceptsLeafSignedByPresentedAuthority() throws {
        let authority = try Authority(commonName: "Trail Remote CA A")
        let chain = [try authority.issueLeaf(), authority.certificate]

        let fingerprint = RemoteTLSDelegate.presentedAuthorityFingerprint(try trust(chain))

        #expect(fingerprint == RemoteTLSDelegate.fingerprint(of: try secCertificate(authority.certificate)))
        #expect(fingerprint?.count == 64)
    }

    @Test("A leaf not signed by the presented CA is refused")
    func refusesLeafNotSignedByPresentedAuthority() throws {
        let presented = try Authority(commonName: "Trail Remote CA A")
        // Same subject name as the presented CA, different key: the issuer name matches but the
        // signature does not verify.
        let impostor = try Authority(commonName: "Trail Remote CA A")
        let chain = [try impostor.issueLeaf(), presented.certificate]

        #expect(RemoteTLSDelegate.presentedAuthorityFingerprint(try trust(chain)) == nil)
    }

    @Test("A bare leaf with no authority is refused")
    func refusesBareLeaf() throws {
        let authority = try Authority(commonName: "Trail Remote CA A")
        #expect(RemoteTLSDelegate.presentedAuthorityFingerprint(try trust([try authority.issueLeaf()])) == nil)
    }

    @Test("After the first handshake the endpoint behaves as pinned")
    func pinsAfterFirstUse() throws {
        let observation = TrailRemoteAuthorityObservation()
        let delegate = RemoteTLSDelegate(authorityFingerprint: "", observation: observation, identity: nil)
        let first = try Authority(commonName: "Trail Remote CA A")
        let second = try Authority(commonName: "Trail Remote CA B")

        #expect(observation.fingerprint == nil)
        #expect(delegate.trustsServer(try trust([try first.issueLeaf(), first.certificate])))
        let recorded = observation.fingerprint
        #expect(recorded == RemoteTLSDelegate.fingerprint(of: try secCertificate(first.certificate)))
        // Another valid authority is now a different identity.
        #expect(!delegate.trustsServer(try trust([try second.issueLeaf(), second.certificate])))
        #expect(delegate.trustsServer(try trust([try first.issueLeaf(), first.certificate])))
        #expect(observation.fingerprint == recorded)
    }

    @Test("A TOFU endpoint has no expected fingerprint and shares its observation")
    func endpointShape() {
        let endpoint = TrailRemoteEndpoint.trustingAuthorityOnFirstUse(host: "192.168.0.9", port: 7321)
        #expect(endpoint.authorityFingerprint.isEmpty)
        #expect(endpoint.observedAuthorityFingerprint == nil)
        _ = endpoint.authorityObservation?.recordIfUnset("ab")
        #expect(endpoint.observedAuthorityFingerprint == "ab")
    }
}

#endif
