import Foundation
import TrailLogging
import TrailRuntime

/// VoiceOver of a physical iPhone as the Runtime's cheap reader (`ScreenReaderStateConnection`): answered from the
/// connection's `IOSDeviceVoiceOverObservation` (one read on first use, then only when the device pushes a toggle),
/// never a device read per input.
extension IOSDeviceSessionConnection: ScreenReaderStateConnection {
    public func screenReaderState() async throws -> ScreenReaderState? {
        guard let enabled = await IOSDeviceVoiceOverObservation.attached(to: self).current() else {
            // The observation already logged why (the read failed): unknown, not "no screen reader".
            Self.logger.debug("VoiceOver state unknown; answering no state", ["device": .id(udid)])
            return nil
        }
        // A touch from the host does not reach VoiceOver on iOS 26: say so while it is on, so input carries the notice.
        return ScreenReaderState(
            enabled: enabled,
            reader: .voiceOver,
            touchReachesReader: enabled && !voiceOverReadsHostTouch ? false : nil
        )
    }
}
