import Foundation
import TrailRuntime

public enum CameraToolLimits {
    public static let maximumIdentifierBytes = 255
    public static let maximumHostCameraNameBytes = 512
    public static let maximumHostCameraDevices = 128
    public static let maximumPathBytes = 4096
    public static let maximumPreviewWidth = 4096
    public static let maximumCodePayloadBytes = 4096
    public static let maximumDetectedCodes = 64
}

/// Host-side Camera authorization. `notApplicable` is for a host whose cameras need no grant; the
/// Android Emulator reads the Mac camera as a child of Trail, so it reports Trail's grant.
public enum HostCameraAuthorizationState: String, Codable, Hashable, Sendable, CaseIterable {
    case authorized
    case denied
    case restricted
    case notDetermined
    case notApplicable
}

/// Provider-observed nature of a host Camera device. Providers must preserve virtual and Desk
/// View devices in the catalog; presentation policy belongs to the consumer.
public enum HostCameraKind: String, Codable, Hashable, Sendable, CaseIterable {
    case builtIn
    case external
    case continuity
    case deskView
    case virtual
    case unknown
}

/// One host Camera device. `id` is the provider's stable identifier and is suitable for
/// `CameraSource.webcamID`; it is never a positional index synthesized by Trail.
public struct HostCameraDevice: Codable, Hashable, Sendable {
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
        selected: Bool? = nil,
        isDefault: Bool? = nil,
        diagnostics: [SafeDiagnostic] = [],
    ) throws {
        guard Self.isCanonical(id, maximumBytes: CameraToolLimits.maximumIdentifierBytes) else {
            throw Self.invalid(field: "id")
        }
        guard Self.isCanonical(
            name,
            maximumBytes: CameraToolLimits.maximumHostCameraNameBytes,
        ) else {
            throw Self.invalid(field: "name")
        }
        self.id = id
        self.name = name
        self.kind = kind
        self.supported = supported
        self.selected = selected
        self.isDefault = isDefault
        self.diagnostics = diagnostics
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: values.decode(String.self, forKey: .id),
            name: values.decode(String.self, forKey: .name),
            kind: values.decode(HostCameraKind.self, forKey: .kind),
            supported: values.decode(Bool.self, forKey: .supported),
            selected: values.decodeIfPresent(Bool.self, forKey: .selected),
            isDefault: values.decodeIfPresent(Bool.self, forKey: .isDefault),
            diagnostics: values.decodeIfPresent([SafeDiagnostic].self, forKey: .diagnostics) ?? [],
        )
    }

    private static func isCanonical(_ value: String, maximumBytes: Int) -> Bool {
        !value.isEmpty
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && value.lengthOfBytes(using: .utf8) <= maximumBytes
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func invalid(field: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "Host Camera device metadata is invalid.",
            details: [.init(key: "field", value: field)],
        )
    }
}

/// Side-effect-free host Camera discovery result. Authorization is catalog-wide because TCC is
/// granted to the responsible host process, not independently to each capture device.
public struct HostCameraCatalog: Codable, Hashable, Sendable {
    public let authorization: HostCameraAuthorizationState
    public let devices: [HostCameraDevice]
    public let diagnostics: [SafeDiagnostic]

    public init(
        authorization: HostCameraAuthorizationState,
        devices: [HostCameraDevice],
        diagnostics: [SafeDiagnostic] = [],
    ) throws {
        var identifiers: Set<String> = []
        guard devices.count <= CameraToolLimits.maximumHostCameraDevices,
              devices.allSatisfy({ identifiers.insert($0.id).inserted }),
              devices.lazy.filter({ $0.selected == true }).count <= 1,
              devices.lazy.filter({ $0.isDefault == true }).count <= 1
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Host Camera catalog is invalid.",
                details: [.init(key: "field", value: "devices")],
            )
        }
        self.authorization = authorization
        self.devices = devices
        self.diagnostics = diagnostics
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            authorization: values.decode(HostCameraAuthorizationState.self, forKey: .authorization),
            devices: values.decode([HostCameraDevice].self, forKey: .devices),
            diagnostics: values.decodeIfPresent([SafeDiagnostic].self, forKey: .diagnostics) ?? [],
        )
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
        if let maxWidth {
            guard (1 ... CameraToolLimits.maximumPreviewWidth).contains(maxWidth) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Camera preview width is invalid.",
                    details: [.init(key: "field", value: "maxWidth")],
                )
            }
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

/// Geometry of the fixed Camera sensor presented to the guest app. `safeArea` is the portion
/// that survives when the app fills its screen while preserving the simulated screen aspect.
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

/// Honest coverage of one app-facing Camera API surface.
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
        origin: CameraPreviewOrigin = .deviceFrame,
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
              payload.lengthOfBytes(using: .utf8) <= CameraToolLimits.maximumCodePayloadBytes
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Camera code payload is invalid.",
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

public enum CameraSourceKind: String, Codable, Hashable, Sendable, CaseIterable {
    case image
    case video
    case webcam
}

public enum CameraSourceFit: String, Codable, Hashable, Sendable, CaseIterable {
    case contain
    case cover
}

