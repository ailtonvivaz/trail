import CoreAudio
import Foundation
import TrailLogging
import TrailRuntime

/// The one place that says which `AudioHardwareCreateProcessTap` status means "macOS refused System Audio
/// Recording". Apple does not document it; the status seen when the permission is denied is
/// `kAudioHardwareIllegalOperationError` ('nope'), which is the only status treated as a refusal. UNVERIFIED on
/// every macOS: any other status is a failure of another kind, logged with its value and never latched as denied.
/// If a probe on a machine with the permission off shows another status, change it here.
public enum SystemAudioTapStatus {
    public static func isPermissionRefusal(_ status: OSStatus) -> Bool {
        status == OSStatus(kAudioHardwareIllegalOperationError)
    }
}

/// Creates and destroys an empty, private process tap: what makes macOS show its System Audio Recording prompt
/// at the moment of the gesture. A creation refused with the permission status (`SystemAudioTapStatus`) is
/// `denied`; any other failure is `notDetermined` (logged), so a broken tap never reads as a permission refusal.
public enum SystemAudioTapProbe {
    private static let logger = TrailLogger(.ios, "system-audio-intent")

    public static func run() -> SystemAudioPermission {
        let description = CATapDescription(stereoMixdownOfProcesses: [])
        description.name = "Trail permission probe"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var tapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else {
            logger.debug("System audio tap probe refused", ["status": .public(Int(status))])
            return SystemAudioTapStatus.isPermissionRefusal(status) ? .denied : .notDetermined
        }
        let destroyed = AudioHardwareDestroyProcessTap(tapID)
        if destroyed != noErr {
            logger.debug("System audio tap probe could not be destroyed", ["status": .public(Int(destroyed))])
        }
        return .granted
    }
}
