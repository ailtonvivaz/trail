import Testing
@testable import TrailScreenRecording

@Suite("Screen audio timing (clock map, silence planning)")
struct ScreenAudioTimingTests {
    private static let rate = 48_000
    private static let zero: UInt64 = 5_000_000_000

    // MARK: - Clock map

    @Test("Host stamp converts to the recording clock through the offset read with it")
    func clockMapUsesOffsetOfBothClocks() {
        let map = ScreenAudioClockMap(zeroNanoseconds: Self.zero)
        // The recording clock is 3 s ahead of host uptime (the Mac slept); the stamp is 100 ms in the past.
        let nowHost: UInt64 = 10_000_000_000
        let nowRecording: UInt64 = 13_000_000_000
        let stamp = nowHost - 100_000_000
        let offset = map.offset(hostNanoseconds: stamp, nowHostNanoseconds: nowHost, nowRecordingNanoseconds: nowRecording)
        // stamp on the recording clock = 12.9 s; zero = 5 s.
        #expect(offset == 7_900_000_000)
    }

    @Test("A stamp before the recording's zero is offset zero")
    func clockMapClampsBeforeZero() {
        let map = ScreenAudioClockMap(zeroNanoseconds: Self.zero)
        let offset = map.offset(hostNanoseconds: 1_000, nowHostNanoseconds: 2_000, nowRecordingNanoseconds: 3_000)
        #expect(offset == 0)
    }

    @Test("A later sleep changes the offset of later blocks, not of earlier ones")
    func clockMapFollowsSleep() {
        let map = ScreenAudioClockMap(zeroNanoseconds: 0)
        let before = map.offset(hostNanoseconds: 1_000_000_000, nowHostNanoseconds: 1_000_000_000, nowRecordingNanoseconds: 1_000_000_000)
        let after = map.offset(hostNanoseconds: 2_000_000_000, nowHostNanoseconds: 2_000_000_000, nowRecordingNanoseconds: 62_000_000_000)
        #expect(before == 1_000_000_000)
        #expect(after == 62_000_000_000)
    }

    // MARK: - Gap planner

    @Test("A contiguous block adds no silence; jitter below the tolerance is not a gap")
    func plannerIgnoresJitter() {
        var planner = ScreenAudioGapPlanner(sampleRate: Self.rate)
        planner.didWrite(frames: 4_800)  // 100 ms
        #expect(planner.silenceFrames(beforeBlockAt: 100_000_000) == 0)
        #expect(planner.silenceFrames(beforeBlockAt: 101_500_000) == 0)
        // 5 ms late is a gap: 240 frames of silence keep the rest of the track in place.
        #expect(planner.silenceFrames(beforeBlockAt: 105_000_000) == 240)
        #expect(planner.silenceFrames(beforeBlockAt: 90_000_000) == 0)
    }

    @Test("A block past the tolerance opens a gap of the missing frames")
    func plannerFillsGap() {
        var planner = ScreenAudioGapPlanner(sampleRate: Self.rate)
        planner.didWrite(frames: 4_800)  // expects next at 100 ms
        // Next block at 600 ms: 500 ms of silence = 24 000 frames.
        #expect(planner.silenceFrames(beforeBlockAt: 600_000_000) == 24_000)
    }

    @Test("The first block late in the recording gets silence from zero")
    func plannerFillsLeadIn() {
        let planner = ScreenAudioGapPlanner(sampleRate: Self.rate)
        #expect(planner.silenceFrames(beforeBlockAt: 2_000_000_000) == 96_000)
    }

    @Test("Finish pads the track up to the video's end, and never trims")
    func plannerPadsToEnd() {
        var planner = ScreenAudioGapPlanner(sampleRate: Self.rate)
        planner.didWrite(frames: 48_000)
        #expect(planner.paddingFrames(upTo: 3_000_000_000) == 96_000)
        #expect(planner.paddingFrames(upTo: 1_000_000_000) == 0)
        #expect(planner.paddingFrames(upTo: 500_000_000) == 0)
    }
}
