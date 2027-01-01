import Foundation
import TrailAPITypes

/// A temporary local app target. Its device ID is valid until discard or loss of the engine.
public struct AppInstance: Hashable, Sendable, Identifiable {
    public enum State: String, Hashable, Sendable {
        case ready, discarding, cleanupRequired
    }

    public var id: String { deviceID }
    public let deviceID: String
    public let applicationID: String
    public let platform: DevicePlatform
    public let engine: String
    public let version: String
    public let state: State
    /// Opened without internet or local network access.
    public let offline: Bool
    public let operations: [String]
    public let loopbackPort: UInt16?
    public let deviceSound: Bool?
    public let statusBar: StatusBar?

    public struct StatusBar: Hashable, Sendable {
        public enum Style: String, Hashable, Sendable { case automatic, light, dark }
        public let time: String
        public let style: Style
        public let tablet: Bool
        public let height: Int
        public let screenWidth: Int
        public let screenHeight: Int

        public init(time: String, style: Style, tablet: Bool, height: Int, screenWidth: Int, screenHeight: Int) {
            self.time = time
            self.style = style
            self.tablet = tablet
            self.height = height
            self.screenWidth = screenWidth
            self.screenHeight = screenHeight
        }
    }

    /// Only canonical local instance identifiers are valid link and response targets.
    public static func platform(forDeviceID id: String) -> DevicePlatform? {
        guard let separator = id.firstIndex(of: ":") else { return nil }
        let suffix = id[id.index(after: separator)...].utf8
        guard suffix.count == 32,
              suffix.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        switch id[..<separator] {
        case "ios-instance": return .ios
        case "android-instance": return .android
        default: return nil
        }
    }

    public init(
        deviceID: String, applicationID: String, platform: DevicePlatform, engine: String,
        version: String, state: State, operations: [String], offline: Bool = false, loopbackPort: UInt16? = nil,
        deviceSound: Bool? = nil, statusBar: StatusBar? = nil
    ) {
        self.deviceID = deviceID
        self.applicationID = applicationID
        self.platform = platform
        self.engine = engine
        self.version = version
        self.state = state
        self.offline = offline
        self.operations = operations
        self.loopbackPort = loopbackPort
        self.deviceSound = deviceSound
        self.statusBar = statusBar
    }
}

public struct AppInstanceList: Hashable, Sendable {
    public let instances: [AppInstance]
    public let metadata: ResponseMetadata
}

public struct AppInstanceReceipt: Hashable, Sendable {
    public let instance: AppInstance
    public let metadata: ResponseMetadata
}

public extension TrailClient {
    func appInstances() async throws -> AppInstanceList {
        try await withEnsuredHostWire { try await $0.appInstances() }
    }

    /// Opening executes a local build. Leave an ambiguous reply for the caller to reconcile
    /// with the instances topic instead of submitting the build again on a refreshed endpoint.
    func openAppInstance(build: URL, loopbackPort: UInt16? = nil, deviceSound: Bool? = nil, metro: Bool = false, foldable: Bool = false, offline: Bool = false) async throws -> AppInstanceReceipt {
        guard build.isFileURL else {
            throw TrailClientError(code: .invalidArgument, message: "Choose a local app build.")
        }
        let host = try requireHostServices()
        let endpoint = try await ensureDaemonState().endpoint.naming(clientName)
        guard endpoint.protocolVersion == .current else {
            throw TrailClientError(code: .protocolMismatch, message: "Update the daemon before opening an app instance.")
        }
        let wire = host.wireFactory.makeClient(for: endpoint)
        return try await wire.openAppInstance(build: build.standardizedFileURL.path, loopbackPort: loopbackPort, deviceSound: deviceSound, metro: metro, foldable: foldable, offline: offline)
    }

    /// The caller sets TrailCallConfirmation only after the user confirms.
    func discardAppInstance(deviceID: String) async throws -> AppInstanceList {
        try await withEnsuredHostWire { try await $0.discardAppInstance(deviceID: deviceID) }
    }
}

public extension TrailObservationTopic where Value == AppInstanceList {
    static var instances: TrailObservationTopic<AppInstanceList> {
        TrailObservationTopic(name: "instances", wire: Components.Schemas.AppInstancesResponse.self) {
            try GeneratedModelMapper.appInstanceList($0)
        }
    }
}

