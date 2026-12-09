#if DEBUG
import CryptoKit
import Security
import SwiftUI

// Disposable check: an identity whose key lives in the Secure Enclave, a client certificate
// issued for it by a test CA, and URLSession presenting it on REST and WebSocket.
// Launch with `-TrailRemoteSpikeMTLS <host>:<port>:<server fingerprint>[,<other host>]`.

struct MTLSSpikeView: View {
    let configuration: String
    @State private var lines: [String] = []

    var body: some View {
        List(lines.indices, id: \.self) { index in
            Text(verbatim: lines[index]).font(.system(.footnote, design: .monospaced))
        }
        .navigationTitle(Text(verbatim: "mTLS test"))
        .task { await run() }
    }

    private func log(_ line: String) {
        print("MTLSSpike: \(line)")
        lines.append(line)
    }

    private func run() async {
        let parts = configuration.split(separator: ":")
        guard parts.count == 3 else { return log("bad configuration \(configuration)") }
        let hosts = parts[0].split(separator: ",").map(String.init)
        let port = String(parts[1])
        let serverFingerprint = String(parts[2])
        do {
            let clock = ContinuousClock()
            let keyStart = clock.now
            let (key, created) = try SpikeIdentity.secureEnclaveKey()
            log("SE key \(created ? "created" : "reused") in \(keyStart.duration(to: clock.now))")
            let x963 = try SpikeIdentity.publicKeyBytes(key)
            log("client fp=\(SpikeIdentity.fingerprint(x963))")

            let host = hosts[0]
            let base = "\(host):\(port)"
            // Case 4: no identity still reaches the server (pairing path).
            let anonymous = SpikeSession(serverFingerprint: serverFingerprint, identity: nil)
            log("4 anon whoami: \(try await anonymous.get("https://\(base)/whoami"))")

            var identity = SpikeIdentity.existingIdentity()
            if identity == nil {
                let der = try await anonymous.post("https://\(base)/csr", body: x963)
                try SpikeIdentity.store(certificateDER: der)
                identity = SpikeIdentity.existingIdentity()
                log("certificate issued and stored (\(der.count) B)")
            } else {
                log("3 identity reused from Keychain (app relaunch)")
            }
            guard let identity else { return log("FAIL no SecIdentity from Keychain") }

            for host in hosts {
                let base = "\(host):\(port)"
                let session = SpikeSession(serverFingerprint: serverFingerprint, identity: identity)
                let start = clock.now
                let who = try await session.get("https://\(base)/whoami")
                log("1 [\(host)] REST whoami: \(who) in \(start.duration(to: clock.now))")
                let wsStart = clock.now
                let (peer, echoed) = try await session.webSocketEcho("wss://\(base)/echo", bytes: 1 << 20)
                log("2 [\(host)] WS first: \(peer) echo 1MiB=\(echoed) in \(wsStart.duration(to: clock.now))")
                log("  client-cert challenges seen: \(session.clientChallenges)")
            }
            log("DONE")
        } catch {
            log("FAIL \(error)")
        }
    }
}

enum SpikeIdentity {
    static let tag = Data("app.vivaz.trail.remote.spike.key".utf8)
    static let certificateLabel = "Trail Remote spike certificate"

    static func secureEnclaveKey() throws -> (SecKey, Bool) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true,
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let item {
            return (item as! SecKey, false)
        }
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, &error
        ) else { throw error!.takeRetainedValue() }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tag,
                kSecAttrAccessControl as String: access,
            ],
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw error!.takeRetainedValue()
        }
        return (key, true)
    }

    static func publicKeyBytes(_ key: SecKey) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let publicKey = SecKeyCopyPublicKey(key),
              let data = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?
        else { throw error?.takeRetainedValue() ?? SpikeError("no public key") }
        return data
    }

    static func fingerprint(_ x963: Data) -> String {
        SHA256.hash(data: x963).map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    static func store(certificateDER: Data) throws {
        guard let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData) else {
            throw SpikeError("bad certificate DER")
        }
        SecItemDelete([kSecClass as String: kSecClassCertificate, kSecAttrLabel as String: certificateLabel] as CFDictionary)
        let status = SecItemAdd([
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: certificate,
            kSecAttrLabel as String: certificateLabel,
        ] as CFDictionary, nil)
        guard status == errSecSuccess else { throw SpikeError("SecItemAdd certificate \(status)") }
    }

    /// The identity the Keychain forms from the stored certificate and the Secure Enclave key.
    static func existingIdentity() -> SecIdentity? {
        var item: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass as String: kSecClassIdentity,
            kSecAttrLabel as String: certificateLabel,
            kSecReturnRef as String: true,
        ] as CFDictionary, &item)
        guard status == errSecSuccess, let item else {
            print("MTLSSpike: identity lookup status=\(status)")
            return nil
        }
        return (item as! SecIdentity)
    }
}

struct SpikeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

final class SpikeSession: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let serverFingerprint: String
    let identity: SecIdentity?
    private(set) var clientChallenges = 0
    private lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)

    init(serverFingerprint: String, identity: SecIdentity?) {
        self.serverFingerprint = serverFingerprint
        self.identity = identity
    }

    func get(_ url: String) async throws -> String {
        let (data, _) = try await session.data(from: URL(string: url)!)
        return String(decoding: data, as: UTF8.self)
    }

    func post(_ url: String, body: Data) async throws -> Data {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        let (data, response) = try await session.upload(for: request, from: body)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SpikeError("csr status \(response)") }
        return data
    }

    func webSocketEcho(_ url: String, bytes: Int) async throws -> (String, Bool) {
        let task = session.webSocketTask(with: URL(string: url)!)
        task.maximumMessageSize = 4 * 1024 * 1024
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }
        let first = try await task.receive()
        var peer = "?"
        if case let .string(text) = first { peer = text }
        let payload = Data((0 ..< bytes).map { UInt8(truncatingIfNeeded: $0) })
        try await task.send(.data(payload))
        let back = try await task.receive()
        if case let .data(data) = back { return (peer, data == payload) }
        return (peer, false)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = challenge.protectionSpace.serverTrust,
                  let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
                  let key = SecCertificateCopyKey(leaf),
                  let x963 = SecKeyCopyExternalRepresentation(key, nil) as Data?,
                  SpikeIdentity.fingerprint(x963) == serverFingerprint
            else {
                print("MTLSSpike: server fingerprint mismatch")
                return (.cancelAuthenticationChallenge, nil)
            }
            return (.useCredential, URLCredential(trust: trust))
        case NSURLAuthenticationMethodClientCertificate:
            clientChallenges += 1
            guard let identity else { return (.performDefaultHandling, nil) }
            return (.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .forSession))
        default:
            return (.performDefaultHandling, nil)
        }
    }
}
#endif
