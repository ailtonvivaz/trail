import Foundation

/// The host's uptime clock in nanoseconds (`mach_absolute_time` converted, not counting sleep), the clock
/// device audio sources stamp their blocks with. `CLOCK_UPTIME_RAW` is `mach_absolute_time` already in
/// nanoseconds, so a source that holds Mach ticks (a CoreMedia host time, an `AudioTimeStamp`) converts with
/// `nanoseconds(machTicks:)`.
package enum ScreenAudioHostTime {
    package static func now() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    package static func nanoseconds(machTicks: UInt64) -> UInt64 {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom != 0 else { return machTicks }
        let (product, overflow) = machTicks.multipliedReportingOverflow(by: UInt64(info.numer))
        if overflow {
            // Past ~584 years of ticks at 1:1; keep the precision loss rather than trap.
            return UInt64(Double(machTicks) * Double(info.numer) / Double(info.denom))
        }
        return product / UInt64(info.denom)
    }
}

/// Stamps the blocks of a device that timestamps its sound on its own clock (microseconds, unrelated to the
/// host's) with host-uptime time. The first block is anchored once (its arrival minus its own duration, the time
/// of its first sample); every later block is `anchor + (deviceStamp - firstDeviceStamp)`. That keeps the track
/// continuous and immune to transport jitter (a burst of blocks read late is not mistaken for a gap or an
/// overlap), and the writer's silence fill takes care of real gaps. Stamps never run backwards.
package struct ScreenAudioDeviceClockAnchor: Sendable {
    private var anchor: (host: UInt64, device: UInt64)?
    private var lastHost: UInt64 = 0

    package init() {}

    package mutating func hostNanoseconds(
        deviceMicroseconds: UInt64,
        arrivedHostNanoseconds: UInt64,
        blockNanoseconds: UInt64
    ) -> UInt64 {
        let origin: (host: UInt64, device: UInt64)
        if let anchor {
            origin = anchor
        } else {
            // Arrival is the end of the first block's samples: its first sample is one duration earlier.
            origin = (
                host: arrivedHostNanoseconds &- min(arrivedHostNanoseconds, blockNanoseconds),
                device: deviceMicroseconds
            )
            anchor = origin
        }
        var host = origin.host &+ (deviceMicroseconds >= origin.device ? (deviceMicroseconds - origin.device) &* 1_000 : 0)
        if host < lastHost { host = lastHost }
        lastHost = host
        return host
    }
}

/// Converts a host-uptime stamp to the recording's own clock.
///
/// The recording clock (`RuntimeClock`, a `ContinuousClock`) counts the Mac's sleep and the host uptime does
/// not, so the two differ by an offset that grows with every sleep. The offset is read once per block, with
/// both clocks sampled together (`nowHost` and `nowRecording`), which keeps a sleep between two blocks out of
/// the conversion.
package struct ScreenAudioClockMap: Sendable, Equatable {
    /// The recording's zero on the runtime clock (`ScreenVideoTimeline.startedAtMonotonicNanoseconds`).
    package let zeroNanoseconds: UInt64

    package init(zeroNanoseconds: UInt64) {
        self.zeroNanoseconds = zeroNanoseconds
    }

    /// Nanoseconds from the recording's start to the stamped instant; zero before the start.
    package func offset(
        hostNanoseconds: UInt64,
        nowHostNanoseconds: UInt64,
        nowRecordingNanoseconds: UInt64
    ) -> UInt64 {
        // Signed, wide arithmetic: the stamp is usually slightly in the past of `now`.
        let runtime = Int128(hostNanoseconds) + Int128(nowRecordingNanoseconds) - Int128(nowHostNanoseconds)
        let offset = runtime - Int128(zeroNanoseconds)
        guard offset > 0 else { return 0 }
        return UInt64(clamping: offset)
    }
}

/// Keeps a PCM track continuous on the recording's clock: tells how many frames of silence go before a block
/// that starts later than the samples written so far, and how many pad the end up to the video's.
///
/// A simulator tap does not call back while nothing plays, so silence is a gap in time, not a block of zeros.
package struct ScreenAudioGapPlanner: Sendable, Equatable {
    package let sampleRate: Int
    /// A block starting later than this past the expected next sample opens a gap; jitter below it is not one.
    /// Small on purpose: the sources stamp blocks sample-accurately (Core Audio host time, anchored device clocks),
    /// and every unfilled gap below the tolerance moves the rest of the track earlier for good (seen on the
    /// simulator: −70 ms after 8 s with 20 ms).
    package let toleranceNanoseconds: UInt64
    package private(set) var framesWritten: Int = 0

    package static let defaultToleranceNanoseconds: UInt64 = 2_000_000

    package init(sampleRate: Int, toleranceNanoseconds: UInt64 = defaultToleranceNanoseconds) {
        self.sampleRate = sampleRate
        self.toleranceNanoseconds = toleranceNanoseconds
    }

    /// Where the next sample would sit, in nanoseconds from the track's start.
    package var expectedNextNanoseconds: UInt64 {
        Self.nanoseconds(frames: framesWritten, sampleRate: sampleRate)
    }

    /// Silence frames to write before a block whose first sample is at `blockOffsetNanoseconds`.
    package func silenceFrames(beforeBlockAt blockOffsetNanoseconds: UInt64) -> Int {
        let expected = expectedNextNanoseconds
        guard blockOffsetNanoseconds > expected, blockOffsetNanoseconds - expected > toleranceNanoseconds else {
            return 0
        }
        return Self.frames(nanoseconds: blockOffsetNanoseconds - expected, sampleRate: sampleRate)
    }

    /// Silence frames that bring the track up to `endOffsetNanoseconds` (zero when it is already there).
    package func paddingFrames(upTo endOffsetNanoseconds: UInt64) -> Int {
        let expected = expectedNextNanoseconds
        guard endOffsetNanoseconds > expected else { return 0 }
        return Self.frames(nanoseconds: endOffsetNanoseconds - expected, sampleRate: sampleRate)
    }

    package mutating func didWrite(frames: Int) {
        framesWritten += frames
    }

    package static func nanoseconds(frames: Int, sampleRate: Int) -> UInt64 {
        guard frames > 0, sampleRate > 0 else { return 0 }
        return UInt64(frames) * 1_000_000_000 / UInt64(sampleRate)
    }

    package static func frames(nanoseconds: UInt64, sampleRate: Int) -> Int {
        guard sampleRate > 0 else { return 0 }
        let (product, overflow) = nanoseconds.multipliedReportingOverflow(by: UInt64(sampleRate))
        guard !overflow else { return Int.max }
        return Int((product + 500_000_000) / 1_000_000_000)
    }
}
