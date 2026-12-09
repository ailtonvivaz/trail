@testable import TrailClient

extension TrailClientWire {
    func setLocation(
        deviceID _: String,
        latitude _: Double,
        longitude _: Double,
        place _: LocationPlace?,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> LocationMutationResult {
        throw TrailClientError(
            code: .internal,
            message: "The test wire does not implement Location set."
        )
    }

    func clearLocation(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> LocationMutationResult {
        throw TrailClientError(
            code: .internal,
            message: "The test wire does not implement Location clear."
        )
    }

    func listAppPermissions(
        deviceID _: String,
        bundleID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> AppPermissionsResult {
        throw TrailClientError(
            code: .internal,
            message: "The test wire does not implement permission listing."
        )
    }

    func setAppPermission(
        deviceID _: String,
        bundleID _: String,
        kind _: PermissionKind,
        status _: PermissionStatus,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> AppPermissionsResult {
        throw TrailClientError(
            code: .internal,
            message: "The test wire does not implement permission mutation."
        )
    }

    func resetAppPermissions(
        deviceID _: String,
        bundleID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> AppPermissionsResult {
        throw TrailClientError(
            code: .internal,
            message: "The test wire does not implement permission reset."
        )
    }
}
