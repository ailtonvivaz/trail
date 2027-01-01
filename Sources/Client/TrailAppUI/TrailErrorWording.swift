import Foundation
import TrailClient
import TrailMedia

/// The words both apps use for an error the daemon (or the client) raised, so the Mac and the iPhone
/// say the same thing. The keys live in each app's catalog (as in `DeviceSurfaceWording`); nothing
/// here is shown as raw daemon text.
public enum TrailErrorWording {
    /// Where the error comes from, as the Desktop groups it (`PresentationError.Kind`).
    public enum Category: Sendable, Hashable {
        case daemon, device, capability, application, timeout, cancelled, invalidRequest, unexpected
    }

    public struct Entry: Sendable {
        public let category: Category
        public let text: LocalizedStringResource
    }

    /// `reason` of a newer Trail (another install) that owns the daemon.
    public static let newerDaemonRunningReason = "newer_daemon_running"

    /// What the person reads for any error: the reason's text when the daemon named one, else the
    /// code's, else the generic ones for a cancelled or unknown error.
    public static func message(for error: any Error) -> LocalizedStringResource {
        if error is CancellationError { return "error.cancelled" }
        guard let clientError = error as? TrailClientError else { return "error.unexpected" }
        let reason = clientError.details.first { $0.key == "reason" }?.value
        return reason.flatMap(reasonKey) ?? entry(for: clientError.code).text
    }

    /// The group and the generic text of a daemon error code.
    public static func entry(for code: TrailClientErrorCode) -> Entry {
        switch code {
        case .daemonUnavailable, .hostTransportUnavailable, .unauthenticated,
             .forbidden, .protocolMismatch:
            return Entry(category: .daemon, text: "error.daemon_unavailable")
        case .deviceNotFound, .deviceAmbiguous, .deviceNotReady, .deviceChanged,
             .deviceIdentityConflict, .sessionStale, .runnerBuildFailed,
             .runnerInstallFailed, .runnerUnavailable, .runnerIncompatible:
            return Entry(category: .device, text: "error.device_unavailable")
        case .capabilityUnavailable, .inputUnsupported:
            return Entry(category: .capability, text: "error.capability_unavailable")
        case .unsupportedCaptureFormat:
            return Entry(category: .capability, text: "error.unsupported_capture_format")
        case .applicationNotForeground, .applicationContextChanged,
             .applicationNotRunning, .applicationNotInstalled:
            return Entry(category: .application, text: "error.application_unavailable")
        case .systemOverlayPresent:
            return Entry(category: .application, text: "error.system_overlay_present")
        case .applicationCrashed:
            return Entry(category: .application, text: "error.application_crashed")
        case .applicationNotResponding:
            return Entry(category: .application, text: "error.application_not_responding")
        case .timeout:
            return Entry(category: .timeout, text: "error.timeout")
        case .actionOutcomeUnknown:
            return Entry(category: .timeout, text: "error.action_outcome_unknown")
        case .cancelled:
            return Entry(category: .cancelled, text: "error.cancelled")
        case .invalidArgument, .targetNotFound, .targetAmbiguous, .targetNotActionable,
             .scrollContainerNotFound:
            return Entry(category: .invalidRequest, text: "error.invalid_request")
        case .claimConflict, .observationStale, .internal:
            return Entry(category: .unexpected, text: "error.unexpected")
        case .deviceControlConflict:
            return Entry(category: .device, text: "error.device_control_conflict")
        case .deviceInUse:
            return Entry(category: .device, text: "error.device_in_use")
        case .deviceInUseByThisTrail:
            return Entry(category: .device, text: "error.device_in_use_by_this_trail")
        case .simulatorFeatureDisabled:
            return Entry(category: .capability, text: "error.simulator_feature_disabled")
        case .screenReaderStateMismatch:
            return Entry(category: .invalidRequest, text: "error.screen_reader_state_mismatch")
        // The Desktop answers it with its own dialog; it shows here only when nothing could retry.
        case .confirmationRequired:
            return Entry(category: .invalidRequest, text: "error.confirmation_required")
        case .licenseRequired:
            return Entry(category: .invalidRequest, text: "error.license_required")
        }
    }

    /// The Android Runner still fails after Trail installed it again: what happened and what to do.
    /// Also the detail of a device use that failed for that reason (`DeviceUsage.failureReason`).
    public static func runnerReasonKey(_ reason: String) -> LocalizedStringResource? {
        reason.hasPrefix("runner_") ? reasonKey(reason) : nil
    }