/// One validated source requested by a Camera consumer.
///
/// Image and video sources carry a host path. Webcam sources may select a stable AVFoundation
/// device identifier, or leave it nil to let the native provider choose its default camera.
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
        switch kind {
        case .image, .video:
            guard Self.isBounded(path, maximumBytes: CameraToolLimits.maximumPathBytes) else {
                throw Self.invalid("path")
            }
            guard webcamID == nil else { throw Self.invalid("webcamId") }
        case .webcam:
            guard path == nil else { throw Self.invalid("path") }
            if webcamID != nil {
                guard Self.isBounded(
                    webcamID,
                    maximumBytes: CameraToolLimits.maximumIdentifierBytes,
                ) else {
                    throw Self.invalid("webcamId")
                }
            }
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

    private enum CodingKeys: String, CodingKey {
        case kind, path, fit, mirror
        case webcamID = "webcamId"
    }

    private static func isBounded(_ value: String?, maximumBytes: Int) -> Bool {
        guard let value else { return false }
        return !value.isEmpty
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && value.lengthOfBytes(using: .utf8) <= maximumBytes
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func invalid(_ field: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "Camera source is invalid.",
            details: [.init(key: "field", value: field)],
        )
    }
}

/// App-scoped Camera selection. The guest hook is fail-closed and therefore never accepts a
/// wildcard bundle allowlist; callers must identify the app whose AVFoundation surface is driven.
public struct CameraSourceSelection: Codable, Hashable, Sendable {
    public let source: CameraSource
    public let applicationID: String

    public init(source: CameraSource, applicationID: String) throws {
        let canonical = applicationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canonical == applicationID,
              !canonical.isEmpty,
              canonical.lengthOfBytes(using: .utf8) <= CameraToolLimits.maximumIdentifierBytes,
              !canonical.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Camera application ID is invalid.",
                details: [.init(key: "field", value: "applicationId")],
            )
        }
        self.source = source
        self.applicationID = canonical
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            source: values.decode(CameraSource.self, forKey: .source),
            applicationID: values.decode(String.self, forKey: .applicationID),
        )
    }

    private enum CodingKeys: String, CodingKey {
        case source
        case applicationID = "applicationId"
    }
}

public enum CameraRuntimeState: String, Codable, Hashable, Sendable, CaseIterable {
    case off
    case pending
    case active
    case failed
}

/// Whether the target app currently holds the replaced camera open (demand-driven capture on iOS
/// Simulator). `nil` when the platform does not observe app capture sessions (e.g. Android).
public enum CameraAppCaptureState: String, Codable, Hashable, Sendable, CaseIterable {
    case waiting
    case streaming
    case closed
}

public struct CameraRuntimeSnapshot: Codable, Hashable, Sendable {
    public let state: CameraRuntimeState
    public let captureState: CameraAppCaptureState?
    public let activeSource: CameraSource?
    public let pendingSource: CameraSource?
    public let applicationID: String?
    public let processID: Int?
    public let diagnostic: SafeDiagnostic?

    public init(
        state: CameraRuntimeState,
        captureState: CameraAppCaptureState? = nil,
        activeSource: CameraSource? = nil,
        pendingSource: CameraSource? = nil,
        applicationID: String? = nil,
        processID: Int? = nil,
        diagnostic: SafeDiagnostic? = nil,
    ) {
        self.state = state
        self.captureState = captureState
        self.activeSource = activeSource
        self.pendingSource = pendingSource
        self.applicationID = applicationID
        self.processID = processID
        self.diagnostic = diagnostic
    }
}

/// Describes who may authorize a cold boot. Providers never reboot a device implicitly.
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

/// Complete transaction outcome. A provider reports both the primary failure and an independent
/// rollback failure, so callers never mistake partially restored state for a successful rollback.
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

public struct CameraMutationPayload: Hashable, Sendable {
    public let report: CameraTransactionReport

    public init(report: CameraTransactionReport) {
        self.report = report
    }
}

public struct CameraRuntimeHealthPayload: Hashable, Sendable {
    public let healthy: Bool
    public let runtime: CameraRuntimeSnapshot

    public init(healthy: Bool, runtime: CameraRuntimeSnapshot) {
        self.healthy = healthy
        self.runtime = runtime
    }
}

public struct CameraActivationConfirmationPayload: Hashable, Sendable {
    public let confirmed: Bool
    public let runtime: CameraRuntimeSnapshot

    public init(confirmed: Bool, runtime: CameraRuntimeSnapshot) {
        self.confirmed = confirmed
        self.runtime = runtime
    }
}

public struct CameraPreviewPayload: Hashable, Sendable {
    public let frame: CameraPreviewFrame?

    public init(frame: CameraPreviewFrame?) {
        self.frame = frame
    }
}

public struct CameraCodesPayload: Hashable, Sendable {
    public let codes: [CameraFrameCode]?

    public init(codes: [CameraFrameCode]?) throws {
        guard codes?.count ?? 0 <= CameraToolLimits.maximumDetectedCodes else {
            throw TrailError(
                code: .invalidArgument,
                message: "Camera code result exceeds its bound.",
                details: [.init(key: "field", value: "codes")],
            )
        }
        self.codes = codes
    }
}

public struct CameraDescriptionResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let description: CameraCapabilityDescription

    private enum CodingKeys: String, CodingKey {
        case generation, description
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}

public struct CameraMutationResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let report: CameraTransactionReport

    private enum CodingKeys: String, CodingKey {
        case generation, report
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}

public struct CameraRuntimeHealthResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let healthy: Bool
    public let runtime: CameraRuntimeSnapshot

    private enum CodingKeys: String, CodingKey {
        case generation, healthy, runtime
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}

public struct CameraActivationConfirmationResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let confirmed: Bool
    public let runtime: CameraRuntimeSnapshot

    private enum CodingKeys: String, CodingKey {
        case generation, confirmed, runtime
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}

public struct CameraPreviewResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let frame: CameraPreviewFrame?

    private enum CodingKeys: String, CodingKey {
        case generation, frame
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}

public struct CameraCodesResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let codes: [CameraFrameCode]?

    private enum CodingKeys: String, CodingKey {
        case generation, codes
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}
