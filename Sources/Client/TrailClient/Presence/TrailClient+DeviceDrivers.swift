import Foundation
import TrailAPITypes

extension TrailClient {
    /// Who uses the device now. Never opens a Session.
    public func deviceDrivers(deviceID: String) async throws -> DeviceDrivers {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.deviceDrivers(deviceID: deviceID)
        }
    }

    /// Reads the single agent currently holding exclusive control of the device, or `nil` when free.
    public func deviceControl(deviceID: String) async throws -> DeviceControlState {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredWire { wire in
            try await wire.deviceControl(deviceID: deviceID)
        }
    }

    /// Immediately clears any active agent's exclusive control reservation on the device (human Take Over).
    public func releaseDeviceControl(deviceID: String) async throws -> DeviceControlReleaseReceipt {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredWire { wire in
            try await wire.releaseDeviceControl(deviceID: deviceID)
        }
    }
}

extension OpenAPIWireClient {
    func deviceDrivers(deviceID: String) async throws -> DeviceDrivers {
        do {
            switch try await api.getDeviceDrivers(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try GeneratedModelMapper.deviceDrivers(response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }
}

