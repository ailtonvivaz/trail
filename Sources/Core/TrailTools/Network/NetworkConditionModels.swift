import Foundation
import TrailRuntime

public enum NetworkConditionProfile: String, Codable, Hashable, Sendable, CaseIterable {
    case unlimited
    case wifi
    case fourG = "4g"
    case threeG = "3g"
    case edge
    case offline
    case custom
}

/// The effective condition applied by the traffic proxy. Built-in profiles are canonical:
/// callers cannot attach arbitrary numbers to a built-in name and misreport what was applied.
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
              loss.isFinite, (0 ... 1).contains(loss),
              !offline || (downKbps == 0 && upKbps == 0 && latencyMilliseconds == 0 && loss == 0)
        else {
            throw TrailError(code: .invalidArgument, message: "Network condition is invalid.")
        }

        if profile != .custom {
            let canonical = Self.canonicalValues(for: profile)
            guard canonical.downKbps == downKbps,
                  canonical.upKbps == upKbps,
                  canonical.latencyMilliseconds == latencyMilliseconds,
                  canonical.loss == loss,
                  canonical.offline == offline
            else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Built-in Network condition values must match their profile."
                )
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
            throw TrailError(
                code: .invalidArgument,
                message: "A custom Network condition requires explicit values."
            )
        }
        return Self(canonicalProfile: profile)
    }

    public static var unlimited: Self {
        Self(canonicalProfile: .unlimited)
    }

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

/// Authoritative proxy readback. `generation` advances only after a condition was applied.
public struct NetworkConditionState: Codable, Hashable, Sendable {
    public let trafficID: String
    public let condition: NetworkCondition
    public let generation: UInt64

    public init(
        trafficID: String,
        condition: NetworkCondition,
        generation: UInt64
    ) throws {
        guard !trafficID.isEmpty,
              trafficID.utf8.count <= 255,
              trafficID == trafficID.trimmingCharacters(in: .whitespacesAndNewlines),
              !trafficID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else {
            throw TrailError(code: .invalidArgument, message: "Network traffic ID is invalid.")
        }
        self.trafficID = trafficID
        self.condition = condition
        self.generation = generation
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            trafficID: values.decode(String.self, forKey: .trafficID),
            condition: values.decode(NetworkCondition.self, forKey: .condition),
            generation: values.decode(UInt64.self, forKey: .generation)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case condition, generation
        case trafficID = "trafficId"
    }
}
