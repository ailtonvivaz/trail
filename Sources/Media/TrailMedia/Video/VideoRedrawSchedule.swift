import CoreMedia
import Foundation

/// Extra pictures to draw between real screen updates, on the export clock. A still
/// screen needs just the caption boundaries and the animated parts of a gesture or turn.
public struct VideoRedrawSchedule {
    private var boundaries: ArraySlice<CMTime>
    private var animations: ArraySlice<Range<CMTime>>

    /// Captions have already been laid out on the output clock. Animation windows are
    /// in the original recording, where the renderer reads the finger and the pose.
    public init(captions: [VideoCaption], animations: [Range<UInt64>], timing: VideoExportTiming) {
        var changes = (captions + timing.markers).flatMap { [$0.start, $0.end] }.compactMap { seconds -> CMTime? in
            guard let ms = CMTimeValue(exactly: (seconds * 1_000).rounded(.up)) else { return nil }
            return CMTime(value: ms, timescale: 1_000)
        }
        var windows: [Range<CMTime>] = []
        for animation in animations.sorted(by: { $0.lowerBound < $1.lowerBound }) where !animation.isEmpty {
            let first = animation.lowerBound
            let length = animation.upperBound - first
            let start: UInt64
            if let map = timing.map {
                guard let mapped = map.outputTime(first) else { continue }
                start = mapped
            } else {
                start = first
            }
            guard start <= Int64.max, length <= UInt64(Int64.max) - start else { continue }
            // Edits retain animations at normal speed. Their end can coincide with the
            // first omitted instant, which has no outputTime of its own.
            let from = CMTime(value: Int64(start), timescale: 1_000_000_000)
            let to = CMTime(value: Int64(start) + Int64(length), timescale: 1_000_000_000)
            changes.append(from)
            changes.append(to)
            if let last = windows.last, last.upperBound >= from {
                windows[windows.count - 1] = last.lowerBound ..< max(last.upperBound, to)
            } else {
                windows.append(from ..< to)
            }
        }
        boundaries = changes.sorted()[...]
        self.animations = windows[...]
    }

    /// Keep every source picture and every change of annotation. Only fill gaps
    /// in an animation, avoiding a second stream of ticks over a fluid scroll.
    public mutating func next(after last: CMTime, before picture: CMTime, animating: Bool = false) -> CMTime? {
        while let time = boundaries.first, time <= last { boundaries.removeFirst() }
        while let window = animations.first, window.upperBound <= last { animations.removeFirst() }
        let next = min(picture, boundaries.first ?? picture)
        if animating || animations.first?.contains(last) == true, next - last > CMTime(value: 1, timescale: 20) {
            return last + CMTime(value: 1, timescale: VideoComposition.framesPerSecond)
        }
        return next < picture ? next : nil
    }
}

extension VideoTimeline {
    /// A touch is visible until its trail finishes fading.
    public var touchWindows: [Range<UInt64>] {
        actions.compactMap(\.touchWindow)
    }

    var turnWindows: [Range<UInt64>] {
        holds.dropFirst().compactMap { hold in
            let end = hold.t.addingReportingOverflow(UInt64(Self.turnSeconds * 1e9))
            return end.overflow ? nil : hold.t ..< end.partialValue
        }
    }
}

extension VideoTimeline.Action {
    var touchWindow: Range<UInt64>? {
        guard !points.isEmpty else { return nil }
        let tail = UInt64(TouchTrail.tailSeconds * 1e9)
        let length = max(durationMilliseconds, points.last?.ms ?? 0)
        guard t <= UInt64.max - tail, length <= (UInt64.max - tail - t) / 1_000_000 else { return nil }
        return t ..< (t + lengthNanoseconds + tail)
    }
}
