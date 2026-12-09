import Foundation
import TrailAPITypes

// MARK: - Mapping

extension GeneratedModelMapper {
    static func physicalDevicePairing(
        _ source: Components.Schemas.PhysicalDevicePairing
    ) throws -> PhysicalDevicePairing {
        guard !source.id.isEmpty,
              let platform = DevicePlatform(rawValue: source.platform.rawValue),
              let method = PhysicalDevicePairingMethod(rawValue: source.method.rawValue),
              let state = PhysicalDevicePairingState(rawValue: source.state.rawValue),
              source.deviceId.map({ !$0.isEmpty }) ?? true,
              source.startedAtMilliseconds >= 0,
              source.expiresAtMilliseconds >= 0
        else {
            throw invalidOutputValue("physicalDevicePairing")
        }
        return PhysicalDevicePairing(
            id: source.id,
            platform: platform,
            method: method,
            state: state,
            deviceID: source.deviceId,
            diagnostic: source.diagnostic.map(diagnostic),
            startedAt: Date(timeIntervalSince1970: TimeInterval(source.startedAtMilliseconds) / 1000),
            expiresAt: Date(timeIntervalSince1970: TimeInterval(source.expiresAtMilliseconds) / 1000)
        )
    }

    static func physicalDevicePairingTicket(
        _ source: Components.Schemas.PhysicalDevicePairingTicketResponse
    ) throws -> PhysicalDevicePairingTicket {
        guard source.qrPayload.map({ !$0.isEmpty }) ?? true else {
            throw invalidOutputValue("physicalDevicePairing.qrPayload")
        }
        return PhysicalDevicePairingTicket(
            pairing: try physicalDevicePairing(source.pairing),
            qrPayload: source.qrPayload,
            metadata: try metadata(source.metadata)
        )
    }

    static func physicalDevicePairingList(
        _ source: Components.Schemas.PhysicalDevicePairingsResponse
    ) throws -> PhysicalDevicePairingList {
        PhysicalDevicePairingList(
            pairings: try source.pairings.map(physicalDevicePairing),
            metadata: try metadata(source.metadata)
        )
    }

}

// MARK: - Wire

extension OpenAPIWireClient {
    func startPhysicalDevicePairing(
        platform: DevicePlatform,
        method: PhysicalDevicePairingMethod,
        code: String?,
        address: String?
    ) async throws -> PhysicalDevicePairingTicket {
        do {
            switch try await api.startPhysicalDevicePairing(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    platform: Components.Schemas.DevicePlatform(rawValue: platform.rawValue) ?? .android,
                    method: Components.Schemas.PhysicalDevicePairingMethod(rawValue: method.rawValue) ?? .qr,
                    code: code,
                    address: address
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let ticket = try GeneratedModelMapper.physicalDevicePairingTicket(response.body.json)
                try validateMetadata(ticket.metadata)
                return ticket
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func physicalDevicePairing(id: String) async throws -> PhysicalDevicePairingTicket {
        do {
            switch try await api.getPhysicalDevicePairing(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(id: id))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let ticket = try GeneratedModelMapper.physicalDevicePairingTicket(response.body.json)
                try validateMetadata(ticket.metadata)
                return ticket
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func cancelPhysicalDevicePairing(id: String) async throws -> PhysicalDevicePairing {
        do {
            switch try await api.cancelPhysicalDevicePairing(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(id: id))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(try GeneratedModelMapper.metadata(body.metadata))
                return try GeneratedModelMapper.physicalDevicePairing(body.pairing)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func connectPhysicalDevice(platform: DevicePlatform, address: String) async throws -> PhysicalDeviceConnectionResult {
        do {
            switch try await deviceLifecycleAPI.connectPhysicalDevice(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    platform: Components.Schemas.DevicePlatform(rawValue: platform.rawValue) ?? .android,
                    address: address
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.physicalDeviceConnection(response.body.json)
                try validateMetadata(result.metadata)
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func disconnectPhysicalDevice(
        platform: DevicePlatform,
        address: String
    ) async throws -> PhysicalDeviceConnectionResult {
        do {
            switch try await api.disconnectPhysicalDevice(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    platform: Components.Schemas.DevicePlatform(rawValue: platform.rawValue) ?? .android,
                    address: address
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.physicalDeviceConnection(response.body.json)
                try validateMetadata(result.metadata)
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func disconnectDeviceWifi(deviceID: String) async throws -> PhysicalDeviceConnectionResult {
        do {
            switch try await api.disconnectPhysicalDevice(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(platform: .android, deviceId: deviceID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.physicalDeviceConnection(response.body.json)
                try validateMetadata(result.metadata)
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

}

// MARK: - Defaults for wires that do not carry the operations

extension TrailClientWire {
    func startPhysicalDevicePairing(
        platform _: DevicePlatform,
        method _: PhysicalDevicePairingMethod,
        code _: String?,
        address _: String?
    ) async throws -> PhysicalDevicePairingTicket { throw devicePairingUnavailable() }

    func physicalDevicePairing(id _: String) async throws -> PhysicalDevicePairingTicket {
        throw devicePairingUnavailable()
    }

    func cancelPhysicalDevicePairing(id _: String) async throws -> PhysicalDevicePairing {
        throw devicePairingUnavailable()
    }

    func connectPhysicalDevice(
        platform _: DevicePlatform,
        address _: String
    ) async throws -> PhysicalDeviceConnectionResult { throw devicePairingUnavailable() }

    func disconnectPhysicalDevice(
        platform _: DevicePlatform,
        address _: String
    ) async throws -> PhysicalDeviceConnectionResult { throw devicePairingUnavailable() }

    func disconnectDeviceWifi(deviceID _: String) async throws -> PhysicalDeviceConnectionResult {
        throw devicePairingUnavailable()
    }

}
