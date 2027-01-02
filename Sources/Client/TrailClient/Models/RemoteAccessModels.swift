import Foundation

/// Remote access to this Mac's daemon, as the Desktop, the CLI and the MCP read it.
public struct TrailRemoteAccessStatus: Codable, Hashable, Sendable {
    public let enabled: Bool
    /// Whether the remote listener accepts connections now.
    public let listening: Bool
    /// Whether macOS denies Trail the Local Network while remote access is on: Trail Mobile cannot
    /// find this Mac until the person allows Trail in System Settings › Privacy & Security › Local Network.
    public let localNetworkDenied: Bool
    public let port: Int
    /// This Mac's local network addresses, while remote access is on.
    public let addresses: [String]
    public let daemonID: String
    /// SHA-256 (lowercase hex) of the daemon's authority certificate, which clients pin.
    public let fingerprint: String
    public let pairingSession: TrailRemotePairingSession?
    public let pendingRequests: [TrailRemotePairingRequest]
    public let clients: [TrailRemoteClient]
    /// Devices that paired by QR in the last ten minutes and are still paired:
    /// the Mac's "paired" notice, with Forget (`revokeRemoteClient`).
    public let recentDirectPairings: [TrailRemoteDirectPairing]
    /// Whether nearby pairing is accepted now.
    public let nearbyPairing: TrailRemoteNearbyPairingState

    private enum CodingKeys: String, CodingKey {
        case enabled, listening, localNetworkDenied, port, addresses
        case daemonID = "daemonId"
        case fingerprint, pairingSession, pendingRequests, clients, recentDirectPairings, nearbyPairing
    }
    public init(
        enabled: Bool,
        listening: Bool,
        localNetworkDenied: Bool = false,
        port: Int,
        addresses: [String],
        daemonID: String,
        fingerprint: String,
        pairingSession: TrailRemotePairingSession?,
        pendingRequests: [TrailRemotePairingRequest],
        clients: [TrailRemoteClient],
        recentDirectPairings: [TrailRemoteDirectPairing] = [],
        nearbyPairing: TrailRemoteNearbyPairingState = .init()
    ) {
        self.enabled = enabled
        self.listening = listening
        self.localNetworkDenied = localNetworkDenied
        self.port = port
        self.addresses = addresses
        self.daemonID = daemonID
        self.fingerprint = fingerprint
        self.pairingSession = pairingSession
        self.pendingRequests = pendingRequests
        self.clients = clients
        self.recentDirectPairings = recentDirectPairings
        self.nearbyPairing = nearbyPairing
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        listening = try values.decode(Bool.self, forKey: .listening)
        localNetworkDenied = try values.decodeIfPresent(Bool.self, forKey: .localNetworkDenied) ?? false
        port = try values.decode(Int.self, forKey: .port)
        addresses = try values.decode([String].self, forKey: .addresses)
        daemonID = try values.decode(String.self, forKey: .daemonID)
        fingerprint = try values.decode(String.self, forKey: .fingerprint)
        pairingSession = try values.decodeIfPresent(TrailRemotePairingSession.self, forKey: .pairingSession)
        pendingRequests = try values.decode([TrailRemotePairingRequest].self, forKey: .pendingRequests)
        clients = try values.decode([TrailRemoteClient].self, forKey: .clients)
        recentDirectPairings = try values.decodeIfPresent([TrailRemoteDirectPairing].self, forKey: .recentDirectPairings) ?? []
        nearbyPairing = try values.decodeIfPresent(TrailRemoteNearbyPairingState.self, forKey: .nearbyPairing) ?? .init()
    }
}

/// Which secret a pairing window issues. The Mac tells them apart by the secret
/// that arrives: a device that scans the QR pairs directly, one that uses the copied link waits
/// for the code and the person's approval.
public enum TrailRemotePairingSecretKind: String, Codable, Hashable, Sendable {
    case qr
    case link
}

