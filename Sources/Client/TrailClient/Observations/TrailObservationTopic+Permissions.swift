import Foundation
import TrailAPITypes

// MARK: - App permissions topic

public extension TrailObservationTopic where Value == TrailObservedReading<AppPermissionsResult> {
    /// The permissions of `applicationID` on the device, as `listAppPermissions(deviceID:bundleID:)`
    /// reads them: the daemon re-reads them when the platform signals a change (and on a safety
    /// interval) while somebody observes, and pushes only changes.
    static func permissions(deviceID: String, applicationID: String) -> Self {
        Self.reading(
            name: "permissions",
            deviceID: deviceID,
            parameters: ["applicationId": applicationID],
            wire: Components.Schemas.AppPermissionsResponse.self
        ) { try GeneratedModelMapper.appPermissions($0) }
    }
}
