import Crypto
import Foundation
import TrailRemotePairing
import TrailRuntime
import X509

/// Pairing a new iPhone or iPad, three ways.
///
/// - **QR**: the Mac opens a short window and shows a QR with a one-time secret of kind `qr`;
///   the device sends the secret and a signing request made with its Secure Enclave key. Opening
///   the QR is the person's act of presence, so the request is allowed at once (the service does
///   it) and the Mac only tells the person afterwards.
/// - **Link**: the same, with a secret of kind `link` (the person clicked "Copy Link"). The
///   request waits until the person at the Mac allows or refuses it; both screens show the same
///   six-digit code, so the person allows the device they hold.
/// - **Nearby**: no secret. The device found the Mac on the local network and asks to pair; the
///   Mac commits to a nonce before it sees the device's, both derive a six-digit code from the two
///   nonces and the two keys (`TrailRemotePairingSAS`), and the person compares it. One request at
///   a time, only while an approver is present, limited per source address (an IPv6 /64 counts as
///   one address) and paused after three refusals, or requests the person saw and let expire, in a
///   row. A request nobody revealed (so the person never saw a prompt) expires without a strike:
///   otherwise one host on the LAN could keep nearby pairing paused for good. The daemon tells the kinds apart by the secret that
///   arrives, never by what the device says.
actor RemotePairingCoordinator {
    /// Which secret a window issues.
    enum SecretKind: String, Sendable {
        case qr
        case link
    }

    /// How a request came in.
    enum Kind: String, Sendable {
        case qr
        case link
        case nearby
    }

    struct Session: Hashable, Sendable {
        let sessionID: String
        let secret: String
        let kind: SecretKind
        let expiresAt: Date
        var failedAttempts = 0
        var used = false
    }

    enum State: String, Sendable {
        /// A nearby request that waits for the device's nonce.
        case awaitingReveal
        case pending
        case allowed
        case refused
        case expired
    }

    struct Request: Hashable, Sendable {
        let requestID: String
        let kind: Kind
        /// Source address of the device's request; nil when the transport did not give one.
        let origin: String?
        let deviceName: String
        let deviceModel: String
        let signingRequestDER: [UInt8]
        let keyFingerprint: String
        /// Six digits; empty while a nearby request waits for the device's nonce.
        var confirmationCode: String
        let requestedAt: Date
        var state: State
        /// When the request entered its current state.
        var stateSince: Date
        var clientID: String?
        var certificateDER: Data?
        /// When an approver put the request in front of the person at the Mac.
        /// The device keeps its code hidden until then; nil while nobody did.
        var shownAt: Date?
        /// What the device reads: a QR request has no prompt to wait for.
        var isShown: Bool { kind == .qr || shownAt != nil }
        /// SHA-256 of the device key's SubjectPublicKeyInfo (nearby).
        var keyHash: [UInt8] = []
        /// The Mac's nonce and its commitment (nearby); the nonce stays secret until the reveal.
        var macNonce: [UInt8] = []
        var commitment: [UInt8] = []
        var deviceNonce: [UInt8] = []
    }

    /// What the Desktop reads about nearby pairing.
    struct NearbyState: Hashable, Sendable {
        let accepting: Bool
        let approverPresent: Bool
        let pausedUntil: Date?
    }

    static let sessionLifetime: TimeInterval = 120
    /// A nearby request waits this long for the device's nonce.
    static let nearbyRevealLifetime: TimeInterval = 30
    /// A revealed nearby request waits this long for the person at the Mac.
    static let nearbyApprovalLifetime: TimeInterval = 120
    /// Nearby requests accepted per source address in `nearbyAddressWindow`.
    static let maximumNearbyRequestsPerAddress = 3
    static let nearbyAddressWindow: TimeInterval = 600
    /// This many nearby requests the person refused, or saw and let expire, in a row pause nearby
    /// pairing. Requests that expire unshown (never revealed, or no approver put the prompt up) never count.
    static let nearbyFailuresBeforePause = 3
    static let nearbyPauseDuration: TimeInterval = 600
    /// An approver (the Desktop reading the status) counts as present this long after its last read.
    static let approverPresenceWindow: TimeInterval = 10
    /// Finished requests stay readable this long after they were made.
    static let retention: TimeInterval = 600
    /// A wrong secret this many times closes the window.
    static let maximumFailedAttempts = 5
    /// Pairing attempts accepted per minute, whatever the session: a guessing device gets nowhere.
    static let maximumAttemptsPerMinute = 10
    /// An unanswered request expires after this long.
    static let requestLifetime: TimeInterval = 300

    private var sessions: [SecretKind: Session] = [:]
    private var requests: [String: Request] = [:]
    private var recentAttempts: [Date] = []
    /// Nearby attempts have their own minute budget: spam on that route never closes the QR's.
    private var recentNearbyAttempts: [Date] = []
    private var nearbyRequestTimes: [String: [Date]] = [:]
    private var consecutiveNearbyFailures = 0
    private var nearbyPausedUntil: Date?
    private var approverSeenAt: Date?
    private var availabilityObserver: (@Sendable (Bool) async -> Void)?
    private var lastAnnouncedAvailability: Bool?
    private var availabilityTimers: [UUID: Task<Void, Never>] = [:]
    /// Requests being allowed right now (certificate issued, client saved): no second decision
    /// may start on them until `decide` finishes or `abandonDecision` gives them back.
    private var deciding: Set<String> = []

    /// Opens a new window of `kind`, closing the previous one of that kind. The kinds are
    /// independent: copying the link does not close the QR.
    func startSession(kind: SecretKind = .qr, now: Date = Date()) -> Session {
        let session = Session(
            sessionID: "pair-\(Self.randomHex(8))",
            secret: Self.randomHex(16),
            kind: kind,
            expiresAt: now.addingTimeInterval(Self.sessionLifetime)
        )
        sessions[kind] = session
        return session
    }

    func activeSession(kind: SecretKind = .qr, now: Date = Date()) -> Session? {
        guard let session = sessions[kind], !session.used, session.expiresAt > now,
              session.failedAttempts < Self.maximumFailedAttempts
        else { return nil }
        return session
    }

    /// Requests waiting for the person at the Mac: nearby ones once revealed, and links. A QR
    /// request never waits (it is allowed as it comes in).
    func pendingRequests(now: Date = Date()) -> [Request] {
        expireStale(now: now)
        return requests.values.filter { $0.state == .pending && $0.kind != .qr }
            .sorted { $0.requestedAt < $1.requestedAt }
    }

    /// Devices that paired by QR in the last ten minutes, for the Mac's "paired" notice.
    func recentDirectPairings(now: Date = Date()) -> [Request] {
        expireStale(now: now)
        return requests.values
            .filter { $0.kind == .qr && $0.state == .allowed && now.timeIntervalSince($0.stateSince) < Self.retention }
            .sorted { $0.requestedAt < $1.requestedAt }
    }

    // MARK: - Approver presence and nearby availability

    /// An approver (the Desktop) read the status now.
    func markApproverPresent(now: Date = Date()) async {
        approverSeenAt = now
        scheduleAvailabilityCheck(after: Self.approverPresenceWindow)
        await refreshAvailability(now: now)
    }

    func approverPresent(now: Date = Date()) -> Bool {
        guard let approverSeenAt else { return false }
        return now.timeIntervalSince(approverSeenAt) < Self.approverPresenceWindow
    }

    func nearbyState(now: Date = Date()) -> NearbyState {
        expireStale(now: now)
        let paused = activePause(now: now)
        let present = approverPresent(now: now)
        return NearbyState(accepting: present && paused == nil, approverPresent: present, pausedUntil: paused)
    }

    /// Lifts the pause three refusals or expirations in a row started.
    func resumeNearby(now: Date = Date()) async {
        nearbyPausedUntil = nil
        consecutiveNearbyFailures = 0
        await refreshAvailability(now: now)
    }

    /// `observer` hears whether nearby pairing is accepted whenever that changes (it feeds the
    /// Bonjour `np` entry).
    func setAvailabilityObserver(_ observer: (@Sendable (Bool) async -> Void)?) {
        availabilityObserver = observer
        lastAnnouncedAvailability = nil
    }

    private func activePause(now: Date) -> Date? {
        guard let until = nearbyPausedUntil, until > now else { return nil }
        return until
    }

    private func refreshAvailability(now: Date) async {
        let accepting = approverPresent(now: now) && activePause(now: now) == nil
        guard accepting != lastAnnouncedAvailability else { return }
        lastAnnouncedAvailability = accepting
        await availabilityObserver?(accepting)
    }

    /// Presence and pauses end without any request arriving: look again when they do.
    private func scheduleAvailabilityCheck(after delay: TimeInterval) {
        guard availabilityObserver != nil else { return }
        let id = UUID()
        availabilityTimers[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay + 0.1))
            guard !Task.isCancelled else { return }
            await self?.refreshAvailability(now: Date())
            await self?.timerFinished(id)
        }
    }

    /// A timer that ran leaves the table (a cancelled one is removed by `reset`).
    private func timerFinished(_ id: UUID) {
        availabilityTimers[id] = nil
    }

    /// How many availability timers are alive (tests).
    var availabilityTimerCount: Int { availabilityTimers.count }

    /// `text` without control, format or line/paragraph separator characters (escape sequences,
    /// bidi overrides), trimmed; nil when nothing printable is left or it is too long.
    static func printable(_ text: String, maximumLength: Int) -> String? {
        let kept = text.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }
        let cleaned = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty, cleaned.count <= maximumLength else { return nil }
        return cleaned
    }

    /// A device asks to pair. Throws `forbidden` for anything but the open window's secret.
    func submit(
        sessionID: String,
        secret: String,
        deviceName: String,
        deviceModel: String,
        signingRequestDER: [UInt8],
        origin: String? = nil,
        now: Date = Date()
    ) throws -> Request {
        // Only attempts at an open window count: a request naming no open session spends
        // nobody's budget, so it cannot lock the person at the Mac out of pairing.
        guard var session = sessions.values.first(where: { $0.sessionID == sessionID }),
              !session.used, session.expiresAt > now,
              session.failedAttempts < Self.maximumFailedAttempts
        else { throw Self.refusal("pairing_session_unavailable") }
        recentAttempts.removeAll { now.timeIntervalSince($0) > 60 }
        guard recentAttempts.count < Self.maximumAttemptsPerMinute else {
            throw Self.refusal("pairing_rate_limited")
        }
        recentAttempts.append(now)
        guard DaemonBearerToken.constantTimeEqual(Array(session.secret.utf8), Array(secret.utf8)) else {
            session.failedAttempts += 1
            sessions[session.kind] = session
            throw Self.refusal("pairing_secret_mismatch")
        }
        let parsed = try Self.parsedDevice(
            deviceName: deviceName, deviceModel: deviceModel, signingRequestDER: signingRequestDER
        )
        let deviceName = parsed.deviceName
        let deviceModel = parsed.deviceModel
        let keyInfo = parsed.keyInfo
        // One device per window: the secret is spent once its request is in.
        session.used = true
        sessions[session.kind] = session
        let pending = Request(
            requestID: "req-\(Self.randomHex(8))",
            kind: session.kind == .qr ? .qr : .link,
            origin: origin,
            deviceName: deviceName,
            deviceModel: deviceModel,
            signingRequestDER: signingRequestDER,
            keyFingerprint: RemoteClientStore.keyFingerprint(subjectPublicKeyInfoDER: keyInfo),
            confirmationCode: Self.confirmationCode(secret: secret, subjectPublicKeyInfoDER: keyInfo),
            requestedAt: now,
            state: .pending,
            stateSince: now
        )
        requests[pending.requestID] = pending
        return pending
    }

    /// Step 1 of nearby pairing: a device asks to pair with no secret. The request waits in
    /// `awaitingReveal` for the device's nonce; the Mac's stays hidden behind its commitment.
    /// `authorityFingerprint` is the 32 raw bytes of the daemon authority's fingerprint.
    func submitNearby(
        deviceName: String,
        deviceModel: String,
        signingRequestDER: [UInt8],
        authorityFingerprint: [UInt8],
        origin: String?,
        now: Date = Date()
    ) throws -> Request {
        expireStale(now: now)
        // Cheap refusals first, none spending a budget.
        if activePause(now: now) != nil { throw Self.refusal("pairing_nearby_paused") }
        guard approverPresent(now: now) else { throw Self.refusal("pairing_no_approver") }
        // Busy before any budget: a request turned away because another one is in flight must not
        // spend the minute budget the person at the Mac needs for their own.
        guard !requests.values.contains(where: { $0.kind == .nearby && ($0.state == .awaitingReveal || $0.state == .pending) })
        else { throw Self.refusal("pairing_nearby_busy") }
        let address = Self.originBucket(origin)
        nearbyRequestTimes = nearbyRequestTimes.compactMapValues { times in
            let kept = times.filter { now.timeIntervalSince($0) < Self.nearbyAddressWindow }
            return kept.isEmpty ? nil : kept
        }
        guard (nearbyRequestTimes[address] ?? []).count < Self.maximumNearbyRequestsPerAddress else {
            throw Self.refusal("pairing_rate_limited")
        }
        recentNearbyAttempts.removeAll { now.timeIntervalSince($0) > 60 }
        guard recentNearbyAttempts.count < Self.maximumAttemptsPerMinute else {
            throw Self.refusal("pairing_rate_limited")
        }
        recentNearbyAttempts.append(now)
        let parsed = try Self.parsedDevice(
            deviceName: deviceName, deviceModel: deviceModel, signingRequestDER: signingRequestDER
        )
        let keyHash = TrailRemotePairingSAS.keyHash(subjectPublicKeyInfoDER: parsed.keyInfo)
        let macNonce = TrailRemotePairingSAS.makeNonce()
        let commitment: [UInt8]
        do {
            commitment = try TrailRemotePairingSAS.commitment(
                authorityFingerprint: authorityFingerprint, keyHash: keyHash, macNonce: macNonce
            )
        } catch {
            throw TrailError(code: .internal, message: "The pairing commitment could not be made.")
        }
        nearbyRequestTimes[address, default: []].append(now)
        let request = Request(
            requestID: "req-\(Self.randomHex(8))",
            kind: .nearby,
            origin: origin,
            deviceName: parsed.deviceName,
            deviceModel: parsed.deviceModel,
            signingRequestDER: signingRequestDER,
            keyFingerprint: RemoteClientStore.keyFingerprint(subjectPublicKeyInfoDER: parsed.keyInfo),
            confirmationCode: "",
            requestedAt: now,
            state: .awaitingReveal,
            stateSince: now,
            keyHash: keyHash,
            macNonce: macNonce,
            commitment: commitment
        )
        requests[request.requestID] = request
        return request
    }

    /// Step 2 of nearby pairing: the device's nonce arrives, the Mac's is opened and the code is
    /// computed. One reveal per request: a second one, or one after the request expired, is
    /// refused. The request is then `pending`, for the person at the Mac.
    func reveal(
        requestID: String,
        deviceNonce: [UInt8],
        authorityFingerprint: [UInt8],
        now: Date = Date()
    ) throws -> Request {
        expireStale(now: now)
        guard var request = requests[requestID], request.kind == .nearby else {
            throw Self.noPendingRequest(requestID)
        }
        guard request.state == .awaitingReveal, request.deviceNonce.isEmpty else {
            throw Self.refusal(request.deviceNonce.isEmpty ? "pairing_reveal_expired" : "pairing_reveal_repeated")
        }
        guard deviceNonce.count == TrailRemotePairingSAS.nonceLength else {
            throw TrailError(code: .invalidArgument, message: "The device nonce must be 32 bytes.")
        }
        let code: String
        do {
            code = try TrailRemotePairingSAS.code(
                authorityFingerprint: authorityFingerprint,
                keyHash: request.keyHash,
                deviceNonce: deviceNonce,
                macNonce: request.macNonce
            )
        } catch {
            throw TrailError(code: .internal, message: "The pairing code could not be made.")
        }
        request.deviceNonce = deviceNonce
        request.confirmationCode = code
        request.state = .pending
        request.stateSince = now
        requests[requestID] = request
        return request
    }

    /// An approver (the Desktop, or the CLI printing the request to a person) put a pending
    /// request in front of the person at the Mac. Idempotent: the first time stays. A request that
    /// is not waiting (unknown, expired, decided) is refused like a decision on it.
    @discardableResult
    func markShown(requestID: String, now: Date = Date()) throws -> Request {
        expireStale(now: now)
        guard var request = requests[requestID], request.state == .pending, request.kind != .qr else {
            throw Self.noPendingRequest(requestID)
        }
        if request.shownAt == nil {
            request.shownAt = now
            requests[requestID] = request
        }
        return request
    }

    /// Whether `code` is the one a `link` or `nearby` request's device shows; refuses when not.
    /// A QR request has no code to compare.
    func verifyCode(_ code: String, requestID: String, now: Date = Date()) throws {
        expireStale(now: now)
        guard let request = requests[requestID], request.state == .pending else {
            throw Self.noPendingRequest(requestID)
        }
        guard request.kind == .qr
            || DaemonBearerToken.constantTimeEqual(Array(request.confirmationCode.utf8), Array(code.utf8))
        else { throw Self.refusal("pairing_code_mismatch") }
    }

    /// The names and the signing request of a device, checked: what both ways in share. The
    /// names reach the Mac's screen and terminal, so they lose control and format characters.
    private static func parsedDevice(
        deviceName: String,
        deviceModel: String,
        signingRequestDER: [UInt8]
    ) throws -> (deviceName: String, deviceModel: String, keyInfo: [UInt8]) {
        guard let deviceName = printable(deviceName, maximumLength: 128),
              let deviceModel = printable(deviceModel, maximumLength: 64)
        else { throw refusal("pairing_device_name_invalid") }
        let request: CertificateSigningRequest
        do {
            request = try CertificateSigningRequest(derEncoded: signingRequestDER)
        } catch {
            throw refusal("pairing_signing_request_malformed")
        }
        guard let publicKey = P256.Signing.PublicKey(request.publicKey),
              request.publicKey.isValidSignature(request.signature, for: request)
        else { throw refusal("pairing_signing_request_invalid") }
        // SubjectPublicKeyInfo DER: what the TLS layer reads from the client certificate too.
        return (deviceName, deviceModel, Array(publicKey.derRepresentation))
    }

    func request(_ requestID: String, now: Date = Date()) -> Request? {
        expireStale(now: now)
        return requests[requestID]
    }

    /// Claims a pending request for allowing it, so a second allow or a refuse arriving while
    /// the certificate is issued and saved (actor reentrancy) is turned away.
    func beginAllowing(_ requestID: String, now: Date = Date()) throws -> Request {
        expireStale(now: now)
        guard let request = requests[requestID], request.state == .pending, !deciding.contains(requestID) else {
            throw Self.noPendingRequest(requestID)
        }
        deciding.insert(requestID)
        return request
    }

    /// Gives back a request `beginAllowing` claimed when allowing it failed.
    func abandonDecision(_ requestID: String) {
        deciding.remove(requestID)
    }

    /// Ends every pairing window and waiting request: remote access was turned off.
    func reset() {
        sessions = [:]
        for (id, request) in requests where request.state == .pending || request.state == .awaitingReveal {
            // Expired by the Mac turning access off, not by the person ignoring it: no strike.
            requests[id]?.state = .expired
        }
        deciding = []
        recentAttempts = []
        recentNearbyAttempts = []
        approverSeenAt = nil
        availabilityTimers.values.forEach { $0.cancel() }
        availabilityTimers = [:]
    }

    /// Marks a pending request allowed (with the issued certificate) or refused. Allowing
    /// needs the claim from `beginAllowing`; refusing a request being allowed is turned away.
    func decide(
        requestID: String,
        allowed: Bool,
        clientID: String? = nil,
        certificateDER: Data? = nil,
        now: Date = Date()
    ) throws -> Request {
        expireStale(now: now)
        guard var request = requests[requestID], request.state == .pending,
              allowed == deciding.contains(requestID)
        else { throw Self.noPendingRequest(requestID) }
        deciding.remove(requestID)
        request.state = allowed ? .allowed : .refused
        request.stateSince = now
        request.clientID = clientID
        request.certificateDER = certificateDER
        requests[requestID] = request
        if request.kind == .nearby { noteNearbyOutcome(allowed: allowed, now: now) }
        return request
    }

    /// Six digits from the secret and the device's key: the device computes the same.
    static func confirmationCode(secret: String, subjectPublicKeyInfoDER: [UInt8]) -> String {
        let digest = Array(SHA256.hash(data: Data(secret.utf8) + Data(subjectPublicKeyInfoDER)))
        let value = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let code = String(value % 1_000_000)
        return String(repeating: "0", count: 6 - code.count) + code
    }

    private func expireStale(now: Date) {
        for (id, request) in requests where request.state == .pending || request.state == .awaitingReveal {
            let age = now.timeIntervalSince(request.stateSince)
            let lifetime: TimeInterval = switch (request.kind, request.state) {
            case (.nearby, .awaitingReveal): Self.nearbyRevealLifetime
            case (.nearby, _): Self.nearbyApprovalLifetime
            default: Self.requestLifetime
            }
            guard age > lifetime else { continue }
            requests[id]?.state = .expired
            // Only a request the person saw (an approver showed its prompt) and ignored is a strike:
            // one revealed but never shown (no approver put it on screen) is not.
            if request.kind == .nearby, request.state == .pending, request.shownAt != nil {
                noteNearbyOutcome(allowed: false, now: now)
            }
        }
        // Finished requests are read once by their device; keep them a while, then drop them.
        requests = requests.filter { now.timeIntervalSince($0.value.requestedAt) < Self.retention }
    }

    /// An allowed nearby request clears the strikes; a refused or expired one adds one, and
    /// the third in a row pauses nearby pairing.
    private func noteNearbyOutcome(allowed: Bool, now: Date) {
        guard !allowed else {
            consecutiveNearbyFailures = 0
            return
        }
        consecutiveNearbyFailures += 1
        guard consecutiveNearbyFailures >= Self.nearbyFailuresBeforePause else { return }
        consecutiveNearbyFailures = 0
        nearbyPausedUntil = now.addingTimeInterval(Self.nearbyPauseDuration)
        scheduleAvailabilityCheck(after: Self.nearbyPauseDuration)
        Task { [weak self] in await self?.refreshAvailability(now: now) }
    }

    /// The key requests are limited by: the address, with an IPv6 address reduced to its /64 (a
    /// host owns a whole /64, so each address in it would otherwise be a fresh budget) and an
    /// IPv4-mapped one to its IPv4 form. Scope ids and brackets are dropped.
    static func originBucket(_ origin: String?) -> String {
        guard var text = origin?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), !text.isEmpty else {
            return "unknown"
        }
        if let zone = text.firstIndex(of: "%") { text = String(text[..<zone]) }
        guard text.contains(":") else { return text }
        var address = in6_addr()
        guard inet_pton(AF_INET6, text, &address) == 1 else { return text }
        let bytes = withUnsafeBytes(of: &address) { Array($0) }
        if bytes[0 ..< 10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
            return bytes[12 ... 15].map(String.init).joined(separator: ".")
        }
        return "v6:" + bytes[0 ..< 8].map { String(format: "%02x", $0) }.joined()
    }

    private static func noPendingRequest(_ requestID: String) -> TrailError {
        TrailError(
            code: .targetNotFound,
            message: "No pairing request is waiting with that ID.",
            details: [.init(key: "requestId", value: requestID)]
        )
    }

    private static func refusal(_ reason: String) -> TrailError {
        TrailError(
            code: .forbidden,
            message: "The pairing request was refused.",
            details: [.init(key: "reason", value: reason)]
        )
    }

    static func randomHex(_ byteCount: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return (0 ..< byteCount).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }
            .joined()
    }
}
