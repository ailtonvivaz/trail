import CoreMedia
import Testing
@testable import TrailMedia

@Suite("VideoRedrawSchedule")
struct VideoRedrawScheduleTests {
    /// Feed actual frame times in milliseconds. Compare only the additional pictures, in
    /// microseconds so that a 30 Hz tick is independent of Core Media's working timescale.
    private func redraws(
        between pictures: [Int64],
        captions: [VideoCaption] = [],
        animations: [Range<UInt64>] = [],
        timing: VideoExportTiming = .init()
    ) throws -> [Int64] {
        var schedule = VideoRedrawSchedule(captions: captions, animations: animations, timing: timing)
        var times: [Int64] = []
        for (start, end) in zip(pictures, pictures.dropFirst()) {
            var last = CMTime(value: start, timescale: 1_000)
            let picture = CMTime(value: end, timescale: 1_000)
            while let next = schedule.next(after: last, before: picture) {
                try #require(last < next && next < picture)
                times.append(next.convertScale(1_000_000, method: .roundHalfAwayFromZero).value)
                last = next
            }
        }
        return times
    }

    @Test("A still screen without annotations needs no redraws")
    func still() throws {
        #expect(try redraws(between: [0, 60_000]) == [])
    }

    @Test("Successive cut indicators use output time and never join the speech track")
    func editIndicators() throws {
        let timing = VideoExportTiming(map: TwoCuts(), markers: [
            VideoCaption(text: "»", start: 0.75, end: 1),
            VideoCaption(text: "»", start: 1.25, end: 1.5),
        ])
        let speech = timing.subtitles([VideoCaption(text: "Done", start: 4.75, end: 5)])
        #expect(speech == [VideoCaption(text: "Done", start: 1.75, end: 2)])
        let times = try redraws(between: [0, 2_000], captions: speech, timing: timing)
        #expect(times == [750_000, 1_000_000, 1_250_000, 1_500_000, 1_750_000])
    }

    @Test("Variable frame gaps retain every caption change once, rounding up to the next millisecond")
    func captions() throws {
        let times = try redraws(between: [0, 33, 127, 2_000, 2_017, 8_000], captions: [
            VideoCaption(text: "First", start: 0, end: 0.1001),
            VideoCaption(text: "Next", start: 0.1001, end: 0.875),
            VideoCaption(text: "Last", start: 2, end: 5.0001),
        ])
        #expect(times == [101_000, 875_000, 5_001_000])
    }

    @Test("Only the animated portion of a gap gets ticks, including the frame that clears the overlay")
    func animation() throws {
        let times = try redraws(between: [0, 10_000], animations: [100_000_000..<200_000_000])
        #expect(times == [100_000, 133_333, 166_667, 200_000])
    }

    @Test("Overlapping and abutting animations share ticks and retain each distinct boundary")
    func overlappingWindows() throws {
        let times = try redraws(between: [0, 1_000], animations: [
            220_000_000..<320_000_000,
            140_000_000..<220_000_000,
            100_000_000..<180_000_000,
            140_000_000..<220_000_000,
            440_000_000..<440_000_000,
        ])
        #expect(times == [100_000, 140_000, 180_000, 220_000, 253_333, 286_667, 320_000])
    }

    @Test("A 25 Hz scroll already has enough pictures to animate the gesture")
    func scroll() throws {
        let times = try redraws(
            between: Array(stride(from: Int64(0), through: 1_000, by: 40)),
            animations: [0..<1_000_000_000]
        )
        #expect(times == [])
    }

    @Test("Only gaps longer than 50 milliseconds get an intermediate tick", arguments: [
        (Int64(49), [Int64]()),
        (Int64(50), [Int64]()),
        (Int64(51), [Int64(33_333)]),
    ])
    func cadence(gap: Int64, expected: [Int64]) throws {
        let times = try redraws(between: [0, gap], animations: [0..<1_000_000_000])
        #expect(times == expected)
    }

    @Test("A caption change interrupts ticks without adding a second picture at the same instant")
    func captionDuringAnimation() throws {
        let times = try redraws(
            between: [0, 500], captions: [VideoCaption(text: "Name", start: 0.125, end: 0.2)],
            animations: [100_000_000..<200_000_000]
        )
        #expect(times == [100_000, 125_000, 158_333, 200_000])
    }

    @Test("A gesture between cuts keeps its end even when the next cut starts there")
    func cutBoundary() throws {
        let times = try redraws(
            between: [0, 2_000],
            captions: [VideoCaption(text: "Name", start: 1.125, end: 1.25)],
            animations: [1_500_000_000..<1_600_000_000, 3_400_000_000..<3_500_000_000],
            timing: VideoExportTiming(map: TwoCuts())
        )
        #expect(times == [1_125_000, 1_250_000, 1_400_000, 1_433_333, 1_466_667, 1_500_000])
    }

    /// Five seconds with [1, 3) and [3.5, 4.5) removed.
    private struct TwoCuts: VideoTimeMapping {
        let outputDuration: UInt64 = 2_000_000_000

        func outputTime(_ source: UInt64) -> UInt64? {
            switch source {
            case 0..<1_000_000_000: source
            case 3_000_000_000..<3_500_000_000: source - 2_000_000_000
            case 4_500_000_000...5_000_000_000: source - 3_000_000_000
            default: nil
            }
        }

        func sourceTime(_ output: UInt64) -> UInt64? {
            switch output {
            case 0..<1_000_000_000: output
            case 1_000_000_000..<1_500_000_000: output + 2_000_000_000
            case 1_500_000_000...2_000_000_000: output + 3_000_000_000
            default: nil
            }
        }
    }

    @Test("Touch windows include the whole path and fade, and reject missing or overflowing input")
    func touchWindows() {
        let point = VideoTimeline.Action.Point(x: 0.5, y: 0.5, ms: 200)
        func action(at t: UInt64, duration: UInt64, points: [VideoTimeline.Action.Point]) -> VideoTimeline.Action {
            .init(t: t, name: "drag", driver: "agent", points: points, durationMilliseconds: duration)
        }
        let timeline = VideoTimeline(holds: [], uprights: [], actions: [
            action(at: 0, duration: 100, points: [point]),
            action(at: 1_000_000_000, duration: 300, points: [point]),
            action(at: 2_000_000_000, duration: 100, points: []),
            action(at: .max, duration: 0, points: [point]),
            action(at: 0, duration: .max, points: [point]),
        ], foldable: false)
        #expect(timeline.touchWindows == [0..<700_000_000, 1_000_000_000..<1_800_000_000])
    }

    @Test("The initial orientation needs no animation and a turn near the clock limit cannot wrap")
    func turns() {
        let timeline = VideoTimeline(holds: [
            .init(t: 0, turns: 0),
            .init(t: 1_000_000_000, turns: 1),
            .init(t: .max, turns: 2),
        ], uprights: [], actions: [], foldable: false)
        #expect(timeline.turnWindows == [1_000_000_000..<1_450_000_000])
    }
}