/// How a pairing request came in.
public enum TrailRemotePairingKind: String, Codable, Hashable, Sendable {
    case qr
    case link
    case nearby
}

/// An open pairing window: what the QR encodes, valid once until `expiresAt`. Only
/// the call that opened the window returns it: the status read never carries it, because a
/// `qr` secret pairs a device with no approval.
public struct TrailRemotePairingSession: Codable, Hashable, Sendable {
    public let sessionID: String
    public let expiresAt: Date
    /// `qr` unless the window was opened for "Copy Link".
    public let kind: TrailRemotePairingSecretKind
    /// `https://gettrail.dev/pair#...`, the QR's content (every field in the fragment). It carries the one-time secret: show it,
    /// never log it.
    public let pairingURL: String

    private enum CodingKeys: String, CodingKey {
        case sessionID = "sessionId"
        case expiresAt, kind, pairingURL
    }
    public init(
        sessionID: String,
        expiresAt: Date,
        pairingURL: String,
        kind: TrailRemotePairingSecretKind = .qr
    ) {
        self.sessionID = sessionID
        self.expiresAt = expiresAt
        self.kind = kind
        self.pairingURL = pairingURL
    }
}

/// A device that paired by scanning the QR, for the Mac's notice.
public struct TrailRemoteDirectPairing: Codable, Hashable, Sendable {
    public let requestID: String
    public let clientID: String
    public let deviceName: String
    public let deviceModel: String
    /// Source address of the device's request.
    public let origin: String?
    public let pairedAt: Date

    private enum CodingKeys: String, CodingKey {
        case requestID = "requestId"
        case clientID = "clientId"
        case deviceName, deviceModel, origin, pairedAt
    }
    public init(
        requestID: String,
        clientID: String,
        deviceName: String,
        deviceModel: String,
        origin: String?,
        pairedAt: Date
    ) {
        self.requestID = requestID
        self.clientID = clientID
        self.deviceName = deviceName
        self.deviceModel = deviceModel
        self.origin = origin
        self.pairedAt = pairedAt
    }
}

/// Whether the Mac takes a nearby pairing request now: an approver must be
/// present (the Desktop reads the status as one) and the pause three refusals started must be over.
public struct TrailRemoteNearbyPairingState: Codable, Hashable, Sendable {
    public let accepting: Bool
    public let approverPresent: Bool
    public let pausedUntil: Date?

    public init(accepting: Bool = false, approverPresent: Bool = false, pausedUntil: Date? = nil) {
        self.accepting = accepting
        self.approverPresent = approverPresent
        self.pausedUntil = pausedUntil
    }
}

/// An iPhone or iPad waiting for the person on the Mac to allow it.
public struct TrailRemotePairingRequest: Codable, Hashable, Sendable, CustomDebugStringConvertible {
    public let requestID: String
    public let deviceName: String
    public let deviceModel: String
    /// For nearby pairing only the local approver receives the digits, until verified.
    /// A link shows the same digits on both devices.
    public let confirmationCode: String
    public let requestedAt: Date
    /// `link` or `nearby` (a QR request never waits); absent reads as `link`.
    public let kind: TrailRemotePairingKind
    /// Source address of the device's request, to judge one the person did not start.
    public let origin: String?
    /// An approver already put this request in front of the person at the Mac.
    public let shown: Bool
    /// Only the service can confirm the code entered by the nearby device.
    public let codeVerified: Bool

    public var debugDescription: String {
        "TrailRemotePairingRequest(kind: \(kind), shown: \(shown), codeVerified: \(codeVerified))"
    }

    private enum CodingKeys: String, CodingKey {
        case requestID = "requestId"
        case deviceName, deviceModel, confirmationCode, requestedAt, kind, origin, shown, codeVerified
    }

