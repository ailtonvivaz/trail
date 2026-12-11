#if !canImport(AVFoundation) && !os(Linux)
import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

/// A host without an audio writer (neither AVFoundation nor Linux's libavcodec). A recording asked for sound gets this
/// sink, which writes nothing and reports the sound as unavailable; sources are not started
/// (`recordsSound`), so no second capture runs for nothing.
package final class ScreenAudioWriter: Sendable {
    package static let fileName = "audio.m4a"
    package static let recordsSound = false

    private let reason = Mutex<ScreenVideoSoundUnavailableReason>(.captureFailed)

    package init(
        directory _: URL,
        timeline _: ScreenVideoTimeline,
        clock _: any RuntimeClock = ContinuousRuntimeClock(),
        hostNow _: @escaping @Sendable () -> UInt64 = ScreenAudioHostTime.now
    ) {
        MediaLog.recording.debug("Screen audio asked for on a host without an audio writer; the video has no sound")
    }

    package func appendPCM(_: ScreenAudioPCMBlock) {}

    package func appendEncoded(_: ScreenAudioEncodedUnit) {}

    package func abandon(reason: ScreenVideoSoundUnavailableReason) {
        self.reason.withLock { $0 = reason }
    }

    package func markInterrupted() {}

    package func finish(endingAtOffset _: UInt64) async -> ScreenVideoSound {
        .unavailable(reason.withLock { $0 })
    }
}
#endif
