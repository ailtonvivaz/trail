import Foundation

enum DesktopHostCameraAuthorization: String, CaseIterable, Hashable, Sendable {
    case authorized
    case denied
    case restricted
    case notDetermined
    case notApplicable
}

enum DesktopHostCameraKind: String, CaseIterable, Identifiable, Hashable, Sendable {
    case builtIn
    case external
    case continuity
    case deskView
    case virtual
    case unknown

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .builtIn: "camera.host_catalog.kind.built_in"
        case .external: "camera.host_catalog.kind.external"
        case .continuity: "camera.host_catalog.kind.continuity"
        case .deskView: "camera.host_catalog.kind.desk_view"
        case .virtual: "camera.host_catalog.kind.virtual"
        case .unknown: "camera.host_catalog.kind.unknown"
        }
    }

    var systemImage: String {
        switch self {
        case .builtIn: "laptopcomputer"
        case .external: "web.camera"
        case .continuity: "iphone.gen3"
        case .deskView: "rectangle.inset.filled.and.camera"
        case .virtual: "camera.filters"
        case .unknown: "camera"
        }
    }
}

struct DesktopHostCameraDiagnosticField: Hashable, Sendable {
    let key: String
    let value: String
}

struct DesktopHostCameraDiagnostic: Identifiable, Hashable, Sendable {
    let code: String
    let message: String
    let fields: [DesktopHostCameraDiagnosticField]

    init(
        code: String,
        message: String,
        fields: [DesktopHostCameraDiagnosticField] = []
    ) {
        self.code = code
        self.message = message
        self.fields = fields
    }

    var id: String {
        ([code, message] + fields.map { "\($0.key)=\($0.value)" }).joined(separator: "|")
    }
}

struct DesktopHostCameraDevice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let kind: DesktopHostCameraKind
    let supported: Bool
    let selected: Bool?
    let isDefault: Bool?
    let diagnostics: [DesktopHostCameraDiagnostic]

    init(
        id: String,
        name: String,
        kind: DesktopHostCameraKind,
        supported: Bool,
        selected: Bool? = nil,
        isDefault: Bool? = nil,
        diagnostics: [DesktopHostCameraDiagnostic] = []
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.supported = supported
        self.selected = selected
        self.isDefault = isDefault
        self.diagnostics = diagnostics
    }
}

enum DesktopHostCameraCatalogValidationError: Error, Hashable, Sendable {
    case emptyStableID
    case duplicateStableID(String)
}

struct DesktopHostCameraCatalog: Hashable, Sendable {
    let authorization: DesktopHostCameraAuthorization
    let devices: [DesktopHostCameraDevice]
    let diagnostics: [DesktopHostCameraDiagnostic]

    init(
        authorization: DesktopHostCameraAuthorization,
        devices: [DesktopHostCameraDevice] = [],
        diagnostics: [DesktopHostCameraDiagnostic] = []
    ) {
        self.authorization = authorization
        self.devices = devices
        self.diagnostics = diagnostics
    }

    func validated() throws -> Self {
        var stableIDs = Set<String>()
        for device in devices {
            guard !device.id.isEmpty else {
                throw DesktopHostCameraCatalogValidationError.emptyStableID
            }
            guard stableIDs.insert(device.id).inserted else {
                throw DesktopHostCameraCatalogValidationError.duplicateStableID(device.id)
            }
        }
        return self
    }

    var allDiagnostics: [DesktopHostCameraDiagnostic] {
        diagnostics + devices.flatMap(\.diagnostics)
    }
}

/// Which Mac cameras the Camera tab offers. Only physical ones for now: virtual cameras (OBS,
/// Streamlabs…) are left out, since a video file covers the scripted case and, on Android, they
/// shift the `webcamN` index of the real ones. `unknown` stays: an Android camera whose kind could
/// not be matched is still a real camera.
struct DesktopHostCameraFilter: Hashable, Sendable {
    func includes(_ device: DesktopHostCameraDevice) -> Bool {
        device.kind != .virtual
    }
}

enum HostCameraPresentationState: Hashable, Sendable {
    case inactive
    case loading
    case authorized
    case denied
    case restricted
    case notDetermined
    case notApplicable
    case failed(PresentationError)
}
