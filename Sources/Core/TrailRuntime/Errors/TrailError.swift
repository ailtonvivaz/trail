public enum TrailErrorCode: String, Codable, Sendable, CaseIterable {
    case invalidArgument = "invalid_argument"
    case unauthenticated
    case forbidden
    case protocolMismatch = "protocol_mismatch"
    case daemonUnavailable = "daemon_unavailable"
    case hostTransportUnavailable = "host_transport_unavailable"
    case deviceNotFound = "device_not_found"
    case deviceAmbiguous = "device_ambiguous"
    case deviceNotReady = "device_not_ready"
    case deviceChanged = "device_changed"
    case deviceIdentityConflict = "device_identity_conflict"
    case capabilityUnavailable = "capability_unavailable"
    case applicationNotForeground = "application_not_foreground"
    case applicationContextChanged = "application_context_changed"
    case applicationNotRunning = "application_not_running"
    case applicationNotInstalled = "application_not_installed"
    /// The target application's process died during the action or wait, or is dead from a crash
    /// it had before it. Details carry the crash id and summary (`trail crash show <id>`).
    case applicationCrashed = "application_crashed"
    /// The target application is not responding while its process lives: Android declared an
    /// ANR during the action or wait. Details carry the ANR's crash id and summary.
    case applicationNotResponding = "application_not_responding"
    case targetNotFound = "target_not_found"
    case targetAmbiguous = "target_ambiguous"
    case targetNotActionable = "target_not_actionable"
    /// A scroll (J3) found nothing that scrolls: no `within` match, no scrollable ancestor of the
    /// target, no scrollable on screen. Trail never swipes blind.
    case scrollContainerNotFound = "scroll_container_not_found"
    case inputUnsupported = "input_unsupported"
    case actionOutcomeUnknown = "action_outcome_unknown"
    /// A `fill` ran, and reading the field back found neither the requested text nor a masked
    /// form of it. Details carry `expected` and `observed`. Not retryable: the fill already
    /// changed the field, so the caller reads the screen before acting again.
    case fillVerificationFailed = "fill_verification_failed"
    /// A system surface (permission dialog, SpringBoard alert, framework dialog) covers the
    /// application and the element target is not in it. Its elements are in the snapshot like any
    /// other; the agent acts on one of them. Detail `systemOwner` names who draws it (Android's
    /// dialog may add none). Trail never acts on it by itself.
    case systemOverlayPresent = "system_overlay_present"
    case runnerBuildFailed = "runner_build_failed"
    case runnerInstallFailed = "runner_install_failed"
    case runnerUnavailable = "runner_unavailable"
    case runnerIncompatible = "runner_incompatible"
    /// A Capture package written in a format newer than this Trail reads.
    case unsupportedCaptureFormat = "unsupported_capture_format"
    /// An action needs a guest feature this Simulator's profile has turned off. The action did
    /// not run: Trail never turns a service back on by itself.
    case simulatorFeatureDisabled = "simulator_feature_disabled"
    /// The action declared `expectScreenReader` and the device's reader is in the other state.
    /// Nothing ran; details carry `expected`, `actual` and `reader`. Trail never turns the reader
    /// on or off by itself (D9).
    case screenReaderStateMismatch = "screen_reader_state_mismatch"
    case claimConflict = "claim_conflict"
    /// Another agent (CLI or MCP client) currently holds exclusive control of this device.
    /// Details name the holder; control frees after inactivity or when released.
    case deviceControlConflict = "device_control_conflict"
    /// Another Trail on this Mac (another build, worktree or data folder) holds the device. Its
    /// details name the holder; the device is taken over only when the user asks.
    case deviceInUse = "device_in_use"
    /// The operation needs a device this daemon is using: a Session is open on it. The caller
    /// stops that use first (`trail devices forget` of a physical device, for example).
    case deviceInUseByThisTrail = "device_in_use_by_this_trail"
    /// A mutating or irreversible operation needs the person's confirmation before it runs (the
    /// daemon asks a human). Details carry `effect`, `scope` and `summary`. Nothing ran.
    case confirmationRequired = "confirmation_required"
    /// A setup needs licenses accepted before it runs. Detail `licenses` lists the ids,
    /// comma-separated. Nothing ran.
    case licenseRequired = "license_required"
    case sessionStale = "session_stale"
    case observationStale = "observation_stale"
    case cancelled
    case timeout
    case `internal`
}

public struct TrailErrorDetail: Codable, Sendable, Hashable {
    public let key: String
    public let value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

public struct TrailError: Error, Codable, Sendable, Hashable, CustomStringConvertible {
    public let code: TrailErrorCode
    public let message: String
    public let retryable: Bool
    public let details: [TrailErrorDetail]
    public let causes: [TrailErrorCode]

    public init(
        code: TrailErrorCode,
        message: String,
        retryable: Bool = false,
        details: [TrailErrorDetail] = [],
        causes: [TrailErrorCode] = []
    ) {
        self.code = code
        self.message = message
        self.retryable = retryable
        self.details = details
        self.causes = causes
    }

    public var description: String {
        "\(code.rawValue): \(message)"
    }
}
