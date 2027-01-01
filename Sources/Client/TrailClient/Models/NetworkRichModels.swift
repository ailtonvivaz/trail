import Crypto
import Foundation

public struct NetworkBodyReference: Codable, Hashable, Sendable {
    public let sha256: String
    public let byteCount: Int
    public let capturedCount: Int
    public let mediaType: String?
    public let charset: String?
    public let contentEncoding: String?
    public let filename: String?
    public let truncated: Bool

    public init(
        sha256: String,
        byteCount: Int,
        capturedCount: Int,
        mediaType: String? = nil,
        charset: String? = nil,
        contentEncoding: String? = nil,
        filename: String? = nil,
        truncated: Bool
    ) throws {
        guard NetworkRichContract.isCanonicalDigest(sha256),
              byteCount >= 0,
              (0 ... NetworkRichContract.maximumCapturedBodyBytes).contains(capturedCount),
              capturedCount <= byteCount,
              truncated == (capturedCount < byteCount),
              NetworkRichContract.isBoundedOptional(mediaType, maximumByteCount: 1_024),
              NetworkRichContract.isBoundedOptional(charset, maximumByteCount: 256),
              NetworkRichContract.isBoundedOptional(contentEncoding, maximumByteCount: 256),
              NetworkRichContract.isBoundedOptional(filename, maximumByteCount: 4_096)
        else {
            throw NetworkRichContract.invalid(field: "reference")
        }
        self.sha256 = sha256
        self.byteCount = byteCount
        self.capturedCount = capturedCount
        self.mediaType = mediaType
        self.charset = charset
        self.contentEncoding = contentEncoding
        self.filename = filename
        self.truncated = truncated
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            sha256: values.decode(String.self, forKey: .sha256),
            byteCount: values.decode(Int.self, forKey: .byteCount),
            capturedCount: values.decode(Int.self, forKey: .capturedCount),
            mediaType: values.decodeIfPresent(String.self, forKey: .mediaType),
            charset: values.decodeIfPresent(String.self, forKey: .charset),
            contentEncoding: values.decodeIfPresent(String.self, forKey: .contentEncoding),
            filename: values.decodeIfPresent(String.self, forKey: .filename),
            truncated: values.decode(Bool.self, forKey: .truncated)
        )
    }
}

public struct NetworkBodyReadResult: Codable, Hashable, Sendable {
    public let trafficID: String
    public let reference: NetworkBodyReference
    public let data: Data
    public let protocolVersion: TrailProtocolVersion

    public init(
        trafficID: String,
        reference: NetworkBodyReference,
        data: Data,
        protocolVersion: TrailProtocolVersion
    ) throws {
        try NetworkRichContract.validateTrafficID(trafficID)
        guard data.count == reference.capturedCount,
              NetworkRichContract.sha256(data) == reference.sha256
        else {
            throw NetworkRichContract.invalid(field: "data", code: .protocolMismatch)
        }
        self.trafficID = trafficID
        self.reference = reference
        self.data = data
        self.protocolVersion = protocolVersion
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            trafficID: values.decode(String.self, forKey: .trafficID),
            reference: values.decode(NetworkBodyReference.self, forKey: .reference),
            data: values.decode(Data.self, forKey: .data),
            protocolVersion: values.decode(TrailProtocolVersion.self, forKey: .protocolVersion)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case reference, data, protocolVersion
        case trafficID = "trafficId"
    }
}

public struct NetworkHARExportResult: Codable, Hashable, Sendable {
    public let trafficID: String
    public let data: Data
    public let protocolVersion: TrailProtocolVersion

    public init(
        trafficID: String,
        data: Data,
        protocolVersion: TrailProtocolVersion
    ) throws {
        try NetworkRichContract.validateTrafficID(trafficID)
        guard !data.isEmpty,
              (try? JSONSerialization.jsonObject(with: data)) != nil
        else {
            throw NetworkRichContract.invalid(field: "data", code: .protocolMismatch)
        }
        self.trafficID = trafficID
        self.data = data
        self.protocolVersion = protocolVersion
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            trafficID: values.decode(String.self, forKey: .trafficID),
            data: values.decode(Data.self, forKey: .data),
            protocolVersion: values.decode(TrailProtocolVersion.self, forKey: .protocolVersion)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case data, protocolVersion
        case trafficID = "trafficId"
    }
}

public struct NetworkEventBackfillResult: Codable, Hashable, Sendable {
    public let trafficID: String
    public let events: [NetworkEvent]
    public let metadata: ResponseMetadata

    public init(
        trafficID: String,
        events: [NetworkEvent],
        metadata: ResponseMetadata
    ) throws {
        try NetworkRichContract.validateTrafficID(trafficID)
        guard events.count <= 5_000 else {
            throw NetworkRichContract.invalid(field: "events", code: .protocolMismatch)
        }
        self.trafficID = trafficID
        self.events = events
        self.metadata = metadata
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            trafficID: values.decode(String.self, forKey: .trafficID),
            events: values.decode([NetworkEvent].self, forKey: .events),
            metadata: values.decode(ResponseMetadata.self, forKey: .metadata)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case events, metadata
        case trafficID = "trafficId"
    }
}

public enum NetworkConditionProfile: String, Codable, Hashable, Sendable, CaseIterable {
    case unlimited
    case wifi
    case fourG = "4g"
    case threeG = "3g"
    case edge
    case offline
    case custom
}

public struct NetworkCondition: Codable, Hashable, Sendable {
    public let profile: NetworkConditionProfile
    public let downKbps: Int
    public let upKbps: Int
    public let latencyMilliseconds: Int
    public let loss: Double
    public let offline: Bool