    /// The nearby code belongs only in the approval window. A serialized status
    /// must never restore it, even if it came from an approver read.
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(requestID, forKey: .requestID)
        try values.encode(deviceName, forKey: .deviceName)
        try values.encode(deviceModel, forKey: .deviceModel)
        try values.encode(kind == .nearby ? "" : confirmationCode, forKey: .confirmationCode)
        try values.encode(requestedAt, forKey: .requestedAt)
        try values.encode(kind, forKey: .kind)
        try values.encodeIfPresent(origin, forKey: .origin)
        try values.encode(shown, forKey: .shown)
        try values.encode(codeVerified, forKey: .codeVerified)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        requestID = try values.decode(String.self, forKey: .requestID)
        deviceName = try values.decode(String.self, forKey: .deviceName)
        deviceModel = try values.decode(String.self, forKey: .deviceModel)
        requestedAt = try values.decode(Date.self, forKey: .requestedAt)
        let kind = try values.decodeIfPresent(TrailRemotePairingKind.self, forKey: .kind) ?? .link
        self.kind = kind
        let code = try values.decode(String.self, forKey: .confirmationCode)
        confirmationCode = kind == .nearby ? "" : code
        origin = try values.decodeIfPresent(String.self, forKey: .origin)
        shown = try values.decodeIfPresent(Bool.self, forKey: .shown) ?? (kind != .nearby)
        codeVerified = try values.decodeIfPresent(Bool.self, forKey: .codeVerified) ?? false
    }
    public init(
        requestID: String,
        deviceName: String,
        deviceModel: String,
        confirmationCode: String,
        requestedAt: Date,
        kind: TrailRemotePairingKind = .link,
        origin: String? = nil,
        shown: Bool = false,
        codeVerified: Bool = false
    ) {
        self.requestID = requestID
        self.deviceName = deviceName
        self.deviceModel = deviceModel
        self.confirmationCode = confirmationCode
        self.requestedAt = requestedAt
        self.kind = kind
        self.origin = origin
        self.shown = shown
        self.codeVerified = codeVerified
    }
}

/// A paired iPhone or iPad.
public struct TrailRemoteClient: Codable, Hashable, Sendable {
    public let clientID: String
    public let deviceName: String
    public let deviceModel: String
    public let pairedAt: Date
    public let lastSeenAt: Date?
    /// When the device's current certificate stops working. A device in use
    /// renews it long before; one past this date pairs again.
    public let certificateExpiresAt: Date?

    private enum CodingKeys: String, CodingKey {
        case clientID = "clientId"
        case deviceName, deviceModel, pairedAt, lastSeenAt, certificateExpiresAt
    }
    public init(
        clientID: String,
        deviceName: String,
        deviceModel: String,
        pairedAt: Date,
        lastSeenAt: Date?,
        certificateExpiresAt: Date? = nil
    ) {
        self.clientID = clientID
        self.deviceName = deviceName
        self.deviceModel = deviceModel
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
        self.certificateExpiresAt = certificateExpiresAt
    }
}

/// A paired device's renewed client certificate.
public struct TrailRemoteClientCertificate: Hashable, Sendable {
    public let certificateDER: Data
    public let expiresAt: Date

    public init(certificateDER: Data, expiresAt: Date) {
        self.certificateDER = certificateDER
        self.expiresAt = expiresAt
    }
}

/// What a device gets back when it asks to pair: the request to follow and the six-digit code
/// it shows, for the person at the Mac to compare.
public struct TrailRemotePairingTicket: Codable, Hashable, Sendable {
    public let requestID: String
    public let confirmationCode: String
    /// `qr` when the secret was the QR's: the Mac pairs the device without a code.
    public let kind: TrailRemotePairingKind

    public init(requestID: String, confirmationCode: String, kind: TrailRemotePairingKind = .link) {
        self.requestID = requestID
        self.confirmationCode = confirmationCode
        self.kind = kind
    }
}

/// The Mac's answer to a nearby pairing request: the request to follow.
public struct TrailNearbyPairingTicket: Hashable, Sendable {
    public let requestID: String
    public let daemonID: String
    public let macName: String
    /// When the request expires. Nothing extends it.
    public let expiresAt: Date

