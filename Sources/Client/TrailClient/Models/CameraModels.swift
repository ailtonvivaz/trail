import Foundation

public enum HostCameraAuthorizationState: String, Codable, Hashable, Sendable, CaseIterable {
    case authorized
    case denied
    case restricted
    case notDetermined = "not-determined"
    case notApplicable = "not-applicable"
}

public enum HostCameraKind: String, Codable, Hashable, Sendable, CaseIterable {
    case builtIn = "built-in"
    case external
    case continuity
    case deskView = "desk-view"
    case virtual
    case unknown
}

public struct HostCameraDevice: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let kind: HostCameraKind
    public let supported: Bool
    public let selected: Bool?
    public let isDefault: Bool?
    public let diagnostics: [SafeDiagnostic]

    public init(
        id: String,
        name: String,
        kind: HostCameraKind,
        supported: Bool,
        selected: Bool?,
        isDefault: Bool?,
        diagnostics: [SafeDiagnostic]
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

public struct HostCameraCatalog: Codable, Hashable, Sendable {
    public let authorization: HostCameraAuthorizationState
    public let devices: [HostCameraDevice]
    public let diagnostics: [SafeDiagnostic]

    public init(
        authorization: HostCameraAuthorizationState,
        devices: [HostCameraDevice],
        diagnostics: [SafeDiagnostic]
    ) {
        self.authorization = authorization
        self.devices = devices
        self.diagnostics = diagnostics
    }
}

public struct HostCameraCatalogResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let catalog: HostCameraCatalog
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        catalog: HostCameraCatalog,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.catalog = catalog
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case generation, catalog, metadata
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}

public enum CameraPreviewFormat: String, Codable, Hashable, Sendable, CaseIterable {
    case png
    case jpeg
}

public struct CameraPreviewRequest: Codable, Hashable, Sendable {
    public let maxWidth: Int?
    public let format: CameraPreviewFormat

    public init(maxWidth: Int? = nil, format: CameraPreviewFormat = .png) throws {
        if let maxWidth, !(1 ... 4096).contains(maxWidth) {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Camera preview width is invalid.",
                details: [.init(key: "field", value: "maxWidth")],
            )
        }
        self.maxWidth = maxWidth
        self.format = format
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            maxWidth: values.decodeIfPresent(Int.self, forKey: .maxWidth),
            format: values.decodeIfPresent(CameraPreviewFormat.self, forKey: .format) ?? .png,
        )
    }
}

public enum CameraPreviewOrigin: String, Codable, Hashable, Sendable {
    case deviceFrame = "device-frame"
    case injectedSource = "injected-source"
}

public struct CameraFrameRect: Codable, Hashable, Sendable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public enum CameraFrameGeometrySource: String, Codable, Hashable, Sendable {
    case trailCanonical = "trail-canonical"
    case platformDictated = "platform-dictated"
}

public struct CameraFrameGeometry: Codable, Hashable, Sendable {
    public let width: Int
    public let height: Int
    public let safeArea: CameraFrameRect?
    public let source: CameraFrameGeometrySource

    public init(
        width: Int,
        height: Int,
        safeArea: CameraFrameRect? = nil,
        source: CameraFrameGeometrySource,
    ) {
        self.width = width
        self.height = height
        self.safeArea = safeArea
        self.source = source
    }
}

public struct CameraSurfaceCoverage: Codable, Hashable, Sendable {
    public let id: String
    public let supported: Bool
    public let note: String?

    public init(id: String, supported: Bool, note: String? = nil) {
        self.id = id
        self.supported = supported
        self.note = note
    }
}

public struct CameraPreviewFrame: Codable, Hashable, Sendable {
    public let format: CameraPreviewFormat
    public let data: Data
    public let width: Int
    public let height: Int
    public let origin: CameraPreviewOrigin
    public let safeArea: CameraFrameRect

    public init(
        format: CameraPreviewFormat,
        data: Data,
        width: Int,
        height: Int,
        origin: CameraPreviewOrigin,
        safeArea: CameraFrameRect,
    ) {
        self.format = format
        self.data = data
        self.width = width
        self.height = height
        self.origin = origin
        self.safeArea = safeArea
    }
}

public enum CameraCodeSymbology: String, Codable, Hashable, Sendable {
    case qr
}