    public init(
        profile: NetworkConditionProfile,
        downKbps: Int,
        upKbps: Int,
        latencyMilliseconds: Int,
        loss: Double = 0,
        offline: Bool = false
    ) throws {
        guard (0 ... 100_000_000).contains(downKbps),
              (0 ... 100_000_000).contains(upKbps),
              (0 ... 600_000).contains(latencyMilliseconds),
              loss.isFinite,
              (0.0 ... 1.0).contains(loss),
              !offline || (downKbps == 0
                  && upKbps == 0
                  && latencyMilliseconds == 0
                  && loss == 0)
        else {
            throw NetworkRichContract.invalid(field: "condition")
        }
        if profile != .custom {
            let canonical = Self.canonicalValues(for: profile)
            guard canonical.downKbps == downKbps,
                  canonical.upKbps == upKbps,
                  canonical.latencyMilliseconds == latencyMilliseconds,
                  canonical.loss == loss,
                  canonical.offline == offline
            else {
                throw NetworkRichContract.invalid(field: "profile")
            }
        }
        self.profile = profile
        self.downKbps = downKbps
        self.upKbps = upKbps
        self.latencyMilliseconds = latencyMilliseconds
        self.loss = loss
        self.offline = offline
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            profile: values.decode(NetworkConditionProfile.self, forKey: .profile),
            downKbps: values.decode(Int.self, forKey: .downKbps),
            upKbps: values.decode(Int.self, forKey: .upKbps),
            latencyMilliseconds: values.decode(Int.self, forKey: .latencyMilliseconds),
            loss: values.decode(Double.self, forKey: .loss),
            offline: values.decode(Bool.self, forKey: .offline)
        )
    }

    public static func preset(_ profile: NetworkConditionProfile) throws -> Self {
        guard profile != .custom else {
            throw NetworkRichContract.invalid(field: "profile")
        }
        return Self(canonicalProfile: profile)
    }

    public static var unlimited: Self { Self(canonicalProfile: .unlimited) }

    private init(canonicalProfile profile: NetworkConditionProfile) {
        let values = Self.canonicalValues(for: profile)
        self.profile = profile
        downKbps = values.downKbps
        upKbps = values.upKbps
        latencyMilliseconds = values.latencyMilliseconds
        loss = values.loss
        offline = values.offline
    }

    private static func canonicalValues(
        for profile: NetworkConditionProfile
    ) -> (
        downKbps: Int,
        upKbps: Int,
        latencyMilliseconds: Int,
        loss: Double,
        offline: Bool
    ) {
        switch profile {
        case .unlimited: (0, 0, 0, 0, false)
        case .wifi: (40_000, 40_000, 2, 0, false)
        case .fourG: (12_000, 12_000, 50, 0, false)
        case .threeG: (1_500, 1_500, 200, 0, false)
        case .edge: (240, 240, 400, 0, false)
        case .offline: (0, 0, 0, 0, true)
        case .custom: (0, 0, 0, 0, false)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case profile, downKbps, upKbps, loss, offline
        case latencyMilliseconds = "latencyMs"
    }
}

public struct NetworkConditionState: Codable, Hashable, Sendable {
    public let trafficID: String
    public let condition: NetworkCondition
    public let generation: UInt64
    /// A simulated connectivity change keeps any explicitly permitted loopback port accessible.
    public let appConnectivityOnly: Bool?
    public let metadata: ResponseMetadata

    public init(
        trafficID: String,
        condition: NetworkCondition,
        generation: UInt64,
        appConnectivityOnly: Bool? = nil,
        metadata: ResponseMetadata
    ) throws {
        try NetworkRichContract.validateTrafficID(trafficID)
        if appConnectivityOnly == true, ![.unlimited, .offline].contains(condition.profile) {
            throw NetworkRichContract.invalid(field: "condition")
        }
        self.appConnectivityOnly = appConnectivityOnly
        self.trafficID = trafficID
        self.condition = condition
        self.generation = generation
        self.metadata = metadata
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            trafficID: values.decode(String.self, forKey: .trafficID),
            condition: values.decode(NetworkCondition.self, forKey: .condition),
            generation: values.decode(UInt64.self, forKey: .generation),
            appConnectivityOnly: values.decodeIfPresent(Bool.self, forKey: .appConnectivityOnly),
            metadata: values.decode(ResponseMetadata.self, forKey: .metadata)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case condition, generation, appConnectivityOnly, metadata
        case trafficID = "trafficId"
    }
}

private enum NetworkRichContract {
    static let maximumCapturedBodyBytes = 10 * 1_024 * 1_024

    static func validateTrafficID(_ value: String) throws {
        guard !value.isEmpty,
              value.utf8.count <= 255,
              value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else {
            throw invalid(field: "trafficId")
        }
    }

    static func isCanonicalDigest(_ value: String) -> Bool {
        value.utf8.count == 64
            && value.allSatisfy { ("0" ... "9").contains($0) || ("a" ... "f").contains($0) }
    }

    static func isBoundedOptional(_ value: String?, maximumByteCount: Int) -> Bool {
        guard let value else { return true }
        return !value.isEmpty
            && value.utf8.count <= maximumByteCount
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func invalid(
        field: String,
        code: TrailClientErrorCode = .invalidArgument
    ) -> TrailClientError {
        TrailClientError(
            code: code,
            message: "The Network artifact data is invalid.",
            details: [.init(key: "field", value: field)]
        )
    }
}