extension GeneratedModelMapper {
    static func appInstance(_ value: Components.Schemas.AppInstance) throws -> AppInstance {
        guard let platform = DevicePlatform(rawValue: value.platform.rawValue),
              let state = AppInstance.State(rawValue: value.state.rawValue),
              !value.applicationId.isEmpty, !value.engine.isEmpty, !value.version.isEmpty
        else { throw invalidOutputValue("instance") }
        guard AppInstance.platform(forDeviceID: value.deviceId) == platform else {
            throw invalidOutputValue("instance.deviceId")
        }
        let port: UInt16?
        if let requested = value.loopbackPort {
            guard let valid = UInt16(exactly: requested), valid > 0 else {
                throw invalidOutputValue("instance.loopbackPort")
            }
            port = valid
        } else {
            port = nil
        }
        if value.operations.contains("get_react_native"), platform != .ios || port == nil {
            throw invalidOutputValue("instance.metro")
        }
        let folds = value.operations.contains("get_fold")
        guard folds == value.operations.contains("set_fold"), !folds || platform == .android else {
            throw invalidOutputValue("instance.foldable")
        }
        let statusBar: AppInstance.StatusBar? = try value.statusBar.map { bar in
            guard platform == .ios, (18...96).contains(bar.height),
                  (200...8192).contains(bar.screenWidth), (200...8192).contains(bar.screenHeight),
                  bar.tablet || bar.screenHeight > bar.screenWidth,
                  let style = AppInstance.StatusBar.Style(rawValue: bar.style),
                  bar.time.wholeMatch(of: /([01]?[0-9]|2[0-3]):[0-5][0-9]/) != nil
            else { throw invalidOutputValue("instance.statusBar") }
            return AppInstance.StatusBar(
                time: bar.time, style: style, tablet: bar.tablet, height: bar.height,
                screenWidth: bar.screenWidth, screenHeight: bar.screenHeight
            )
        }
        return AppInstance(
            deviceID: value.deviceId, applicationID: value.applicationId, platform: platform,
            engine: value.engine, version: value.version, state: state, operations: value.operations,
            offline: value.offline, loopbackPort: port, deviceSound: value.deviceSound, statusBar: statusBar
        )
    }

    static func appInstanceList(_ body: Components.Schemas.AppInstancesResponse) throws -> AppInstanceList {
        let instances = try body.instances.map(appInstance)
        guard Set(instances.map(\.id)).count == instances.count else {
            throw invalidOutputValue("instances.deviceId")
        }
        return try AppInstanceList(instances: instances, metadata: metadata(body.metadata))
    }
}

extension OpenAPIWireClient {
    func appInstances() async throws -> AppInstanceList {
        do {
            switch try await api.listInstances(headers: .init(xTrailProtocolVersion: requestedProtocol.description)) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.appInstanceList(response.body.json)
                try validateMetadata(result.metadata)
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch { throw normalize(error) }
    }

    func openAppInstance(build: String, loopbackPort: UInt16? = nil, deviceSound: Bool? = nil, metro: Bool = false, foldable: Bool = false, offline: Bool = false) async throws -> AppInstanceReceipt {
        do {
            switch try await deviceLifecycleAPI.openInstance(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    build: build, deviceSound: deviceSound, foldable: foldable ? true : nil, metro: metro ? true : nil,
                    loopbackPort: loopbackPort.map(Int.init), offline: offline ? true : nil
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                let metadata = try GeneratedModelMapper.metadata(body.metadata)
                try validateMetadata(metadata)
                let instance = try GeneratedModelMapper.appInstance(body.instance)
                guard instance.operations.contains("get_fold") == foldable else {
                    throw GeneratedModelMapper.invalidOutputValue("instance.foldable")
                }
                guard instance.operations.contains("get_react_native") == metro else {
                    throw GeneratedModelMapper.invalidOutputValue("instance.metro")
                }
                guard instance.deviceSound == deviceSound else {
                    throw GeneratedModelMapper.invalidOutputValue("instance.deviceSound")
                }
                // Asking for a connected app may still get an offline one; the instance says which.
                guard instance.offline || !offline else {
                    throw GeneratedModelMapper.invalidOutputValue("instance.offline")
                }
                guard instance.loopbackPort == loopbackPort else {
                    throw GeneratedModelMapper.invalidOutputValue("instance.loopbackPort")
                }
                return AppInstanceReceipt(instance: instance, metadata: metadata)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch { throw normalize(error) }
    }

    func discardAppInstance(deviceID: String) async throws -> AppInstanceList {
        do {
            switch try await deviceLifecycleAPI.discardInstance(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.appInstanceList(response.body.json)
                try validateMetadata(result.metadata)
                guard !result.instances.contains(where: { $0.id == deviceID }) else {
                    throw GeneratedModelMapper.invalidOutputValue("discardInstance.deviceId")
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch { throw normalize(error) }
    }
}
