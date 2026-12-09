import Foundation
import Synchronization
import TrailMedia
import TrailRuntime

/// What a device call does to the device, which decides what a timeout means.
public enum IOSDeviceCallKind: Sendable, Hashable {
    /// A read: a timeout only means no answer.
    case read
    /// Changes the device: a timeout leaves the outcome unknown.
    case change
    /// An install: a change whose device refusals are also mapped to the install diagnostics.
    case install
}

/// The one translation of a physical-device service failure into a `TrailError`.
///
/// Only a lost tunnel retires the Session: `.tunnelLost` (or a generation that is no longer alive) becomes
/// `device_not_ready` / `device_disconnected` with no marker, which `SessionSlot` treats as before. Every other
/// failure belongs to the one call: it carries `TrailError.generationIntact()` so the Session goes on. A timeout on a
/// change stays `action_outcome_unknown` and not retryable (the caller must not repeat an action blindly), but it does
/// not bring the Session down.
public enum IOSDeviceFailureContainment {
    /// `reason` of a service link that failed while the tunnel was alive.
    public static let serviceLinkLostReason = "service_link_lost"
    /// `reason` of a refusal or an unexpected failure the device reported.
    public static let deviceRefusedReason = "device_refused"
    /// `reason` of a call not sent because the device service did not answer recently (backoff window).
    public static let serviceBackoffReason = "device_service_backoff"

    /// - Parameters:
    ///   - generationAlive: `false` when the generation is known dead at translation time; it wins over the failure.
    ///   - context: how the device's own text is mapped to a diagnostic (`IOSDeviceFailureMapper`).
    ///   - unsupportedReason: what a missing service means for the caller.
    ///   - details: public details added to every error (device, capability, operation).
    ///   - slowLink: counts the timeouts that left the tunnel alive.
    public static func trailError(
        _ failure: IOSDeviceServiceFailure,
        kind: IOSDeviceCallKind,
        deviceID: DeviceID,
        generationAlive: Bool = true,
        context: IOSDeviceFailureContext = .other,
        unsupportedReason: PhysicalDeviceDiagnostic = .osVersionUnsupported,
        details extra: [TrailErrorDetail] = [],
        slowLink: IOSDeviceSlowLinkTracker? = nil
    ) -> TrailError {
        let details = [TrailErrorDetail(key: "deviceId", value: deviceID.rawValue)] + extra
        if case .tunnelLost = failure { return disconnected(details) }
        if !generationAlive { return disconnected(details) }

        if let diagnostic = IOSDeviceFailureMapper.diagnostic(for: failure, context: kind == .install ? .install : context) {
            var reason = details + [.init(key: "reason", value: diagnostic.code)]
            reason += diagnostic.fields.map { TrailErrorDetail(key: $0.key, value: $0.value) }
            return TrailError(code: .invalidArgument, message: diagnostic.message, details: reason).generationIntact()
        }
        let error: TrailError
        switch failure {
        case .tunnelLost:
            return disconnected(details)
        case .unavailable:
            error = TrailError(
                code: .capabilityUnavailable,
                message: "The physical device's service link failed; the device itself is still connected.",
                retryable: true,
                details: details + [.init(key: "reason", value: serviceLinkLostReason)]
            )
        case .timeout:
            slowLink?.recordTimeout()
            error = TrailError(
                code: kind == .read ? .timeout : .actionOutcomeUnknown,
                message: "The physical device did not answer in time.",
                retryable: kind == .read,
                details: details
            )
        case let .backingOff(message):
            // Nothing was sent: a change did not happen (not `action_outcome_unknown`), and the slow-link counter
            // is not fed (no device traffic, no new evidence).
            error = TrailError(
                code: .capabilityUnavailable,
                message: message,
                retryable: true,
                details: details + [.init(key: "reason", value: serviceBackoffReason)]
            )
        case let .unsupported(message):
            error = TrailError(
                code: .capabilityUnavailable,
                message: message,
                details: details + [.init(key: "reason", value: unsupportedReason.rawValue)]
            )
        case let .rejected(message):
            error = TrailError(code: .invalidArgument, message: message, details: details)
        case let .refused(message), let .other(message):
            error = TrailError(
                code: .capabilityUnavailable,
                message: message,
                details: details + [.init(key: "reason", value: deviceRefusedReason)]
            )
        }
        return error.generationIntact()
    }

