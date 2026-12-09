import Foundation
import TrailAPITypes

// MARK: - Location state

public extension TrailObservationTopic where Value == TrailObservedReading<LocationReadbackResult> {
    /// The device's simulated location as `currentLocation` reads it. The daemon re-reads after
    /// every location set or cleared through Trail and every step of a trip; the Android
    /// Emulator's own GPS changes show within about 5 s; on the iOS Simulator a location set outside
    /// Trail (Xcode, `simctl`) cannot be read back.
    static func location(deviceID: String) -> Self {
        Self.reading(
            name: "location",
            deviceID: deviceID,
            wire: Components.Schemas.LocationReadbackResponse.self
        ) { try OpenAPIWireClient.locationReadback($0) }
    }
}

public extension TrailObservationTopic where Value == LocationPlacesSnapshot {
    /// The saved places as `locationPlaces` reads them, after every change made
    /// through Trail by anyone.
    static var locationPlaces: Self {
        TrailObservationTopic(
            name: "locationPlaces",
            wire: Components.Schemas.LocationPlacesResponse.self
        ) { try OpenAPIWireClient.locationPlacesSnapshot($0) }
    }
}

public extension TrailObservationTopic where Value == SavedDeepLinkCollection {
    /// One application's saved Deep Links as `savedDeepLinks` reads them, after
    /// every link saved or deleted through Trail by anyone.
    static func deepLinks(applicationID: String) -> Self {
        TrailObservationTopic(
            name: "deepLinks",
            parameters: ["applicationId": applicationID],
            wire: Components.Schemas.SavedDeepLinkCollectionResponse.self
        ) { try OpenAPIWireClient.savedDeepLinks($0, expectedApplicationID: applicationID) }
    }
}

// MARK: - App Data
//
// Each topic is the finite read of the matching call, read again by the daemon when the app's data
// folder changes (iOS Simulator) or every 3 s (Android Emulator), so no screen needs a reload.

public extension TrailObservationTopic where Value == TrailObservedReading<AppDataSourceList> {
    /// The application's App Data sources as `appDataSources` reads them.
    static func appDataSources(deviceID: String, applicationID: String) -> Self {
        Self.reading(
            name: "appDataSources",
            deviceID: deviceID,
            parameters: ["applicationId": applicationID],
            wire: Components.Schemas.AppDataSourcesResponse.self
        ) { try GeneratedModelMapper.appDataSources($0) }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<AppDataContentResult> {
    /// One source's content as `appDataContent` reads it.
    static func appDataContent(deviceID: String, applicationID: String, sourceID: String) -> Self {
        Self.reading(
            name: "appDataContent",
            deviceID: deviceID,
            parameters: ["applicationId": applicationID, "sourceId": sourceID],
            wire: Components.Schemas.AppDataContentResponse.self
        ) { try GeneratedModelMapper.appDataContent($0) }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<AppDataTableResult> {
    /// One page of one table as `appDataTable` reads it.
    static func appDataTable(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        table: String,
        offset: Int = 0,
        limit: Int? = nil,
        includeInternal: Bool = false
    ) -> Self {
        var parameters = [
            "applicationId": applicationID, "sourceId": sourceID, "table": table,
            "offset": String(offset), "includeInternal": includeInternal ? "true" : "false",
        ]
        if let limit { parameters["limit"] = String(limit) }
        return Self.reading(
            name: "appDataTable",
            deviceID: deviceID,
            parameters: parameters,
            wire: Components.Schemas.AppDataTableResponse.self
        ) { try GeneratedModelMapper.appDataTable($0) }
    }
}
