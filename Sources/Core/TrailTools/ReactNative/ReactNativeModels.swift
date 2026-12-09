import Foundation
import TrailRuntime

/// A Metro dev server Trail can reach from the host, e.g. `127.0.0.1:8081`.
///
/// The origin matters: Metro's inspector proxy (and Expo's stricter wrapper) only accepts a
/// debugger WebSocket whose `Origin` matches the server's own base URL, so every request reuses
/// the exact origin this endpoint was reached with.
public struct MetroEndpoint: Codable, Hashable, Sendable, CustomStringConvertible {
    public let host: String
    public let port: Int

    public init(host: String = "127.0.0.1", port: Int) {
        self.host = host
        self.port = port
    }

    /// `http://127.0.0.1:8081`, the `Origin` of the debugger WebSocket (Expo requires this exact one).
    public var origin: String { "http://\(host):\(port)" }

    public var baseURL: URL {
        // `host` and `port` come from Trail itself (defaults, `adb reverse`), never from the app.
        URL(string: origin)!
    }

    public var description: String { "\(host):\(port)" }
}

/// What a React Native target reports it can do (Metro `/json/list` → `reactNative.capabilities`).
public struct ReactNativeTargetCapabilities: Codable, Hashable, Sendable {
    /// Several debuggers may attach at once; without it a new debugger evicts the previous one.
    public let supportsMultipleDebuggers: Bool
    /// The debugger socket survives a JS reload.
    public let nativePageReloads: Bool

    public init(supportsMultipleDebuggers: Bool, nativePageReloads: Bool) {
        self.supportsMultipleDebuggers = supportsMultipleDebuggers
        self.nativePageReloads = nativePageReloads
    }
}

/// One debuggable page as Metro lists it.
public struct MetroTarget: Decodable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let description: String
    public let appID: String?
    public let deviceName: String?
    public let logicalDeviceID: String?
    public let webSocketDebuggerURL: String
    public let capabilities: ReactNativeTargetCapabilities

    private enum CodingKeys: String, CodingKey {
        case id, title, description, deviceName, reactNative
        case appID = "appId"
        case webSocketDebuggerURL = "webSocketDebuggerUrl"
    }

    private struct ReactNativeBlock: Decodable {
        let logicalDeviceId: String?
        let capabilities: [String: Bool]?
    }

    public init(
        id: String,
        title: String,
        description: String,
        appID: String?,
        deviceName: String?,
        logicalDeviceID: String?,
        webSocketDebuggerURL: String,
        capabilities: ReactNativeTargetCapabilities
    ) {
        self.id = id
        self.title = title
        self.description = description
        self.appID = appID
        self.deviceName = deviceName
        self.logicalDeviceID = logicalDeviceID
        self.webSocketDebuggerURL = webSocketDebuggerURL
        self.capabilities = capabilities
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        title = try values.decodeIfPresent(String.self, forKey: .title) ?? ""
        description = try values.decodeIfPresent(String.self, forKey: .description) ?? ""
        appID = try values.decodeIfPresent(String.self, forKey: .appID)
        deviceName = try values.decodeIfPresent(String.self, forKey: .deviceName)
        webSocketDebuggerURL = try values.decode(String.self, forKey: .webSocketDebuggerURL)
        let block = try values.decodeIfPresent(ReactNativeBlock.self, forKey: .reactNative)
        logicalDeviceID = block?.logicalDeviceId
        capabilities = ReactNativeTargetCapabilities(
            supportsMultipleDebuggers: block?.capabilities?["supportsMultipleDebuggers"] ?? false,
            nativePageReloads: block?.capabilities?["nativePageReloads"] ?? false
        )
    }

    /// One running app instance on one device: React Native's `logicalDeviceId` (on iOS a hash of
    /// the app's vendor id and bundle, stable across reloads and relaunches), else the page id.
    public var instanceKey: String { logicalDeviceID ?? id }

    /// Page number after the device prefix (`<logicalDeviceId>-<page>`), newest is highest.
    var pageNumber: Int {
        id.split(separator: "-").last.flatMap { Int($0) } ?? 0
    }
}

/// How Trail recognises its device among Metro's targets.
public struct ReactNativeDeviceIdentity: Hashable, Sendable {
    public enum Platform: String, Hashable, Sendable { case ios, android }

