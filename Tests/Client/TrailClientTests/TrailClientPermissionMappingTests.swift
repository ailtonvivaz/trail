import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient Permission mapping")
struct TrailClientPermissionMappingTests {
    @Test("Android catalogs preserve distinct read-only unknown permissions")
    func mapsAndroidUnknownPermissionsWithoutNotifications() throws {
        let result = try GeneratedModelMapper.appPermissions(permissionResponse(
            permissions: [
                permission(kind: .camera, label: "Camera", native: "android.permission.CAMERA"),
                permission(
                    kind: .unknown,
                    label: "Unknown",
                    status: .denied,
                    native: "android.permission.ALPHA",
                ),
                permission(
                    kind: .unknown,
                    label: "Unknown",
                    status: .granted,
                    native: "android.permission.ZETA",
                ),
            ],
        ))

        #expect(result.permissions.map(\.kind) == [.camera, .unknown, .unknown])
        #expect(result.permissions.suffix(2).map(\.nativeIdentifiers) == [
            ["android.permission.ALPHA"],
            ["android.permission.ZETA"],
        ])
        #expect(result.permissions.suffix(2).map(\.status) == [.denied, .granted])
    }

    @Test("Canonical permission kinds remain unique")
    func rejectsDuplicateCanonicalKind() {
        #expect(throws: TrailClientError.self) {
            _ = try GeneratedModelMapper.appPermissions(permissionResponse(
                permissions: [
                    permission(kind: .camera, label: "Camera", native: "android.permission.CAMERA"),
                    permission(
                        kind: .camera,
                        label: "Camera",
                        native: "android.permission.CAMERA_SECONDARY",
                    ),
                ],
            ))
        }
    }

    @Test("Unknown permission entries cannot alias one native permission")
    func rejectsDuplicateUnknownNativeIdentifier() {
        #expect(throws: TrailClientError.self) {
            _ = try GeneratedModelMapper.appPermissions(permissionResponse(
                permissions: [
                    permission(
                        kind: .unknown,
                        label: "Unknown",
                        native: "android.permission.CUSTOM",
                    ),
                    permission(
                        kind: .unknown,
                        label: "Unknown",
                        native: "android.permission.CUSTOM",
                    ),
                ],
            ))
        }
    }
}

private func permission(
    kind: Components.Schemas.PermissionKind,
    label: String,
    status: Components.Schemas.PermissionStatus = .notDetermined,
    native: String,
) -> Components.Schemas.AppPermission {
    .init(
        kind: kind,
        label: label,
        status: status,
        settableStatuses: kind == .unknown ? [] : [.notDetermined, .denied, .granted],
        nativeIdentifiers: [native],
        impacts: kind == .unknown ? [] : [
            .init(status: .notDetermined, impact: .none),
            .init(status: .denied, impact: .none),
            .init(status: .granted, impact: .none),
        ],
    )
}

private func permissionResponse(
    permissions: [Components.Schemas.AppPermission],
) -> Components.Schemas.AppPermissionsResponse {
    .init(
        deviceId: "android-emulator:Pixel_9_API_36",
        sessionId: "session-permissions-android",
        generation: 2,
        bundleId: "com.example.permissions",
        permissions: permissions,
        metadata: .init(
            protocolVersion: .init(major: 0, minor: 1),
            correlationId: "corr-permissions-android",
        ),
    )
}
