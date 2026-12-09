import Foundation
import TrailCoreAPI

/// Who uses one device now (`POST /v0/device-drivers`, topic `deviceDrivers`).
/// Every CLI, MCP server or Desktop with a lease on the device's Session, plus those that let go in
/// the last 15 seconds, oldest first. The daemon's own work never appears. The list is the same for
/// every client: a client hides its own entry by `TrailClient.clientInstanceID`.
public struct DeviceDrivers: Codable, Hashable, Sendable {
    public let deviceID: String
    public let drivers: [DeviceDriver]

    public init(deviceID: String, drivers: [DeviceDriver]) {
        self.deviceID = deviceID
        self.drivers = drivers
    }

    /// The list without one client (the caller itself).
    public func excluding(instanceID: String) -> [DeviceDriver] {
        drivers.filter { $0.client.instanceID != instanceID }
    }

    enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case drivers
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

public extension TrailObservationTopic where Value == DeviceDrivers {
    /// Who uses the device, as `deviceDrivers(deviceID:)` reads it, at every lease acquired or
    /// released and when a client's 15 s grace ends.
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
    static func deviceDrivers(_ source: Components.Schemas.DeviceDriversResponse) throws -> DeviceDrivers {
        guard !source.deviceId.isEmpty else { throw invalidOutputValue("deviceDrivers.deviceId") }
        return DeviceDrivers(
            deviceID: source.deviceId,
            drivers: try source.drivers.map { driver in
                guard driver.sinceMonotonicNanoseconds >= 0 else {
                    throw invalidOutputValue("deviceDrivers.sinceMonotonicNanoseconds")
                }
                return DeviceDriver(
                    client: try clientAuthor(driver.client),
                    active: driver.active,
                    sinceMonotonicNanoseconds: UInt64(driver.sinceMonotonicNanoseconds)
                )
            }
        )
    }
}
