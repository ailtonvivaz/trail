import CoreAudio
import Foundation
import TrailLogging
import TrailRuntime

/// The one place that says which `AudioHardwareCreateProcessTap` status means "macOS refused System Audio
/// Recording". Apple does not document it; `kAudioHardwareIllegalOperationError` ('nope') is the only status
/// treated as a refusal. Any other status is a failure of another kind, logged with its value and never latched as
/// denied. macOS usually does not refuse here at all: the tap works and delivers zeros
/// (`SystemAudioPermissionReader`).
public enum SystemAudioTapStatus {
    public static func isPermissionRefusal(_ status: OSStatus) -> Bool {
        status == OSStatus(kAudioHardwareIllegalOperationError)
    }
}

/// Makes macOS ask for System Audio Recording at the moment of the gesture, and reports the answer.
///
/// Creating a tap asks nothing: macOS decides when a device that reads the tap starts. So the probe starts a
/// private tap of no process at all (it captures nothing), waits for the answer and destroys it. The outcome is
/// what macOS has on record, never the success of the Core Audio calls: those succeed without the permission too.
public enum SystemAudioTapProbe {
    private static let logger = TrailLogger(.ios, "system-audio-intent")
    /// How long the person has to answer the prompt before the gesture reports `notDetermined`. A later answer is
    /// seen by the next recording.
    private static let answerTimeout: Duration = .seconds(30)

    public static func run() -> SystemAudioPermission {
        // Already answered: nothing to ask.
        if let onRecord = SystemAudioPermissionReader.read(), onRecord != .notDetermined { return onRecord }

        let description = CATapDescription(stereoMixdownOfProcesses: [])
        description.name = "Trail permission probe"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var tapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else {
            log(status, "create-tap")
            return SystemAudioTapStatus.isPermissionRefusal(status) ? .denied : .notDetermined
        }
        defer { log(AudioHardwareDestroyProcessTap(tapID), "destroy-tap") }

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Trail permission probe",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        guard log(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &deviceID), "create-aggregate") else {
            return .notDetermined
        }
        defer { log(AudioHardwareDestroyAggregateDevice(deviceID), "destroy-aggregate") }

        var procID: AudioDeviceIOProcID?
        let queue = DispatchQueue(label: "dev.trail.system-audio-probe")
        guard log(AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, queue) { _, _, _, _, _ in }, "create-ioproc"),
              let procID
        else { return .notDetermined }
        defer { log(AudioDeviceDestroyIOProcID(deviceID, procID), "destroy-ioproc") }

        guard log(AudioDeviceStart(deviceID, procID), "device-start") else { return .notDetermined }
        defer { log(AudioDeviceStop(deviceID, procID), "device-stop") }
        return waitForAnswer()
    }

    /// macOS tells nobody when the prompt is answered, so its record is read until it changes. Runs on the
    /// gesture's own thread (`SystemAudioRecordingIntent.grant`).
    private static func waitForAnswer() -> SystemAudioPermission {
        let deadline = ContinuousClock.now + answerTimeout
        while ContinuousClock.now < deadline {
            guard let onRecord = SystemAudioPermissionReader.read() else { return .notDetermined }
            if onRecord != .notDetermined { return onRecord }
            Thread.sleep(forTimeInterval: 0.1)
        }
        logger.debug("System Audio Recording prompt not answered in time, or not shown")
        return .notDetermined
    }

    @discardableResult
    private static func log(_ status: OSStatus, _ step: StaticString) -> Bool {
        guard status != noErr else { return true }
        logger.debug("System audio probe step failed", ["step": .public(step), "status": .public(Int(status))])
        return false
    }
}
