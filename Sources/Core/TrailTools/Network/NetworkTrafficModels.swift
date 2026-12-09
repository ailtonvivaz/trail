import Foundation
import TrailRuntime

public enum NetworkTrafficLifecycle: String, Codable, Hashable, Sendable {
    case off
    case starting
    case intercepting
    case reattachRequired = "reattach-required"
    case stopping
    case failed
}

public struct NetworkTrafficStartRequest: Codable, Hashable, Sendable {
    public let applicationID: String
    public let trafficID: String?

    public init(applicationID: String, trafficID: String? = nil) throws {
        let validated = try NetworkProxyConfiguration(
            port: 1,
            trafficID: trafficID ?? "generated-traffic",
            applicationID: applicationID
        )
        self.applicationID = validated.applicationID
        self.trafficID = trafficID.map { _ in validated.trafficID }
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            applicationID: values.decode(String.self, forKey: .applicationID),
            trafficID: values.decodeIfPresent(String.self, forKey: .trafficID)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case applicationID = "applicationId"
        case trafficID = "trafficId"
    }
}

/// Where a traffic's requests come from. Chosen automatically per app when traffic starts: a React
/// Native app in Debug with a reachable Metro is read from its JavaScript; anything else goes
/// through the MITM proxy. Never both at once.
public enum NetworkTrafficSource: String, Codable, Hashable, Sendable {
    case proxy
    case javascript
}

/// The React Native inspector a `javascript` traffic reads from.
public struct NetworkTrafficInspector: Codable, Hashable, Sendable {
    /// Metro endpoint, e.g. `127.0.0.1:8081`.
    public let endpoint: String
    public let targetID: String
    public let reactNativeVersion: String?

    public init(endpoint: String, targetID: String, reactNativeVersion: String? = nil) {
        self.endpoint = endpoint
        self.targetID = targetID
        self.reactNativeVersion = reactNativeVersion
    }

    private enum CodingKeys: String, CodingKey {
        case endpoint, reactNativeVersion
        case targetID = "targetId"
    }
}

public struct NetworkTrafficState: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let lifecycle: NetworkTrafficLifecycle
    public let trafficID: String?
    public let applicationID: String?
    public let sessionID: String?
    public let generation: UInt64?
    public let proxy: String?
    public let mechanism: String?
    public let caInstalled: Bool?
    public let requiresRelaunch: Bool?
    public let verified: Bool?
    public let openConnectionCount: Int
    public let reason: String?
    /// nil reads as the proxy.
    public let source: NetworkTrafficSource?
    public let inspector: NetworkTrafficInspector?

    public init(
        deviceID: DeviceID,
        lifecycle: NetworkTrafficLifecycle,
        trafficID: String? = nil,
        applicationID: String? = nil,
        sessionID: String? = nil,
        generation: UInt64? = nil,
        proxy: String? = nil,
        mechanism: String? = nil,
        caInstalled: Bool? = nil,
        requiresRelaunch: Bool? = nil,
        verified: Bool? = nil,
        openConnectionCount: Int = 0,
        reason: String? = nil,
        source: NetworkTrafficSource? = nil,
        inspector: NetworkTrafficInspector? = nil
    ) {
        self.deviceID = deviceID
        self.lifecycle = lifecycle
        self.trafficID = trafficID
        self.applicationID = applicationID
        self.sessionID = sessionID
        self.generation = generation
        self.proxy = proxy
        self.mechanism = mechanism
        self.caInstalled = caInstalled
        self.requiresRelaunch = requiresRelaunch
        self.verified = verified
        self.openConnectionCount = openConnectionCount
        self.reason = reason
        self.source = source
        self.inspector = inspector
    }

    private enum CodingKeys: String, CodingKey {
        case lifecycle, proxy, mechanism, caInstalled, requiresRelaunch, verified
        case openConnectionCount, reason, source, inspector
        case deviceID = "deviceId"
        case trafficID = "trafficId"
        case applicationID = "applicationId"
        case sessionID = "sessionId"
        case generation
    }
}
