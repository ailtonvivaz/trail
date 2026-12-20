import Synchronization
import TrailVideoTiming

/// Finds a video's still stretches while it is recorded: the recorder reports each picture that
/// differs from the one before, the sound writer each block of sound, and at the stop
/// `StillStretches` decides from those alone. Nothing is kept per frame; memory is bounded by the
/// video's length (`VideoActivity`).
///
/// A picture the recorder could not compare (a frame replaced while the encoder was busy, a copy
/// or decode that failed) is reported as a change, and sound that could not be measured as sound:
/// an edit never removes what the recorder did not see or hear.
///
/// Safe from any queue. Times are nanoseconds on the video's clock.
public final class ScreenVideoStillness: Sendable {
    private struct State {
        var picture = VideoActivity()
        var sound = SoundActivityMeter()
    }

    private let state = Mutex(State())

    public init() {}

    /// The picture at `nanoseconds` differs from the one before it (or nobody could tell).
    public func pictureChanged(at nanoseconds: UInt64) {
        state.withLock { $0.picture.mark(at: nanoseconds) }
    }

    /// Interleaved samples, full scale ±1, whose first frame is at `startNanoseconds`.
    public func measureSound(
        _ samples: UnsafeBufferPointer<Float>, channels: Int, sampleRate: Int, startNanoseconds: UInt64
    ) {
        state.withLock {
            $0.sound.measure(samples, channels: channels, sampleRate: sampleRate, startNanoseconds: startNanoseconds)
        }
    }

    /// Interleaved 16-bit samples whose first frame is at `startNanoseconds`.
    public func measureSound(
        _ samples: UnsafeBufferPointer<Int16>, channels: Int, sampleRate: Int, startNanoseconds: UInt64
    ) {
        state.withLock {
            $0.sound.measure(samples, channels: channels, sampleRate: sampleRate, startNanoseconds: startNanoseconds)
        }
    }

    /// Sound that was recorded but could not be measured.
    public func soundUnknown(_ range: Range<UInt64>) {
        state.withLock { $0.sound.markUnknown(range) }
    }

    /// The still stretches of the stopped video. `sound` is what the writer reported: time it lost
    /// counts as sound, and a loss list it had to cut short leaves no stretch to trust.
    public func stretches(durationNanoseconds duration: UInt64, sound: ScreenVideoSound) -> [ScreenVideoStretch] {
        state.withLock { state in
            var meter = state.sound
            if case .recorded(let track) = sound {
                if track.gapsTruncated == true { return [] }
                for gap in track.gaps ?? [] {
                    meter.markUnknown(gap.startNanoseconds ..< gap.startNanoseconds.saturatingAdd(gap.durationNanoseconds))
                }
            }
            return StillStretches.find(duration: duration, picture: state.picture, sound: meter.finish())
                .map(ScreenVideoStretch.init)
        }
    }
}
