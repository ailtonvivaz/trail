/// The one rule for the parts of a video where nothing happens: the picture does not change and
/// the sound is silent for at least `minimumDuration`. It reads only the video and its sound, so it
/// holds for any video: one being recorded, one recorded before, one brought from elsewhere.
///
/// All times are nanoseconds on the video's clock.
public enum StillStretches {
    /// The shortest still stretch an edit touches.
    public static let minimumDuration: UInt64 = 2_000_000_000
    /// Kept at each end of a stretch, so the edit shows a short pause instead of a jump.
    public static let margin: UInt64 = 500_000_000

    /// The stretches of at least `minimumDuration` inside `0 ..< duration` where neither the picture
    /// nor the sound shows activity, in order.
    public static func find(duration: UInt64, picture: VideoActivity, sound: VideoActivity) -> [Range<UInt64>] {
        var union = VideoActivity()
        for span in picture.spans + sound.spans where span.lowerBound <= duration {
            union.mark(span.lowerBound ..< min(span.upperBound, duration))
        }
        var stretches: [Range<UInt64>] = []
        var cursor: UInt64 = 0
        for span in union.spans {
            if span.lowerBound >= cursor, span.lowerBound - cursor >= minimumDuration {
                stretches.append(cursor ..< span.lowerBound)
            }
            cursor = max(cursor, span.upperBound)
        }
        if duration >= cursor, duration - cursor >= minimumDuration {
            stretches.append(cursor ..< duration)
        }
        return stretches
    }

    /// `stretches` less the time nobody saw (the device was lost, the picture only held): what is
    /// left of each stretch, where it still lasts `minimumDuration`.
    public static func excluding(_ unknown: [Range<UInt64>], from stretches: [Range<UInt64>]) -> [Range<UInt64>] {
        var pieces = stretches
        for gap in unknown where !gap.isEmpty {
            pieces = pieces.flatMap { piece -> [Range<UInt64>] in
                guard gap.lowerBound < piece.upperBound, gap.upperBound > piece.lowerBound else { return [piece] }
                return [piece.lowerBound ..< max(piece.lowerBound, gap.lowerBound), min(piece.upperBound, gap.upperBound) ..< piece.upperBound]
                    .filter { !$0.isEmpty }
            }
        }
        return pieces.filter { $0.upperBound - $0.lowerBound >= minimumDuration }
    }

    /// What an edit removes or speeds up: each stretch less `margin` at both ends. A stretch shorter
    /// than `minimumDuration` is left alone.
    public static func editable(_ stretches: [Range<UInt64>]) -> [Range<UInt64>] {
        stretches.compactMap { stretch in
            let length = stretch.upperBound - stretch.lowerBound
            guard length >= minimumDuration, length > 2 * margin else { return nil }
            return (stretch.lowerBound + margin) ..< (stretch.upperBound - margin)
        }
    }
}

/// What an export does with the still stretches of a video.
public enum StillStretchHandling: Hashable, Sendable, CaseIterable {
    /// Removes each stretch, keeping its margins.
    case skip
    /// Plays the whole video at its own pace.
    case keep
    /// Plays each stretch, margins aside, at `VideoTimeMap.acceleration` times its speed.
    case speedUp
}

/// The moments a video shows activity (the picture changing, or sound), as spans on the video's
/// clock. Spans closer than `StillStretches.minimumDuration` are joined: the gap between them can
/// never hold a still stretch. So memory stays bounded by the video's length, at most one span per
/// `minimumDuration`, however many frames or sound windows are marked.
public struct VideoActivity: Hashable, Sendable {
    /// Ordered and apart by at least `StillStretches.minimumDuration`.
    public private(set) var spans: [Range<UInt64>] = []

    public init() {}

    public init(spans: [Range<UInt64>]) {
        for span in spans { mark(span) }
    }

    /// Something happened at this instant: a new picture, for one.
    public mutating func mark(at instant: UInt64) {
        mark(instant ..< instant)
    }

    /// Something happened during `range`. Marks usually arrive in order; one that arrives late is
    /// placed where it belongs.
    public mutating func mark(_ range: Range<UInt64>) {
        if let last = spans.last, range.lowerBound >= last.lowerBound {
            if Self.joins(last, range) {
                spans[spans.count - 1] = last.lowerBound ..< max(last.upperBound, range.upperBound)
            } else {
                spans.append(range)
            }
            return
        }
        var index = spans.partitionPoint { $0.lowerBound > range.lowerBound }
        var merged = range
        if index > 0, Self.joins(spans[index - 1], merged) {
            index -= 1
            merged = spans[index].lowerBound ..< max(spans[index].upperBound, merged.upperBound)
            spans.remove(at: index)
        }
        while index < spans.count, Self.joins(merged, spans[index]) {
            merged = merged.lowerBound ..< max(merged.upperBound, spans[index].upperBound)
            spans.remove(at: index)
        }
        spans.insert(merged, at: index)
    }

    /// `later` starts at or after `earlier`.
    private static func joins(_ earlier: Range<UInt64>, _ later: Range<UInt64>) -> Bool {
        later.lowerBound <= earlier.upperBound || later.lowerBound - earlier.upperBound < StillStretches.minimumDuration
    }
}

extension UInt64 {
    /// `self + other`, or the largest value when that overflows: times read from a file never trap.
    public func saturatingAdd(_ other: UInt64) -> UInt64 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? .max : sum
    }
}

extension Array {
    /// The first index whose element satisfies `belongs`, for an array where every element that
    /// satisfies it comes after every one that does not.
    fileprivate func partitionPoint(where belongs: (Element) -> Bool) -> Int {
        var lower = 0
        var upper = count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if belongs(self[middle]) {
                upper = middle
            } else {
                lower = middle + 1
            }
        }
        return lower
    }
}

extension VideoTimeMap {
    /// The time map that treats the video's still stretches as `handling` says.
    public init(duration: UInt64, stillStretches: [Range<UInt64>], handling: StillStretchHandling) {
        switch handling {
        case .keep:
            self.init(duration: duration)
        case .skip:
            self.init(duration: duration, sections: StillStretches.editable(stillStretches))
        case .speedUp:
            self.init(duration: duration, sections: StillStretches.editable(stillStretches), accelerated: true)
        }
    }
}