public struct CameraFrameCode: Codable, Hashable, Sendable {
    public let payload: String
    public let symbology: CameraCodeSymbology

    public init(payload: String, symbology: CameraCodeSymbology = .qr) throws {
        guard !payload.isEmpty,
              payload.utf8.count <= 4096
        else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The daemon returned an invalid Camera code.",
                details: [.init(key: "field", value: "payload")],
            )
        }
        self.payload = payload
        self.symbology = symbology
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            payload: values.decode(String.self, forKey: .payload),
            symbology: values.decode(CameraCodeSymbology.self, forKey: .symbology),
        )
    }
}

public struct CameraPreviewResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let frame: CameraPreviewFrame?
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        frame: CameraPreviewFrame?,
        metadata: ResponseMetadata,
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.frame = frame
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case generation, frame, metadata
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}

public struct CameraCodesResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let codes: [CameraFrameCode]?
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        codes: [CameraFrameCode]?,
        metadata: ResponseMetadata,
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.codes = codes
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case generation, codes, metadata
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}

public enum CameraSourceKind: String, Codable, Hashable, Sendable, CaseIterable {
    case image
    case video
    case webcam
    case pattern
    case blue
    case red
}

public enum CameraSourceFit: String, Codable, Hashable, Sendable, CaseIterable {
    case contain
    case cover
}

public struct CameraSource: Codable, Hashable, Sendable {
    public let kind: CameraSourceKind
    public let path: String?
    public let webcamID: String?
    public let fit: CameraSourceFit
    /// Whether the picture is flipped horizontally, like a selfie camera. Absent means the kind's
    /// default: on for a webcam, off for an image and a video.
    public let mirror: Bool

    public static func defaultMirror(for kind: CameraSourceKind) -> Bool {
        kind == .webcam
    }

    public init(
        kind: CameraSourceKind,
        path: String? = nil,
        webcamID: String? = nil,
        fit: CameraSourceFit = .contain,
        mirror: Bool? = nil,
    ) throws {
        let path = try Self.validateOptional(path, field: "path", maximumBytes: 4096)
        let webcamID = try Self.validateOptional(webcamID, field: "webcamId", maximumBytes: 255)
        switch kind {
        case .image, .video:
            guard path != nil, webcamID == nil else { throw Self.invalid("source") }
        case .webcam:
            guard path == nil else { throw Self.invalid("path") }
        case .pattern, .blue, .red:
            guard path == nil, webcamID == nil, fit == .contain, mirror != true else { throw Self.invalid("source") }
        }
        self.kind = kind
        self.path = path
        self.webcamID = webcamID
        self.fit = fit
        self.mirror = mirror ?? Self.defaultMirror(for: kind)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            kind: values.decode(CameraSourceKind.self, forKey: .kind),
            path: values.decodeIfPresent(String.self, forKey: .path),
            webcamID: values.decodeIfPresent(String.self, forKey: .webcamID),
            fit: values.decodeIfPresent(CameraSourceFit.self, forKey: .fit) ?? .contain,
            mirror: values.decodeIfPresent(Bool.self, forKey: .mirror),
        )
    }

    private static func validateOptional(
        _ value: String?,
        field: String,
        maximumBytes: Int,
    ) throws -> String? {
        guard let value else { return nil }
        guard !value.isEmpty,
              value.utf8.count <= maximumBytes,
              value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw invalid(field) }
        return value
    }

    private static func invalid(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .invalidArgument,
            message: "Camera source is invalid.",
            details: [.init(key: "field", value: field)],
        )
    }

    private enum CodingKeys: String, CodingKey {
        case kind, path, fit, mirror
        case webcamID = "webcamId"
    }
}

public struct CameraSourceSelection: Codable, Hashable, Sendable {
    public let source: CameraSource
    public let applicationID: String

    /// Test text for a generated source, never included in camera observations.
    public let qr: String?