    public let platform: Platform
    /// iOS: the device name, which RN reports verbatim (`UIDevice.name`). Android: the product model
    /// (`ro.product.model`), which RN reports inside a longer device name.
    public let name: String
    /// Other names RN may report for this device: since iOS 16 an app on a physical iPhone sees the
    /// generic model name ("iPhone", "iPad") unless it has the user-assigned-name entitlement.
    public let alternativeNames: [String]
    /// Names of the other devices Trail knows (a Simulator named "iPhone"): a target reporting one of
    /// them is never this device's through an alternative name.
    public let excludedNames: Set<String>
    /// Generic names another physical device's app may report ("iPhone"): a device whose own name is
    /// one of them cannot tell its target from that device's by name alone.
    public let contestedNames: Set<String>
    /// The target must prove it runs on this device (a marker written through it shows up in this
    /// device's own log) before Trail attaches. A physical device's name does not identify it: two
    /// iPhones both report "iPhone", two phones of one model the same model. A Simulator's or an
    /// emulator's name is unique on the Mac, so the name alone does.
    public let requiresOwnershipProof: Bool
    /// Trail knows another physical device of this platform. Without one, a physical device's single
    /// matching target is its own, as before the log challenge existed: nothing else could claim it.
    public let hasPhysicalPeers: Bool

    public init(
        platform: Platform,
        name: String,
        alternativeNames: [String] = [],
        excludedNames: Set<String> = [],
        contestedNames: Set<String> = [],
        requiresOwnershipProof: Bool = false,
        hasPhysicalPeers: Bool = true
    ) {
        self.platform = platform
        self.name = name
        self.alternativeNames = alternativeNames
        self.excludedNames = excludedNames
        self.contestedNames = contestedNames
        self.requiresOwnershipProof = requiresOwnershipProof
        self.hasPhysicalPeers = hasPhysicalPeers
    }

    /// The same identity, aware of the other devices Trail knows (of the same platform): their names
    /// are excluded from this device's alternative names, the generic names their apps may report are
    /// contested, and whether any is physical decides if a lone target still needs proof.
    public func excluding(otherDevices: [DeviceDescriptor]) -> ReactNativeDeviceIdentity {
        let names = Set(otherDevices.map(\.name)).subtracting([name])
        let generic = otherDevices.reduce(into: Set<String>()) { result, device in
            guard device.platform == .iOS, device.environment == .physical else { return }
            result.formUnion(Self.appleGenericNames(hardwareModel: device.hardwareModel))
        }
        return ReactNativeDeviceIdentity(
            platform: platform,
            name: name,
            alternativeNames: alternativeNames,
            excludedNames: excludedNames.union(names),
            contestedNames: contestedNames.union(generic),
            requiresOwnershipProof: requiresOwnershipProof,
            hasPhysicalPeers: otherDevices.contains { $0.environment == .physical }
        )
    }

    /// The name an app on a physical Apple device sees without the user-assigned-name entitlement
    /// (`UIDevice.model`), by hardware family.
    public static func appleGenericNames(hardwareModel: String?) -> [String] {
        guard let hardwareModel else { return ["iPhone", "iPad"] }
        if hardwareModel.hasPrefix("iPhone") { return ["iPhone"] }
        if hardwareModel.hasPrefix("iPad") { return ["iPad"] }
        if hardwareModel.hasPrefix("iPod") { return ["iPod touch"] }
        return []
    }
}

/// Whether the selected app can be inspected over Metro right now, and why not when it can't.
public enum ReactNativeInspectionState: String, Codable, Hashable, Sendable, CaseIterable {
    /// A Metro answers and lists exactly one target for this app on this device.
    case connected
    /// No Metro answered on any candidate endpoint.
    case noMetro
    /// Metro answers but has no target for this app on this device (release build, other app,
    /// app not running).
    case targetNotFound
    /// Metro lists this app on a device Trail cannot tell apart by name, and the target could not
    /// prove it runs on this one (it allows one debugger, or its marker never reached this device's
    /// log); Trail will not guess.
    case ambiguousTarget
    /// Another debugger (React Native DevTools) took the app, which allows one at a time. Trail
    /// does not take it back on its own; reconnecting does.
    case displaced
}

/// Result of looking for the selected app's React Native inspector.
public struct ReactNativeStatus: Codable, Hashable, Sendable {
    public let state: ReactNativeInspectionState
    public let metro: MetroEndpoint?
    public let target: ReactNativeStatusTarget?

    public init(state: ReactNativeInspectionState, metro: MetroEndpoint? = nil, target: ReactNativeStatusTarget? = nil) {
        self.state = state
        self.metro = metro
        self.target = target
    }
}

public struct ReactNativeStatusTarget: Codable, Hashable, Sendable {
    public let id: String
    public let deviceName: String?
    public let capabilities: ReactNativeTargetCapabilities
    /// Read from the app once per target (`ReactNativeApplication.metadataUpdated`).
    public let reactNativeVersion: String?

    public init(id: String, deviceName: String?, capabilities: ReactNativeTargetCapabilities, reactNativeVersion: String?) {
        self.id = id
        self.deviceName = deviceName
        self.capabilities = capabilities
        self.reactNativeVersion = reactNativeVersion
    }
}
