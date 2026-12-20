/// Reversible clocks shared by the recorder, the exporter and live playback.
/// Only changes of speed or position take space. All times are nanoseconds.
public struct VideoTimeMap: Hashable, Sendable {
    public static let acceleration: UInt64 = 4

    public struct Edit: Codable, Hashable, Sendable {
        public let source: Range<UInt64>
        /// Empty for a cut. Its lower bound is the instant playback resumes.
        public let output: Range<UInt64>

        public init(source: Range<UInt64>, output: Range<UInt64>) {
            self.source = source
            self.output = output
        }
    }

    public let duration: UInt64
    public let edits: [Edit]

    public var outputDuration: UInt64 {
        guard let last = edits.last else { return duration }
        return last.output.upperBound + (duration - last.source.upperBound)
    }

    /// Intervals are already approved, ordered and disjoint. Treat malformed
    /// or missing metadata as a request to keep the whole recording.
    public init(duration: UInt64, sections: [Range<UInt64>] = [], accelerated: Bool = false) {
        self.duration = duration
        var result: [Edit] = []
        var saved: UInt64 = 0
        var cursor: UInt64 = 0
        for source in sections {
            guard source.lowerBound >= cursor, source.upperBound <= duration else {
                edits = []
                return
            }
            cursor = source.upperBound
            let length = source.upperBound - source.lowerBound
            // A speed change must still have a distinct length in the millisecond contract.
            guard length >= (accelerated ? Self.acceleration : 1) * 1_000_000 else { continue }
            let retained = accelerated ? 1 + (length - 1) / Self.acceleration : 0
            let at = source.lowerBound - saved
            result.append(Edit(source: source, output: at ..< (at + retained)))
            saved += length - retained
        }
        edits = result
    }

    /// A removed source instant has no exported picture. At 4×, four adjacent nanoseconds
    /// share one output nanosecond. The source endpoint maps to the output endpoint.
    public func outputTime(_ source: UInt64) -> UInt64? {
        guard source <= duration else { return nil }
        guard let edit = lastEdit(startingBy: source, on: \.source) else { return source }
        if source < edit.source.upperBound {
            guard !edit.output.isEmpty else { return nil }
            return edit.output.lowerBound + (source - edit.source.lowerBound) / Self.acceleration
        }
        return edit.output.upperBound + (source - edit.source.upperBound)
    }

    /// At a cut, select the picture after the cut. During acceleration, select the first
    /// source instant represented by this output nanosecond.
    public func sourceTime(_ output: UInt64) -> UInt64? {
        guard output <= outputDuration else { return nil }
        guard let edit = lastEdit(startingBy: output, on: \.output) else { return output }
        if output < edit.output.upperBound {
            return edit.source.lowerBound + (output - edit.output.lowerBound) * Self.acceleration
        }
        return edit.source.upperBound + (output - edit.output.upperBound)
    }

    private func lastEdit(startingBy time: UInt64, on clock: KeyPath<Edit, Range<UInt64>>) -> Edit? {
        var lower = 0
        var upper = edits.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if edits[middle][keyPath: clock].lowerBound <= time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower == 0 ? nil : edits[lower - 1]
    }
}
