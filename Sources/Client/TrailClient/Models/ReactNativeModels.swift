/// Where a Network traffic's requests come from. Chosen automatically by the
/// daemon: a React Native app in Debug with a reachable Metro is read from its JavaScript; any
/// other app goes through the proxy.
public enum NetworkTrafficSource: String, Codable, Hashable, Sendable, CaseIterable {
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

public enum ReactNativeInspectionState: String, Codable, Hashable, Sendable, CaseIterable {
    /// A Metro answers and lists this app's target on this device.
    case connected
    /// No Metro answered.
    case noMetro
    /// Metro answers without a target for this app here (release build, other app, not running).
    case targetNotFound
    /// More than one device matches; Trail does not guess.
    case ambiguousTarget
    /// Another debugger (React Native DevTools) took the app, which allows one at a time. Trail
    /// waits for ``TrailClient/reconnectReactNative(deviceID:applicationID:)``.
    case displaced
}

public struct ReactNativeTargetCapabilities: Codable, Hashable, Sendable {
    public let supportsMultipleDebuggers: Bool
    public let nativePageReloads: Bool

    public init(supportsMultipleDebuggers: Bool, nativePageReloads: Bool) {
        self.supportsMultipleDebuggers = supportsMultipleDebuggers
        self.nativePageReloads = nativePageReloads
    }
}

public struct ReactNativeStatusTarget: Codable, Hashable, Sendable {
    public let id: String
    public let deviceName: String?
    public let capabilities: ReactNativeTargetCapabilities
    public let reactNativeVersion: String?

    public init(id: String, deviceName: String?, capabilities: ReactNativeTargetCapabilities, reactNativeVersion: String?) {
        self.id = id
        self.deviceName = deviceName
        self.capabilities = capabilities
        self.reactNativeVersion = reactNativeVersion
    }
}

/// Whether Trail can read the app's JavaScript through Metro, and why not when it cannot.
public struct ReactNativeStatus: Codable, Hashable, Sendable {
    public let deviceID: String
    public let applicationID: String
    public let state: ReactNativeInspectionState
    /// Metro endpoint that answered, e.g. `127.0.0.1:8081`.
    public let metro: String?
    public let target: ReactNativeStatusTarget?
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        applicationID: String,
        state: ReactNativeInspectionState,
        metro: String?,
        target: ReactNativeStatusTarget?,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.applicationID = applicationID
        self.state = state
        self.metro = metro
        self.target = target
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case state, metro, target, metadata
        case deviceID = "deviceId"
        case applicationID = "applicationId"
    }
}
