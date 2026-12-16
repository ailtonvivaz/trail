import Foundation
import TrailAPITypes
import TrailRuntime

/// Network sharing's operations, on the loopback listener only: a paired device never reaches them.
extension DaemonOpenAPIHandler {
    func getNetworkSharing(
        _ input: Operations.GetNetworkSharing.Input
    ) async throws -> Operations.GetNetworkSharing.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(Self.status(try await localNetworkSharing().snapshot(), context: context))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func changeNetworkSharing(
        _ input: Operations.ChangeNetworkSharing.Input
    ) async throws -> Operations.ChangeNetworkSharing.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let service = try localNetworkSharing()
            guard case let .json(change) = input.body else { throw Self.oneNetworkSharingChange }
            let snapshot = switch (change.enabled, change.addDomain, change.removeDomain, change.removeDeviceId) {
            case let (enabled?, nil, nil, nil): try await service.setEnabled(enabled)
            case let (nil, domain?, nil, nil): try await service.addDomain(domain)
            case let (nil, nil, domain?, nil): try await service.removeDomain(domain)
            case let (nil, nil, nil, deviceID?): try await service.removeDevice(id: deviceID)
            default: throw Self.oneNetworkSharingChange
            }
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(Self.status(snapshot, context: context))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func startNetworkSharingInvitation(
        _ input: Operations.StartNetworkSharingInvitation.Input
    ) async throws -> Operations.StartNetworkSharingInvitation.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let invitation = try await localNetworkSharing().startInvitation()
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    url: invitation.url, expiresAt: invitation.expiresAt,
                    metadata: DaemonWireMapper.metadata(
                        correlationID: context.correlationID, protocolVersion: context.protocolVersion
                    )
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func endNetworkSharingInvitations(
        _ input: Operations.EndNetworkSharingInvitations.Input
    ) async throws -> Operations.EndNetworkSharingInvitations.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let service = try localNetworkSharing()
            await service.endInvitations()
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(Self.status(try await service.snapshot(), context: context))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    private func localNetworkSharing() throws -> NetworkSharingService {
        guard DaemonRemoteRequest.caller == nil else {
            throw TrailError(code: .forbidden, message: "This operation is not available remotely.")
        }
        return application.networkSharing
    }

    private static let oneNetworkSharingChange = TrailError(
        code: .invalidArgument,
        message: "Send exactly one change: enabled, addDomain, removeDomain or removeDeviceId."
    )

    private static func status(
        _ snapshot: NetworkSharingSnapshot, context: RequestContext
    ) -> Components.Schemas.NetworkSharingStatus {
        DaemonNetworkSharingWire.status(
            snapshot, correlationID: context.correlationID, protocolVersion: context.protocolVersion
        )
    }
}

/// Wire shape of `NetworkSharingSnapshot` (`/v0/network-sharing`, topic `networkSharing`).
enum DaemonNetworkSharingWire {
    static func status(
        _ snapshot: NetworkSharingSnapshot, correlationID: String, protocolVersion: ProtocolVersion
    ) -> Components.Schemas.NetworkSharingStatus {
        .init(
            enabled: snapshot.enabled,
            listening: snapshot.listening,
            issue: snapshot.issue.map {
                switch $0 {
                case .noLocalNetwork: .noLocalNetwork
                case .portUnavailable: .portUnavailable
                }
            },
            port: snapshot.port,
            addresses: snapshot.addresses,
            domains: snapshot.domains,
            devices: snapshot.devices.map { entry in
                .init(
                    id: entry.device.id,
                    name: entry.device.name,
                    kind: kind(entry.device.kind),
                    ipAddress: entry.device.ipAddress,
                    addedAt: entry.device.addedAt,
                    lastUsedAt: entry.device.lastUsedAt,
                    inUse: entry.inUse,
                    addressChanged: entry.addressChanged
                )
            },
            metadata: DaemonWireMapper.metadata(correlationID: correlationID, protocolVersion: protocolVersion)
        )
    }

    private static func kind(
        _ kind: NetworkSharingDevice.Kind
    ) -> Components.Schemas.NetworkSharingDevice.KindPayload {
        switch kind {
        case .iphone: .iphone
        case .ipad: .ipad
        case .android: .android
        case .other: .other
        }
    }
}
