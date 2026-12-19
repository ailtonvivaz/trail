/// Check a recorder's equality measurements against the actual presentation
/// timestamps. A missing sample invalidates its run, including the time before
/// the loss. Other verified runs in the segment remain usable.
public struct VideoFrameCoverage: Sendable {
    // The movie can quantize recording timestamps to 600 ticks per second.
    private static let tolerance: UInt64 = 1_666_667
    private let end: UInt64
    private var pending: ArraySlice<ScreenVideoFrameRun>
    private var count: UInt64 = 0
    private var first: UInt64?
    private var last: UInt64?
    private var continuous = true
    private var cursor: UInt64
    private var gaps: [Range<UInt64>] = []

    public var hasCandidates: Bool { !pending.isEmpty }

    public init(runs: [ScreenVideoFrameRun], bounds: Range<UInt64>, frames: UInt64) {
        cursor = bounds.lowerBound
        end = bounds.upperBound
        pending = []
        guard runs.count <= ScreenVideoFrameRuns.limit else { return }
        var remaining = frames
        var previous: UInt64?
        for run in runs {
            guard run.startNanoseconds >= cursor, run.startNanoseconds < run.endNanoseconds,
                  run.endNanoseconds <= end, run.frames >= 2, run.frames <= remaining,
                  previous.map({ $0 < run.startNanoseconds }) ?? true else { return }
            previous = run.endNanoseconds
            remaining -= run.frames
        }
        pending = runs[...]
    }

    public mutating func observe(_ time: UInt64) {
        while let run = pending.first {
            if time > run.endNanoseconds, time - run.endNanoseconds > Self.tolerance {
                finishRun()
                continue
            }
            if time < run.startNanoseconds, run.startNanoseconds - time > Self.tolerance { return }
            if let last, time <= last || time - last > VideoEditPlan.maximumSampleGap {
                continuous = false
            }
            if first == nil { first = time }
            last = time
            count += 1
            return
        }
    }

    public mutating func unverifiedIntervals() -> [Range<UInt64>] {
        if !pending.isEmpty { finishRun() }
        if cursor < end { gaps.append(cursor ..< end) }
        cursor = end
        pending = []
        return gaps
    }

    private mutating func finishRun() {
        let run = pending.removeFirst()
        defer {
            count = 0
            continuous = true
            first = nil
            last = nil
        }
        guard continuous, count == run.frames, let first, let last,
              first <= run.startNanoseconds || first - run.startNanoseconds <= Self.tolerance,
              last >= run.endNanoseconds || run.endNanoseconds - last <= Self.tolerance else { return }
        // Rounding can narrow the verified interval, but cannot extend it.
        let start = max(first, run.startNanoseconds)
        let stop = min(last, run.endNanoseconds)
        guard start < stop else { return }
        if cursor < start { gaps.append(cursor ..< start) }
        cursor = stop
    }
}
