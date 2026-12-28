import CoreGraphics
import Foundation

struct DesktopCameraTarget: Hashable, Sendable {
    let deviceID: String
    let applicationID: String?
}

enum DesktopCameraSourceKind: String, CaseIterable, Identifiable, Hashable, Sendable {
    case image
    case video
    case webcam
    case pattern
    case blue
    case red

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .image: "camera.source.image"
        case .video: "camera.source.video"
        case .webcam: "camera.source.webcam"
        case .pattern: "instance.camera.pattern"
        case .blue: "instance.camera.blue"
        case .red: "instance.camera.red"
        }
    }

    var systemImage: String {
        switch self {
        case .image, .pattern, .blue, .red: "trail.image"
        case .video: "trail.video-file"
        case .webcam: "trail.webcam"
        }
    }

    var isFileSource: Bool { self == .image || self == .video }
    var isGenerated: Bool { self == .pattern || self == .blue || self == .red }
}

enum DesktopCameraSourceFit: String, CaseIterable, Identifiable, Hashable, Sendable {
    case contain
    case cover

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .contain: "camera.fit.contain"
        case .cover: "camera.fit.cover"
        }
    }
}

struct DesktopCameraSource: Hashable, Sendable {
    let kind: DesktopCameraSourceKind
    let path: String?
    let webcamID: String?
    let fit: DesktopCameraSourceFit
    /// Flipped horizontally, like a selfie camera (what the app receives).
    var mirror: Bool = false
    var qr: String? = nil
}

enum DesktopCameraRuntimeState: String, Hashable, Sendable {
    case off
    case pending
    case active
    case failed
}

enum DesktopCameraAppCaptureState: String, Hashable, Sendable {
    case waiting
    case streaming
    case closed
}

enum DesktopCameraDiagnosticFieldName: String, Hashable, Sendable {
    case requiredFlag
}

struct DesktopCameraDiagnosticField: Hashable, Sendable {
    let key: String
    let value: String
}

struct DesktopCameraDiagnostic: Hashable, Sendable {
    let code: String
    let message: String
    let fields: [DesktopCameraDiagnosticField]

    func value(for field: DesktopCameraDiagnosticFieldName) -> String? {
        fields.first { $0.key == field.rawValue }?.value
    }

    var requiredFlag: String? {
        value(for: .requiredFlag)
    }

    var additionalFields: [DesktopCameraDiagnosticField] {
        fields.filter { $0.key != DesktopCameraDiagnosticFieldName.requiredFlag.rawValue }
    }
}

struct DesktopCameraRuntime: Hashable, Sendable {
    let state: DesktopCameraRuntimeState
    var hasQRCode: Bool? = nil
    var captureState: DesktopCameraAppCaptureState? = nil
    let activeSource: DesktopCameraSource?
    let pendingSource: DesktopCameraSource?
    let applicationID: String?
    let processID: Int?
    let diagnostic: DesktopCameraDiagnostic?
}

enum DesktopCameraColdBootPolicy: Hashable, Sendable {
    case unsupported
    case userApprovalRequired

    var title: LocalizedStringResource {
        switch self {
        case .unsupported: "camera.capability.cold_boot_policy.unsupported"
        case .userApprovalRequired: "camera.capability.cold_boot_policy.user_approval_required"
        }
    }
}

enum DesktopCameraApplyTiming: Hashable, Sendable {
    case immediate
    case nextCameraOpen

    var title: LocalizedStringResource {
        switch self {
        case .immediate: "camera.capability.applies_on.immediate"
        case .nextCameraOpen: "camera.capability.applies_on.next_camera_open"
        }
    }
}

enum DesktopCameraPreviewOrigin: Hashable, Sendable {
    case deviceFrame
    case injectedSource

    var title: LocalizedStringResource {
        switch self {
        case .deviceFrame: "camera.preview.origin.device_frame"
        case .injectedSource: "camera.preview.origin.injected_source"
        }
    }
}

enum DesktopCameraGeometrySource: Hashable, Sendable {
    case trailCanonical
    case platformDictated

    var title: LocalizedStringResource {
        switch self {
        case .trailCanonical: "camera.geometry.source.trail_canonical"
        case .platformDictated: "camera.geometry.source.platform_dictated"
        }
    }
}

struct DesktopCameraFrameRect: Hashable, Sendable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    var isValid: Bool { x >= 0 && y >= 0 && width > 0 && height > 0 }
}

struct DesktopCameraFrameGeometry: Hashable, Sendable {
    let width: Int
    let height: Int
    let safeArea: DesktopCameraFrameRect?
    let source: DesktopCameraGeometrySource
}

struct DesktopCameraSurface: Identifiable, Hashable, Sendable {
    let id: String
    let supported: Bool
    let note: String?

    var statusTitle: LocalizedStringResource {
        supported ? "camera.surface.supported" : "camera.surface.unsupported"
    }

    var statusSystemImage: String {
        supported ? "trail.success" : "trail.error"
    }
}

