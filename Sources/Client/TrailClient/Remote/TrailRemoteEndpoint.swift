import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Security)
import CryptoKit
import Security

/// A Mac's Trail daemon as Trail Mobile reaches it: its remote listener on the local network,
/// pinned to the daemon's own certificate authority, with this device's client identity once
/// paired.
public struct TrailRemoteEndpoint: Sendable, Hashable {
    public let host: String
    public let port: Int
    /// SHA-256 (lowercase hex) of the daemon's authority certificate, from the pairing QR. The
    /// TLS chain must carry that certificate and chain to it alone.
    public let authorityFingerprint: String
    /// The paired client's identity (Secure Enclave key + issued certificate); nil before pairing,
    /// when only the pairing operations answer.
    public let clientIdentity: TrailRemoteClientIdentity?
    /// Non-nil only in trust-on-first-use mode (`trustingAuthorityOnFirstUse`): where the
    /// authority the Mac presented is recorded. `authorityFingerprint` is empty in that mode.
    public let authorityObservation: TrailRemoteAuthorityObservation?

    public init(host: String, port: Int, authorityFingerprint: String, clientIdentity: TrailRemoteClientIdentity?) {
        self.host = host
        self.port = port
        self.authorityFingerprint = authorityFingerprint.lowercased()
        self.clientIdentity = clientIdentity
        self.authorityObservation = nil
    }

    private init(host: String, port: Int, observation: TrailRemoteAuthorityObservation) {
        self.host = host
        self.port = port
        self.authorityFingerprint = ""
        self.clientIdentity = nil
        self.authorityObservation = observation
    }

    /// An endpoint with no expected fingerprint, for pairing with a Mac found on the network
    /// (the nearby protocol: the confirmation code, not the pin, is what authenticates the
    /// Mac). The first TLS handshake is accepted when the server's leaf is signed by the
    /// authority certificate the chain presents; that authority's fingerprint is recorded in
    /// `authorityObservation` and every later handshake on this endpoint is pinned to it.
    public static func trustingAuthorityOnFirstUse(
        host: String,
        port: Int,
        observation: TrailRemoteAuthorityObservation = TrailRemoteAuthorityObservation()
    ) -> TrailRemoteEndpoint {
        TrailRemoteEndpoint(host: host, port: port, observation: observation)
    }

    /// The authority fingerprint (lowercase hex SHA-256 of its DER) seen in trust-on-first-use
    /// mode; nil before the first handshake, and always nil for a pinned endpoint.
    public var observedAuthorityFingerprint: String? { authorityObservation?.fingerprint }

    var baseURL: URL? {
        var components = URLComponents()
        components.scheme = "https"
        // An IPv6 literal needs brackets in a URL.
        components.host = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        components.port = port
        return components.url
    }
}

/// Where a trust-on-first-use endpoint records the authority it saw. Reference type so the
/// caller that built the endpoint reads what the TLS delegate recorded. Identity-compared.
public final class TrailRemoteAuthorityObservation: @unchecked Sendable, Hashable {
    private let lock = NSLock()
    private var recorded: String?

    public init() {}

    /// Lowercase hex SHA-256 of the DER of the authority certificate first accepted.
    public var fingerprint: String? {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    /// Records `candidate` if nothing is recorded yet, and returns the fingerprint now in force.
    func recordIfUnset(_ candidate: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let recorded { return recorded }
        recorded = candidate
        return candidate
    }

    public static func == (lhs: TrailRemoteAuthorityObservation, rhs: TrailRemoteAuthorityObservation) -> Bool {
        lhs === rhs
    }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// A keychain identity: the Secure Enclave private key and the certificate the daemon issued.
public struct TrailRemoteClientIdentity: @unchecked Sendable, Hashable {
    // SecIdentity is an immutable CF object, safe to share across threads.
    public let identity: SecIdentity

    public init(_ identity: SecIdentity) {
        self.identity = identity
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.identity, rhs.identity) }
    public func hash(into hasher: inout Hasher) { hasher.combine(CFHash(identity)) }
}

/// URL sessions whose TLS trusts only the pinned daemon authority and answers client
/// certificate requests with the paired identity. One per remote endpoint, shared by REST and
/// WebSockets; invalidated with it.
final class DaemonTransport: @unchecked Sendable, Hashable {
    let standard: URLSession
    let lifecycle: URLSession

