import Foundation
import TrailAPITypes

/// Wires without network sharing (test fakes) answer that they lack it.
extension TrailClientWire {
    func networkSharing() async throws -> TrailNetworkSharingStatus { throw networkSharingUnavailable() }
    func changeNetworkSharing(_: TrailNetworkSharingChange) async throws -> TrailNetworkSharingStatus {
        throw networkSharingUnavailable()
    }
    func startNetworkSharingInvitation() async throws -> TrailNetworkSharingInvitation {
        throw networkSharingUnavailable()
    }
    func endNetworkSharingInvitations() async throws { throw networkSharingUnavailable() }

    private func networkSharingUnavailable() -> TrailClientError {
        TrailClientError(code: .internal, message: "This client wire does not implement network sharing.")
    }
}

extension OpenAPIWireClient {
    func networkSharing() async throws -> TrailNetworkSharingStatus {
        do {
            switch try await api.getNetworkSharing(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return NetworkSharingWireMapper.status(try response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func changeNetworkSharing(_ change: TrailNetworkSharingChange) async throws -> TrailNetworkSharingStatus {
        let body: Components.Schemas.NetworkSharingChangeRequest =
            switch change {
            case let .enabled(enabled): .init(enabled: enabled)
            case let .addDomain(domain): .init(addDomain: domain)
            case let .removeDomain(domain): .init(removeDomain: domain)
            case let .removeDevice(id): .init(removeDeviceId: id)
            }
        do {
            switch try await api.changeNetworkSharing(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(body)
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return NetworkSharingWireMapper.status(try response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func startNetworkSharingInvitation() async throws -> TrailNetworkSharingInvitation {
        do {
            switch try await api.startNetworkSharingInvitation(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                return .init(url: body.url, expiresAt: body.expiresAt)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func endNetworkSharingInvitations() async throws {
        do {
            switch try await api.endNetworkSharingInvitations(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }
}