struct DesktopCameraDescription: Hashable, Sendable {
    let deviceID: String
    let sessionID: String
    let generation: UInt64
    let supportedSources: [DesktopCameraSourceKind]
    let requiresColdBoot: Set<DesktopCameraSourceKind>
    /// The sources whose fit changes what the app sees (Android: image and video; the Emulator
    /// crops a webcam itself).
    var fitSources: Set<DesktopCameraSourceKind> = Set(DesktopCameraSourceKind.allCases)
    /// The sources whose mirror changes what the app sees (Android: none, the Emulator cannot flip).
    var mirrorSources: Set<DesktopCameraSourceKind> = Set(DesktopCameraSourceKind.allCases)
    let coldBootPolicy: DesktopCameraColdBootPolicy
    let coldBootHint: String?
    let appliesOn: DesktopCameraApplyTiming
    let surfaces: [DesktopCameraSurface]
    let previewOrigin: DesktopCameraPreviewOrigin?
    let frame: DesktopCameraFrameGeometry?
    let runtime: DesktopCameraRuntime
    let warnings: [DesktopCameraDiagnostic]
    let correlationID: String

    var fileSources: [DesktopCameraSourceKind] {
        supportedSources.filter(\.isFileSource)
    }

    var supportsWebcam: Bool { supportedSources.contains(.webcam) }
}

struct DesktopCameraColdBootRequest: Identifiable, Hashable, Sendable {
    let applicationID: String
    /// The source the restart brings up; nil when the restart finishes turning the camera off.
    let source: DesktopCameraSource?
    let hint: String?
    let correlationID: String

    var id: String { "\(applicationID):\(correlationID)" }
}

enum DesktopCameraMutationOperation: Hashable, Sendable {
    case setSource
    case clear
    case restartRuntime
    case releaseRuntime
}

enum DesktopCameraMutationDisposition: Hashable, Sendable {
    case committed
    case unchanged
    case rolledBack
    case rollbackFailed
}

struct DesktopCameraMutation: Hashable, Sendable {
    let deviceID: String
    let sessionID: String
    let generation: UInt64
    let operation: DesktopCameraMutationOperation
    let disposition: DesktopCameraMutationDisposition
    let runtime: DesktopCameraRuntime
    let failure: DesktopCameraDiagnostic?
    let rollbackFailure: DesktopCameraDiagnostic?
    let correlationID: String

    var committed: Bool {
        disposition == .committed || disposition == .unchanged
    }
}

enum DesktopCameraPreviewFormat: Hashable, Sendable {
    case png
    case jpeg
}

struct DesktopCameraPreview: Hashable, Sendable {
    let deviceID: String
    let sessionID: String
    let generation: UInt64
    let format: DesktopCameraPreviewFormat
    let data: Data
    let width: Int
    let height: Int
    let origin: DesktopCameraPreviewOrigin
    let safeArea: DesktopCameraFrameRect
    let correlationID: String
}

extension DesktopCameraPreview {
    /// Width over height of the whole frame the app receives (the sensor), not only the part a
    /// full-screen preview shows: the card shows what the camera hands the app.
    var aspectRatio: CGFloat {
        height > 0 && width > 0 ? CGFloat(width) / CGFloat(height) : 4.0 / 3.0
    }
}

struct DesktopCameraCode: Identifiable, Hashable, Sendable {
    let payload: String
    let symbology: String

    var id: String { "\(symbology):\(payload)" }
}

enum DesktopCameraCodesState: Hashable, Sendable {
    case notRequested
    case unavailable
    case known([DesktopCameraCode])
}

struct DesktopCameraHealth: Hashable, Sendable {
    let healthy: Bool
    let runtime: DesktopCameraRuntime
}

enum CameraPresentationState: Hashable, Sendable {
    case inactive
    case loading
    case ready
    case unavailable(PresentationError)
    case failed(PresentationError)
}

