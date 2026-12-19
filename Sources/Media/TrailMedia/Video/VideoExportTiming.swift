import CoreMedia
import Foundation
import TrailVideoTiming

/// The writer consumes the caller's time map without needing a device runtime.
public protocol VideoTimeMapping: Sendable {
    var outputDuration: UInt64 { get }
    func outputTime(_ source: UInt64) -> UInt64?
    func sourceTime(_ output: UInt64) -> UInt64?
}

extension VideoTimeMap: VideoTimeMapping {}

public struct VideoExportTiming: Sendable {
    static let timescale: CMTimeScale = 60_000
    public let map: (any VideoTimeMapping)?
    public var edits: [VideoTimeMap.Edit] { (map as? VideoTimeMap)?.edits ?? [] }
    public let bitRate: VideoBitRate
    /// Visual edit cues in output time. They never enter the speech track.
    public let markers: [VideoCaption]
    public let outputDuration: UInt64?
    private let recordedDuration: UInt64?
    /// The recording's length when edits apply: where the sound is cut before it is edited.
    var recordingDuration: UInt64? { (map as? VideoTimeMap)?.duration ?? recordedDuration }
    let requiresAllTracks: Bool

    public init(
        map: (any VideoTimeMapping)? = nil, bitRate: VideoBitRate = .original,
        markers: [VideoCaption] = [], recordedDuration: UInt64? = nil, requiresAllTracks: Bool = false
    ) {
        self.map = map
        self.recordedDuration = recordedDuration
        self.requiresAllTracks = requiresAllTracks || map != nil || bitRate == .compact
        outputDuration = map?.outputDuration ?? recordedDuration
        self.bitRate = bitRate
        self.markers = markers
    }

    public static func preview(
        duration: UInt64, sections: [Range<UInt64>], accelerated: Bool
    ) -> VideoExportTiming {
        let clock = VideoTimeMap(duration: duration, sections: sections, accelerated: accelerated)
        return clock.edits.isEmpty ? VideoExportTiming() : VideoExportTiming(clock: clock)
    }

    /// Mark a jump just before it happens. Exact source and output times belong
    /// in the export result. Marker duration uses the playback clock.
    public init(clock: VideoTimeMap, bitRate: VideoBitRate = .original, context: Double = 0.5) {
        let markers = clock.edits.map { edit in
            let at = Double(edit.output.lowerBound) / 1e9
            if !edit.output.isEmpty {
                return VideoCaption(text: "4×", start: at, end: Double(edit.output.upperBound) / 1e9)
            }
            return VideoCaption(text: "»", start: max(0, at - min(0.5, context)), end: at)
        }
        self.init(map: clock, bitRate: bitRate, markers: markers, recordedDuration: clock.duration)
    }

    /// Only compression chooses an encoding budget. The time map controls playback.
    func encodingSeconds(duration: UInt64) -> Double {
        Double(recordedDuration ?? duration) / 1e9
    }

    public func end(_ original: CMTime) -> CMTime {
        guard let outputDuration, let value = Int64(exactly: outputDuration) else { return original }
        return CMTime(value: value, timescale: 1_000_000_000)
    }

    public func presentationTime(_ original: CMTime) -> CMTime? {
        guard let map else { return original }
        let time = original.convertScale(1_000_000_000, method: .roundHalfAwayFromZero)
        guard time.isNumeric, time.value >= 0,
              let mapped = map.outputTime(UInt64(time.value)), mapped < map.outputDuration else { return nil }
        return CMTime(value: Int64(mapped), timescale: 1_000_000_000)
    }

    public func sourceTime(_ time: CMTime) -> UInt64 {
        guard time.isNumeric else { return 0 }
        let output = UInt64(max(0, time.convertScale(1_000_000_000, method: .roundHalfAwayFromZero).value))
        guard let map else { return output }
        return map.sourceTime(min(output, map.outputDuration)) ?? output
    }

    /// When a selection removes the current picture, resume at the join.
    public func playbackPosition(for source: UInt64) -> CMTime {
        let output = map?.outputTime(source)
            ?? edits.first(where: { $0.source.contains(source) })?.output.lowerBound
            ?? outputDuration.map { min($0, source) } ?? source
        return CMTime(value: Int64(clamping: output), timescale: 1_000_000_000)
    }

    /// Speech is always protected. Each already laid-out phrase keeps its full length.
    public func subtitles(_ parts: [VideoCaption]) -> [VideoCaption] {
        guard let map else { return parts }
        return parts.compactMap { part in
            guard let start = UInt64(exactly: (part.start * 1e9).rounded()),
                  let mapped = map.outputTime(start), mapped <= start else { return nil }
            let offset = Double(start - mapped) / 1e9
            return VideoCaption(text: part.text, start: part.start - offset, end: part.end - offset, wholeEnd: part.wholeEnd.map { $0 - offset })
        }
    }
}
