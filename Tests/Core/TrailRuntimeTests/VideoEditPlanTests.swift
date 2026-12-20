import Foundation
import Testing
@testable import TrailRuntime

@Suite("VideoEditPlan")
struct VideoEditPlanTests {
    private let second: UInt64 = 1_000_000_000

    private func plan(
        _ mode: VideoEditPlan.Mode = .smart,
        pauses: [Range<UInt64>] = [0..<20_000_000_000],
        restored: [Range<UInt64>] = [],
        failures: [UInt64] = [],
        protected: [Range<UInt64>] = [],
        events: [ScreenVideoEvent] = [],
        audio: Bool = false,
        steps: [VideoScenarioStep] = []
    ) -> VideoEditPlan {
        VideoEditPlan(
            duration: 20 * second, mode: mode, confirmedPauses: pauses, restored: restored, failures: failures,
            minimumPause: 5 * second, context: second, beforeFailure: 4 * second,
            protected: protected, events: events, hasAudio: audio, scenarioSteps: steps
        )
    }

    @Test("Original and unclassified audio preserve the source clock")
    func identity() {
        let identity = VideoEditPlan(duration: 20 * second)
        #expect(plan(.original) == identity)
        #expect(plan(audio: true) == identity)
        #expect(identity.sourceTime(20 * second) == 20 * second)
        #expect(identity.outputTime(20 * second + 1) == nil)
    }

    private static let drivers: [(ScreenVideoAction.Driver, ScreenVideoAction.Driver)] = [
        (.human, .human), (.agent, .agent), (.human, .agent), (.agent, .human),
    ]

    @Test("The gap between actions cannot confirm a pause, whoever performed them",
          arguments: [VideoEditPlan.Mode.smart, .accelerated, .highlights], drivers)
    func uncertain(_ mode: VideoEditPlan.Mode, pair: (ScreenVideoAction.Driver, ScreenVideoAction.Driver)) {
        let result = plan(mode, pauses: [], events: [
            ScreenVideoEvent(t: second, kind: .action, action: .init(name: "tap", driver: pair.0)),
            ScreenVideoEvent(t: 19 * second, kind: .action, action: .init(name: "tap", driver: pair.1)),
        ])
        #expect(result == VideoEditPlan(duration: 20 * second))
    }

    @Test("A confirmed pause between human or agent gestures preserves both gestures at normal speed",
          arguments: [VideoEditPlan.Mode.smart, .accelerated, .highlights], drivers)
    func confirmed(_ mode: VideoEditPlan.Mode, pair: (ScreenVideoAction.Driver, ScreenVideoAction.Driver)) {
        let swipe = ScreenVideoAction(
            name: "swipe", driver: pair.0, points: [.init(x: 0.2, y: 0.8, ms: 2_000)], durationMilliseconds: 1_000
        )
        let drag = ScreenVideoAction(
            name: "drag", driver: pair.1, points: [.init(x: 0.8, y: 0.2, ms: 1_000)], durationMilliseconds: 2_000
        )
        let result = plan(mode, events: [
            ScreenVideoEvent(t: second, kind: .action, action: swipe),
            ScreenVideoEvent(t: 17 * second, kind: .action, action: drag),
        ])
        let resume = mode == .accelerated ? 7 * second : 4 * second
        #expect(result.edits == [.init(source: (4 * second)..<(16 * second), output: (4 * second)..<resume)])
        #expect(result.outputTime(second) == second)
        #expect(result.outputTime(3 * second) == 3 * second)
        #expect(result.outputTime(17 * second) == resume + second)
        #expect(result.outputTime(19 * second) == resume + 3 * second)
    }

    @Test("The minimum pause includes both margins", arguments: [
        (4_999_999_999 as UInt64, false),
        (5_000_000_000, true),
        (5_000_000_001, true),
        (20_000_000_001, false),
    ])
    func threshold(length: UInt64, eligible: Bool) {
        let result = plan(pauses: [0..<length])
        #expect(result.edits.map(\.source) == (eligible ? [second ..< (length - second)] : []))
    }