    /// Any error of a device call as a `TrailError`: cancellation and a `TrailError` keep their meaning, a service
    /// failure is translated, the rest is told as an unexpected device failure.
    public static func map(
        _ error: any Error,
        kind: IOSDeviceCallKind,
        deviceID: DeviceID,
        generationAlive: Bool = true,
        context: IOSDeviceFailureContext = .other,
        unsupportedReason: PhysicalDeviceDiagnostic = .osVersionUnsupported,
        details: [TrailErrorDetail] = [],
        slowLink: IOSDeviceSlowLinkTracker? = nil
    ) -> any Error {
        switch error {
        case is CancellationError:
            return error
        case let error as TrailError:
            return error
        case let failure as IOSDeviceServiceFailure:
            return trailError(
                failure, kind: kind, deviceID: deviceID, generationAlive: generationAlive, context: context,
                unsupportedReason: unsupportedReason, details: details, slowLink: slowLink
            )
        default:
            return trailError(
                .other(String(describing: type(of: error))), kind: kind, deviceID: deviceID,
                generationAlive: generationAlive, context: context, unsupportedReason: unsupportedReason,
                details: details, slowLink: slowLink
            )
        }
    }

    // MARK: - Input (HID, orientation)

    /// A failed HID or orientation send as a `TrailError`. `delivered` counts the phases of this action already
    /// acknowledged: with any, the action is half done and its outcome unknown whatever the cause.
    ///
    /// - `.tunnelLost` (or a dead generation): `device_disconnected` with no marker, so the Session is retired; an
    ///   action with delivered phases keeps `action_outcome_unknown` (non-retryable) gaining the disconnected reason.
    /// - `.unavailable` (service link dropped, tunnel alive): `capabilityUnavailable` / `service_link_lost`, retryable,
    ///   `generationIntact`; with delivered phases `action_outcome_unknown` + `generationIntact`.
    /// - `.timeout`: `action_outcome_unknown`, non-retryable, `generationIntact`.
    /// - `.rejected`, `.other`: nothing delivered is an `internal` retryable refusal; with delivered phases the same
    ///   `action_outcome_unknown`. Both `generationIntact`.
    public static func inputError(
        _ failure: IOSDeviceInputFailure,
        delivered: Int,
        deviceID: DeviceID,
        generationAlive: Bool = true,
        context: [TrailErrorDetail] = [],
        slowLink: IOSDeviceSlowLinkTracker? = nil
    ) -> TrailError {
        let unknown = TrailError(
            code: .actionOutcomeUnknown,
            message: "The touch may have reached the device, but its acknowledgement was not received. Read the screen before repeating the action.",
            retryable: false,
            details: context
        )
        if case .tunnelLost = failure {
            return delivered > 0 ? unknown.disconnecting(deviceID: deviceID) : .deviceDisconnected(deviceID: deviceID)
        }
        if !generationAlive {
            return delivered > 0 ? unknown.disconnecting(deviceID: deviceID) : .deviceDisconnected(deviceID: deviceID)
        }
        switch failure {
        case .tunnelLost:
            return .deviceDisconnected(deviceID: deviceID)
        case .timeout:
            slowLink?.recordTimeout()
            return unknown.generationIntact()
        case .unavailable:
            if delivered > 0 { return unknown.generationIntact() }
            return TrailError(
                code: .capabilityUnavailable,
                message: "The physical device's input link failed; the device itself is still connected. Retry.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)] + context
                    + [.init(key: "reason", value: serviceLinkLostReason)]
            ).generationIntact()
        case .rejected, .other:
            if delivered > 0 { return unknown.generationIntact() }
            return TrailError(
                code: .internal,
                message: "The physical device refused the touch before it was sent.",
                retryable: true,
                details: context
            ).generationIntact()
        }
    }

    // MARK: - Media (screen stream, screenshot)

    /// What the media call was doing, which decides the reason of a failure that left the tunnel alive.
    public enum MediaCall: Sendable, Hashable {
        case status, open, screenshot
    }