extension DesktopCameraDiagnostic {
    /// A short translated sentence for a `describe()` warning. The backend's own message stays
    /// available as the tooltip; an unknown code gets the generic coverage sentence.
    var warningTitle: LocalizedStringResource {
        switch code {
        case "android_camera_clear_cold_boot_conditional": "camera.warning.android_camera_clear_cold_boot_conditional"
        case "android_camera_clear_requires_cold_boot": "camera.warning.android_camera_clear_requires_cold_boot"
        case "android_camera_cold_boot_required": "camera.warning.android_camera_cold_boot_required"
        case "android_camera_confirmation_boot_mode_only": "camera.warning.android_camera_confirmation_boot_mode_only"
        case "android_camera_health_state_only": "camera.warning.android_camera_health_state_only"
        case "android_camera_operation_unavailable": "camera.warning.android_camera_operation_unavailable"
        case "android_camera_partially_available": "camera.warning.android_camera_partially_available"
        case "android_camera_preview_format_limited": "camera.warning.android_camera_preview_format_limited"
        case "android_camera_restart_reloads_scene": "camera.warning.android_camera_restart_reloads_scene"
        case "android_camera_set_cold_boot_conditional": "camera.warning.android_camera_set_cold_boot_conditional"
        case "android_camera_switch_requires_cold_boot": "camera.warning.android_camera_switch_requires_cold_boot"
        case "ios_camera_app_relaunch_required": "camera.warning.ios_camera_app_relaunch_required"
        case "ios_camera_hook_activation_failed": "camera.warning.ios_camera_hook_activation_failed"
        case "ios_camera_hook_clear_failed": "camera.warning.ios_camera_hook_clear_failed"
        case "ios_camera_hook_rollback_failed": "camera.warning.ios_camera_hook_rollback_failed"
        case "ios_camera_runtime_restart_failed": "camera.warning.ios_camera_runtime_restart_failed"
        case "ios_camera_runtime_restore_failed": "camera.warning.ios_camera_runtime_restore_failed"
        case "ios_camera_runtime_rollback_failed": "camera.warning.ios_camera_runtime_rollback_failed"
        case "ios_camera_runtime": "camera.warning.ios_camera_runtime"
        case "ios_camera_source_commit_failed": "camera.warning.ios_camera_source_commit_failed"
        case "ios_camera_source_prepare_failed": "camera.warning.ios_camera_source_prepare_failed"
        default: "camera.warning.unknown"
        }
    }
}

extension DesktopCameraFrameGeometry {
    /// The part of the frame the app shows, in frame pixels (the whole frame without a safe area).
    var visibleRect: CGRect {
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        guard let safeArea, safeArea.isValid else { return full }
        let area = CGRect(x: safeArea.x, y: safeArea.y, width: safeArea.width, height: safeArea.height)
            .intersection(full)
        return area.isEmpty ? full : area
    }

    /// The visible part normalized to the frame (0…1, top-left origin).
    var normalizedVisibleRect: CGRect {
        guard width > 0, height > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let rect = visibleRect
        return CGRect(
            x: rect.minX / CGFloat(width),
            y: rect.minY / CGFloat(height),
            width: rect.width / CGFloat(width),
            height: rect.height / CGFloat(height)
        )
    }

    /// Width over height of the whole frame the app receives (the sensor).
    var aspectRatio: CGFloat {
        height > 0 && width > 0 ? CGFloat(width) / CGFloat(height) : 4.0 / 3.0
    }

    /// Where Trail draws a `source`-sized picture in this frame, normalized to the frame (0…1,
    /// top-left origin), the way `CameraFrameComposer` composes it: scaled against the full sensor
    /// frame with the fit and centered on it. Cover may reach past 0…1; the frame clips it.
    func contentRegion(source: CGSize, fit: DesktopCameraSourceFit) -> CGRect {
        guard source.width > 0, source.height > 0, width > 0, height > 0 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let frameWidth = CGFloat(width)
        let frameHeight = CGFloat(height)
        let scaleX = frameWidth / source.width
        let scaleY = frameHeight / source.height
        let scale = fit == .cover ? max(scaleX, scaleY) : min(scaleX, scaleY)
        let drawWidth = source.width * scale
        let drawHeight = source.height * scale
        return CGRect(
            x: ((frameWidth - drawWidth) / 2) / frameWidth,
            y: ((frameHeight - drawHeight) / 2) / frameHeight,
            width: drawWidth / frameWidth,
            height: drawHeight / frameHeight
        )
    }
}

/// How the Android Emulator shapes a Mac camera into what the app sees. It has no fit: its webcam
/// source crops the camera to 16:9 (`webcam_source_mac.mm`, `shallowCropToAspectRatio` to the
/// 1280×720 the scene asks for), the scene renderer center-crops that into the camera frame
/// (`ImageScaler::AspectFitZoom`), and the app shows the frame's safe area.
enum EmulatorWebcamGeometry {
    static let sceneAspectRatio: CGFloat = 16.0 / 9.0

    /// The part of a `source`-sized camera picture that lands in the whole camera frame (the
    /// sensor the app receives), normalized to 0…1 with a top-left origin.
    static func frameRegion(source: CGSize, frame: DesktopCameraFrameGeometry) -> CGRect {
        guard source.width > 0, source.height > 0, frame.width > 0, frame.height > 0 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let scene = centerCrop(CGRect(origin: .zero, size: source), to: sceneAspectRatio)
        let shown = centerCrop(scene, to: frame.aspectRatio)
        return CGRect(
            x: shown.minX / source.width,
            y: shown.minY / source.height,
            width: shown.width / source.width,
            height: shown.height / source.height
        )
    }

    /// The largest centered part of `rect` with the given aspect ratio.
    static func centerCrop(_ rect: CGRect, to aspectRatio: CGFloat) -> CGRect {
        guard rect.height > 0, aspectRatio > 0 else { return rect }
        if rect.width / rect.height > aspectRatio {
            let width = rect.height * aspectRatio
            return CGRect(x: rect.midX - width / 2, y: rect.minY, width: width, height: rect.height)
        }
        let height = rect.width / aspectRatio
        return CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height)
    }
}
