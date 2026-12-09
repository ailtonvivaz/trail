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

