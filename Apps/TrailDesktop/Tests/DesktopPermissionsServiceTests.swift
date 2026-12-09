import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop Permissions service boundary")
struct DesktopPermissionsServiceTests {
    @Test("Capability operations remain independent and preserve diagnostic codes")
    func mapsCapabilityOperations() {
        let capability = TrailDesktopService.permissionsCapability(
            ToolCapabilityReport(
                providerID: "provider",
                deviceID: "ios:one",
                sessionID: "session",
                generation: 1,
                capabilities: [
                    ToolCapabilityAvailability(
                        capabilityID: .permissions,
                        status: .degraded,
                        operations: [
                            ToolOperationAvailability(operationID: "list", status: .ready),
                            ToolOperationAvailability(
                                operationID: "set",
                                status: .unavailable,
                                diagnostic: SafeDiagnostic(
                                    code: "set_unavailable",
                                    message: "Not presentation copy"
                                )
                            ),
                            ToolOperationAvailability(
                                operationID: "reset",
                                status: .degraded,
                                diagnostic: SafeDiagnostic(
                                    code: "reset_best_effort",
                                    message: "Not presentation copy"
                                )
                            ),
                        ]
                    ),
                ],
                metadata: metadata
            ),
            expectedDeviceID: "ios:one"
        )

        #expect(capability.list.status == .ready)
        #expect(capability.set.status == .unavailable)
        #expect(capability.set.diagnostic?.code == "set_unavailable")
        #expect(capability.reset.status == .degraded)
        #expect(capability.reset.diagnostic?.code == "reset_best_effort")
    }

    @Test("The catalog preserves order, intermediate states, and unknown identities")
    func mapsCatalogWithoutProviderCopy() throws {
        let target = DesktopPermissionsTarget(deviceID: "android:pixel", applicationID: "app.one")
        let mapped = try TrailDesktopService.permissionsCatalog(
            AppPermissionsResult(
                deviceID: target.deviceID,
                sessionID: "permission-session",
                generation: 7,
                bundleID: target.applicationID,
                permissions: [
                    AppPermission(
                        kind: .location,
                        status: .grantedApproximate,
                        settableStatuses: [.notDetermined, .denied, .grantedApproximate, .grantedAlways],
                        nativeIdentifiers: ["android.permission.ACCESS_COARSE_LOCATION"],
                        impacts: [
                            .notDetermined: .none,
                            .denied: .appRestart,
                            .grantedApproximate: .none,
                            .grantedAlways: .none,
                        ],
                        note: "This provider note must not become product copy."
                    ),
                    AppPermission(
                        kind: .unknown,
                        status: .unknown,
                        settableStatuses: [],
                        nativeIdentifiers: ["vendor.permission.ONE"],
                        impacts: [:],
                        note: "Unknown provider copy"
                    ),
                    AppPermission(
                        kind: .unknown,
                        status: .unknown,
                        settableStatuses: [],
                        nativeIdentifiers: ["vendor.permission.TWO"],
                        impacts: [:]
                    ),
                ],
                note: "Provider note",
                metadata: metadata
            ),
            expectedTarget: target
        )

        #expect(mapped.target == target)
        #expect(mapped.generation == 7)
        #expect(mapped.rows.map(\.id) == [
            .canonical(.location),
            .unknown(nativeIdentifier: "vendor.permission.ONE"),
            .unknown(nativeIdentifier: "vendor.permission.TWO"),
        ])
        #expect(mapped.rows.first?.status == .grantedApproximate)
        #expect(mapped.rows.first?.impacts[.denied] == .appRestart)
    }

    @Test("A response for another application is rejected")
    func rejectsTargetMismatch() {
        let target = DesktopPermissionsTarget(deviceID: "ios:one", applicationID: "app.expected")
        let result = AppPermissionsResult(
            deviceID: target.deviceID,
            sessionID: "session",
            generation: 1,
            bundleID: "app.other",
            permissions: [],
            note: nil,
            metadata: metadata
        )

        #expect(throws: DesktopPermissionsServiceError.invalidResponse(
            "permissions_application_mismatch"
        )) {
            try TrailDesktopService.permissionsCatalog(result, expectedTarget: target)
        }
    }

    @Test("Every canonical kind and status owns a localized resource")
    func presentationResourcesAreComplete() {
        #expect(Set(DesktopPermissionKind.allCases.map { $0.title.key }).count
            == DesktopPermissionKind.allCases.count)
        #expect(Set(DesktopPermissionStatus.allCases.map { $0.title.key }).count
            == DesktopPermissionStatus.allCases.count)
        #expect(DesktopPermissionKind.camera.title.key == "permissions.kind.camera")
        #expect(DesktopPermissionStatus.grantedLimited.title.key
            == "permissions.status.granted_limited")
    }
}

private let metadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "permissions-test"
)
