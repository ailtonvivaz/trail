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
    public let operations: [String]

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
        version: String, state: State, operations: [String]
    ) {
        self.deviceID = deviceID
        self.applicationID = applicationID
        self.platform = platform
        self.engine = engine
        self.version = version
        self.state = state
        self.operations = operations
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
    func openAppInstance(build: URL) async throws -> AppInstanceReceipt {
        guard build.isFileURL else {
            throw TrailClientError(code: .invalidArgument, message: "Choose a local app build.")
        }
        let host = try requireHostServices()
        let endpoint = try await ensureDaemonState().endpoint.naming(clientName)
        guard endpoint.protocolVersion == .current else {
            throw TrailClientError(code: .protocolMismatch, message: "Update the daemon before opening an app instance.")
        }
        let wire = host.wireFactory.makeClient(for: endpoint)
        return try await wire.openAppInstance(build: build.standardizedFileURL.path)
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
        return AppInstance(
            deviceID: value.deviceId, applicationID: value.applicationId, platform: platform,
            engine: value.engine, version: value.version, state: state, operations: value.operations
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

    func openAppInstance(build: String) async throws -> AppInstanceReceipt {
        do {
            switch try await deviceLifecycleAPI.openInstance(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(build: build))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                let metadata = try GeneratedModelMapper.metadata(body.metadata)
                try validateMetadata(metadata)
                return try AppInstanceReceipt(instance: GeneratedModelMapper.appInstance(body.instance), metadata: metadata)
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