    /// A failed media call as a `TrailError`. Only `.tunnelLost` (or a dead generation) is
    /// `device_not_ready` / `device_disconnected`, which retires the Session; everything else is a retryable
    /// `capabilityUnavailable` marked `generationIntact` with a stable reason:
    ///
    /// | call | failure | reason |
    /// |---|---|---|
    /// | any | `.tunnelLost` | `device_disconnected` (`deviceNotReady`, retires) |
    /// | status | `.unavailable` | `service_link_lost` |
    /// | status | other | `media_status_unavailable` |
    /// | open | `.unavailable` | `service_link_lost` |
    /// | open | `.refused` | `media_stream_refused` |
    /// | open | other | `media_stream_open_failed` |
    /// | screenshot | any | `screenshot_failed` |
    public static func mediaError(
        _ failure: IOSDeviceMediaFailure,
        call: MediaCall,
        deviceID: DeviceID,
        generationAlive: Bool = true,
        slowLink: IOSDeviceSlowLinkTracker? = nil
    ) -> TrailError {
        if case .tunnelLost = failure { return disconnected([.init(key: "deviceId", value: deviceID.rawValue)]) }
        if !generationAlive { return disconnected([.init(key: "deviceId", value: deviceID.rawValue)]) }
        if case .timeout = failure { slowLink?.recordTimeout() }
        let reason: String
        let message: String
        switch (call, failure) {
        case (_, .cameraPermissionRequired):
            return TrailError(
                code: .capabilityUnavailable,
                message: "Camera access is needed to mirror a device with iOS \(PhysicalDeviceMirroring.lastCoreMediaIOMajorVersion) or earlier via USB.",
                retryable: false,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "reason", value: "camera_permission_required"),
                ]
            ).generationIntact()
        case (_, .cameraPermissionDenied):
            return TrailError(
                code: .capabilityUnavailable,
                message: "Camera access is denied. Allow Camera access for Trail in System Settings to mirror this device (iOS \(PhysicalDeviceMirroring.lastCoreMediaIOMajorVersion) or earlier) via USB.",
                retryable: false,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "reason", value: "camera_permission_denied"),
                ]
            ).generationIntact()
        case (.screenshot, _):
            reason = "screenshot_failed"
            message = "The physical device screenshot failed. Retry."
        case (_, .unavailable):
            reason = serviceLinkLostReason
            message = "The physical device's media service link failed; the device itself is still connected. Retry."
        case (.status, _):
            reason = "media_status_unavailable"
            message = "The physical device's media server could not be read. Retry; if it keeps failing, reconnect the device."
        case (.open, .refused):
            reason = "media_stream_refused"
            message = "The physical device refused to start the screen stream."
        case (.open, _):
            reason = "media_stream_open_failed"
            message = "The screen stream of the physical device could not be started. Retry; if it keeps failing, reconnect the device."
        }
        return TrailError(
            code: .capabilityUnavailable,
            message: message,
            retryable: true,
            details: [.init(key: "deviceId", value: deviceID.rawValue), .init(key: "reason", value: reason)]
        ).generationIntact()
    }

    /// The tunnel is gone: no marker, so the Session is retired.
    private static func disconnected(_ details: [TrailErrorDetail]) -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: "The connection to the physical device was lost.",
            retryable: true,
            details: details + [.init(key: "reason", value: PhysicalDeviceDiagnostic.deviceDisconnected.rawValue)]
        )
    }
}

/// Counts the timeouts in a row that left the tunnel alive. At `threshold` the device reports the `slow_link`
/// diagnostic; any answer resets it. One per device generation, so a new Session starts clean.
public final class IOSDeviceSlowLinkTracker: Sendable {
    public static let defaultThreshold = 3
    /// `SafeDiagnostic.code` the device carries while its link is slow.
    public static let diagnosticCode = "slow_link"

    private let threshold: Int
    private let onChange: @Sendable () -> Void
    private let timeouts = Mutex(0)

    /// - Parameter onChange: called after `isSlow` flips, outside the lock; it must not block.
    public init(threshold: Int = defaultThreshold, onChange: @escaping @Sendable () -> Void = {}) {
        self.threshold = max(1, threshold)
        self.onChange = onChange
    }

    public var isSlow: Bool { timeouts.withLock { $0 >= threshold } }

    public func recordTimeout() {
        let flipped = timeouts.withLock { count -> Bool in
            count += 1
            return count == threshold
        }
        if flipped { onChange() }
    }

    public func recordSuccess() {
        let flipped = timeouts.withLock { count -> Bool in
            defer { count = 0 }
            return count >= threshold
        }
        if flipped { onChange() }
    }

    public static var diagnostic: SafeDiagnostic {
        SafeDiagnostic(
            code: diagnosticCode,
            message: "The connection to the device is slow: its calls keep timing out."
        )
    }
}
