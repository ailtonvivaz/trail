import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop Host Camera models")
struct DesktopHostCameraModelsTests {
    @Test("Catalog validates stable identifiers")
    func validatesStableIdentifiers() throws {
        let valid = DesktopHostCameraCatalog(
            authorization: .authorized,
            devices: [device(id: "camera-1"), device(id: "camera-2")]
        )
        #expect(try valid.validated() == valid)

        let duplicate = DesktopHostCameraCatalog(
            authorization: .authorized,
            devices: [device(id: "camera-1"), device(id: "camera-1")]
        )
        #expect(throws: DesktopHostCameraCatalogValidationError.duplicateStableID("camera-1")) {
            try duplicate.validated()
        }
    }

    @Test("Only physical cameras are offered")
    func onlyPhysicalCameras() {
        let filter = DesktopHostCameraFilter()
        #expect(filter.includes(device(id: "built-in", kind: .builtIn)))
        #expect(filter.includes(device(id: "external", kind: .external)))
        #expect(filter.includes(device(id: "continuity", kind: .continuity)))
        #expect(filter.includes(device(id: "desk-view", kind: .deskView)))
        // An Android camera whose kind could not be matched is still a real camera.
        #expect(filter.includes(device(id: "unknown", kind: .unknown)))
        #expect(!filter.includes(device(id: "virtual", kind: .virtual)))
    }

    @Test("Public catalog mapping preserves stable identity, TCC state, and diagnostics")
    func mapsPublicCatalog() throws {
        let value = try TrailDesktopService.hostCameraCatalog(
            HostCameraCatalogResult(
                deviceID: "device",
                sessionID: "session",
                generation: 1,
                catalog: HostCameraCatalog(
                    authorization: .authorized,
                    devices: [
                        HostCameraDevice(
                            id: "stable-camera",
                            name: "Camera",
                            kind: .continuity,
                            supported: true,
                            selected: true,
                            isDefault: false,
                            diagnostics: [SafeDiagnostic(
                                code: "camera_note",
                                message: "Camera note.",
                                fields: [.init(key: "transport", value: "continuity")]
                            )]
                        ),
                    ],
                    diagnostics: []
                ),
                metadata: ResponseMetadata(
                    protocolVersion: .current,
                    correlationID: "correlation"
                )
            ),
            expectedDeviceID: "device"
        )

        #expect(value.authorization == .authorized)
        #expect(value.devices.first?.id == "stable-camera")
        #expect(value.devices.first?.kind == .continuity)
        #expect(value.devices.first?.diagnostics.first?.fields.first?.value == "continuity")
    }
}

private func device(
    id: String,
    kind: DesktopHostCameraKind = .external,
    selected: Bool? = nil,
    supported: Bool = true
) -> DesktopHostCameraDevice {
    DesktopHostCameraDevice(
        id: id,
        name: id,
        kind: kind,
        supported: supported,
        selected: selected
    )
}