    public init(source: CameraSource, applicationID: String, qr: String? = nil) throws {
        if let qr {
            guard source.kind == .blue || source.kind == .red, !qr.isEmpty, qr.utf8.count <= 256, !qr.utf8.contains(0)
            else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "Use 1 to 256 UTF-8 bytes of QR text with a blue or red camera source.",
                    details: [.init(key: "field", value: "qr")],
                )
            }
        }
        self.qr = qr
        guard !applicationID.isEmpty,
              applicationID.utf8.count <= 255,
              applicationID == applicationID.trimmingCharacters(in: .whitespacesAndNewlines),
              !applicationID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Camera application ID is invalid.",
                details: [.init(key: "field", value: "applicationId")],
            )
        }
        self.source = source
        self.applicationID = applicationID
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            source: values.decode(CameraSource.self, forKey: .source),
            applicationID: values.decode(String.self, forKey: .applicationID),
            qr: values.decodeIfPresent(String.self, forKey: .qr),
        )
    }

    private enum CodingKeys: String, CodingKey {
        case source, qr
        case applicationID = "applicationId"
    }
}

public enum CameraRuntimeState: String, Codable, Hashable, Sendable, CaseIterable {
    case off
    case pending
    case active
    case failed
}

public enum CameraAppCaptureState: String, Codable, Hashable, Sendable, CaseIterable {
    case waiting
    case streaming
    case closed
}

public struct CameraRuntimeSnapshot: Codable, Hashable, Sendable {
    public let state: CameraRuntimeState
    public let hasQRCode: Bool?
    public let captureState: CameraAppCaptureState?
    public let activeSource: CameraSource?
    public let pendingSource: CameraSource?
    public let applicationID: String?
    public let processID: Int?
    public let diagnostic: SafeDiagnostic?

    public init(
        state: CameraRuntimeState,
        hasQRCode: Bool? = nil,
        captureState: CameraAppCaptureState? = nil,
        activeSource: CameraSource? = nil,
        pendingSource: CameraSource? = nil,
        applicationID: String? = nil,
        processID: Int? = nil,
        diagnostic: SafeDiagnostic? = nil,
    ) {
        self.state = state
        self.hasQRCode = hasQRCode
        self.captureState = captureState
        self.activeSource = activeSource
        self.pendingSource = pendingSource
        self.applicationID = applicationID
        self.processID = processID
        self.diagnostic = diagnostic
    }

    private enum CodingKeys: String, CodingKey {
        case state, captureState, activeSource, pendingSource, diagnostic
        case hasQRCode = "hasQrCode"
        case applicationID = "applicationId"
        case processID = "processId"
    }
}

public enum CameraColdBootPolicy: String, Codable, Hashable, Sendable {
    case unsupported
    case userApprovalRequired = "user-approval-required"
}

public enum CameraApplyTiming: String, Codable, Hashable, Sendable {
    case immediate
    case nextCameraOpen = "next-camera-open"
}

public struct CameraCapabilityDescription: Codable, Hashable, Sendable {
    public let supportedSources: [CameraSourceKind]
    public let requiresColdBoot: [CameraSourceKind]
    /// The supported sources whose `fit` changes what the app sees. A source outside it is shaped
    /// by the platform (the Android Emulator crops a webcam itself) and reports the fit it gets.
    public let fitSources: [CameraSourceKind]
    /// The supported sources whose `mirror` changes what the app sees. A source outside it is
    /// not mirrored by the platform (the Android Emulator cannot flip its webcam) and reports
    /// `mirror` false.
    public let mirrorSources: [CameraSourceKind]
    public let coldBootPolicy: CameraColdBootPolicy
    public let coldBootHint: String?
    public let appliesOn: CameraApplyTiming
    public let surfaces: [CameraSurfaceCoverage]
    public let previewOrigin: CameraPreviewOrigin?
    public let frame: CameraFrameGeometry?
    public let runtime: CameraRuntimeSnapshot
    public let warnings: [SafeDiagnostic]

