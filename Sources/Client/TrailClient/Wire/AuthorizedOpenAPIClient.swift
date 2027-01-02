import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import HTTPTypes
import OpenAPIRuntime
import OpenAPIURLSession
import TrailAPITypes

extension OpenAPIWireClient {
    func applicationContext(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ApplicationContextSnapshot {
        do {
            let response: Operations.GetApplicationContext.Output.Ok
            switch try await api.getApplicationContext(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: try parityClientKind(clientKind),
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            let result: ApplicationContextSnapshot = try parityDecode(
                response.body.json,
                field: "applicationContext"
            )
            try validateMetadata(result.metadata)
            try validateResolvedDeviceID(result.deviceID, context: "application.context")
            return result
        } catch {
            throw normalize(error)
        }
    }

    func sendPush(
        deviceID: String,
        applicationID: String,
        payload: Data,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> SimulatedPushReceipt {
        do {
            let request = Components.Schemas.NotificationOperationRequest(
                deviceId: deviceID,
                clientKind: try parityClientKind(clientKind),
                clientInstanceId: clientInstanceID,
                operation: .sendPush,
                applicationId: applicationID,
                payload: try decodePushPayload(payload)
            )
            switch try await api.performNotificationOperation(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(request)
            ) {
            case let .ok(response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let receipt = try response.body.json
                try validateMetadata(GeneratedModelMapper.metadata(receipt.metadata))
                try validateResolvedDeviceID(receipt.deviceId, context: "app.send-push")
                guard receipt.operation == .sendPush, receipt.applicationId == applicationID else {
                    throw parityProtocolError("notificationOperation")
                }
                return SimulatedPushReceipt(
                    deviceID: receipt.deviceId,
                    applicationID: applicationID,
                    notificationsAllowed: receipt.notificationsAllowed
                )
            case let .default(_, response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    private func decodePushPayload<Payload: Decodable>(_ data: Data) throws -> Payload {
        do {
            return try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            throw TrailClientError(code: .invalidArgument, message: "Provide a JSON object for the push payload.")
        }
    }

    func savedDeepLinks(applicationID: String) async throws -> SavedDeepLinkCollection {
        do {
            let response: Operations.ListSavedDeepLinks.Output.Ok
            switch try await api.listSavedDeepLinks(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(applicationId: applicationID))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            return try savedDeepLinks(response.body.json, expectedApplicationID: applicationID)
        } catch {
            throw normalize(error)
        }
    }

    func saveDeepLink(
        applicationID: String,
        name: String,
        url: URL
    ) async throws -> SavedDeepLinkCollection {
        do {
            let response: Operations.SaveDeepLink.Output.Ok
            switch try await api.saveDeepLink(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    applicationId: applicationID,
                    name: name,
                    url: url.absoluteString
                ))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            return try savedDeepLinks(response.body.json, expectedApplicationID: applicationID)
        } catch {
            throw normalize(error)
        }
    }

    func deleteSavedDeepLink(
        applicationID: String,
        linkID: String
    ) async throws -> SavedDeepLinkDeletion {
        do {
            let response: Operations.DeleteSavedDeepLink.Output.Ok
            switch try await api.deleteSavedDeepLink(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(applicationId: applicationID, linkId: linkID))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            let wire = try response.body.json
            let metadata = try GeneratedModelMapper.metadata(wire.metadata)
            try validateMetadata(metadata)
            guard wire.applicationId == applicationID, wire.linkId == linkID else {
                throw parityProtocolError("deepLinkDeletion")
            }
            return SavedDeepLinkDeletion(
                applicationID: wire.applicationId,
                linkID: wire.linkId,
                deleted: wire.deleted,
                metadata: metadata
            )
        } catch {
            throw normalize(error)
        }
    }

    func currentLocation(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> LocationReadbackResult {
        do {
            let response: Operations.GetCurrentLocation.Output.Ok
            switch try await api.getCurrentLocation(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: try parityClientKind(clientKind),
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            let result = try Self.locationReadback(try response.body.json)
            try validateMetadata(result.metadata)
            return result
        } catch {
            throw normalize(error)
        }
    }

    func locationPlaces() async throws -> LocationPlacesSnapshot {
        do {
            let response: Operations.GetLocationPlaces.Output.Ok
            switch try await api.getLocationPlaces(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            return try locationPlaces(try response.body.json)
        } catch {
            throw normalize(error)
        }
    }

    func upsertLocationPlace(_ place: SavedLocationPlace) async throws -> LocationPlacesSnapshot {
        do {
            let response: Operations.UpsertLocationPlace.Output.Ok
            switch try await api.upsertLocationPlace(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(value1: wireLocationPlace(place)))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            return try locationPlaces(try response.body.json)
        } catch {
            throw normalize(error)
        }
    }

    func deleteLocationPlace(id: UUID) async throws -> LocationPlacesSnapshot {
        do {
            let response: Operations.DeleteLocationPlace.Output.Ok
            switch try await api.deleteLocationPlace(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(id: id.uuidString))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            return try locationPlaces(try response.body.json)
        } catch {
            throw normalize(error)
        }
    }

    func setLocationPlacePinned(id: UUID, pinned: Bool) async throws -> LocationPlacesSnapshot {
        do {
            let response: Operations.SetLocationPlacePinned.Output.Ok
            switch try await api.setLocationPlacePinned(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(id: id.uuidString, pinned: pinned))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            return try locationPlaces(try response.body.json)
        } catch {
            throw normalize(error)
        }
    }

    func searchLocationPlaces(
        deviceID: String?,
        query: String,
        limit: Int?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> LocationSearchResult {
        do {
            let response: Operations.SearchLocationPlaces.Output.Ok
            switch try await api.searchLocationPlaces(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: try parityClientKind(clientKind),
                    clientInstanceId: clientInstanceID,
                    query: query,
                    limit: limit
                ))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            let body = try response.body.json
            let metadata = try GeneratedModelMapper.metadata(body.metadata)
            try validateMetadata(metadata)
            return LocationSearchResult(
                places: try body.places.map(Self.locationPlace),
                metadata: metadata
            )
        } catch {
            throw normalize(error)
        }
    }

    func startLocationTrip(
        deviceID: String,
        destination: LocationTripDestination,
        mode: LocationTravelMode,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> LocationTripStatus {
        do {
            guard let wireMode = Components.Schemas.LocationTravelMode(rawValue: mode.rawValue)
            else { throw parityProtocolError("mode") }
            let wireDestination: Components.Schemas.LocationTripDestination = switch destination {
            case let .place(place): .init(place: Self.wireLocationPlaceReference(place))
            case let .coordinates(point):
                .init(coordinates: .init(latitude: point.latitude, longitude: point.longitude))
            case let .placeID(id): .init(placeId: id)
            case let .query(text): .init(query: text)
            }
            let response: Operations.StartLocationTrip.Output.Ok
            switch try await api.startLocationTrip(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: try parityClientKind(clientKind),
                    clientInstanceId: clientInstanceID,
                    destination: wireDestination,
                    mode: wireMode
                ))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            return try locationTrip(try response.body.json)
        } catch {
            throw normalize(error)
        }
    }

    func locationTrip(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> LocationTripStatus {
        do {
            let response: Operations.GetLocationTrip.Output.Ok
            switch try await api.getLocationTrip(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: try parityClientKind(clientKind),
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            return try locationTrip(try response.body.json)
        } catch {
            throw normalize(error)
        }
    }

    func controlLocationTrip(
        deviceID: String,
        action: LocationTripControlAction,
        mode: LocationTravelMode?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> LocationTripStatus {
        do {
            guard let wireAction = Components.Schemas.LocationTripControlAction(
                rawValue: action.rawValue
            ) else { throw parityProtocolError("action") }
            let wireMode: Components.Schemas.LocationTravelMode?
            if let mode {
                guard let value = Components.Schemas.LocationTravelMode(rawValue: mode.rawValue)
                else { throw parityProtocolError("mode") }
                wireMode = value
            } else {
                wireMode = nil
            }
            let response: Operations.ControlLocationTrip.Output.Ok
            switch try await api.controlLocationTrip(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: try parityClientKind(clientKind),
                    clientInstanceId: clientInstanceID,
                    action: wireAction,
                    mode: wireMode
                ))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            return try locationTrip(try response.body.json)
        } catch {
            throw normalize(error)
        }
    }

    func hostCameras(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> HostCameraCatalogResult {
        do {
            let response: Operations.ListHostCameras.Output.Ok
            switch try await api.listHostCameras(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: try parityClientKind(clientKind),
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            let result: HostCameraCatalogResult = try parityDecode(
                response.body.json,
                field: "hostCameraCatalog"
            )
            try validateMetadata(result.metadata)
            try validateResolvedDeviceID(result.deviceID, context: "camera.host")
            return result
        } catch {
            throw normalize(error)
        }
    }

    func readNetworkBody(
        trafficID: String,
        reference: NetworkBodyReference
    ) async throws -> NetworkBodyReadResult {
        do {
            let response: Operations.ReadNetworkBody.Output.Ok
            let selectedVersion: TrailProtocolVersion
            switch try await api.readNetworkBody(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    trafficId: trafficID,
                    reference: wireNetworkBodyReference(reference)
                ))
            ) {
            case let .ok(value):
                selectedVersion = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            guard response.headers.xTrailTrafficID == trafficID,
                  response.headers.xTrailBodySHA256 == reference.sha256,
                  response.headers.xTrailBodyByteCount == reference.capturedCount
            else { throw parityProtocolError("networkBody.headers") }
            let body: HTTPBody = switch response.body {
            case let .binary(value): value
            }
            let data = try await Data(collecting: body, upTo: reference.capturedCount)
            return try NetworkBodyReadResult(
                trafficID: trafficID,
                reference: reference,
                data: data,
                protocolVersion: selectedVersion
            )
        } catch {
            throw normalize(error)
        }
    }

    func exportNetworkHAR(trafficID: String) async throws -> NetworkHARExportResult {
        do {
            let response: Operations.ExportNetworkHAR.Output.Ok
            let selectedVersion: TrailProtocolVersion
            switch try await api.exportNetworkHAR(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(trafficId: trafficID))
            ) {
            case let .ok(value):
                selectedVersion = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            guard response.headers.xTrailTrafficID == trafficID else {
                throw parityProtocolError("trafficId")
            }
            let data: Data = switch response.body {
            case let .json(value): Data(value.utf8)
            }
            return try NetworkHARExportResult(
                trafficID: trafficID,
                data: data,
                protocolVersion: selectedVersion
            )
        } catch {
            throw normalize(error)
        }
    }

    func readNetworkEventBackfill(
        trafficID: String,
        limit: Int
    ) async throws -> NetworkEventBackfillResult {
        do {
            let response: Operations.ReadNetworkEventBackfill.Output.Ok
            switch try await api.readNetworkEventBackfill(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(trafficId: trafficID, limit: limit))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            let result: NetworkEventBackfillResult = try parityDecode(
                response.body.json,
                field: "networkBackfill"
            )
            try validateMetadata(result.metadata)
            guard result.trafficID == trafficID, result.events.count <= limit else {
                throw parityProtocolError("networkBackfill")
            }
            return result
        } catch {
            throw normalize(error)
        }
    }

    func applyNetworkCondition(
        trafficID: String,
        condition: NetworkCondition
    ) async throws -> NetworkConditionState {
        do {
            let response: Operations.ApplyNetworkCondition.Output.Ok
            switch try await api.applyNetworkCondition(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    trafficId: trafficID,
                    condition: wireNetworkCondition(condition)
                ))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            return try networkConditionState(try response.body.json, trafficID: trafficID)
        } catch {
            throw normalize(error)
        }
    }

    func networkConditionState(trafficID: String) async throws -> NetworkConditionState {
        do {
            let response: Operations.GetNetworkConditionState.Output.Ok
            switch try await api.getNetworkConditionState(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(trafficId: trafficID))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            return try networkConditionState(try response.body.json, trafficID: trafficID)
        } catch {
            throw normalize(error)
        }
    }

    func clearNetworkCondition(trafficID: String) async throws -> NetworkConditionState {
        do {
            let response: Operations.ClearNetworkCondition.Output.Ok
            switch try await api.clearNetworkCondition(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(trafficId: trafficID))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            return try networkConditionState(try response.body.json, trafficID: trafficID)
        } catch {
            throw normalize(error)
        }
    }

    func reconcileNetworkCondition(trafficID: String) async throws -> NetworkConditionState {
        do {
            let response: Operations.ReconcileNetworkCondition.Output.Ok
            switch try await api.reconcileNetworkCondition(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(trafficId: trafficID))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                response = value
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
            return try networkConditionState(try response.body.json, trafficID: trafficID)
        } catch {
            throw normalize(error)
        }
    }

    func applicationIcon(
        deviceID: String,
        applicationID: String,
        revisionHint: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ApplicationIconResult {
        do {
            guard let wireKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) else {
                throw iconProtocolError("clientKind")
            }
            let descriptorResponse: Operations.GetApplicationIcon.Output.Ok
            switch try await api.getApplicationIcon(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    applicationId: applicationID,
                    revisionHint: revisionHint,
                    clientKind: wireKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                descriptorResponse = response
            case let .default(_, response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }

            let wire = try descriptorResponse.body.json
            let metadata = try GeneratedModelMapper.metadata(wire.metadata)
            try validateMetadata(metadata)
            guard wire.applicationId == applicationID else { throw iconProtocolError("applicationId") }
            let availability: ApplicationIconAvailability
            switch wire.availability {
            case .available:
                guard wire.unavailableReason == nil,
                      let mediaType = wire.mediaType?.rawValue,
                      let sha256 = wire.sha256,
                      let revision = wire.revision,
                      wire.byteCount > 0,
                      wire.byteCount <= 4 * 1_024 * 1_024,
                      sha256 == revision
                else { throw iconProtocolError("availableDescriptor") }
                _ = mediaType
                availability = .available
            case .unavailable:
                guard let rawReason = wire.unavailableReason?.rawValue,
                      let reason = ApplicationIconUnavailableReason(rawValue: rawReason),
                      wire.mediaType == nil,
                      wire.byteCount == 0,
                      wire.sha256 == nil,
                      wire.revision == nil,
                      !wire.assetAvailable,
                      !wire.unchanged
                else { throw iconProtocolError("unavailableDescriptor") }
                availability = .unavailable(reason)
            }
            if wire.unchanged {
                guard revisionHint == wire.revision, !wire.assetAvailable else {
                    throw iconProtocolError("unchanged")
                }
            }
            let descriptor = ApplicationIconDescriptor(
                applicationID: wire.applicationId,
                availability: availability,
                mediaType: wire.mediaType?.rawValue,
                byteCount: wire.byteCount,
                sha256: wire.sha256,
                revision: wire.revision
            )
            let data: Data?
            if wire.assetAvailable {
                guard !wire.unchanged,
                      let revision = wire.revision,
                      let sha256 = wire.sha256,
                      let mediaType = wire.mediaType?.rawValue
                else { throw iconProtocolError("assetDescriptor") }
                data = try await readApplicationIconAsset(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    revision: revision,
                    sha256: sha256,
                    mediaType: mediaType,
                    byteCount: wire.byteCount,
                    clientKind: wireKind,
                    clientInstanceID: clientInstanceID
                )
            } else {
                data = nil
            }
            return ApplicationIconResult(descriptor: descriptor, data: data, metadata: metadata)
        } catch {
            throw normalize(error)
        }
    }

    private func readApplicationIconAsset(
        deviceID: String,
        applicationID: String,
        revision: String,
        sha256: String,
        mediaType: String,
        byteCount: Int,
        clientKind: Components.Schemas.ClientKind,
        clientInstanceID: String
    ) async throws -> Data {
        let response: Operations.ReadApplicationIconAsset.Output.Ok
        switch try await api.readApplicationIconAsset(
            headers: .init(xTrailProtocolVersion: requestedProtocol.description),
            body: .json(.init(
                deviceId: deviceID,
                applicationId: applicationID,
                revision: revision,
                sha256: sha256,
                clientKind: clientKind,
                clientInstanceId: clientInstanceID
            ))
        ) {
        case let .ok(value):
            _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
            response = value
        case let .default(_, value):
            _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
            throw GeneratedModelMapper.clientError(try value.body.json.error)
        }
        guard response.headers.xTrailApplicationID == applicationID,
              response.headers.xTrailIconRevision == revision,
              response.headers.xTrailAssetSHA256 == sha256,
              response.headers.xTrailAssetContentType?.rawValue == mediaType,
              response.headers.contentLength == byteCount
        else { throw iconProtocolError("assetHeaders") }
        let body: HTTPBody
        switch response.body {
        case let .png(value):
            guard mediaType == "image/png" else { throw iconProtocolError("assetMediaType") }
            body = value
        case let .jpeg(value):
            guard mediaType == "image/jpeg" else { throw iconProtocolError("assetMediaType") }
            body = value
        }
        let data = try await Data(collecting: body, upTo: byteCount)
        guard data.count == byteCount, ScreenshotWireMapper.sha256(data) == sha256 else {
            throw iconProtocolError("assetIntegrity")
        }
        return data
    }

    // MARK: Scenario

    func validateScenario(source: String, fileName: String) async throws -> TrailScenarioValidation {
        do {
            switch try await api.validateScenario(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(source: source, fileName: fileName))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                let body = try value.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return try parityDecode(body, field: "scenarioValidation")
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func startScenarioRun(
        deviceID: String,
        source: String,
        fileName: String,
        environment: [String: String],
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> TrailScenarioRunStart {
        do {
            switch try await api.startScenarioRun(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: try parityClientKind(clientKind),
                    clientInstanceId: clientInstanceID,
                    source: source,
                    fileName: fileName,
                    env: .init(additionalProperties: environment)
                ))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                let body = try value.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return try parityDecode(body, field: "scenarioRunStart")
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func readScenarioRun(_ selector: TrailScenarioRunSelector) async throws -> TrailScenarioRunResult {
        do {
            switch try await api.readScenarioRun(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(runId: selector.runID, deviceId: selector.deviceID))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                return try scenarioRunResult(try value.body.json)
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func cancelScenarioRun(_ selector: TrailScenarioRunSelector) async throws -> TrailScenarioRunResult {
        do {
            switch try await api.cancelScenarioRun(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(runId: selector.runID, deviceId: selector.deviceID))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                return try scenarioRunResult(try value.body.json)
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func scenarioSchema() async throws -> Data {
        do {
            switch try await api.getScenarioSchema(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                return try encoder.encode(try value.body.json)
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func captureSettings() async throws -> TrailCaptureSettings {
        do {
            switch try await api.getCaptureSettings(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                let body = try value.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return CaptureSettingsWireMapper.settings(body)
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func changeCaptureSettings(
        recordsDeviceSound: Bool?,
        soundReminderSuppressed: Bool?
    ) async throws -> TrailCaptureSettings {
        do {
            switch try await api.changeCaptureSettings(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    recordsDeviceSound: recordsDeviceSound,
                    soundReminderSuppressed: soundReminderSuppressed
                ))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                let body = try value.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return CaptureSettingsWireMapper.settings(body)
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func quitSettings() async throws -> TrailQuitSettings {
        do {
            switch try await api.getQuitSettings(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                let body = try value.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return QuitSettingsWireMapper.settings(body)
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func changeQuitSettings(
        keepInMenuBar: Bool?,
        devicesOnQuit: TrailQuitDevicesPolicy?
    ) async throws -> TrailQuitSettings {
        do {
            switch try await api.changeQuitSettings(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    keepInMenuBar: keepInMenuBar,
                    devicesOnQuit: devicesOnQuit.map(QuitSettingsWireMapper.policy)
                ))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                let body = try value.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return QuitSettingsWireMapper.settings(body)
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func platformSetup() async throws -> TrailPlatformSetupSnapshot {
        do {
            switch try await api.getPlatformSetup(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                let body = try value.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return try PlatformSetupWireMapper.snapshot(body)
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func startPlatformSetup(
        platform: DevicePlatform,
        confirm: Bool,
        build: String?,
        model: String?,
        acceptedLicenses: [String],
        systemVersion: String?,
        deviceName: String?,
        components: [String]
    ) async throws -> TrailPlatformSetupJob {
        do {
            switch try await api.startPlatformSetup(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    platform: PlatformSetupWireMapper.wirePlatform(platform),
                    confirm: confirm,
                    build: build,
                    model: model,
                    acceptedLicenses: acceptedLicenses.isEmpty ? nil : acceptedLicenses,
                    systemVersion: systemVersion,
                    deviceName: deviceName,
                    components: components.isEmpty ? nil : components
                ))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                let body = try value.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return try PlatformSetupWireMapper.job(body.job)
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func removePlatformComponent(
        platform: DevicePlatform,
        component: String,
        confirm: Bool
    ) async throws -> TrailPlatformSetupJob {
        do {
            switch try await api.removePlatformComponent(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    platform: PlatformSetupWireMapper.wirePlatform(platform),
                    component: component,
                    confirm: confirm
                ))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                let body = try value.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return try PlatformSetupWireMapper.job(body.job)
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func platformSetupLicense(platform: DevicePlatform, id: String) async throws -> TrailPlatformSetupLicenseText {
        do {
            switch try await api.getPlatformSetupLicense(
                path: .init(id: id),
                query: .init(platform: PlatformSetupWireMapper.wirePlatform(platform)),
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                let body = try value.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return TrailPlatformSetupLicenseText(id: body.id, text: body.text)
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func cancelPlatformSetup(platform: DevicePlatform, component: String?) async throws -> TrailPlatformSetupJob? {
        do {
            switch try await api.cancelPlatformSetup(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(platform: PlatformSetupWireMapper.wirePlatform(platform), component: component))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                let body = try value.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return try body.job.map(PlatformSetupWireMapper.job)
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func detectPlatformSetup() async throws -> TrailPlatformSetupSnapshot {
        do {
            switch try await api.detectPlatformSetup(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                let body = try value.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return try PlatformSetupWireMapper.snapshot(body)
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func toolsets() async throws -> TrailToolsetSettings {
        do {
            switch try await api.getToolsets(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                let body = try value.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return ToolsetsWireMapper.settings(body)
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func setToolsets(_ enabled: Set<TrailToolset>) async throws -> TrailToolsetSettings {
        do {
            switch try await api.setToolsets(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(enabled: ToolsetsWireMapper.ids(enabled)))
            ) {
            case let .ok(value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                let body = try value.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return ToolsetsWireMapper.settings(body)
            case let .default(_, value):
                _ = try validateProtocolHeader(value.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try value.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    private func scenarioRunResult(_ source: Components.Schemas.ScenarioRunResponse) throws -> TrailScenarioRunResult {
        try validateMetadata(GeneratedModelMapper.metadata(source.metadata))
        return try parityDecode(source, field: "scenarioRun")
    }

    private func iconProtocolError(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon returned invalid Application icon data.",
            details: [.init(key: "field", value: field)]
        )
    }

    private func parityClientKind(
        _ source: TrailClientKind
    ) throws -> Components.Schemas.ClientKind {
        guard let result = Components.Schemas.ClientKind(rawValue: source.rawValue) else {
            throw parityProtocolError("clientKind")
        }
        return result
    }

    private func parityDecode<Result: Decodable, Source: Encodable>(
        _ source: Source,
        field: String
    ) throws -> Result {
        do {
            return try JSONDecoder().decode(Result.self, from: JSONEncoder().encode(source))
        } catch {
            throw parityProtocolError(field)
        }
    }

    private func savedDeepLinks(
        _ source: Components.Schemas.SavedDeepLinkCollectionResponse,
        expectedApplicationID: String
    ) throws -> SavedDeepLinkCollection {
        let collection = try Self.savedDeepLinks(source, expectedApplicationID: expectedApplicationID)
        try validateMetadata(collection.metadata)
        return collection
    }

    /// One application's saved Deep Links; also the `deepLinks` topic's payload. The caller
    /// validates the metadata against its own protocol.
    static func savedDeepLinks(
        _ source: Components.Schemas.SavedDeepLinkCollectionResponse,
        expectedApplicationID: String
    ) throws -> SavedDeepLinkCollection {
        let metadata = try GeneratedModelMapper.metadata(source.metadata)
        guard source.applicationId == expectedApplicationID else {
            throw Self.parityProtocolError("applicationId")
        }
        return SavedDeepLinkCollection(
            applicationID: source.applicationId,
            links: try source.links.map { link in
                guard link.applicationId == expectedApplicationID,
                      let url = URL(string: link.url),
                      url.scheme?.isEmpty == false
                else { throw Self.parityProtocolError("deepLink") }
                return SavedDeepLink(
                    id: link.id,
                    applicationID: link.applicationId,
                    name: link.name,
                    url: url,
                    createdAt: link.createdAt
                )
            },
            metadata: metadata
        )
    }

    private func wireLocationPlace(
        _ source: SavedLocationPlace
    ) -> Components.Schemas.SavedLocationPlace {
        .init(
            id: source.id.uuidString,
            name: source.name,
            detail: source.detail,
            coordinates: .init(
                latitude: source.coordinates.latitude,
                longitude: source.coordinates.longitude
            ),
            placeId: source.placeID,
            pinned: source.pinned,
            lastUsedAt: source.lastUsedAt,
            createdAt: source.createdAt,
            updatedAt: source.updatedAt
        )
    }

    private static func wireLocationPlaceReference(
        _ source: LocationPlace
    ) -> Components.Schemas.LocationPlace {
        .init(
            name: source.name,
            detail: source.detail,
            coordinates: .init(
                latitude: source.coordinates.latitude,
                longitude: source.coordinates.longitude
            ),
            placeId: source.placeID
        )
    }

    static func locationPlace(
        _ source: Components.Schemas.LocationPlace
    ) throws -> LocationPlace {
        LocationPlace(
            name: source.name,
            detail: source.detail,
            coordinates: try LocationCoordinates(
                latitude: source.coordinates.latitude,
                longitude: source.coordinates.longitude
            ),
            placeID: source.placeId
        )
    }

    /// The location readback response as the public result; also the `location` topic's payload.
    /// The caller validates the metadata against its own protocol.
    static func locationReadback(
        _ wire: Components.Schemas.LocationReadbackResponse
    ) throws -> LocationReadbackResult {
        let metadata = try GeneratedModelMapper.metadata(wire.metadata)
        try validateResolvedDeviceID(wire.deviceId, context: "location.readback")
        guard let generation = UInt64(exactly: wire.generation),
              let revision = UInt64(exactly: wire.revision)
        else { throw Self.parityProtocolError("locationReadback") }
        let provenance = LocationAppliedProvenance(rawValue: wire.provenance.rawValue)
        guard let provenance else { throw Self.parityProtocolError("provenance") }
        let state: LocationAppliedState
        switch wire.state {
        case .set:
            guard let latitude = wire.latitude, let longitude = wire.longitude else {
                throw Self.parityProtocolError("coordinates")
            }
            state = .set(
                coordinates: try LocationCoordinates(
                    latitude: latitude,
                    longitude: longitude
                ),
                provenance: provenance,
                revision: revision
            )
        case .cleared:
            guard wire.latitude == nil, wire.longitude == nil else {
                throw Self.parityProtocolError("coordinates")
            }
            state = .cleared(provenance: provenance, revision: revision)
        }
        return LocationReadbackResult(
            deviceID: wire.deviceId,
            sessionID: wire.sessionId,
            generation: generation,
            state: state,
            place: try wire.place.map(Self.locationPlace),
            metadata: metadata
        )
    }

    private func locationPlaces(
        _ source: Components.Schemas.LocationPlacesResponse
    ) throws -> LocationPlacesSnapshot {
        let snapshot = try Self.locationPlacesSnapshot(source)
        try validateMetadata(snapshot.metadata)
        return snapshot
    }

    /// The saved places as the public snapshot; also the `locationPlaces` topic's
    /// payload. The caller validates the metadata against its own protocol.
    static func locationPlacesSnapshot(
        _ source: Components.Schemas.LocationPlacesResponse
    ) throws -> LocationPlacesSnapshot {
        let metadata = try GeneratedModelMapper.metadata(source.metadata)
        let places = try source.places.map { place -> SavedLocationPlace in
            guard let id = UUID(uuidString: place.id) else {
                throw Self.parityProtocolError("place.id")
            }
            return SavedLocationPlace(
                id: id,
                name: place.name,
                detail: place.detail,
                coordinates: try LocationCoordinates(
                    latitude: place.coordinates.latitude,
                    longitude: place.coordinates.longitude
                ),
                placeID: place.placeId,
                pinned: place.pinned,
                lastUsedAt: place.lastUsedAt,
                createdAt: place.createdAt,
                updatedAt: place.updatedAt
            )
        }
        return LocationPlacesSnapshot(places: places, metadata: metadata)
    }

    private func locationTrip(
        _ source: Components.Schemas.LocationTripStatusResponse
    ) throws -> LocationTripStatus {
        let result: LocationTripStatus = try parityDecode(
            source,
            field: "locationTrip"
        )
        try validateMetadata(result.metadata)
        try validateResolvedDeviceID(result.deviceID, context: "location.trip")
        return result
    }

    private func wireNetworkBodyReference(
        _ source: NetworkBodyReference
    ) -> Components.Schemas.NetworkBodyReference {
        .init(
            sha256: source.sha256,
            byteCount: source.byteCount,
            capturedCount: source.capturedCount,
            mediaType: source.mediaType,
            charset: source.charset,
            contentEncoding: source.contentEncoding,
            filename: source.filename,
            truncated: source.truncated
        )
    }

    private func wireNetworkCondition(
        _ source: NetworkCondition
    ) -> Components.Schemas.NetworkCondition {
        let profile: Components.Schemas.NetworkConditionProfile = switch source.profile {
        case .unlimited: .unlimited
        case .wifi: .wifi
        case .fourG: ._4g
        case .threeG: ._3g
        case .edge: .edge
        case .offline: .offline
        case .custom: .custom
        }
        return .init(
            profile: profile,
            downKbps: source.downKbps,
            upKbps: source.upKbps,
            latencyMs: source.latencyMilliseconds,
            loss: source.loss,
            offline: source.offline
        )
    }

    private func networkConditionState(
        _ source: Components.Schemas.NetworkConditionStateResponse,
        trafficID: String
    ) throws -> NetworkConditionState {
        let result: NetworkConditionState = try parityDecode(
            source,
            field: "networkCondition"
        )
        try validateMetadata(result.metadata)
        guard result.trafficID == trafficID else { throw parityProtocolError("trafficId") }
        return result
    }

    private func parityProtocolError(_ field: String) -> TrailClientError {
        Self.parityProtocolError(field)
    }

    private static func parityProtocolError(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon returned invalid Desktop parity data.",
            details: [.init(key: "field", value: field)]
        )
    }
}

struct OpenAPIWireClient: TrailClientWire, WireResponseValidating {
    /// The 23 operations the shared client code needs live in `CoreOpenAPIWire`; this wire forwards
    /// them, so no operation is implemented twice. The generated client below carries the rest.
    let core: CoreOpenAPIWire
    let api: any APIProtocol
    let deviceLifecycleAPI: any APIProtocol
    let requestedProtocol: TrailProtocolVersion

    init(endpoint: DaemonEndpoint, session: URLSession? = nil) {
        let sessions = CoreOpenAPIWire.Sessions(endpoint: endpoint, session: session)
        core = CoreOpenAPIWire(endpoint: endpoint, sessions: sessions)
        requestedProtocol = endpoint.protocolVersion
        let middlewares = endpoint.clientMiddlewares
        api = Client(
            serverURL: endpoint.baseURL,
            transport: URLSessionTransport(configuration: .init(session: sessions.standard)),
            middlewares: middlewares
        )
        deviceLifecycleAPI = Client(
            serverURL: endpoint.baseURL,
            transport: URLSessionTransport(configuration: .init(session: sessions.lifecycle)),
            middlewares: middlewares
        )
    }

    init(api: any APIProtocol, core: CoreOpenAPIWire, requestedProtocol: TrailProtocolVersion = .current) {
        self.core = core
        self.api = api
        deviceLifecycleAPI = api
        self.requestedProtocol = requestedProtocol
    }

    func hostReadiness() async throws -> HostReadinessReport {
        do {
            switch try await api.getHostReadiness(headers: .init(
                xTrailProtocolVersion: requestedProtocol.description
            )) {
            case let .ok(response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let report = try GeneratedModelMapper.hostReadiness(response.body.json)
                try validateMetadata(report.metadata)
                return report
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func devices() async throws -> DeviceList {
        do {
            switch try await api.listDevices(headers: .init(
                xTrailProtocolVersion: requestedProtocol.description
            )) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let devices = try GeneratedModelMapper.deviceList(response.body.json)
                try validateMetadata(devices.metadata)
                return devices
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func prepareDevice(deviceID: String, confirm: Bool) async throws -> DevicePrepareReceipt {
        do {
            switch try await deviceLifecycleAPI.prepareDevice(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID, confirm: confirm))
            ) {
            case let .ok(response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let receipt = try GeneratedModelMapper.devicePrepare(response.body.json)
                try validateMetadata(receipt.metadata)
                return receipt
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func forgetDevice(deviceID: String) async throws -> DeviceForgetReceipt {
        do {
            switch try await deviceLifecycleAPI.forgetDevice(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let receipt = try GeneratedModelMapper.deviceForget(response.body.json)
                try validateMetadata(receipt.metadata)
                return receipt
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func deleteDevice(deviceID: String) async throws -> DeviceDeleteReceipt {
        do {
            switch try await deviceLifecycleAPI.deleteDevice(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let receipt = try GeneratedModelMapper.deviceDelete(response.body.json)
                try validateMetadata(receipt.metadata)
                return receipt
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func physicalDevicePreferences() async throws -> PhysicalDevicePreferences {
        do {
            switch try await deviceLifecycleAPI.getPhysicalDevicePreferences(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(try GeneratedModelMapper.metadata(body.metadata))
                return GeneratedModelMapper.physicalDevicePreferences(body)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func setPhysicalDevicePreferences(
        _ preferences: PhysicalDevicePreferences
    ) async throws -> PhysicalDevicePreferences {
        do {
            switch try await deviceLifecycleAPI.setPhysicalDevicePreferences(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(turnOnWirelessWhenPlugged: preferences.turnOnWirelessWhenPlugged))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(try GeneratedModelMapper.metadata(body.metadata))
                return GeneratedModelMapper.physicalDevicePreferences(body)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func sessions() async throws -> SessionList {
        do {
            switch try await api.listSessions(headers: .init(
                xTrailProtocolVersion: requestedProtocol.description
            )) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let sessions = try GeneratedModelMapper.sessionList(response.body.json)
                try validateMetadata(sessions.metadata)
                return sessions
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func simulatorProfileCatalog() async throws -> TrailSimulatorProfileCatalog {
        do {
            switch try await api.getSimulatorProfileCatalog(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return SimulatorProfileWireMapper.catalog(try response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func simulatorProfile(
        deviceID: String?,
        bundleID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> TrailSimulatorProfile {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.getSimulatorProfile(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    bundleId: bundleID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return SimulatorProfileWireMapper.profile(body)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func changeSimulatorProfile(
        _ change: TrailSimulatorProfileChange,
        deviceID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> TrailSimulatorProfile {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        let operation: Components.Schemas.SimulatorProfileChangeOperation
        var feature: String?
        var slimEnabled: Bool?
        var reason: String?

        switch change {
        case let .setSlim(enabled):
            operation = .setSlim
            slimEnabled = enabled
        case let .enableFeature(id, why):
            operation = .enableFeature
            feature = id
            reason = why
        case let .disableFeature(id, why):
            operation = .disableFeature
            feature = id
            reason = why
        case .slimNow:
            operation = .slimNow
        case .restoreStock:
            operation = .restoreStock
        case .resetDevice:
            operation = .resetDevice
        case .clearAppleWidgets:
            operation = .clearAppleWidgets
        case .restoreHomeLayout:
            operation = .restoreHomeLayout
        case .cancelHomeLayoutChange:
            operation = .cancelHomeLayoutChange
        case let .setAll(enabled, why):
            operation = enabled ? .enableAll : .disableAll
            reason = why
        }

        do {
            switch try await api.changeSimulatorProfile(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    operation: operation,
                    feature: feature,
                    slimEnabled: slimEnabled,
                    reason: reason
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return SimulatorProfileWireMapper.profile(body)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func measureSimulatorProfile(
        deviceID: String,
        topCount: Int,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> TrailSimulatorMeasurement {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.measureSimulatorProfile(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    topCount: topCount
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return SimulatorProfileWireMapper.measurement(body)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func probeSession(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> SessionProbeResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.probeSession(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let probe = try GeneratedModelMapper.probe(response.body.json)
                try validateMetadata(probe.metadata)
                return probe
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func deviceRotationLock(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceRotationLockResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.getDeviceRotationLock(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.deviceRotationLock(response.body.json)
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

    func protectedScreen(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ProtectedScreenResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.getProtectedScreen(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.protectedScreenResult(response.body.json)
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

    func changeDeviceOrientation(
        deviceID: String,
        orientation: DevicePhysicalOrientation,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceOrientationChangeResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            guard let wireOrientation = Components.Schemas.DevicePhysicalOrientation(rawValue: orientation.rawValue) else {
                throw TrailClientError(code: .invalidArgument, message: "Unknown device orientation.")
            }
            switch try await api.changeDeviceOrientation(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    orientation: wireOrientation
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.deviceOrientationChange(response.body.json)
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

    func presentDevice(deviceID: String) async throws -> DevicePresentationResult {
        do {
            switch try await api.presentDevice(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.devicePresentation(response.body.json)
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

    func toolCapabilities(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ToolCapabilityReport {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.listToolCapabilities(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let report = try GeneratedModelMapper.toolCapabilities(response.body.json)
                try validateMetadata(report.metadata)
                guard report.metadata.protocolVersion == selectedProtocol else {
                    throw protocolMetadataMismatch(
                        header: selectedProtocol,
                        metadata: report.metadata.protocolVersion
                    )
                }
                try validateResolvedDeviceID(report.deviceID, context: "tools.capabilities")
                return report
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func listApplications(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ApplicationList {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.listApplications(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let result = try GeneratedModelMapper.applicationList(response.body.json)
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

    func applicationDetails(
        deviceID: String,
        applicationID: String?,
        includeDataSize: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ApplicationDetails {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.getApplicationDetails(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    applicationId: applicationID,
                    includeDataSize: includeDataSize
                ))
            ) {
            case let .ok(response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let details = try GeneratedModelMapper.applicationDetails(response.body.json)
                try validateMetadata(details.metadata)
                return details
            case let .default(_, response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func exportApplication(
        deviceID: String,
        applicationID: String?,
        destination: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ApplicationExport {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.exportApplication(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    applicationId: applicationID,
                    destination: destination
                ))
            ) {
            case let .ok(response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let export = try GeneratedModelMapper.applicationExport(response.body.json)
                try validateMetadata(export.metadata)
                return export
            case let .default(_, response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func performApplicationOperation(
        deviceID: String,
        operation: ClientApplicationOperation,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ApplicationOperationReceipt {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            let request = applicationOperationRequest(
                deviceID: deviceID,
                operation: operation,
                clientKind: generatedKind,
                clientInstanceID: clientInstanceID
            )
            // An install copies the whole package to the device (a 200 MB APK takes minutes), longer
            // than the ordinary 60-second request timeout: it rides the long finite-operation
            // transport, whose budget matches the provider's install deadline.
            let transport: any APIProtocol
            if case .install = operation { transport = deviceLifecycleAPI } else { transport = api }
            switch try await transport.performApplicationOperation(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(request)
            ) {
            case let .ok(response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let receipt = try GeneratedModelMapper.applicationOperation(response.body.json)
                try validateMetadata(receipt.metadata)
                try validateResolvedDeviceID(receipt.deviceID, context: "application.operation")
                return receipt
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func readLogBackfill(
        deviceID: String,
        scope: LogBackfillScope,
        applicationID: String?,
        limit: Int,
        lookbackSeconds: Int,
        source: LogSource?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> LogBackfillResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        let generatedScope: Components.Schemas.LogBackfillScope = switch scope {
        case .device: .device
        case .application: .application
        }
        do {
            switch try await api.readLogBackfill(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    scope: generatedScope,
                    applicationId: applicationID,
                    limit: limit,
                    lookbackSeconds: lookbackSeconds,
                    source: source.map { $0 == .javascript ? .javascript : .system }
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let result = try GeneratedModelMapper.logBackfill(response.body.json)
                try validateMetadata(result.metadata)
                guard result.metadata.protocolVersion == selectedProtocol else {
                    throw protocolMetadataMismatch(
                        header: selectedProtocol,
                        metadata: result.metadata.protocolVersion
                    )
                }
                try validateResolvedDeviceID(result.deviceID, context: "logs.backfill")
                guard result.scope == scope,
                      result.applicationID == applicationID,
                      result.limit == limit,
                      result.lookbackSeconds == lookbackSeconds
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned log backfill for a different request."
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func exportLogArchive(
        deviceID: String,
        lookbackSeconds: Int?,
        destinationDirectory: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> LogArchiveExport {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.exportLogArchive(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    lookbackSeconds: lookbackSeconds,
                    destinationDirectory: destinationDirectory
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let result = try GeneratedModelMapper.logArchiveExport(response.body.json)
                try validateMetadata(result.metadata)
                guard result.metadata.protocolVersion == selectedProtocol else {
                    throw protocolMetadataMismatch(
                        header: selectedProtocol,
                        metadata: result.metadata.protocolVersion
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func samplePerformance(
        deviceID: String,
        applicationID: String?,
        processID: Int?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> PerformanceSample {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.samplePerformance(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    applicationId: applicationID,
                    processId: processID
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let result = try GeneratedModelMapper.performanceSample(response.body.json)
                try validateMetadata(result.metadata)
                try validateResolvedDeviceID(result.deviceID, context: "performance.sample")
                guard result.metadata.protocolVersion == selectedProtocol,
                      result.applicationID == applicationID || applicationID == nil
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned a performance sample for a different request."
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func setLocation(
        deviceID: String,
        latitude: Double,
        longitude: Double,
        place: LocationPlace?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> LocationMutationResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.setLocation(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    latitude: latitude,
                    longitude: longitude,
                    place: place.map(Self.wireLocationPlaceReference)
                ))
            ) {
            case let .ok(response):
                return try validatedLocationMutation(
                    response.body.json,
                    header: response.headers.xTrailProtocolVersion,
                    deviceID: deviceID,
                    expectedMutation: .set,
                    expectedCoordinates: try .init(latitude: latitude, longitude: longitude)
                )
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func clearLocation(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> LocationMutationResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.clearLocation(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                return try validatedLocationMutation(
                    response.body.json,
                    header: response.headers.xTrailProtocolVersion,
                    deviceID: deviceID,
                    expectedMutation: .clear,
                    expectedCoordinates: nil
                )
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    private func validatedLocationMutation(
        _ source: Components.Schemas.LocationMutationResponse,
        header: String?,
        deviceID: String,
        expectedMutation: LocationMutation,
        expectedCoordinates: LocationCoordinates?
    ) throws -> LocationMutationResult {
        let selected = try validateProtocolHeader(header)
        let result = try GeneratedModelMapper.locationMutation(source)
        try validateMetadata(result.metadata)
        try validateResolvedDeviceID(result.deviceID, context: "location.mutation")
        guard result.metadata.protocolVersion == selected,
              result.mutation == expectedMutation,
              result.coordinates == expectedCoordinates
        else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The daemon returned a location result for a different request."
            )
        }
        return result
    }

    func listAppPermissions(
        deviceID: String,
        bundleID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> AppPermissionsResult {
        let kind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.listAppPermissions(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: kind,
                    clientInstanceId: clientInstanceID,
                    bundleId: bundleID
                ))
            ) {
            case let .ok(response):
                return try validatedAppPermissions(
                    response.body.json,
                    header: response.headers.xTrailProtocolVersion,
                    deviceID: deviceID,
                    bundleID: bundleID
                )
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func setAppPermission(
        deviceID: String,
        bundleID: String,
        kind: PermissionKind,
        status: PermissionStatus,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> AppPermissionsResult {
        let clientKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        guard let wireKind = Components.Schemas.PermissionKind(rawValue: kind.rawValue),
              let wireStatus = Components.Schemas.PermissionStatus(rawValue: status.rawValue)
        else {
            throw TrailClientError(code: .internal, message: "Permission input has no wire mapping.")
        }
        do {
            switch try await api.setAppPermission(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: clientKind,
                    clientInstanceId: clientInstanceID,
                    bundleId: bundleID,
                    kind: wireKind,
                    status: wireStatus
                ))
            ) {
            case let .ok(response):
                let result = try validatedAppPermissions(
                    response.body.json,
                    header: response.headers.xTrailProtocolVersion,
                    deviceID: deviceID,
                    bundleID: bundleID
                )
                guard result.permissions.contains(where: { $0.kind == kind && $0.status == status })
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon did not confirm the requested permission state."
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func resetAppPermissions(
        deviceID: String,
        bundleID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> AppPermissionsResult {
        let kind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.resetAppPermissions(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: kind,
                    clientInstanceId: clientInstanceID,
                    bundleId: bundleID
                ))
            ) {
            case let .ok(response):
                let result = try validatedAppPermissions(
                    response.body.json,
                    header: response.headers.xTrailProtocolVersion,
                    deviceID: deviceID,
                    bundleID: bundleID
                )
                guard result.permissions
                    .filter({ !$0.settableStatuses.isEmpty })
                    .allSatisfy({ $0.status == .notDetermined })
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon did not confirm the permission reset."
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    private func validatedAppPermissions(
        _ source: Components.Schemas.AppPermissionsResponse,
        header: String?,
        deviceID: String,
        bundleID: String
    ) throws -> AppPermissionsResult {
        let selected = try validateProtocolHeader(header)
        let result = try GeneratedModelMapper.appPermissions(source)
        try validateMetadata(result.metadata)
        try validateResolvedDeviceID(result.deviceID, context: "permissions")
        guard result.metadata.protocolVersion == selected,
              result.bundleID == bundleID
        else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The daemon returned permissions for a different request."
            )
        }
        return result
    }

    func detectBiometricPrompt(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> BiometricPromptResult {
        let kind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.detectBiometricPrompt(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: kind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                let selected = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.biometricPrompt(response.body.json)
                try validateBiometricResult(
                    deviceID: result.deviceID,
                    metadata: result.metadata,
                    expectedDeviceID: deviceID,
                    selectedProtocol: selected
                )
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func biometricEnrollment(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> BiometricEnrollmentResult {
        let kind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.getBiometricEnrollment(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: kind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                return try validatedBiometricEnrollment(
                    response.body.json,
                    header: response.headers.xTrailProtocolVersion,
                    deviceID: deviceID
                )
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func setBiometricEnrollment(
        deviceID: String,
        enrolled: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> BiometricEnrollmentResult {
        let kind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.setBiometricEnrollment(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: kind,
                    clientInstanceId: clientInstanceID,
                    enrolled: enrolled
                ))
            ) {
            case let .ok(response):
                let result = try validatedBiometricEnrollment(
                    response.body.json,
                    header: response.headers.xTrailProtocolVersion,
                    deviceID: deviceID
                )
                guard result.enrolled == enrolled else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon did not confirm the requested biometric enrollment."
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func respondToBiometricPrompt(
        deviceID: String,
        outcome: BiometricMatchOutcome,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> BiometricMatchResult {
        let kind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        guard let wireOutcome = Components.Schemas.BiometricMatchOutcome(rawValue: outcome.rawValue)
        else {
            throw TrailClientError(code: .internal, message: "Biometric outcome has no wire mapping.")
        }
        do {
            switch try await api.respondToBiometricPrompt(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: kind,
                    clientInstanceId: clientInstanceID,
                    outcome: wireOutcome
                ))
            ) {
            case let .ok(response):
                let selected = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.biometricMatch(response.body.json)
                try validateBiometricResult(
                    deviceID: result.deviceID,
                    metadata: result.metadata,
                    expectedDeviceID: deviceID,
                    selectedProtocol: selected
                )
                guard result.outcome == outcome else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned a different biometric outcome."
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    private func validatedBiometricEnrollment(
        _ source: Components.Schemas.BiometricEnrollmentResponse,
        header: String?,
        deviceID: String
    ) throws -> BiometricEnrollmentResult {
        let selected = try validateProtocolHeader(header)
        let result = try GeneratedModelMapper.biometricEnrollment(source)
        try validateBiometricResult(
            deviceID: result.deviceID,
            metadata: result.metadata,
            expectedDeviceID: deviceID,
            selectedProtocol: selected
        )
        return result
    }

    private func validateBiometricResult(
        deviceID: String,
        metadata: ResponseMetadata,
        expectedDeviceID _: String,
        selectedProtocol: TrailProtocolVersion
    ) throws {
        try validateMetadata(metadata)
        try validateResolvedDeviceID(deviceID, context: "biometrics")
        guard metadata.protocolVersion == selectedProtocol else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The daemon returned biometrics for a different request."
            )
        }
    }

    func readClipboard(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ClipboardReadResult {
        let kind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.readClipboard(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: kind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                let selected = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.clipboardRead(response.body.json)
                try validateClipboardResult(
                    deviceID: result.deviceID,
                    metadata: result.metadata,
                    expectedDeviceID: deviceID,
                    selectedProtocol: selected
                )
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func writeClipboard(
        deviceID: String,
        text: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ClipboardWriteResult {
        let kind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            try ClipboardContract.validate(text: text)
            switch try await api.writeClipboard(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: kind,
                    clientInstanceId: clientInstanceID,
                    text: text
                ))
            ) {
            case let .ok(response):
                let selected = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.clipboardWrite(response.body.json)
                try validateClipboardResult(
                    deviceID: result.deviceID,
                    metadata: result.metadata,
                    expectedDeviceID: deviceID,
                    selectedProtocol: selected
                )
                guard result.byteCount == text.utf8.count else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned a different clipboard byte count."
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    private func validateClipboardResult(
        deviceID: String,
        metadata: ResponseMetadata,
        expectedDeviceID _: String,
        selectedProtocol: TrailProtocolVersion
    ) throws {
        try validateMetadata(metadata)
        try validateResolvedDeviceID(deviceID, context: "clipboard")
        guard metadata.protocolVersion == selectedProtocol else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The daemon returned clipboard data for a different request."
            )
        }
    }

    func captureAccessibilityTree(
        deviceID: String,
        detail: AccessibilityTreeDetail,
        applicationID: String?,
        include: Set<AccessibilityTreeLayer>,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> AccessibilityTreeResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.captureAccessibilityTree(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    detail: Components.Schemas.AccessibilityTreeDetail(rawValue: detail.rawValue),
                    applicationId: applicationID,
                    include: include.isEmpty ? nil : AccessibilityTreeLayer.allCases
                        .filter(include.contains)
                        .compactMap { Components.Schemas.AccessibilityTreeLayer(rawValue: $0.rawValue) }
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let result = try GeneratedModelMapper.accessibilityTree(response.body.json)
                try validateMetadata(result.metadata)
                try validateResolvedDeviceID(result.deviceID, context: "accessibility.tree")
                guard result.metadata.protocolVersion == selectedProtocol
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned an accessibility tree for a different request."
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func accessibilityHitTest(
        deviceID: String,
        point: NormalizedPoint,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> AccessibilityHitTestResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.accessibilityHitTest(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    point: .init(x: point.x, y: point.y)
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let result = try GeneratedModelMapper.accessibilityHitTest(response.body.json)
                try validateMetadata(result.metadata)
                try validateResolvedDeviceID(result.deviceID, context: "accessibility.hitTest")
                guard result.metadata.protocolVersion == selectedProtocol,
                      result.point == point
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned an accessibility hit-test for a different request."
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func readAccessibilitySettings(
        deviceID: String,
        mode: AccessibilitySettingsReadMode,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> AccessibilitySettingsResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        guard let generatedMode = Components.Schemas.AccessibilitySettingsReadMode(
            rawValue: mode.rawValue
        ) else { throw TrailClientError(code: .invalidArgument, message: "Invalid settings mode.") }
        do {
            switch try await api.readAccessibilitySettings(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    mode: generatedMode
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let result = try GeneratedModelMapper.accessibilitySettings(response.body.json)
                try validateMetadata(result.metadata)
                try validateResolvedDeviceID(result.deviceID, context: "accessibility.settings")
                guard result.metadata.protocolVersion == selectedProtocol,
                      result.mode == mode
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned accessibility settings for a different request."
                    )
                }
                return result
            case let .default(_, response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func applyAccessibilitySetting(
        deviceID: String,
        key: AccessibilitySettingKey,
        value: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> AccessibilitySettingMutationResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        guard let generatedKey = Components.Schemas.AccessibilitySettingKey(rawValue: key.rawValue)
        else { throw TrailClientError(code: .invalidArgument, message: "Invalid setting key.") }
        do {
            switch try await api.applyAccessibilitySetting(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    key: generatedKey,
                    value: value
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let result = try GeneratedModelMapper.accessibilitySettingMutation(
                    response.body.json
                )
                try validateMetadata(result.metadata)
                try validateResolvedDeviceID(result.deviceID, context: "accessibility.setting")
                guard result.metadata.protocolVersion == selectedProtocol,
                      result.current.key == key,
                      result.current.value == value
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon did not confirm the requested accessibility setting."
                    )
                }
                return result
            case let .default(_, response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func restartAccessibilityService(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> AccessibilityServiceRestartResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.restartAccessibilityService(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let result = try GeneratedModelMapper.accessibilityServiceRestart(response.body.json)
                try validateMetadata(result.metadata)
                try validateResolvedDeviceID(result.deviceID, context: "accessibility.serviceRestart")
                guard result.metadata.protocolVersion == selectedProtocol else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon answered the accessibility service restart for a different protocol."
                    )
                }
                return result
            case let .default(_, response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func restoreAccessibilitySettings(
        deviceID: String,
        settings: [AccessibilitySettingState],
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> AccessibilitySettingsResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.restoreAccessibilitySettings(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    settings: try settings.map(GeneratedModelMapper.wireAccessibilitySettingState)
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let result = try GeneratedModelMapper.accessibilitySettings(response.body.json)
                try validateMetadata(result.metadata)
                let requestedValues = Dictionary(uniqueKeysWithValues: settings.compactMap { state in
                    state.value.map { (state.key, $0) }
                })
                let returnedValues = Dictionary(uniqueKeysWithValues: result.settings.compactMap {
                    state in state.value.map { (state.key, $0) }
                })
                try validateResolvedDeviceID(result.deviceID, context: "accessibility.restore")
                guard result.metadata.protocolVersion == selectedProtocol,
                      result.mode == .full,
                      requestedValues.allSatisfy({ returnedValues[$0.key] == $0.value })
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon did not confirm the restored accessibility settings."
                    )
                }
                return result
            case let .default(_, response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func listAppDataSources(
        deviceID: String,
        applicationID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> AppDataSourceList {
        let kind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.listAppDataSources(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: kind,
                    clientInstanceId: clientInstanceID,
                    applicationId: applicationID
                ))
            ) {
            case let .ok(response):
                let selected = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.appDataSources(response.body.json)
                try validateAppDataIdentity(
                    result.deviceID,
                    result.applicationID,
                    result.metadata,
                    expectedDeviceID: deviceID,
                    expectedApplicationID: applicationID,
                    selectedProtocol: selected
                )
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch { throw normalize(error) }
    }

    func readAppDataContent(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> AppDataContentResult {
        let kind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.readAppDataContent(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: kind,
                    clientInstanceId: clientInstanceID,
                    applicationId: applicationID,
                    sourceId: sourceID
                ))
            ) {
            case let .ok(response):
                let selected = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.appDataContent(response.body.json)
                try validateAppDataIdentity(
                    result.deviceID,
                    result.applicationID,
                    result.metadata,
                    expectedDeviceID: deviceID,
                    expectedApplicationID: applicationID,
                    selectedProtocol: selected
                )
                guard result.sourceID == sourceID else { throw appDataResponseMismatch() }
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch { throw normalize(error) }
    }

    func readAppDataTable(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        table: String,
        offset: Int,
        limit: Int,
        includeInternal: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> AppDataTableResult {
        let kind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.readAppDataTable(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: kind,
                    clientInstanceId: clientInstanceID,
                    applicationId: applicationID,
                    sourceId: sourceID,
                    table: table,
                    offset: offset,
                    limit: limit,
                    includeInternal: includeInternal
                ))
            ) {
            case let .ok(response):
                let selected = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.appDataTable(response.body.json)
                try validateAppDataIdentity(
                    result.deviceID,
                    result.applicationID,
                    result.metadata,
                    expectedDeviceID: deviceID,
                    expectedApplicationID: applicationID,
                    selectedProtocol: selected
                )
                guard result.sourceID == sourceID,
                      result.table == table,
                      result.offset == offset,
                      result.rows.count <= limit
                else { throw appDataResponseMismatch() }
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch { throw normalize(error) }
    }

    func configureNetworkProxy(
        deviceID: String,
        configuration: NetworkProxyConfiguration,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> NetworkProxyConfigurationResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.configureNetworkProxy(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    host: configuration.host,
                    port: configuration.port,
                    caCertificatePath: configuration.caCertificatePath,
                    trafficId: configuration.trafficID,
                    applicationId: configuration.applicationID
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.networkConfiguration(response.body.json)
                try validateMetadata(result.metadata)
                try validateResolvedDeviceID(result.deviceID, context: "network.configure")
                guard result.metadata.protocolVersion == selectedProtocol
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned a Network configuration for a different request."
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func clearNetworkProxy(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> NetworkProxyClearResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.clearNetworkProxy(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.networkClear(response.body.json)
                try validateMetadata(result.metadata)
                try validateResolvedDeviceID(result.deviceID, context: "network.clear")
                guard result.metadata.protocolVersion == selectedProtocol
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned a Network clear result for a different request."
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func probeNetworkProxy(
        deviceID: String,
        trafficID: String,
        applicationID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> NetworkProxyProbeResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.probeNetworkProxy(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    trafficId: trafficID,
                    applicationId: applicationID
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.networkProbe(response.body.json)
                try validateMetadata(result.metadata)
                try validateResolvedDeviceID(result.deviceID, context: "network.probe")
                guard result.metadata.protocolVersion == selectedProtocol
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned a Network probe for a different request."
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func startNetworkTraffic(
        deviceID: String,
        applicationID: String,
        trafficID: String?,
        javascriptOnly: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> NetworkTrafficState {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.startNetworkTraffic(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    applicationId: applicationID,
                    trafficId: trafficID,
                    javascriptOnly: javascriptOnly ? true : nil
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let state = try GeneratedModelMapper.networkTrafficState(response.body.json)
                try validateMetadata(state.metadata)
                try validateResolvedDeviceID(state.deviceID, context: "network.capture.start")
                guard state.metadata.protocolVersion == selectedProtocol,
                      state.applicationID == applicationID,
                      trafficID == nil || state.trafficID == trafficID
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned a Network capture for a different request."
                    )
                }
                return state
            case let .default(_, response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func reactNativeStatus(
        deviceID: String,
        applicationID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ReactNativeStatus {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.getReactNativeStatus(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    applicationId: applicationID
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let status = try GeneratedModelMapper.reactNativeStatus(response.body.json)
                try validateMetadata(status.metadata)
                try validateResolvedDeviceID(status.deviceID, context: "reactNative.status")
                return status
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func reconnectReactNative(
        deviceID: String,
        applicationID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ReactNativeStatus {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.reconnectReactNative(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    applicationId: applicationID
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let status = try GeneratedModelMapper.reactNativeStatus(response.body.json)
                try validateMetadata(status.metadata)
                try validateResolvedDeviceID(status.deviceID, context: "reactNative.reconnect")
                return status
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func networkTrafficState(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> NetworkTrafficState {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.getNetworkTrafficState(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let state = try GeneratedModelMapper.networkTrafficState(response.body.json)
                try validateMetadata(state.metadata)
                try validateResolvedDeviceID(state.deviceID, context: "network.capture.state")
                guard state.metadata.protocolVersion == selectedProtocol
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned Network capture state for another device."
                    )
                }
                return state
            case let .default(_, response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func stopNetworkTraffic(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> NetworkTrafficState {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.stopNetworkTraffic(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let state = try GeneratedModelMapper.networkTrafficState(response.body.json)
                try validateMetadata(state.metadata)
                try validateResolvedDeviceID(state.deviceID, context: "network.capture.stop")
                guard state.metadata.protocolVersion == selectedProtocol
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon stopped Network capture for another device."
                    )
                }
                return state
            case let .default(_, response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func queryNetworkFlows(
        deviceID: String?,
        trafficID: String,
        operation: NetworkFlowQueryOperation,
        flowID: String?,
        limit: Int,
        filter: NetworkFlowQueryFilter,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> NetworkFlowQueryResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        let generatedOperation = Components.Schemas.NetworkFlowQueryOperation(
            rawValue: operation.rawValue
        )!
        do {
            switch try await api.queryNetworkFlows(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    trafficId: trafficID,
                    operation: generatedOperation,
                    flowId: flowID,
                    limit: limit,
                    host: filter.host,
                    method: filter.method,
                    status: filter.status,
                    route: filter.route
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let result = try GeneratedModelMapper.networkFlowQuery(response.body.json)
                try validateMetadata(result.metadata)
                guard result.metadata.protocolVersion == selectedProtocol,
                      result.trafficID == trafficID,
                      result.operation == operation
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned a mismatched Network flow query."
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func diagnoseDeviceFrame(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceShellFrameDiagnosisReport {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.diagnoseDeviceFrame(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let report = try GeneratedModelMapper.deviceShellFrameDiagnosisReport(response.body.json)
                try validateMetadata(report.metadata)
                return report
            case let .default(_, response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func repairDeviceFrame(
        deviceID: String,
        confirm: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceShellFrameRepairReport {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.repairDeviceFrame(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    confirm: confirm
                ))
            ) {
            case let .ok(response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let report = try GeneratedModelMapper.deviceShellFrameRepairReport(response.body.json)
                try validateMetadata(report.metadata)
                return report
            case let .default(_, response):
                _ = try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func captureScreenImage(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ScreenCapture {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.captureScreenImage(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                return try await ScreenshotWireMapper.capture(
                    response,
                    protocolVersion: selectedProtocol
                )
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func capturePerceptionSnapshot(
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> PerceptionSnapshot {
        try await capturePerceptionSnapshot(
            deviceID: deviceID,
            applicationID: applicationID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            projection: nil
        )
    }

    func captureAgentPerceptionSnapshot(
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> PerceptionSnapshot {
        try await capturePerceptionSnapshot(
            deviceID: deviceID,
            applicationID: applicationID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            projection: .agent
        )
    }

    func captureAgentPerceptionSnapshot(
        deviceID: String,
        applicationID: String?,
        include: Set<PerceptionLayer>,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> PerceptionSnapshot {
        try await capturePerceptionSnapshot(
            deviceID: deviceID,
            applicationID: applicationID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            projection: .agent,
            include: include
        )
    }

    private func capturePerceptionSnapshot(
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        projection: Components.Schemas.PerceptionProjection?,
        include: Set<PerceptionLayer> = []
    ) async throws -> PerceptionSnapshot {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.capturePerceptionSnapshot(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    applicationId: applicationID,
                    projection: projection,
                    include: include.isEmpty ? nil : PerceptionLayer.allCases
                        .filter(include.contains)
                        .compactMap { Components.Schemas.PerceptionLayer(rawValue: $0.rawValue) }
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let snapshot = try GeneratedModelMapper.perceptionSnapshot(response.body.json)
                try validateMetadata(snapshot.metadata)
                guard snapshot.metadata.protocolVersion == selectedProtocol else {
                    throw protocolMetadataMismatch(
                        header: selectedProtocol,
                        metadata: snapshot.metadata.protocolVersion
                    )
                }
                try validatePerceptionProjection(snapshot, requested: projection)
                if let applicationID, snapshot.applicationID != applicationID {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned perception for a different application.",
                        details: [
                            .init(key: "requested", value: applicationID),
                            .init(key: "received", value: snapshot.applicationID),
                        ]
                    )
                }
                return snapshot
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func scroll(
        deviceID: String,
        request: ScrollRequest,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        agentEvidence: Bool
    ) async throws -> ScrollResult {
        let projection: Components.Schemas.PerceptionProjection? = agentEvidence ? .agent : nil
        do {
            switch try await api.scrollUntil(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(GeneratedModelMapper.wireScrollRequest(
                    request,
                    deviceID: deviceID,
                    clientKind: clientKind,
                    clientInstanceID: clientInstanceID,
                    perceptionProjection: projection
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let result = try GeneratedModelMapper.scrollResult(response.body.json)
                try validateMetadata(result.metadata)
                try validatePerceptionProjection(result.terminalSnapshot, requested: projection)
                guard result.metadata.protocolVersion == selectedProtocol else {
                    throw protocolMetadataMismatch(
                        header: selectedProtocol,
                        metadata: result.metadata.protocolVersion
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func waitForSynchronization(
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        policy: InputCompletionPolicy,
        baseline: ObservationReference?,
        visualBaseline: VisualObservationReference?
    ) async throws -> SynchronizationWaitResult {
        try await waitForSynchronization(
            deviceID: deviceID,
            applicationID: applicationID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            policy: policy,
            baseline: baseline,
            visualBaseline: visualBaseline,
            element: nil,
            perceptionProjection: nil
        )
    }

    func waitForAgentSynchronization(
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        policy: InputCompletionPolicy,
        baseline: ObservationReference?,
        visualBaseline: VisualObservationReference?
    ) async throws -> SynchronizationWaitResult {
        try await waitForSynchronization(
            deviceID: deviceID,
            applicationID: applicationID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            policy: policy,
            baseline: baseline,
            visualBaseline: visualBaseline,
            element: nil,
            perceptionProjection: .agent
        )
    }

    func waitForElement(
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        policy: InputCompletionPolicy,
        condition: ElementWaitCondition,
        agentEvidence: Bool
    ) async throws -> SynchronizationWaitResult {
        try await waitForSynchronization(
            deviceID: deviceID,
            applicationID: applicationID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            policy: policy,
            baseline: nil,
            visualBaseline: nil,
            element: condition,
            perceptionProjection: agentEvidence ? .agent : nil
        )
    }

    private func waitForSynchronization(
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        policy: InputCompletionPolicy,
        baseline: ObservationReference?,
        visualBaseline: VisualObservationReference?,
        element: ElementWaitCondition?,
        perceptionProjection: Components.Schemas.PerceptionProjection?
    ) async throws -> SynchronizationWaitResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.waitForSynchronization(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    applicationId: applicationID,
                    policy: GeneratedModelMapper.wireCompletionPolicy(policy),
                    baseline: baseline.map(GeneratedModelMapper.wireObservationReference),
                    visualBaseline: visualBaseline.map(
                        GeneratedModelMapper.wireVisualObservationReference
                    ),
                    perceptionProjection: perceptionProjection,
                    element: element.map(GeneratedModelMapper.wireElementWaitCondition)
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let result = try GeneratedModelMapper.synchronizationWaitResult(response.body.json)
                try validateMetadata(result.metadata)
                try validatePerceptionProjection(
                    result.synchronization.terminalSnapshot,
                    requested: perceptionProjection
                )
                let synchronization = result.synchronization
                let deviceIDs = [
                    baseline?.deviceID,
                    visualBaseline?.deviceID,
                    synchronization.baseline?.deviceID,
                    synchronization.terminalSnapshot?.deviceID,
                    synchronization.visualBaseline?.deviceID,
                    synchronization.terminalVisualObservation?.deviceID,
                ].compactMap { $0 }
                let canonicalDeviceID = deviceIDs.first
                guard result.metadata.protocolVersion == selectedProtocol,
                      canonicalDeviceID == nil
                        || deviceIDs.allSatisfy({ $0 == canonicalDeviceID }),
                      applicationID == nil
                        || synchronization.baseline?.applicationID == nil
                        || synchronization.baseline?.applicationID == applicationID,
                      applicationID == nil
                        || synchronization.terminalSnapshot?.applicationID == nil
                        || synchronization.terminalSnapshot?.applicationID == applicationID
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned synchronization for a different request."
                    )
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func retireDaemon(bootID: String) async throws {
        do {
            switch try await api.retireDaemon(headers: .init(
                xTrailProtocolVersion: requestedProtocol.description
            )) {
            case let .accepted(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let shutdown = try GeneratedModelMapper.shutdown(response.body.json)
                try validateMetadata(shutdown.metadata)
                guard shutdown.accepted, shutdown.daemonBootID == bootID else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The registered daemon did not confirm its retirement."
                    )
                }
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func shutdown() async throws -> DaemonShutdownResult {
        do {
            switch try await api.shutdownDaemon(headers: .init(
                xTrailProtocolVersion: requestedProtocol.description,
                xTrailShutdownIntent: "stop"
            )) {
            case let .accepted(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let shutdown = try GeneratedModelMapper.shutdown(response.body.json)
                try validateMetadata(shutdown.metadata)
                return shutdown
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func startCapture(
        deviceID: String,
        kind: CaptureKind,
        applicationID: String?,
        deviceSound: Bool?,
        fullPage: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> CaptureResult {
        do {
            switch try await api.startCapture(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    kind: kind == .video ? .video : .image,
                    applicationId: applicationID,
                    fullPage: fullPage ? true : nil,
                    deviceSound: deviceSound,
                    clientKind: Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.captureResult(response.body.json)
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

    func stopCapture(captureID: String) async throws -> CaptureResult {
        do {
            switch try await api.stopCapture(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(captureId: captureID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.captureResult(response.body.json)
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

    func appendCaptureViews(deviceID: String, views: [CaptureView]) async throws -> Int {
        do {
            switch try await api.appendCaptureViews(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    views: views.map {
                        .init(
                            ageMilliseconds: $0.ageMilliseconds,
                            hingeAngleDegrees: $0.hingeAngleDegrees,
                            rotation: $0.rotation,
                            foldTurnShare: $0.foldTurnShare
                        )
                    }
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return Int(try response.body.json.accepted)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func listCaptures(deviceID: String?, kind: CaptureKind?) async throws -> CaptureListResult {
        do {
            switch try await api.listCaptures(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID, kind: kind.map { $0 == .video ? .video : .image }))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                let result = CaptureListResult(
                    captures: try body.captures.map(GeneratedModelMapper.capture),
                    pageScans: body.pageScans?.map { PageScan(deviceId: $0.deviceId, pages: $0.pages) },
                    metadata: try GeneratedModelMapper.metadata(body.metadata)
                )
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

    /// An export reads and encodes the whole Capture: it rides the long finite-operation transport.
    func exportCapture(_ reference: CaptureReference, options: CaptureExportOptions) async throws -> CaptureExportResult {
        let exportID = options.exportID ?? UUID().uuidString
        do {
            let (captureID, path) = Self.wire(reference)
            switch try await deviceLifecycleAPI.exportCapture(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    exportId: exportID,
                    captureId: captureID,
                    path: path,
                    framed: options.framed,
                    background: options.background,
                    aspect: options.aspect.flatMap { Components.Schemas.CaptureAspect(rawValue: $0.rawValue) },
                    touches: options.touches,
                    touchColor: options.touchColor,
                    codec: options.codec.flatMap { Components.Schemas.CaptureCodec(rawValue: $0.rawValue) },
                    captions: options.captions,
                    pauses: options.pauses.flatMap { Components.Schemas.CapturePauses(rawValue: $0.rawValue) }
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                let result = CaptureExportResult(
                    export: try GeneratedModelMapper.captureExport(body.export),
                    metadata: try GeneratedModelMapper.metadata(body.metadata)
                )
                try validateMetadata(result.metadata)
                if let returned = result.export.exportID, UUID(uuidString: returned) != UUID(uuidString: exportID) {
                    throw TrailClientError(code: .protocolMismatch, message: "The reply belongs to a different export.")
                }
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            // The transport may stop waiting while the daemon is still writing the export.
            let cause = (error as? OpenAPIRuntime.ClientError)?.underlyingError ?? error
            let code = (cause as? URLError)?.code
            if cause is CancellationError || code == .cancelled {
                throw normalize(CancellationError())
            }
            if code == .timedOut {
                throw TrailClientError(
                    code: .timeout,
                    message: "Timed out waiting for the export to finish.",
                    details: [
                        .init(key: "reason", value: "capture_export_timeout"),
                        .init(key: "exportId", value: exportID),
                    ]
                )
            }
            throw normalize(error)
        }
    }

    func readCapture(_ reference: CaptureReference) async throws -> CaptureResult {
        do {
            let (captureID, path) = Self.wire(reference)
            switch try await api.readCapture(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(captureId: captureID, path: path))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                let result = CaptureResult(
                    capture: try GeneratedModelMapper.capture(body.capture),
                    metadata: try GeneratedModelMapper.metadata(body.metadata)
                )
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

    /// An import copies the whole package: it rides the long finite-operation transport.
    func importCapture(path: String) async throws -> CaptureImportResult {
        do {
            switch try await deviceLifecycleAPI.importCapture(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(path: path))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                let result = CaptureImportResult(
                    capture: try GeneratedModelMapper.capture(body.capture),
                    imported: body.imported,
                    metadata: try GeneratedModelMapper.metadata(body.metadata)
                )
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

    private static func wire(_ reference: CaptureReference) -> (captureID: String?, path: String?) {
        switch reference {
        case let .id(captureID): (captureID, nil)
        case let .path(path): (nil, path)
        }
    }

    func deleteCaptures(captureIDs: [String]) async throws -> CaptureDeleteResult {
        do {
            switch try await api.deleteCaptures(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(captureIds: captureIDs))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                let result = CaptureDeleteResult(
                    deleted: body.deleted,
                    metadata: try GeneratedModelMapper.metadata(body.metadata)
                )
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

    // MARK: Crashes

    func listCrashes(_ query: CrashListQuery) async throws -> CrashListResult {
        do {
            switch try await api.listCrashes(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: query.deviceID,
                    applicationId: query.applicationID,
                    since: query.since,
                    includeSystem: query.includeSystem,
                    limit: query.limit
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                let result = CrashListResult(
                    crashes: try body.crashes.map(GeneratedModelMapper.crashSummary),
                    metadata: try GeneratedModelMapper.metadata(body.metadata)
                )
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

    /// A read that waits for the system report rides the long finite-operation transport.
    func readCrash(_ reference: String, detail: CrashDetail, waitMilliseconds: Int?) async throws -> CrashReadResult {
        do {
            let transport = (waitMilliseconds ?? 0) > 0 ? deviceLifecycleAPI : api
            switch try await transport.readCrash(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    crashId: reference,
                    detail: Components.Schemas.CrashDetail(rawValue: detail.rawValue),
                    waitMilliseconds: waitMilliseconds
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                let result = CrashReadResult(
                    summary: try GeneratedModelMapper.crashSummary(body.summary),
                    report: try body.report.map(GeneratedModelMapper.crashReport),
                    path: body.path,
                    metadata: try GeneratedModelMapper.metadata(body.metadata)
                )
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

    func exportCrash(_ reference: String, directory: String) async throws -> CrashExportResult {
        do {
            switch try await deviceLifecycleAPI.exportCrash(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(crashId: reference, directory: directory))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                let result = CrashExportResult(
                    crashID: body.crashId,
                    path: body.path,
                    files: body.files,
                    metadata: try GeneratedModelMapper.metadata(body.metadata)
                )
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

    func deleteCrashes(_ deletion: CrashDeletion) async throws -> CrashDeleteResult {
        do {
            let body: Components.Schemas.CrashDeleteRequest = switch deletion {
            case let .ids(ids):
                .init(crashIds: ids)
            case let .matching(deviceID, applicationID, includeSystem):
                .init(filter: .init(deviceId: deviceID, applicationId: applicationID, includeSystem: includeSystem))
            }
            switch try await api.deleteCrashes(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(body)
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                let result = CrashDeleteResult(
                    deleted: body.deleted,
                    metadata: try GeneratedModelMapper.metadata(body.metadata)
                )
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

    private func applicationOperationRequest(
        deviceID: String,
        operation: ClientApplicationOperation,
        clientKind: Components.Schemas.ClientKind,
        clientInstanceID: String
    ) -> Components.Schemas.ApplicationOperationRequest {
        let wireOperation: Components.Schemas.ApplicationOperation
        var applicationID: String?
        var bundlePath: String?
        var url: String?
        var relaunch: Bool?
        var arguments: [String]?
        switch operation {
        case let .select(value):
            wireOperation = .select; applicationID = value
        case let .install(value):
            wireOperation = .install; bundlePath = value
        case let .uninstall(value):
            wireOperation = .uninstall; applicationID = value
        case let .launch(value, options):
            wireOperation = .launch
            applicationID = value
            relaunch = options.relaunch
            arguments = options.arguments
        case let .activate(value):
            wireOperation = .activate; applicationID = value
        case let .terminate(value):
            wireOperation = .terminate; applicationID = value
        case let .reset(value):
            wireOperation = .reset; applicationID = value
        case let .clearData(value):
            wireOperation = .clearData; applicationID = value
        case let .openURL(value):
            wireOperation = .openUrl; url = value.absoluteString
        }
        return .init(
            deviceId: deviceID,
            clientKind: clientKind,
            clientInstanceId: clientInstanceID,
            operation: wireOperation,
            applicationId: applicationID,
            bundlePath: bundlePath,
            url: url,
            relaunch: relaunch,
            arguments: arguments
        )
    }

    private func validateAppDataIdentity(
        _ deviceID: String,
        _ applicationID: String,
        _ metadata: ResponseMetadata,
        expectedDeviceID _: String,
        expectedApplicationID: String,
        selectedProtocol: TrailProtocolVersion
    ) throws {
        try validateMetadata(metadata)
        try validateResolvedDeviceID(deviceID, context: "appData")
        guard metadata.protocolVersion == selectedProtocol,
              applicationID == expectedApplicationID
        else { throw appDataResponseMismatch() }
    }

    private func appDataResponseMismatch() -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon returned App Data for a different request."
        )
    }


    // MARK: - The core operations, implemented once in `CoreOpenAPIWire`

    func health() async throws -> DaemonHealth {
        try await core.health()
    }

    func startDevice(deviceID: String, coldBoot: Bool) async throws -> DeviceStartReceipt {
        try await core.startDevice(deviceID: deviceID, coldBoot: coldBoot)
    }

    func stopDevice(deviceID: String) async throws -> DeviceStopReceipt {
        try await core.stopDevice(deviceID: deviceID)
    }

    func restartDevice(deviceID: String) async throws -> DeviceRestartReceipt {
        try await core.restartDevice(deviceID: deviceID)
    }

    func takeOverDevice(deviceID: String) async throws -> DeviceTakeOverReceipt {
        try await core.takeOverDevice(deviceID: deviceID)
    }

    func deviceControl(deviceID: String) async throws -> DeviceControlState {
        try await core.deviceControl(deviceID: deviceID)
    }

    func releaseDeviceControl(deviceID: String) async throws -> DeviceControlReleaseReceipt {
        try await core.releaseDeviceControl(deviceID: deviceID)
    }

    func useDevice(deviceID: String) async throws -> DeviceUseReceipt {
        try await core.useDevice(deviceID: deviceID)
    }

    func releaseDevice(deviceID: String) async throws -> DeviceUseReleaseReceipt {
        try await core.releaseDevice(deviceID: deviceID)
    }

    func deviceFold(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceFoldResult {
        try await core.deviceFold(
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID
        )
    }

    func changeDeviceFold(
        deviceID: String,
        target: DeviceFoldTarget,
        orientation: DevicePhysicalOrientation?,
        sweepMilliseconds: Int?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceFoldChangeResult {
        try await core.changeDeviceFold(
            deviceID: deviceID,
            target: target,
            orientation: orientation,
            sweepMilliseconds: sweepMilliseconds,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID
        )
    }

    func setDeviceRotationLock(
        deviceID: String,
        automatic: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceRotationLockResult {
        try await core.setDeviceRotationLock(
            deviceID: deviceID,
            automatic: automatic,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID
        )
    }

    func screenInfo(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ScreenInfo {
        try await core.screenInfo(
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID
        )
    }

    func resolveDeviceFrame(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceFrame {
        try await core.resolveDeviceFrame(
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID
        )
    }

    func resolveDeviceModel(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceModelDescriptor {
        try await core.resolveDeviceModel(
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID
        )
    }

    func readDeviceModelChunk(
        _ descriptor: DeviceModelDescriptor,
        offset: Int,
        length: Int,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> Data {
        try await core.readDeviceModelChunk(
            descriptor,
            offset: offset,
            length: length,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID
        )
    }

    func performInput(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        actionID: String,
        action: InputAction,
        completion: InputCompletionPolicy,
        scrollIntoView: Bool,
        expectScreenReader: ScreenReaderExpectation?,
        agentEvidence: Bool
    ) async throws -> ActionReceipt {
        try await core.performInput(
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            actionID: actionID,
            action: action,
            completion: completion,
            scrollIntoView: scrollIntoView,
            expectScreenReader: expectScreenReader,
            agentEvidence: agentEvidence
        )
    }

    func submitRemotePairing(
        sessionID: String,
        secret: String,
        deviceName: String,
        deviceModel: String,
        signingRequestDER: Data
    ) async throws -> TrailRemotePairingTicket {
        try await core.submitRemotePairing(
            sessionID: sessionID,
            secret: secret,
            deviceName: deviceName,
            deviceModel: deviceModel,
            signingRequestDER: signingRequestDER
        )
    }

    func submitNearbyPairing(
        deviceName: String,
        deviceModel: String,
        signingRequestDER: Data,
        codeProof: String
    ) async throws -> TrailNearbyPairingTicket {
        try await core.submitNearbyPairing(
            deviceName: deviceName,
            deviceModel: deviceModel,
            signingRequestDER: signingRequestDER,
            codeProof: codeProof
        )
    }

    func updateNearbyPairing(
        requestID: String, operation: TrailNearbyPairingOperation
    ) async throws -> TrailRemotePairingOutcome {
        try await core.updateNearbyPairing(requestID: requestID, operation: operation)
    }

    func readRemotePairing(requestID: String) async throws -> TrailRemotePairingOutcome {
        try await core.readRemotePairing(requestID: requestID)
    }

    func renewRemoteClientCertificate() async throws -> TrailRemoteClientCertificate {
        try await core.renewRemoteClientCertificate()
    }

    func useDeviceOverWifi(deviceID: String) async throws -> PhysicalDeviceConnectionResult {
        try await core.useDeviceOverWifi(deviceID: deviceID)
    }

    func restartADBServer() async throws {
        try await core.restartADBServer()
    }
}
