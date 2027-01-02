import Foundation
import TrailAppUI
import TrailClient
import TrailInstallation
import TrailMedia

/// A newer Trail (another install) owns the daemon, so this Trail stops and says what runs where
/// (`newer_daemon_running` from `DaemonLifecycle`).
struct NewerTrailInfo: Hashable, Sendable {
    let daemonVersion: String
    /// The newer Trail's `traild`; empty when its registry did not say.
    let daemonExecutable: String
    let clientVersion: String
    /// `TrailInstallationChannel` of this Trail: `homebrew`, `app` or `standalone`.
    let clientChannel: TrailInstallationChannel?
    /// How to update this Trail, as the client words it (`brew upgrade …` or the releases page).
    let remedy: String

    static let reason = TrailErrorWording.newerDaemonRunningReason

    init?(_ error: TrailClientError) {
        func detail(_ key: String) -> String? { error.details.first { $0.key == key }?.value }
        guard detail("reason") == Self.reason else { return nil }
        daemonVersion = detail("daemonVersion") ?? ""
        daemonExecutable = detail("daemonExecutable") ?? ""
        clientVersion = detail("clientVersion") ?? ""
        clientChannel = detail("clientChannel").flatMap(TrailInstallationChannel.init(rawValue:))
        remedy = detail("remedy") ?? ""
    }

    var isHomebrew: Bool { clientChannel == .homebrew }

    /// "Trail 0.3.0 · /Applications/Trail.app": the newer Trail's `.app` when its `traild` is inside
    /// one, else the executable; the home folder shortened.
    var runningLine: String {
        var line = "Trail \(daemonVersion)"
        if let location {
            line += " · \(location)"
        }
        return line
    }

    private var location: String? {
        guard !daemonExecutable.isEmpty else { return nil }
        var path = daemonExecutable
        if let range = path.range(of: ".app/") {
            path = String(path[..<range.lowerBound]) + ".app"
        }
        return (path as NSString).abbreviatingWithTildeInPath
    }
}

struct PresentationError: Error, Identifiable, Hashable, Sendable {
    enum Kind: String, Hashable, Sendable {
        case daemon
        case device
        case capability
        case application
        case timeout
        case cancelled
        case invalidRequest
        case unexpected
    }

    let id: UUID
    let kind: Kind
    let localizationKey: LocalizedStringResource
    let technicalCode: String
    let retryable: Bool
    let correlationID: String?
    /// The other Trail on this Mac that drives the device, for `device_in_use`.
    let deviceHolder: TrailDeviceHolder?
    /// The daemon's `reason` detail, when it names what to do next.
    let reason: String?
    /// What the person can read and copy under "Details": the daemon's report, or only the code of
    /// an error the Desktop raised itself.
    let report: TrailErrorReport
    /// Set when a newer Trail owns the daemon: the gate and the menu bar show it, no alert.
    let newerTrail: NewerTrailInfo?

    init(
        id: UUID = UUID(),
        kind: Kind,
        localizationKey: LocalizedStringResource,
        technicalCode: String,
        retryable: Bool,
        correlationID: String? = nil,
        deviceHolder: TrailDeviceHolder? = nil,
        reason: String? = nil,
        report: TrailErrorReport? = nil,
        newerTrail: NewerTrailInfo? = nil
    ) {
        self.newerTrail = newerTrail
        self.deviceHolder = deviceHolder
        self.reason = reason
        self.report = report ?? TrailErrorReport(lines: [.init(key: "code", value: technicalCode)])
        self.id = id
        self.kind = kind
        self.localizationKey = localizationKey
        self.technicalCode = technicalCode
        self.retryable = retryable
        self.correlationID = correlationID
    }

    static func == (lhs: PresentationError, rhs: PresentationError) -> Bool {
        lhs.id == rhs.id
            && lhs.kind == rhs.kind
            && lhs.localizationKey.key == rhs.localizationKey.key
            && lhs.technicalCode == rhs.technicalCode
            && lhs.retryable == rhs.retryable
            && lhs.correlationID == rhs.correlationID
    }

    /// An Emulator opened outside Trail: the mirror needs Trail to boot it again.
    var needsTrailBoot: Bool { reason == "emulator_control_token_unavailable" }

    /// Another app took a physical iPhone's screen; opening the mirror again takes it back.
    var mediaSessionTaken: Bool { reason == "media_session_taken" }

