import Foundation
import TrailRuntime

/// What the caller was doing when the device refused (T1-d). The same device text means different things.
public enum IOSDeviceFailureContext: Sendable, Hashable {
    case install
    /// Reading app data, attaching, or anything that needs the app to be debuggable.
    case appAccess
    case other
}

/// Maps a physical-device failure to an actionable diagnostic. Returns nil when the failure is not one of the
/// known causes (the caller keeps its generic error). Matching is on the library's error text and the stable
/// codes of Apple's frameworks, never on screen content.
public enum IOSDeviceFailureMapper {
    public static func diagnostic(
        for failure: IOSDeviceServiceFailure,
        context: IOSDeviceFailureContext
    ) -> SafeDiagnostic? {
        guard case .refused = failure else {
            // Only a device answer carries these causes; unavailable/timeout stay with their own handling.
            if case .other = failure { return map(failure.message, context: context) }
            return nil
        }
        return map(failure.message, context: context)
    }

    static func map(_ message: String, context: IOSDeviceFailureContext) -> SafeDiagnostic? {
        let text = message.lowercased()

        if matchesExpired(text) {
            return PhysicalDeviceDiagnostic.profileExpired.diagnostic()
        }
        if context == .install, matchesInstalldRefusal(text) {
            return PhysicalDeviceDiagnostic.signatureInvalidForUDID.diagnostic()
        }
        if context == .appAccess, matchesActionError3(text) {
            return PhysicalDeviceDiagnostic.requiresDevSignedApp.diagnostic()
        }
        return nil
    }

    /// `CoreDevice.ActionError` code 3 ("operation not permitted" for an app that is not `get-task-allow`).
    private static func matchesActionError3(_ text: String) -> Bool {
        guard text.contains("actionerror") else { return false }
        let patterns = ["actionerror 3", "actionerror code 3", "actionerror(3", "actionerror error 3", "actionerror, code=3", "code=3", "code: 3", "code 3"]
        return patterns.contains { text.contains($0) }
    }

    /// `installd` (MobileInstallation) refusals about the signature, the profile or the device not being listed.
    private static func matchesInstalldRefusal(_ text: String) -> Bool {
        let markers = [
            "applicationverificationfailed",
            "0xe8008015", // a valid provisioning profile for this executable was not found
            "0xe8008012", // the code signature could not be verified
            "0xe800801c", // no code signature found
            "valid provisioning profile for this executable was not found",
            "does not include the device",
            "profile doesn't include the currently connected device",
            "no code signature found",
            "installd",
            "miinstallererrordomain",
        ]
        return markers.contains { text.contains($0) }
    }

    private static func matchesExpired(_ text: String) -> Bool {
        let markers = ["profile has expired", "provisioning profile has expired", "profile is expired", "profileexpired"]
        return markers.contains { text.contains($0) }
    }
}