    public init(
        supportedSources: [CameraSourceKind],
        requiresColdBoot: [CameraSourceKind] = [],
        fitSources: [CameraSourceKind]? = nil,
        mirrorSources: [CameraSourceKind]? = nil,
        coldBootPolicy: CameraColdBootPolicy = .unsupported,
        coldBootHint: String? = nil,
        appliesOn: CameraApplyTiming = .immediate,
        surfaces: [CameraSurfaceCoverage] = [],
        previewOrigin: CameraPreviewOrigin? = nil,
        frame: CameraFrameGeometry? = nil,
        runtime: CameraRuntimeSnapshot,
        warnings: [SafeDiagnostic] = [],
    ) {
        self.supportedSources = supportedSources
        self.requiresColdBoot = requiresColdBoot
        self.fitSources = fitSources ?? supportedSources
        self.mirrorSources = mirrorSources ?? supportedSources
        self.coldBootPolicy = coldBootPolicy
        self.coldBootHint = coldBootHint
        self.appliesOn = appliesOn
        self.surfaces = surfaces
        self.previewOrigin = previewOrigin
        self.frame = frame
        self.runtime = runtime
        self.warnings = warnings
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let supported = try values.decode([CameraSourceKind].self, forKey: .supportedSources)
        self.init(
            supportedSources: supported,
            requiresColdBoot: try values.decode([CameraSourceKind].self, forKey: .requiresColdBoot),
            // Absent: every supported source takes the fit.
            fitSources: try values.decodeIfPresent([CameraSourceKind].self, forKey: .fitSources),
            // Absent: every supported source takes the mirror.
            mirrorSources: try values.decodeIfPresent([CameraSourceKind].self, forKey: .mirrorSources),
            coldBootPolicy: try values.decode(CameraColdBootPolicy.self, forKey: .coldBootPolicy),
            coldBootHint: try values.decodeIfPresent(String.self, forKey: .coldBootHint),
            appliesOn: try values.decode(CameraApplyTiming.self, forKey: .appliesOn),
            surfaces: try values.decode([CameraSurfaceCoverage].self, forKey: .surfaces),
            previewOrigin: try values.decodeIfPresent(CameraPreviewOrigin.self, forKey: .previewOrigin),
            frame: try values.decodeIfPresent(CameraFrameGeometry.self, forKey: .frame),
            runtime: try values.decode(CameraRuntimeSnapshot.self, forKey: .runtime),
            warnings: try values.decode([SafeDiagnostic].self, forKey: .warnings),
        )
    }

    private enum CodingKeys: String, CodingKey {
        case supportedSources, requiresColdBoot, fitSources, mirrorSources, coldBootPolicy, coldBootHint, appliesOn
        case surfaces, previewOrigin, frame, runtime, warnings
    }
}

public enum CameraMutationOperation: String, Codable, Hashable, Sendable {
    case setSource = "set_source"
    case clear
    case restartRuntime = "restart_runtime"
    case releaseRuntime = "release_runtime"
}

public enum CameraTransactionDisposition: String, Codable, Hashable, Sendable {
    case committed
    case unchanged
    case rolledBack = "rolled_back"
    case rollbackFailed = "rollback_failed"
}

public struct CameraTransactionReport: Codable, Hashable, Sendable {
    public let operation: CameraMutationOperation
    public let disposition: CameraTransactionDisposition
    public let previous: CameraRuntimeSnapshot
    public let current: CameraRuntimeSnapshot
    public let failure: SafeDiagnostic?
    public let rollbackFailure: SafeDiagnostic?

    public init(
        operation: CameraMutationOperation,
        disposition: CameraTransactionDisposition,
        previous: CameraRuntimeSnapshot,
        current: CameraRuntimeSnapshot,
        failure: SafeDiagnostic? = nil,
        rollbackFailure: SafeDiagnostic? = nil,
    ) {
        self.operation = operation
        self.disposition = disposition
        self.previous = previous
        self.current = current
        self.failure = failure
        self.rollbackFailure = rollbackFailure
    }

    public var committed: Bool {
        disposition == .committed || disposition == .unchanged
    }
}

public struct CameraDescriptionResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let description: CameraCapabilityDescription
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        description: CameraCapabilityDescription,
        metadata: ResponseMetadata,
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.description = description
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case generation, description, metadata
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}

public struct CameraMutationResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let report: CameraTransactionReport
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        report: CameraTransactionReport,
        metadata: ResponseMetadata,
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.report = report
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case generation, report, metadata
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}

public struct CameraRuntimeHealthResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let healthy: Bool
    public let runtime: CameraRuntimeSnapshot
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        healthy: Bool,
        runtime: CameraRuntimeSnapshot,
        metadata: ResponseMetadata,
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.healthy = healthy
        self.runtime = runtime
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case generation, healthy, runtime, metadata
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}

public struct CameraActivationConfirmationResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let confirmed: Bool
    public let runtime: CameraRuntimeSnapshot
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        confirmed: Bool,
        runtime: CameraRuntimeSnapshot,
        metadata: ResponseMetadata,
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.confirmed = confirmed
        self.runtime = runtime
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case generation, confirmed, runtime, metadata
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}