    @Test("Restoring a range splits overlapping confirmations into two independent cuts")
    func restored() {
        let result = plan(
            pauses: [(8 * second)..<(19 * second), second..<(10 * second)],
            restored: [(8 * second)..<(11 * second)]
        )
        #expect(result.edits == [
            .init(source: (2 * second)..<(7 * second), output: (2 * second)..<(2 * second)),
            .init(source: (12 * second)..<(18 * second), output: (7 * second)..<(7 * second)),
        ])
        #expect(result.outputDuration == 9 * second)
        #expect(result.outputTime(2 * second - 1) == 2 * second - 1)
        #expect(result.outputTime(2 * second) == nil)
        #expect(result.outputTime(7 * second - 1) == nil)
        #expect(result.outputTime(7 * second) == 2 * second)
        #expect(result.sourceTime(7 * second - 1) == 12 * second - 1)
        #expect(result.sourceTime(7 * second) == 18 * second)
        #expect(result.sourceTime(9 * second) == 20 * second)
        #expect(result.sourceTime(9 * second + 1) == nil)
        #expect(result.outputTime(20 * second) == 9 * second)
    }

    @Test("One protected interval spans several pauses and leaves short fragments intact")
    func overlappingEvidence() {
        let result = plan(
            pauses: [0..<(6 * second), (8 * second)..<(14 * second), (15 * second)..<(20 * second)],
            protected: [(4 * second)..<(12 * second), (11 * second)..<(16 * second)]
        )
        #expect(result.edits == [])
    }

    @Test("Acceleration keeps the final partial nanosecond and aligns the following frame")
    func accelerated() {
        let result = plan(.accelerated, pauses: [0..<(10 * second + 1)])
        #expect(result.edits == [
            .init(source: second..<(9 * second + 1), output: second..<(3 * second + 1)),
        ])
        #expect(result.outputTime(second + 3) == second)
        #expect(result.outputTime(second + 4) == second + 1)
        #expect(result.sourceTime(second + 1) == second + 4)
        #expect(result.sourceTime(3 * second) == 9 * second)
        #expect(result.sourceTime(3 * second + 1) == 9 * second + 1)
        #expect(result.outputDuration == 14 * second)
    }

    @Test("Highlights counts the full stable window between visual changes toward the minimum pause")
    func highlightsMinimum() {
        let result = plan(.highlights, protected: [0..<(4 * second), (9 * second)..<(20 * second)])
        #expect(result.edits.map(\.source) == [4_500_000_000..<8_500_000_000])
    }

    @Test("Shorter visual margins still protect a full gesture and its fade", arguments: [
        (VideoEditPlan.Mode.smart, 2_500_000_000 as UInt64, 5_260_000_000 as UInt64),
        (.highlights, 2_250_000_000, 5_010_000_000),
    ])
    func shortPauses(mode: VideoEditPlan.Mode, first: UInt64, secondStart: UInt64) {
        let swipe = ScreenVideoAction(name: "swipe", driver: .agent, durationMilliseconds: 400)
        let result = VideoEditPlan(
            duration: 14 * second, mode: mode, confirmedPauses: [(2 * second)..<(11 * second)],
            restored: [], failures: [], minimumPause: VideoEditPlan.defaultMinimumPause,
            context: VideoEditPlan.defaultContext, beforeFailure: VideoEditPlan.defaultBeforeFailure,
            protected: [], events: [.init(t: 11 * second, kind: .action, action: swipe)], hasAudio: false,
            visualActivity: [(4 * second)..<4_760_000_000]
        )
        #expect(result.edits.map(\.source) == [
            first..<(6 * second - first), secondStart..<10_500_000_000,
        ])
        #expect(result.outputTime(11_900_000_000) == result.outputDuration - 2_100_000_000)
    }

    @Test("Two seconds between events qualify even when each event needs more context than the visual cut")
    func adjacentEvents() {
        let result = VideoEditPlan(
            duration: 10 * second, mode: .highlights, confirmedPauses: [0..<(10 * second)],
            restored: [], failures: [], minimumPause: VideoEditPlan.defaultMinimumPause,
            context: VideoEditPlan.defaultContext, beforeFailure: VideoEditPlan.defaultBeforeFailure,
            protected: [0..<(2 * second), (4 * second)..<(5 * second), 6_999_999_999..<(10 * second)],
            events: [], hasAudio: false
        )
        #expect(result.edits == [.init(source: 2_500_000_000..<3_500_000_000, output: 2_500_000_000..<2_500_000_000)])
    }

    @Test("Shorter defaults never spend the lead-in to a failure", arguments: [
        VideoEditPlan.Mode.smart, .accelerated, .highlights,
    ])
    func defaultFailureProtection(mode: VideoEditPlan.Mode) {
        let result = VideoEditPlan(
            duration: 20 * second, mode: mode, confirmedPauses: [0..<(14 * second)],
            restored: [], failures: [14 * second], minimumPause: VideoEditPlan.defaultMinimumPause,
            context: VideoEditPlan.defaultContext, beforeFailure: VideoEditPlan.defaultBeforeFailure,
            protected: [], events: [], hasAudio: false
        )
        #expect(result.edits.map(\.source.upperBound) == [4 * second])
        #expect(result.outputTime(4 * second) == result.outputDuration - 16 * second)
    }

    @Test("Highlights retains the full failure lead and tail")
    func highlights() {
        let result = plan(.highlights, failures: [10 * second])
        #expect(result.edits.map(\.source) == [
            (second / 2)..<(6 * second), (11 * second)..<(20 * second - second / 2),
        ])
    }

    @Test("Panel, orientation and pose changes split waits", arguments: [
        ScreenVideoEvent.Kind.segment, .geometry, .fold, .view,
    ])
    func transition(_ kind: ScreenVideoEvent.Kind) {
        let result = plan(events: [ScreenVideoEvent(t: 10 * second, kind: kind)])
        #expect(result.edits.map(\.source) == [
            second..<(9 * second), (11 * second)..<(19 * second),
        ])
    }

    @Test("A gesture lasts through both the declared duration and its last movement", arguments: [
        (ScreenVideoAction.Driver.human, 1_000 as UInt64, 3_000 as UInt64),
        (.agent, 3_000, 1_000),
    ])
    func gesture(driver: ScreenVideoAction.Driver, duration: UInt64, point: UInt64) {
        let swipe = ScreenVideoAction(
            name: "swipe", driver: driver, points: [.init(x: 0.2, y: 0.6, ms: point)],
            durationMilliseconds: duration
        )
        let result = plan(events: [ScreenVideoEvent(t: 8 * second, kind: .action, action: swipe)])
        #expect(result.edits.map(\.source) == [
            second..<(7 * second), (12 * second)..<(19 * second),
        ])
    }

    @Test("Even a touch just outside a confirmed wait keeps its whole ripple")
    func edgeContext() {
        let result = VideoEditPlan(
            duration: 20 * second, mode: .highlights, confirmedPauses: [(2 * second)..<(18 * second)],
            restored: [], failures: [], minimumPause: second, context: 0, beforeFailure: 0,
            protected: [(18 * second + 100_000_000)..<(19 * second)],
            events: [
                ScreenVideoEvent(t: 1_900_000_000, kind: .action, action: .init(name: "tap", driver: .human)),
            ], hasAudio: false
        )
        #expect(result.edits.map(\.source) == [2_400_000_000..<17_600_000_000])
    }

    @Test("An accelerated interval must occupy a millisecond on the output clock")
    func submillisecond() {
        let result = VideoEditPlan(
            duration: 20 * second, mode: .accelerated,
            confirmedPauses: [0..<2_003_999_999, (5 * second)..<7_004_000_000],
            restored: [], failures: [], minimumPause: second, context: second, beforeFailure: 0,
            protected: [], events: [], hasAudio: false
        )
        #expect(result.edits == [
            .init(source: 6_000_000_000..<6_004_000_000, output: 6_000_000_000..<6_001_000_000),
        ])
    }

    @Test("Speech without a reliable end protects the rest of the movie")
    func speech() {
        let result = plan(events: [
            ScreenVideoEvent(t: 14 * second, kind: .speech, speech: .init(text: "Next")),
            ScreenVideoEvent(t: 6 * second, kind: .speech, speech: .init(text: "First", endT: 8 * second)),
        ])
        #expect(result.edits.map(\.source) == [
            second..<(5 * second), (9 * second)..<(13 * second),
        ])
    }

    @Test("With the voice in the recorded sound, speech without an end protects only its start")
    func speechInSound() {
        let result = VideoEditPlan(
            duration: 20 * second, mode: .smart, confirmedPauses: [0..<20 * second], restored: [], failures: [],
            minimumPause: 5 * second, context: second, beforeFailure: 4 * second, protected: [],
            events: [ScreenVideoEvent(t: 6 * second, kind: .speech, speech: .init(text: "Next"))],
            hasAudio: false, soundShowsSpeech: true
        )
        #expect(result.edits.map(\.source) == [second..<(5 * second), (7 * second)..<(19 * second)])
    }

    @Test("A screen reader command bounds a pause like a gesture")
    func screenReaderBound() {
        let command = ScreenVideoAction(name: VideoEditPlan.screenReaderAction, driver: .human)
        let events = [
            ScreenVideoEvent(t: second, kind: .action, action: command),
            ScreenVideoEvent(t: 10 * second, kind: .action, action: command),
        ]
        #expect(VideoEditPlan.boundedByGestures([2 * second..<9 * second], events: events, duration: 20 * second))
        let unknown = events.map {
            ScreenVideoEvent(t: $0.t, kind: .action, action: .init(name: "speechRate", driver: .human))
        }
        #expect(!VideoEditPlan.boundedByGestures([2 * second..<9 * second], events: unknown, duration: 20 * second))
        let result = plan(pauses: [2 * second..<9 * second], events: events)
        #expect(result.edits.map(\.source) == [3 * second..<8 * second])
    }

    @Test("An incomplete record prevents edits", arguments: [
        ScreenVideoEvent(t: 0, kind: .speech),
        ScreenVideoEvent(t: 0, kind: .action),
        ScreenVideoEvent(t: 0, kind: .action, action: .init(name: "drag", driver: .agent, durationMilliseconds: .max)),
    ])
    func incomplete(_ event: ScreenVideoEvent) {
        #expect(plan(events: [event]).edits == [])
    }

    @Test("The time map accepts the entire unsigned clock range")
    func limits() {
        let result = VideoEditPlan(
            duration: .max, mode: .accelerated, confirmedPauses: [0..<UInt64.max], restored: [], failures: [],
            minimumPause: 0, context: 0, beforeFailure: .max, protected: [], events: [], hasAudio: false
        )
        #expect(result.outputDuration == (1 << 62) + 2)
        #expect(result.sourceTime(result.outputDuration) == UInt64.max)
        #expect(result.outputTime(.max) == result.outputDuration)
        #expect(VideoEditPlan(duration: 0).sourceTime(0) == 0)
    }

    private func step(
        _ start: UInt64, _ end: UInt64, run: String = "example", index: Int? = 0,
        outcome: VideoScenarioStep.Outcome = .passed, partial: Bool = false, uncertain: Bool = false
    ) -> VideoScenarioStep {
        VideoScenarioStep(
            runID: run, index: index, tool: index == nil ? nil : "tap", outcome: outcome,
            partial: partial, effectUncertain: uncertain,
            startNanoseconds: start * second, endNanoseconds: end * second
        )
    }

    @Test("Highlights protects the entire run including gaps between its steps")
    func scenarioRun() {
        let first = step(6, 7)
        let secondStep = step(13, 14, index: 1)
        let result = plan(.highlights, steps: [secondStep, first])
        #expect(result.edits.map(\.source) == [
            500_000_000..<5_000_000_000, 15_000_000_000..<19_500_000_000,
        ])
        #expect(result.mappedSteps([first, secondStep]) == [
            .init(step: first, source: 6_000_000_000..<7_000_000_000, output: 1_500_000_000..<2_500_000_000),
            .init(step: secondStep, source: 13_000_000_000..<14_000_000_000, output: 8_500_000_000..<9_500_000_000),
        ])
    }

    @Test("A confirmed pause between different runs can accelerate while both steps retain their length")
    func betweenRuns() {
        let first = step(1, 2)
        let last = step(15, 19, run: "other")
        let result = plan(.accelerated, steps: [first, last])
        #expect(result.edits == [
            .init(source: 3_000_000_000..<14_000_000_000, output: 3_000_000_000..<5_750_000_000),
        ])
        #expect(result.mappedSteps([first, last]) == [
            .init(step: first, source: 1_000_000_000..<2_000_000_000, output: 1_000_000_000..<2_000_000_000),
            .init(step: last, source: 15_000_000_000..<19_000_000_000, output: 6_750_000_000..<10_750_000_000),
        ])
    }

    @Test("The failure lead starts before the operation, even if evidence collection took time", arguments: [
        (VideoScenarioStep.Outcome.failed, false),
        (.cancelled, false),
        (.passed, true),
    ])
    func scenarioFailure(outcome: VideoScenarioStep.Outcome, uncertain: Bool) {
        let operation = step(10, 13, outcome: outcome, uncertain: uncertain)
        let result = plan(steps: [operation])
        #expect(result.edits.map(\.source) == [
            1_000_000_000..<6_000_000_000, 14_000_000_000..<19_000_000_000,
        ])
    }

    @Test("A run-level failure can have no tool, index or elapsed time")
    func runFailure() {
        let failure = step(10, 10, index: nil, outcome: .failed)
        let result = plan(steps: [failure])
        #expect(result.mappedSteps([failure]) == [
            .init(step: failure, source: 10_000_000_000..<10_000_000_000, output: 5_000_000_000..<5_000_000_000),
        ])
    }

    @Test("An unedited video keeps the partial steps at both recording boundaries")
    func partialSteps() {
        let first = step(0, 2, partial: true)
        let last = step(15, 20, index: 1, outcome: .incomplete, partial: true)
        let steps = [first, last]
        let original = plan(.original, steps: steps)
        #expect(plan(steps: steps) == original)
        #expect(original.mappedSteps(steps) == [
            .init(step: first, source: 0..<2_000_000_000, output: 0..<2_000_000_000),
            .init(step: last, source: 15_000_000_000..<20_000_000_000, output: 15_000_000_000..<20_000_000_000),
        ])
    }

    @Test("Invalid observations disable editing and produce no invented step times")
    func invalidSteps() {
        let valid = step(10, 11)
        let steps = [
            step(8, 7), step(19, 21), step(1, 2, run: ""), step(1, 2, index: -1),
            VideoScenarioStep(
                runID: "example", index: 1, tool: "tap arguments", outcome: .passed,
                partial: false, effectUncertain: false, startNanoseconds: 0, endNanoseconds: second
            ),
            VideoScenarioStep(
                runID: "example", index: 1, tool: nil, outcome: .passed,
                partial: false, effectUncertain: false, startNanoseconds: 0, endNanoseconds: second
            ),
        ]
        for invalid in steps {
            let result = plan(steps: [valid, invalid])
            #expect(result.edits == [])
            #expect(result.mappedSteps([valid, invalid]).map(\.step) == [valid])
        }
        #expect(plan().mappedSteps([valid]) == [])
    }

    @Test("The recording stores only the step identity, outcome and observed times")
    func scenarioEncoding() throws {
        let record = step(1, 2, outcome: .failed, uncertain: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(record)
        let expected = """
        {"effectUncertain":true,"endNanoseconds":2000000000,"index":0,"outcome":"failed",\
        "partial":false,"runID":"example","startNanoseconds":1000000000,"tool":"tap"}
        """
        #expect(encoded == Data(expected.utf8))
        #expect(try JSONDecoder().decode(VideoScenarioStep.self, from: encoded) == record)
        let invalid = expected.replacingOccurrences(of: "failed", with: "unknown")
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(VideoScenarioStep.self, from: Data(invalid.utf8))
        }
    }
}
