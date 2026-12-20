/// Tells sound from silence for `StillStretches`: the peak of each `window` on the video's clock,
/// audible from `threshold` (about −50 dBFS), and each audible window widened by `slack` on both
/// sides so the first and last syllables of a voice are never at the edge of an edit.
///
/// The same meter reads sound as it is recorded and sound decoded from a file. Feed it in any
/// block size; windows are aligned on the video's clock, not on the blocks.
public struct SoundActivityMeter: Sendable {
    public static let window: UInt64 = 20_000_000
    /// About −50 dBFS: quieter than speech or an interface sound, louder than dither and hiss.
    public static let threshold: Float = 0.0032
    public static let slack: UInt64 = 100_000_000

    public private(set) var activity = VideoActivity()
    private var current: UInt64?
    private var peak: Float = 0

    public init() {}

    /// Interleaved samples, full scale ±1, whose first frame is at `startNanoseconds`.
    public mutating func measure(
        _ samples: UnsafeBufferPointer<Float>, channels: Int, sampleRate: Int, startNanoseconds: UInt64
    ) {
        guard channels > 0, sampleRate > 0 else { return }
        let frames = samples.count / channels
        for frame in 0 ..< frames {
            var level: Float = 0
            for channel in 0 ..< channels {
                let sample = samples[frame * channels + channel]
                // A sample that is not a number cannot prove silence.
                level = max(level, sample.isFinite ? sample.magnitude : .infinity)
            }
            observe(level, at: startNanoseconds.saturatingAdd(UInt64(frame) * 1_000_000_000 / UInt64(sampleRate)))
        }
    }

    /// Interleaved 16-bit samples whose first frame is at `startNanoseconds`.
    public mutating func measure(
        _ samples: UnsafeBufferPointer<Int16>, channels: Int, sampleRate: Int, startNanoseconds: UInt64
    ) {
        guard channels > 0, sampleRate > 0 else { return }
        let frames = samples.count / channels
        for frame in 0 ..< frames {
            var level: Float = 0
            for channel in 0 ..< channels {
                level = max(level, Float(samples[frame * channels + channel].magnitude) / 32_768)
            }
            observe(level, at: startNanoseconds.saturatingAdd(UInt64(frame) * 1_000_000_000 / UInt64(sampleRate)))
        }
    }

    /// Time whose sound is unknown (the source could not deliver it) counts as sound: an edit
    /// never removes what nobody heard.
    public mutating func markUnknown(_ range: Range<UInt64>) {
        activity.mark(Self.widened(range))
    }

    /// Closes the last window. Call once all sound was measured.
    public mutating func finish() -> VideoActivity {
        close()
        return activity
    }

    private mutating func observe(_ level: Float, at time: UInt64) {
        let window = time / Self.window
        if window != current {
            close()
            current = window
        }
        peak = max(peak, level)
    }

    private mutating func close() {
        defer {
            current = nil
            peak = 0
        }
        guard let current, peak >= Self.threshold else { return }
        let start = current * Self.window
        activity.mark(Self.widened(start ..< start.saturatingAdd(Self.window)))
    }

    private static func widened(_ range: Range<UInt64>) -> Range<UInt64> {
        (range.lowerBound - min(range.lowerBound, slack)) ..< range.upperBound.saturatingAdd(slack)
    }
}