    /// A daemon `reason` detail that says more than its code: what is wrong with an app
    /// artifact the provider refused, or a device whose lock screen holds the tool back.
    public static func reasonKey(_ reason: String) -> LocalizedStringResource? {
        switch reason {
        case "ios_app_not_debuggable": "error.ios_app_not_debuggable"
        case "ios_app_not_running": "error.ios_app_not_running"
        case "ios_http_unavailable": "error.ios_http_unavailable"
        case "ios_http_cleanup_pending": "error.ios_http_cleanup_pending"
        case "ios_http_disconnected": "error.ios_http_disconnected"
        case "javascript_unavailable": "error.javascript_unavailable"
        case "full_page_overlap": "error.full_page_overlap"
        case newerDaemonRunningReason: "error.newer_daemon_running"
        case "android_app_not_debuggable": "error.android_app_not_debuggable"
        case "android_debug_process_unavailable": "error.android_debug_process_unavailable"
        case "android_debugger_unavailable": "error.android_debugger_unavailable"
        case "daemon_busy": "error.daemon_busy"
        case "daemon_replacement_deferred": "error.daemon_replacement_deferred"
        case "daemon_replacement_timed_out": "error.daemon_replacement_timed_out"
        case "app_data_container_missing": "error.app_data_container_missing"
        case "push_requires_simulator": "error.push.simulator"
        case "notifications_not_authorized": "error.push.permission"
        case "push_invalid_apns": "error.push.apns"
        case "push_wrong_application": "error.push.target"
        case "push_too_large": "error.push.size"
        case "push_background_rejected": "error.push.background"
        case "push_rejected": "error.push.rejected"
        case "push_requires_debug": "error.push.debug"
        case "push_requires_firebase": "error.push.firebase"
        case "push_run_as": "error.push.run_as"
        case "push_invalid_firebase": "error.push.android_payload"
        case "push_firebase_limit": "error.push.android_limit"
        case "capture_export_timeout": "error.capture_export_timeout"
        case "device_locked": "error.device_locked_until_unlock"
        // A physical iPhone's accessibility service went silent; the Elements tool offers the restart.
        case "accessibility_service_unresponsive": "error.accessibility_service_unresponsive"
        case "device_unlocking": "error.device_unlocking"
        case "fingerprint_enrollment_stuck": "error.fingerprint_enrollment_stuck"
        case "unknown_screen_lock": "error.unknown_screen_lock"
        case "device_build": "application.install.error.device_build"
        case "unreadable_archive": "application.install.error.unreadable_archive"
        case "archive_without_application": "application.install.error.archive_without_app"
        case "unsupported_artifact": "application.install.error.unsupported_artifact"
        // A physical iPhone refusing a build before or during the install (`ProvisioningPrecheck`, `installd`).
        case "simulator_build": "application.install.error.simulator_build"
        case "store_build": "application.install.error.store_build"
        case "signature_invalid_for_udid": "application.install.error.signature_invalid_for_udid"
        case "profile_expired": "application.install.error.profile_expired"
        case "artifact_missing": "application.install.error.artifact_unavailable"
        case "emulator_control_token_unavailable": "error.emulator_not_started_by_trail"
        // Take Over that did not end with the device (`FileDeviceOwnershipRegistry.requestRelease`).
        case "holder_unresponsive": "error.device_holder_unresponsive"
        case "holder_still_releasing": "error.device_holder_still_releasing"
        // A physical iPhone: what the link or the device is missing.
        case "physical_unsupported": "error.physical_unsupported"
        case "requires_local_artifact": "error.requires_local_artifact"
        case "outside_app_under_test": "error.outside_app_under_test"
        case "url_scheme_unhandled": "error.url_scheme_unhandled"
        case "ddi_missing": "error.ddi_missing"
        case "slow_link": "error.slow_link"
        case "service_link_lost": "error.service_link_lost"
        // Regional on a physical iPhone: the time zone is read only.
        case "ios_device_time_zone_not_settable": "error.ios_time_zone_not_settable"
        case "ios_device_single_language": "error.ios_single_language"
        case "ios_device_language_unsupported": "error.ios_language_unsupported"
        case "ios_device_change_refused": "error.ios_change_refused"
        case "ios_device_region_unsupported_for_language": "error.ios_region_unsupported_for_language"
        case "ios_simulator_voiceover_touch_unsupported": "error.ios_simulator_voiceover_touch_unsupported"
        // The mirror's media path of a physical device: a transient failure, told as one.
        case "media_status_unavailable": "error.media_status_unavailable"
        case "media_stream_refused": "error.media_stream_refused"
        case "media_stream_open_failed": "error.media_stream_open_failed"
        case "media_stop_failed": "error.media_stop_failed"
        case "camera_permission_required": "error.camera_permission_required \(String(PhysicalDeviceMirroring.lastCoreMediaIOMajorVersion))"
        case "camera_permission_denied": "error.camera_permission_denied \(String(PhysicalDeviceMirroring.lastCoreMediaIOMajorVersion))"
        case "cmio_requires_usb": "error.cmio_requires_usb \(String(PhysicalDeviceMirroring.lastCoreMediaIOMajorVersion))"
        case "screenshot_failed": "error.screenshot_failed"
        case "screen_size_unavailable": "error.screen_size_unavailable"
        // A physical device's Session that is not ready, could not open, or was stopped from Trail.
        case "device_preparing": "error.device_preparing"
        case "session_open_failed": "error.session_open_failed"
        case "use_stopped": "error.use_stopped"
        // Input and app access on a physical iPhone.
        case "character_untypeable": "error.character_untypeable"
        case "focus_not_acquired": "error.focus_not_acquired"
        case "ui_orientation_unknown": "error.ui_orientation_unknown"
        case "application_changes_unavailable": "error.application_changes_unavailable"
        case "requires_dev_signed_app": "error.requires_dev_signed_app"
        case "ios_device_clipboard_text_promised": "error.ios_clipboard_text_promised"
        // The Android Runner still fails after Trail installed it again.
        case "runner_not_starting": "error.runner_not_starting"
        case "runner_still_incompatible": "error.runner_still_incompatible"
        case "runner_install_refused": "error.runner_install_refused"
        // Not mapped on purpose (internal, nothing for the person to do): `device_tools_unavailable`,
        // `session_required`, `use_failed` (the Desktop reads the use state instead), `media_session_busy`
        // and `profile_expiring` (the daemon never raises them as an error reason).
        default: nil
        }
    }
}