    public init(requestID: String, daemonID: String, macName: String, expiresAt: Date) {
        self.requestID = requestID
        self.daemonID = daemonID
        self.macName = macName
        self.expiresAt = expiresAt
    }
}

/// A single directed operation on the nearby request. None carries the digits.
public enum TrailNearbyPairingOperation: Hashable, Sendable {
    /// Starts an attempt at the code with the device's first message. It spends one of the three.
    case begin(message: Data)
    /// The device's proof, sent only after the Mac's was checked.
    case finish(attempt: Int, proof: Data)
    /// The Mac's proof did not match the digits the person entered.
    case reject(attempt: Int)
    case cancel
    case wait(shown: Bool, verified: Bool)
    case status
}

/// Where a device's pairing request stands; once allowed, its client ID and certificate.
public struct TrailRemotePairingOutcome: Codable, Hashable, Sendable {
    public enum State: String, Codable, Hashable, Sendable {
        case pending
        case allowed
        case refused
        case expired
    }

    public let requestID: String
    public let state: State
    public let clientID: String?
    /// The issued client certificate, DER.
    public let certificateDER: Data?
    /// Whether the Mac presented the request. Nearby entry waits for this signal.
    public let shown: Bool
    public let codeVerified: Bool?
    public let attemptsExhausted: Bool
    /// The Mac's side of the attempt that `begin` started. Only in its answer.
    public let attempt: TrailNearbyPairingAnswer?

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        requestID = try values.decode(String.self, forKey: .requestID)
        state = try values.decode(State.self, forKey: .state)
        clientID = try values.decodeIfPresent(String.self, forKey: .clientID)
        certificateDER = try values.decodeIfPresent(Data.self, forKey: .certificateDER)
        shown = try values.decode(Bool.self, forKey: .shown)
        codeVerified = try values.decodeIfPresent(Bool.self, forKey: .codeVerified)
        attemptsExhausted = try values.decodeIfPresent(Bool.self, forKey: .attemptsExhausted) ?? false
        attempt = try values.decodeIfPresent(TrailNearbyPairingAnswer.self, forKey: .attempt)
    }

    public init(
        requestID: String,
        state: State,
        clientID: String?,
        certificateDER: Data?,
        shown: Bool = true,
        codeVerified: Bool? = nil,
        attemptsExhausted: Bool = false,
        attempt: TrailNearbyPairingAnswer? = nil
    ) {
        self.requestID = requestID
        self.state = state
        self.clientID = clientID
        self.certificateDER = certificateDER
        self.shown = shown
        self.codeVerified = codeVerified
        self.attemptsExhausted = attemptsExhausted
        self.attempt = attempt
    }
}

/// What the Mac answers to the start of an attempt.
public struct TrailNearbyPairingAnswer: Codable, Hashable, Sendable {
    public let number: Int
    /// Proves that the Mac knows the digits, to a device that entered the same ones.
    public let proof: Data

    public init(number: Int, proof: Data) {
        self.number = number
        self.proof = proof
    }
}

/// When a paired device asks its Mac for a fresh client certificate. A certificate lasts 90 days
/// and the Mac refuses an expired one, so a device renews early and often: each renewal restarts
/// the 90 days, and a device that connects at least once in that time never pairs again.
public enum TrailRemoteCertificateRenewal {
    /// A certificate older than this is renewed at the next connection.
    public static let interval: TimeInterval = 7 * 24 * 3_600

    /// Whether to renew now. `renewedAt` is when this device last received a certificate (pairing
    /// counts); nil when unknown, which renews.
    public static func isDue(renewedAt: Date?, now: Date = Date()) -> Bool {
        guard let renewedAt else { return true }
        // A clock set back must not postpone renewal forever.
        return now.timeIntervalSince(renewedAt) >= interval || renewedAt > now
    }
}