    init(endpoint: TrailRemoteEndpoint) {
        let delegate = RemoteTLSDelegate(
            authorityFingerprint: endpoint.authorityFingerprint,
            observation: endpoint.authorityObservation,
            identity: endpoint.clientIdentity?.identity
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 15
        // More than the system's six, for requests that wait on the device (see `DaemonEndpoint`), and
        // well under what the daemon admits from one source.
        configuration.httpMaximumConnectionsPerHost = 12
        standard = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        // Starting a cold device is a finite request with a long provider deadline.
        let lifecycleConfiguration = URLSessionConfiguration.ephemeral
        lifecycleConfiguration.timeoutIntervalForRequest = 300
        lifecycleConfiguration.timeoutIntervalForResource = 300
        lifecycle = URLSession(configuration: lifecycleConfiguration, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        // A session keeps its delegate until invalidated.
        standard.finishTasksAndInvalidate()
        lifecycle.finishTasksAndInvalidate()
    }

    static func == (lhs: DaemonTransport, rhs: DaemonTransport) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

final class RemoteTLSDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let authorityFingerprint: String
    private let observation: TrailRemoteAuthorityObservation?
    private let identity: SecIdentity?

    init(authorityFingerprint: String, observation: TrailRemoteAuthorityObservation? = nil, identity: SecIdentity?) {
        self.authorityFingerprint = authorityFingerprint
        self.observation = observation
        self.identity = identity
    }

    /// A nearby request belongs to this endpoint only. A redirect must never
    /// replay a verification or send the entered digits elsewhere.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        observation == nil ? request : nil
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        answer(challenge)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        answer(challenge)
    }

    private func answer(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = challenge.protectionSpace.serverTrust,
                  trustsServer(trust)
            else { return (.cancelAuthenticationChallenge, nil) }
            return (.useCredential, URLCredential(trust: trust))
        case NSURLAuthenticationMethodClientCertificate:
            guard let identity else { return (.performDefaultHandling, nil) }
            return (.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .forSession))
        default:
            return (.performDefaultHandling, nil)
        }
    }

    /// Pinned endpoints check the fixed fingerprint. Trust-on-first-use endpoints accept the
    /// presented authority once, record it, and from then on require exactly that one.
    func trustsServer(_ trust: SecTrust) -> Bool {
        guard let observation else { return Self.trustsPinnedAuthority(trust, fingerprint: authorityFingerprint) }
        if let recorded = observation.fingerprint {
            return Self.trustsPinnedAuthority(trust, fingerprint: recorded)
        }
        guard let presented = Self.presentedAuthorityFingerprint(trust) else { return false }
        // Two first handshakes can race; the one that records first wins, the other must match.
        return observation.recordIfUnset(presented) == presented
    }

    /// Trust-on-first-use evaluation. Returns the fingerprint of a certificate in the chain
    /// (never the leaf) that signs the leaf and evaluates as the only anchor, or nil when no
    /// presented certificate does (a leaf signed by some other CA, or a bare self-signed leaf).
    static func presentedAuthorityFingerprint(_ trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], chain.count > 1 else {
            return nil
        }
        for candidate in chain.dropFirst() {
            guard SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess,
                  SecTrustSetAnchorCertificates(trust, [candidate] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess
            else { continue }
            if SecTrustEvaluateWithError(trust, nil) { return fingerprint(of: candidate) }
        }
        return nil
    }

    /// The chain carries the authority whose DER hashes to `fingerprint`, and evaluates with it as
    /// the only anchor. Basic X.509 rules, not the public-web TLS ones (host name, 825-day
    /// lifetime, CT): the daemon is reached by its LAN address and its own authority, pinned from
    /// the QR, is what identifies it.
    static func trustsPinnedAuthority(_ trust: SecTrust, fingerprint: String) -> Bool {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let authority = chain.first(where: { Self.fingerprint(of: $0) == fingerprint })
        else { return false }
        guard SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [authority] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess
        else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }

    static func fingerprint(of certificate: SecCertificate) -> String {
        let der = SecCertificateCopyData(certificate) as Data
        return SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }
}
#endif