    /// CoreMediaIO mirroring on iOS 26 needs macOS Camera permission before starting.
    var cameraPermissionRequired: Bool { reason == "camera_permission_required" }

    /// macOS Camera permission was denied or restricted for Trail.
    var cameraPermissionDenied: Bool { reason == "camera_permission_denied" }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(kind)
        hasher.combine(localizationKey.key)
        hasher.combine(technicalCode)
        hasher.combine(retryable)
        hasher.combine(correlationID)
    }

    /// A refused engine version is told with the version found and the ones accepted.
    private static func refusedEngineVersion(_ details: [TrailErrorDetail]) -> LocalizedStringResource? {
        func detail(_ key: String) -> String? { details.first { $0.key == key }?.value }
        guard detail("reason") == "android_engine_version", let found = detail("found"),
              let minimum = detail("minimum"), let before = detail("before") else { return nil }
        return "error.instance_engine_version_android \(found) \(minimum) \(before)"
    }

    private static func instanceReason(_ reason: String) -> LocalizedStringResource? {
        switch reason {
        case "engine_busy": "error.instance_busy"
        case "ios_instance_engine_unavailable", "control_handshake", "engine_protocol": "error.instance_engine_ios"
        case "android_instance_engine_unavailable", "android_engine_version", "android_engine_digest",
             "android_control_version", "android_auth_denied", "android_auth_required": "error.instance_engine_android"
        case "instance_launch_timeout": "error.instance_launch_timeout"
        case "signing_timeout": "error.instance_signing_timeout"
        case "signing_failed": "error.instance_signing_failed"
        case "instance_build": "error.instance_build_ios"
        case "invalid_android_build": "error.instance_build_android"
        case "instance_cleanup_required": "error.instance_cleanup"
        case "instance_offline_only": "error.instance_offline_only"
        case "instance_reserved_port": "error.instance_reserved_port"
        case "instance_action_unconfirmed": "error.instance_input"
        case "instance_disconnected", "instance_authority", "instance_ended": "error.instance_ended"
        case "android_revision_changed", "instance_target_changed": "error.instance_changed"
        case "instance_no_focus": "error.instance_no_focus"
        case "instance_camera_image": "error.instance_camera_image"
        case "instance_shake_focus": "error.instance_shake_focus"
        case "instance_lifecycle", "instance_command", "instance_input_unsupported",
             "instance_launch", "instance_reset", "instance_terminate", "instance_install",
             "instance_activate", "instance_uninstall", "instance_clear_data", "instance_url",
             "instance_details", "instance_export", "instance_type", "instance_multiple_contacts",
             "instance_video", "instance_video_sound", "android_stream_codec", "instance_pointer", "instance_host_unsupported": "error.instance_unavailable"
        default: nil
        }
    }

    static func map(_ error: any Error) -> PresentationError {
        if error is CancellationError {
            return PresentationError(
                kind: .cancelled,
                localizationKey: "error.cancelled",
                technicalCode: "cancelled",
                retryable: true
            )
        }
        guard let clientError = error as? TrailClientError else {
            return PresentationError(
                kind: .unexpected,
                localizationKey: "error.unexpected",
                technicalCode: String(reflecting: type(of: error)),
                retryable: true
            )
        }

        let entry = TrailErrorWording.entry(for: clientError.code)
        let kind: Kind = switch entry.category {
        case .daemon: .daemon
        case .device: .device
        case .capability: .capability
        case .application: .application
        case .timeout: .timeout
        case .cancelled: .cancelled
        case .invalidRequest: .invalidRequest
        case .unexpected: .unexpected
        }
        let reason = clientError.details.first { $0.key == "reason" }?.value
        return PresentationError(
            kind: kind,
            localizationKey: refusedEngineVersion(clientError.details)
                ?? reason.flatMap(instanceReason) ?? reason.flatMap(TrailErrorWording.reasonKey) ?? entry.text,
            technicalCode: clientError.code.rawValue,
            retryable: clientError.retryable,
            correlationID: clientError.correlationID,
            deviceHolder: TrailDeviceHolder(inUse: clientError),
            reason: reason,
            report: TrailErrorReport(clientError),
            newerTrail: NewerTrailInfo(clientError)
        )
    }
}

enum CapabilityAvailability: Hashable, Sendable {
    case unknown
    case available
    case unavailable(PresentationError)
}
