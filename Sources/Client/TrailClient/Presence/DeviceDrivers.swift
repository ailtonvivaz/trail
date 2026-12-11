import Foundation
import TrailCoreAPI

/// Who uses one device now (`POST /v0/device-drivers`, topic `deviceDrivers`).
/// Every CLI, MCP server or Desktop with a lease on the device's Session, plus those that let go in
/// the last 15 seconds, oldest first. The daemon's own work never appears. `controller` carries the
/// single agent (CLI or MCP client) currently holding exclusive control, or `nil` when free.
public struct DeviceDrivers: Codable, Hashable, Sendable {
    public let deviceID: String
    public let drivers: [DeviceDriver]
    /// The single agent holding exclusive control of the device, or `nil` when free.
    public let controller: DeviceDriver?

    public init(deviceID: String, drivers: [DeviceDriver], controller: DeviceDriver? = nil) {
        self.deviceID = deviceID
        self.drivers = drivers
        self.controller = controller
    }

    /// The list without one client (the caller itself).
    public func excluding(instanceID: String) -> [DeviceDriver] {
        drivers.filter { $0.client.instanceID != instanceID }
    }

    enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case drivers
        case controller
    }
}

public struct DeviceDriver: Codable, Hashable, Sendable {
    public let client: TrailClientAuthor
    /// Holds a lease now; false during the 15 seconds after it let go.
    public let active: Bool
    /// When its presence began (daemon monotonic clock); stable while it is present.
    public let sinceMonotonicNanoseconds: UInt64

    public init(client: TrailClientAuthor, active: Bool, sinceMonotonicNanoseconds: UInt64) {
        self.client = client
        self.active = active
        self.sinceMonotonicNanoseconds = sinceMonotonicNanoseconds
    }
}

/// Exclusive single-agent control state for one device (`POST /v0/device-control`).
public struct DeviceControlState: Codable, Hashable, Sendable {
    public let deviceID: String
    public let controller: DeviceDriver?
    public let metadata: ResponseMetadata

    public init(deviceID: String, controller: DeviceDriver?, metadata: ResponseMetadata) {
        self.deviceID = deviceID
        self.controller = controller
        self.metadata = metadata
    }

    enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case controller
        case metadata
    }
}

/// Result of releasing an agent's exclusive control reservation (`POST /v0/device-control-releases`).
public struct DeviceControlReleaseReceipt: Codable, Hashable, Sendable {
    public let deviceID: String
    public let released: Bool
    public let previousController: DeviceDriver?
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        released: Bool,
        previousController: DeviceDriver?,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.released = released
        self.previousController = previousController
        self.metadata = metadata
    }

    enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case released
        case previousController
        case metadata
    }
}

public extension TrailObservationTopic where Value == DeviceDrivers {
    /// Who uses the device, as `deviceDrivers(deviceID:)` reads it, at every lease acquired or
    /// released, on Take Over / control release, and when a client's 15 s grace ends.
    static func deviceDrivers(deviceID: String) -> Self {
        TrailObservationTopic(
            name: "deviceDrivers",
            deviceID: deviceID,
            wire: Components.Schemas.DeviceDriversResponse.self
        ) { wire in
            try GeneratedModelMapper.deviceDrivers(wire)
        }
    }
}

extension GeneratedModelMapper {
    static func deviceDriver(_ source: Components.Schemas.DeviceDriver) throws -> DeviceDriver {
        guard source.sinceMonotonicNanoseconds >= 0 else {
            throw invalidOutputValue("deviceDrivers.sinceMonotonicNanoseconds")
        }
        return DeviceDriver(
            client: try clientAuthor(source.client),
            active: source.active,
            sinceMonotonicNanoseconds: UInt64(source.sinceMonotonicNanoseconds)
        )
    }

    static func deviceDrivers(_ source: Components.Schemas.DeviceDriversResponse) throws -> DeviceDrivers {
        guard !source.deviceId.isEmpty else { throw invalidOutputValue("deviceDrivers.deviceId") }
        return DeviceDrivers(
            deviceID: source.deviceId,
            drivers: try source.drivers.map(deviceDriver(_:)),
            controller: try source.controller.map(deviceDriver(_:))
        )
    }

    static func deviceControl(_ source: Components.Schemas.DeviceControlResponse) throws -> DeviceControlState {
        guard !source.deviceId.isEmpty else { throw invalidOutputValue("deviceControl.deviceId") }
        return DeviceControlState(
            deviceID: source.deviceId,
            controller: try source.controller.map(deviceDriver(_:)),
            metadata: try metadata(source.metadata)
        )
    }

    static func deviceControlRelease(
        _ source: Components.Schemas.DeviceControlReleaseResponse
    ) throws -> DeviceControlReleaseReceipt {
        guard !source.deviceId.isEmpty else { throw invalidOutputValue("deviceControlRelease.deviceId") }
        return DeviceControlReleaseReceipt(
            deviceID: source.deviceId,
            released: source.released,
            previousController: try source.previousController.map(deviceDriver(_:)),
            metadata: try metadata(source.metadata)
        )
    }
}
