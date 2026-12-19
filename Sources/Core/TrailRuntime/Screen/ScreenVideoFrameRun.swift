/// A sequence of consecutive, identical pictures accepted by the recorder.
/// Both endpoints are actual picture timestamps on the recording clock.
/// This describes the screen only. It cannot identify why an interaction paused.
public struct ScreenVideoFrameRun: Sendable, Codable, Hashable {
    public let startNanoseconds: UInt64
    public let endNanoseconds: UInt64
    public let frames: UInt64

    public init(startNanoseconds: UInt64, endNanoseconds: UInt64, frames: UInt64) {
        self.startNanoseconds = startNanoseconds
        self.endNanoseconds = endNanoseconds
        self.frames = frames
    }
}

/// Accumulate runs without retaining picture data or one event per frame.
/// Once the budget is full, later pictures carry no evidence for editing.
public struct ScreenVideoFrameRuns: Sendable, Hashable {
    public static let limit = 4_096
    public private(set) var runs: [ScreenVideoFrameRun] = []
    private var last: UInt64?
    private var interrupted = false

    public init() {}

    public mutating func interrupt() {
        interrupted = true
    }

    public mutating func observe(at nanoseconds: UInt64, matchingPrevious: Bool) {
        if let last, nanoseconds <= last {
            interrupt()
            return
        }
        defer {
            last = nanoseconds
            interrupted = false
        }
        guard matchingPrevious, !interrupted, let last,
              nanoseconds - last <= VideoEditPlan.maximumSampleGap else { return }
        if let previous = runs.last, previous.endNanoseconds == last {
            runs[runs.count - 1] = ScreenVideoFrameRun(
                startNanoseconds: previous.startNanoseconds,
                endNanoseconds: nanoseconds,
                frames: previous.frames + 1
            )
        } else if runs.count < Self.limit {
            runs.append(ScreenVideoFrameRun(startNanoseconds: last, endNanoseconds: nanoseconds, frames: 2))
        }
    }
}
