import Foundation

extension TrailClient {
    public func applicationContext(deviceID: String) async throws -> ApplicationContextSnapshot {
        try validateDesktopParityTarget(deviceID)
        return try await withEnsuredHostWire {
            try await $0.applicationContext(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    public func applicationIcon(
        deviceID: String,
        applicationID: String,
        revisionHint: String? = nil
    ) async throws -> ApplicationIconResult {
        try validateDesktopParityTarget(deviceID)
        try validateApplicationIdentifier(applicationID)
        if let revisionHint, !isCanonicalDigest(revisionHint) {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The application icon revision hint is invalid.",
                details: [.init(key: "field", value: "revisionHint")]
            )
        }
        return try await withEnsuredHostWire {
            try await $0.applicationIcon(
                deviceID: deviceID,
                applicationID: applicationID,
                revisionHint: revisionHint,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    public func savedDeepLinks(applicationID: String) async throws -> SavedDeepLinkCollection {
        try validateDeepLinkApplicationID(applicationID)
        return try await withEnsuredHostWire { try await $0.savedDeepLinks(applicationID: applicationID) }
    }

    public func saveDeepLink(
        applicationID: String,
        name: String,
        url: URL
    ) async throws -> SavedDeepLinkCollection {
        try validateDeepLinkApplicationID(applicationID)
        try validateSavedDeepLinkName(name)
        try validateSavedDeepLinkURL(url)
        return try await withEnsuredHostWire {
            try await $0.saveDeepLink(applicationID: applicationID, name: name, url: url)
        }
    }

    public func deleteSavedDeepLink(
        applicationID: String,
        linkID: String
    ) async throws -> SavedDeepLinkDeletion {
        try validateDeepLinkApplicationID(applicationID)
        try validateSavedDeepLinkID(linkID)
        return try await withEnsuredHostWire {
            try await $0.deleteSavedDeepLink(applicationID: applicationID, linkID: linkID)
        }
    }

    public func currentLocation(deviceID: String) async throws -> LocationReadbackResult {
        try validateDesktopParityTarget(deviceID)
        return try await withEnsuredHostWire {
            try await $0.currentLocation(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    public func locationPlaces() async throws -> LocationPlacesSnapshot {
        try await withEnsuredHostWire { try await $0.locationPlaces() }
    }

    public func upsertLocationPlace(
        _ place: SavedLocationPlace
    ) async throws -> LocationPlacesSnapshot {
        try validateSavedLocationPlace(place)
        return try await withEnsuredHostWire { try await $0.upsertLocationPlace(place) }
    }

    public func deleteLocationPlace(id: UUID) async throws -> LocationPlacesSnapshot {
        try await withEnsuredHostWire { try await $0.deleteLocationPlace(id: id) }
    }

    /// Finds places for a text query, best first (at most `limit`, 1...10, default 5). With a
    /// `deviceID` the ranking is biased to the device's simulated position.
    public func searchLocationPlaces(
        query: String,
        deviceID: String? = nil,
        limit: Int? = nil
    ) async throws -> LocationSearchResult {
        if let deviceID { try validateDesktopParityTarget(deviceID) }
        try validateLocationText(query, field: "query", maximumByteCount: 256)
        if let limit, !(1 ... 10).contains(limit) {
            throw invalidParityArgument(
                field: "limit",
                message: "The Location search limit must be between 1 and 10."
            )
        }
        return try await withEnsuredHostWire {
            try await $0.searchLocationPlaces(
                deviceID: deviceID,
                query: query,
                limit: limit,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// Starts a trip of the device to `destination` in `mode` (the daemon plans the road and
    /// plays it in real time). One trip per device: it replaces the running one, from any client.
    public func startLocationTrip(
        deviceID: String,
        destination: LocationTripDestination,
        mode: LocationTravelMode
    ) async throws -> LocationTripStatus {
        try validateDesktopParityTarget(deviceID)
        try validateLocationTripDestination(destination)
        return try await withEnsuredHostWire {
            try await $0.startLocationTrip(
                deviceID: deviceID,
                destination: destination,
                mode: mode,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    public func locationTrip(deviceID: String) async throws -> LocationTripStatus {
        try validateDesktopParityTarget(deviceID)
        return try await withEnsuredHostWire {
            try await $0.locationTrip(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// Opens a latest-only stream for the selected device's Location trip state, on the
    /// observation channel (`locationTrip` topic): `opened.snapshot` is the current status,
    /// `events` every later one. A dropped connection is re-established by the channel itself;
    /// the stream throws only when the subscription ends for good.
    public func openLocationTripObservation(
        deviceID: String
    ) async throws -> LocationTripFollow {
        try validateDesktopParityTarget(deviceID)
        return try await LocationTripObservationBridge.open(
            deviceID: deviceID,
            upstream: observe(TrailObservationTopic<LocationTripStatus>.locationTrip(
                deviceID: deviceID
            ))
        )
    }

    /// Pauses, resumes or stops the device's trip, or (`configure`, which requires `mode`)
    /// changes how it travels: only the speed changes, the road is not re-traced. Any client may.
    public func controlLocationTrip(
        deviceID: String,
        action: LocationTripControlAction,
        mode: LocationTravelMode? = nil
    ) async throws -> LocationTripStatus {
        try validateDesktopParityTarget(deviceID)
        if action == .configure {
            guard mode != nil else {
                throw invalidParityArgument(
                    field: "mode",
                    message: "Location trip configuration requires a mode."
                )
            }
        } else if mode != nil {
            throw invalidParityArgument(
                field: "action",
                message: "Only the configure action accepts a Location trip mode."
            )
        }
        return try await withEnsuredHostWire {
            try await $0.controlLocationTrip(
                deviceID: deviceID,
                action: action,
                mode: mode,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    public func hostCameras(deviceID: String) async throws -> HostCameraCatalogResult {
        try validateDesktopParityTarget(deviceID)
        return try await withEnsuredHostWire {
            try await $0.hostCameras(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    public func readNetworkBody(
        trafficID: String,
        reference: NetworkBodyReference
    ) async throws -> NetworkBodyReadResult {
        try validateParityNetworkTrafficID(trafficID)
        return try await withEnsuredHostWire {
            try await $0.readNetworkBody(trafficID: trafficID, reference: reference)
        }
    }

    public func exportNetworkHAR(trafficID: String) async throws -> NetworkHARExportResult {
        try validateParityNetworkTrafficID(trafficID)
        return try await withEnsuredHostWire {
            try await $0.exportNetworkHAR(trafficID: trafficID)
        }
    }

    public func readNetworkEventBackfill(
        trafficID: String,
        limit: Int = 500
    ) async throws -> NetworkEventBackfillResult {
        try validateParityNetworkTrafficID(trafficID)
        guard (1 ... 5_000).contains(limit) else {
            throw invalidParityArgument(
                field: "limit",
                message: "The Network event backfill limit is invalid."
            )
        }
        return try await withEnsuredHostWire {
            try await $0.readNetworkEventBackfill(trafficID: trafficID, limit: limit)
        }
    }

    public func applyNetworkCondition(
        trafficID: String,
        condition: NetworkCondition
    ) async throws -> NetworkConditionState {
        try validateParityNetworkTrafficID(trafficID)
        return try await withEnsuredHostWire {
            try await $0.applyNetworkCondition(trafficID: trafficID, condition: condition)
        }
    }

    public func networkConditionState(trafficID: String) async throws -> NetworkConditionState {
        try validateParityNetworkTrafficID(trafficID)
        return try await withEnsuredHostWire {
            try await $0.networkConditionState(trafficID: trafficID)
        }
    }

    public func clearNetworkCondition(trafficID: String) async throws -> NetworkConditionState {
        try validateParityNetworkTrafficID(trafficID)
        return try await withEnsuredHostWire {
            try await $0.clearNetworkCondition(trafficID: trafficID)
        }
    }

    public func reconcileNetworkCondition(trafficID: String) async throws -> NetworkConditionState {
        try validateParityNetworkTrafficID(trafficID)
        return try await withEnsuredHostWire {
            try await $0.reconcileNetworkCondition(trafficID: trafficID)
        }
    }

    private func validateDesktopParityTarget(_ deviceID: String) throws {
        try validateOperationIdentity(deviceID: deviceID)
        try validateParityIdentity(deviceID, field: "deviceId")
        try validateParityIdentity(clientInstanceID, field: "clientInstanceId")
    }
}

private func validateParityIdentity(
    _ value: String,
    field: String,
    maximumByteCount: Int = 1_024
) throws {
    guard !value.isEmpty,
          value.utf8.count <= maximumByteCount,
          value == value.trimmingCharacters(in: .whitespacesAndNewlines)
    else {
        throw TrailClientError(
            code: .invalidArgument,
            message: "A Desktop parity operation identifier is invalid.",
            details: [.init(key: "field", value: field)]
        )
    }
}

private func validateDeepLinkApplicationID(_ value: String) throws {
    try validateParityIdentity(
        value,
        field: "applicationId",
        maximumByteCount: 300
    )
    guard value.unicodeScalars.allSatisfy({
        !CharacterSet.whitespacesAndNewlines.contains($0)
            && !CharacterSet.controlCharacters.contains($0)
    }) else {
        throw invalidParityArgument(
            field: "applicationId",
            message: "The saved Deep Link application identifier is invalid."
        )
    }
}

private func validateApplicationIdentifier(_ value: String) throws {
    try validateParityIdentity(
        value,
        field: "applicationId",
        maximumByteCount: 255
    )
    guard value.unicodeScalars.allSatisfy({
        !CharacterSet.whitespacesAndNewlines.contains($0)
            && !CharacterSet.controlCharacters.contains($0)
    }) else {
        throw invalidParityArgument(
            field: "applicationId",
            message: "The application identifier is invalid."
        )
    }
}

private func validateSavedDeepLinkID(_ value: String) throws {
    try validateParityIdentity(value, field: "linkId", maximumByteCount: 64)
    guard value.unicodeScalars.allSatisfy({ scalar in
        scalar.isASCII
            && (CharacterSet.alphanumerics.contains(scalar)
                || scalar == "_" || scalar == "-")
    }) else {
        throw invalidParityArgument(
            field: "linkId",
            message: "The saved Deep Link identifier is invalid."
        )
    }
}

private func validateSavedDeepLinkName(_ value: String) throws {
    try validateParityIdentity(value, field: "name", maximumByteCount: 4_096)
    guard value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
        throw invalidParityArgument(
            field: "name",
            message: "The saved Deep Link name is invalid."
        )
    }
}

private func validateSavedDeepLinkURL(_ value: URL) throws {
    let string = value.absoluteString
    guard value.baseURL == nil,
          !string.isEmpty,
          string.utf8.count <= 4_096,
          string == string.trimmingCharacters(in: .whitespacesAndNewlines),
          let scheme = value.scheme,
          isValidURLScheme(scheme),
          string.unicodeScalars.allSatisfy({ scalar in
              !CharacterSet.whitespacesAndNewlines.contains(scalar)
                  && !CharacterSet.controlCharacters.contains(scalar)
          })
    else {
        throw invalidParityArgument(
            field: "url",
            message: "A saved Deep Link requires a canonical absolute URL."
        )
    }
}

private func isValidURLScheme(_ value: String) -> Bool {
    guard let first = value.unicodeScalars.first,
          CharacterSet.letters.contains(first)
    else { return false }
    return value.unicodeScalars.dropFirst().allSatisfy { scalar in
        scalar.isASCII
            && (CharacterSet.alphanumerics.contains(scalar)
                || scalar == "+" || scalar == "-" || scalar == ".")
    }
}

private func validateSavedLocationPlace(_ place: SavedLocationPlace) throws {
    try validateSavedLocationName(place.name, field: "name")
    try validateSavedLocationCoordinates(place.coordinates)
    try validateSavedLocationDates(createdAt: place.createdAt, updatedAt: place.updatedAt)
}

private func validateSavedLocationName(_ value: String, field: String) throws {
    try validateParityIdentity(value, field: field, maximumByteCount: 256)
    guard value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
        throw invalidParityArgument(
            field: field,
            message: "A saved Location name is invalid."
        )
    }
}

private func validateSavedLocationCoordinates(_ coordinates: LocationCoordinates) throws {
    guard coordinates.latitude.isFinite,
          (-90.0 ... 90.0).contains(coordinates.latitude)
    else {
        throw invalidParityArgument(
            field: "latitude",
            message: "A saved Location latitude is invalid."
        )
    }
    guard coordinates.longitude.isFinite,
          (-180.0 ... 180.0).contains(coordinates.longitude)
    else {
        throw invalidParityArgument(
            field: "longitude",
            message: "A saved Location longitude is invalid."
        )
    }
}

private func validateSavedLocationDates(createdAt: Date, updatedAt: Date) throws {
    guard createdAt.timeIntervalSinceReferenceDate.isFinite,
          updatedAt.timeIntervalSinceReferenceDate.isFinite,
          updatedAt >= createdAt
    else {
        throw invalidParityArgument(
            field: "updatedAt",
            message: "A saved Location update time must not precede its creation time."
        )
    }
}

private func validateLocationText(_ value: String, field: String, maximumByteCount: Int) throws {
    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          value.utf8.count <= maximumByteCount
    else {
        throw invalidParityArgument(
            field: field,
            message: "The Location \(field) must be 1 to \(maximumByteCount) bytes of text."
        )
    }
}

private func validateLocationTripDestination(_ destination: LocationTripDestination) throws {
    switch destination {
    case let .place(place):
        try validateSavedLocationName(place.name, field: "destination.place.name")
        try validateSavedLocationCoordinates(place.coordinates)
    case let .coordinates(point):
        try validateSavedLocationCoordinates(point)
    case let .placeID(id):
        try validateLocationText(id, field: "destination.placeId", maximumByteCount: 512)
    case let .query(text):
        try validateLocationText(text, field: "destination.query", maximumByteCount: 256)
    }
}

private func validateParityNetworkTrafficID(_ value: String) throws {
    try validateParityIdentity(value, field: "trafficId", maximumByteCount: 255)
    guard !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
        throw invalidParityArgument(
            field: "trafficId",
            message: "The Network capture identifier is invalid."
        )
    }
}

private func invalidParityArgument(field: String, message: String) -> TrailClientError {
    TrailClientError(
        code: .invalidArgument,
        message: message,
        details: [.init(key: "field", value: field)]
    )
}

private func isCanonicalDigest(_ value: String) -> Bool {
    value.utf8.count == 64
        && value.allSatisfy { ("0" ... "9").contains($0) || ("a" ... "f").contains($0) }
}
