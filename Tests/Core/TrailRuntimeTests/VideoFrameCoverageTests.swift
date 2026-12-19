import Testing
@testable import TrailRuntime

@Suite("VideoFrameCoverage")
struct VideoFrameCoverageTests {
    private let bounds: Range<UInt64> = 0..<3_000_000_000

    private func gaps(_ times: [UInt64], frames: UInt64 = 3) -> [Range<UInt64>] {
        let run = ScreenVideoFrameRun(startNanoseconds: 1_000_000_000, endNanoseconds: 2_000_000_000, frames: frames)
        var coverage = VideoFrameCoverage(runs: [run], bounds: bounds, frames: frames)
        for time in times { coverage.observe(time) }
        return coverage.unverifiedIntervals()
    }

    @Test("Pictures alone cannot establish a run when the recorder reported none")
    func noRuns() {
        var coverage = VideoFrameCoverage(runs: [], bounds: bounds, frames: 2)
        #expect(!coverage.hasCandidates)
        coverage.observe(0)
        coverage.observe(1_000_000_000)
        let result = coverage.unverifiedIntervals()
        #expect(result == [bounds])
    }

    @Test("An inconsistent manifest invalidates the entire list, including its valid prefix", arguments: [
        ScreenVideoFrameRun(startNanoseconds: 9, endNanoseconds: 12, frames: 2), // Before this segment
        .init(startNanoseconds: 35, endNanoseconds: 51, frames: 2), // Beyond the end
        .init(startNanoseconds: 35, endNanoseconds: 35, frames: 2),
        .init(startNanoseconds: 40, endNanoseconds: 35, frames: 2),
        .init(startNanoseconds: 10, endNanoseconds: 15, frames: 2), // Reversed order
        .init(startNanoseconds: 25, endNanoseconds: 40, frames: 2), // Overlap
        .init(startNanoseconds: 30, endNanoseconds: 40, frames: 2), // Same sample claimed twice
        .init(startNanoseconds: 35, endNanoseconds: 40, frames: 1),
        .init(startNanoseconds: 35, endNanoseconds: 40, frames: 3), // More than four frames in total
        .init(startNanoseconds: 35, endNanoseconds: 40, frames: .max),
    ])
    func invalidManifest(run: ScreenVideoFrameRun) {
        let valid = ScreenVideoFrameRun(startNanoseconds: 20, endNanoseconds: 30, frames: 2)
        var coverage = VideoFrameCoverage(runs: [valid, run], bounds: 10..<50, frames: 4)
        #expect(!coverage.hasCandidates)
        coverage.observe(20)
        coverage.observe(30)
        let result = coverage.unverifiedIntervals()
        #expect(result == [10..<50])
    }

    @Test("Absent, missing and extra pictures invalidate the whole run", arguments: [
        [UInt64](),
        [1_000_000_000, 2_000_000_000],
        [1_000_000_000, 1_300_000_000, 1_500_000_000, 2_000_000_000],
    ])
    func mismatchedCount(times: [UInt64]) {
        #expect(gaps(times) == [bounds])
    }

    @Test("A matching count cannot hide duplicate or regressing timestamps", arguments: [
        UInt64(1_500_000_000), 1_499_999_999,
    ])
    func nonIncreasing(time: UInt64) {
        #expect(gaps([1_000_000_000, 1_500_000_000, time, 2_000_000_000], frames: 4) == [bounds])
    }

    @Test("Outward quantization by one movie tick never extends the recorded interval")
    func outward() {
        #expect(gaps([998_333_333, 1_500_000_000, 2_001_666_667]) == [
            0..<1_000_000_000, 2_000_000_000..<3_000_000_000,
        ])
    }

    @Test("Inward quantization by one movie tick narrows the verified interval")
    func inward() {
        #expect(gaps([1_001_666_667, 1_500_000_000, 1_998_333_333]) == [
            0..<1_001_666_667, 1_998_333_333..<3_000_000_000,
        ])
    }

    @Test("Either endpoint outside the rounding allowance invalidates the run", arguments: [
        (UInt64(1_001_666_668), UInt64(2_000_000_000)),
        (1_000_000_000, 1_998_333_332),
        (998_333_332, 2_000_000_000),
        (1_000_000_000, 2_001_666_668),
    ])
    func beyondTolerance(start: UInt64, end: UInt64) {
        #expect(gaps([start, 1_500_000_000, end]) == [bounds])
    }

    @Test("A loss in the middle leaves both neighboring runs usable")
    func isolatedLoss() {
        let runs = [
            ScreenVideoFrameRun(startNanoseconds: 0, endNanoseconds: 1_000_000_000, frames: 2),
            .init(startNanoseconds: 2_000_000_000, endNanoseconds: 3_000_000_000, frames: 3),
            .init(startNanoseconds: 4_000_000_000, endNanoseconds: 5_000_000_000, frames: 2),
        ]
        var coverage = VideoFrameCoverage(runs: runs, bounds: 0..<5_000_000_000, frames: 7)
        for second: UInt64 in 0...5 { coverage.observe(second * 1_000_000_000) }
        let result = coverage.unverifiedIntervals()
        #expect(result == [1_000_000_000..<4_000_000_000])
        #expect(!coverage.hasCandidates)
    }

    @Test("A gap above one second invalidates a run even with the right count")
    func longGap() {
        let run = ScreenVideoFrameRun(startNanoseconds: 0, endNanoseconds: 2_000_000_000, frames: 3)
        var coverage = VideoFrameCoverage(runs: [run], bounds: bounds, frames: 3)
        coverage.observe(0)
        coverage.observe(1_000_000_001)
        coverage.observe(2_000_000_000)
        let result = coverage.unverifiedIntervals()
        #expect(result == [bounds])
    }

    @Test("At the clock limit unrelated samples do not expand coverage and finalization is idempotent")
    func lastTick() {
        let start = UInt64.max - 1_000_000_000
        let run = ScreenVideoFrameRun(startNanoseconds: start, endNanoseconds: .max, frames: 2)
        var coverage = VideoFrameCoverage(runs: [run], bounds: 0..<UInt64.max, frames: 3)
        coverage.observe(0)
        coverage.observe(start)
        coverage.observe(.max)
        let result = coverage.unverifiedIntervals()
        let again = coverage.unverifiedIntervals()
        #expect(result == [0..<start])
        #expect(again == result)
    }

    @Test("A list above the recorder limit is rejected instead of trusting its prefix")
    func limit() {
        let limit = ScreenVideoFrameRuns.limit
        var runs = (0..<limit).map { index in
            let start = UInt64(index) * 10_000_000
            return ScreenVideoFrameRun(startNanoseconds: start, endNanoseconds: start + 5_000_000, frames: 2)
        }
        let end = UInt64(limit) * 10_000_000
        let bounds = 0..<(end + 5_000_000)
        let frames = UInt64(limit + 1) * 2
        let full = VideoFrameCoverage(runs: runs, bounds: bounds, frames: frames)
        #expect(full.hasCandidates)
        runs.append(.init(startNanoseconds: end, endNanoseconds: bounds.upperBound, frames: 2))
        var overflow = VideoFrameCoverage(runs: runs, bounds: bounds, frames: frames)
        #expect(!overflow.hasCandidates)
        let result = overflow.unverifiedIntervals()
        #expect(result == [bounds])
    }
}
