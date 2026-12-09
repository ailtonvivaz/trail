public enum NetworkTrafficLifecycle: String, Codable, Hashable, Sendable, CaseIterable {
    case off
    case starting
    case intercepting
    case reattachRequired = "reattach-required"
    case stopping
    case failed
}

public struct NetworkTrafficState: Codable, Hashable, Sendable {
    public let deviceID: String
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
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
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
        inspector: NetworkTrafficInspector? = nil,
        metadata: ResponseMetadata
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
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case lifecycle, proxy, mechanism, caInstalled, requiresRelaunch, verified
        case openConnectionCount, reason, metadata, source, inspector
        case deviceID = "deviceId"
        case trafficID = "trafficId"
        case applicationID = "applicationId"
        case sessionID = "sessionId"
        case generation
    }
}
