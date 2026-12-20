import AVFoundation
import TrailVideoTiming

/// A video's time map applied to the media that plays and exports it. Times are nanoseconds; the
/// source clock is the recording's, the output clock the edited movie's.
extension VideoTimeMap {
    /// Removes or speeds up each edited stretch on every track of `composition`, which runs on the
    /// source clock. The last edit goes first, so the earlier ones keep their source times.
    package func apply(to composition: AVMutableComposition) {
        for edit in edits.reversed() {
            let range = CMTimeRange(start: Self.time(edit.source.lowerBound), end: Self.time(edit.source.upperBound))
            if edit.output.isEmpty {
                composition.removeTimeRange(range)
            } else {
                composition.scaleTimeRange(range, toDuration: Self.time(edit.output.upperBound - edit.output.lowerBound))
            }
        }
    }

    /// The source instant an output picture shows.
    package func sourceNanoseconds(_ output: CMTime) -> UInt64 {
        guard output.isNumeric else { return 0 }
        let nanoseconds = UInt64(max(0, output.convertScale(1_000_000_000, method: .roundHalfAwayFromZero).value))
        return sourceTime(min(nanoseconds, outputDuration)) ?? nanoseconds
    }

    /// Where a source instant lands in the output; an instant that was removed lands at the join.
    package func outputNanoseconds(_ source: UInt64) -> UInt64 {
        if let output = outputTime(min(source, duration)) { return output }
        return edits.last { $0.source.lowerBound <= source }?.output.lowerBound ?? source
    }

    /// Captions on the output clock. A caption removed whole is dropped; one cut through keeps the
    /// part that plays.
    package func captions(_ captions: [VideoCaption]) -> [VideoCaption] {
        captions.compactMap { caption in
            let start = Self.seconds(outputNanoseconds(Self.nanoseconds(caption.start)))
            let end = Self.seconds(outputNanoseconds(Self.nanoseconds(caption.end)))
            guard end > start else { return nil }
            return VideoCaption(
                text: caption.text,
                start: start,
                end: end,
                wholeEnd: caption.wholeEnd.map { Self.seconds(outputNanoseconds(Self.nanoseconds($0))) }
            )
        }
    }

    package static func time(_ nanoseconds: UInt64) -> CMTime {
        CMTime(value: CMTimeValue(clamping: nanoseconds), timescale: 1_000_000_000)
    }

    private static func nanoseconds(_ seconds: Double) -> UInt64 {
        UInt64(max(0, (seconds * 1e9).rounded()))
    }

    private static func seconds(_ nanoseconds: UInt64) -> Double {
        Double(nanoseconds) / 1e9
    }
}
