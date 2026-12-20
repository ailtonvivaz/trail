import TrailVideoTiming

/// The time map for one export. Both clocks start at zero and count nanoseconds.
/// Only changed intervals need entries. Between them, both clocks advance at the same rate.
public struct VideoEditPlan: Hashable, Sendable {
    public static let defaultMinimumPause: UInt64 = 2_000_000_000
    public static let defaultContext: UInt64 = 500_000_000
    public static let defaultBeforeFailure: UInt64 = 10_000_000_000
    /// Longest gap between decoded pictures that can corroborate a confirmed pause.
    public static let maximumSampleGap: UInt64 = 1_000_000_000
    private static let minimumEventContext: UInt64 = 500_000_000

    public enum Mode: String, Codable, Hashable, Sendable {
        case original
        case smart
        case accelerated
        case highlights
    }

    public enum Sensitivity: String, Codable, Hashable, Sendable {
        case balanced
        case strict
    }

    public typealias Edit = VideoTimeMap.Edit
    public let timeMap: VideoTimeMap
    public var duration: UInt64 { timeMap.duration }
    public var edits: [Edit] { timeMap.edits }
    public var outputDuration: UInt64 { timeMap.outputDuration }

    public func outputTime(_ source: UInt64) -> UInt64? { timeMap.outputTime(source) }
    public func sourceTime(_ output: UInt64) -> UInt64? { timeMap.sourceTime(output) }

    public init(duration: UInt64) {
        timeMap = VideoTimeMap(duration: duration)
    }

    static func isGesture(_ kind: InputActionKind) -> Bool {
        switch kind {
        case .tap, .doubleTap, .longPress, .swipe, .drag, .pinch, .multiTouch: true
        default: false
        }
    }

    /// A command to the screen reader (move, activate, escape) bounds a pause like a gesture.
    public static let screenReaderAction = "screenReader"

    /// An automatic interval belongs to a single pair of consecutive gestures.
    /// A missing action from a partial timeline must not join two such pairs.
    public static func boundedByGestures(
        _ pauses: [Range<UInt64>], events: [ScreenVideoEvent], duration: UInt64
    ) -> Bool {
        var actions = events.filter { $0.kind == .action }.sorted { $0.t < $1.t }[...]
        func gesture(_ event: ScreenVideoEvent?) -> Bool {
            guard let event, event.t <= duration, let action = event.action else { return false }
            if action.name == "touch" { return !action.points.isEmpty }
            if action.name == screenReaderAction { return true }
            return InputActionKind(rawValue: action.name).map(isGesture) == true
        }
        for pause in pauses {
            var preceding: ScreenVideoEvent?
            while let first = actions.first, first.t < pause.lowerBound {
                preceding = actions.removeFirst()
            }
            guard gesture(preceding), let next = actions.first, next.t > pause.upperBound,
                  gesture(next) else { return false }
        }
        return !pauses.isEmpty
    }

    /// Only a confirmed pause by a person or an agent permits an edit. A still picture, sparse
    /// samples and the time between two actions say nothing about what the app was doing.
    /// Unclassified sound can include speech throughout the recording.
    public init(
        duration: UInt64,
        mode: Mode,
        confirmedPauses: [Range<UInt64>],
        restored: [Range<UInt64>],
        failures: [UInt64],
        minimumPause: UInt64,
        context: UInt64,
        beforeFailure: UInt64,
        protected: [Range<UInt64>],
        events: [ScreenVideoEvent],
        hasAudio: Bool,
        soundShowsSpeech: Bool = false,
        scenarioSteps: [VideoScenarioStep] = [],
        visualActivity: [Range<UInt64>] = []
    ) {
        guard mode != .original, !hasAudio, !confirmedPauses.isEmpty, duration > 0 else {
            timeMap = VideoTimeMap(duration: duration)
            return
        }
        // Highlights trims more of the wait while keeping the full context of recorded events.
        let margin = max(1, mode == .highlights ? context / 2 : context)
        // Measure the uninterrupted pause first, then fit the edit inside the
        // available context. Otherwise a shorter margin in Highlights could
        // disqualify a pause that Smart accepts between the very same events.
        var keep = restored + visualActivity
        var contextWindows: [Range<UInt64>] = []
        func preserve(_ range: Range<UInt64>, lead: UInt64 = 0, fullContext: Bool = true) {
            let padding = max(fullContext ? context : margin, Self.minimumEventContext)
            let start = min(duration, range.lowerBound)
            let end = min(duration, range.upperBound)
            keep.append(start ..< end)
            let before = max(padding, lead)
            contextWindows.append((start - min(start, before)) ..< (end + min(duration - end, padding)))
        }
        // Highlights uses the shorter margin around visual changes. Explicit
        // interactions, speech and failures still retain the full context.
        for range in protected { preserve(range, fullContext: false) }
        for failure in failures {
            preserve(failure ..< failure, lead: beforeFailure)
        }
        // Evidence collection and transitions between steps belong to the run.
        // Separate runs leave the intervening time eligible for confirmed pauses.
        var runs: [String: Range<UInt64>] = [:]
        for step in scenarioSteps {
            guard let interval = step.interval(in: duration) else {
                timeMap = VideoTimeMap(duration: duration)
                return
            }
            let run = runs[step.runID] ?? interval
            runs[step.runID] = min(run.lowerBound, interval.lowerBound) ..< max(run.upperBound, interval.upperBound)
            if step.outcome == .failed || step.outcome == .cancelled || step.effectUncertain {
                // The result can arrive after evidence collection. Keep the lead
                // before the operation that failed, even if it took a long time.
                preserve(interval, lead: beforeFailure)
            }
        }
        for run in runs.values { preserve(run) }
        for event in events {
            guard let range = Self.activity(event, duration: duration, soundShowsSpeech: soundShowsSpeech) else {
                timeMap = VideoTimeMap(duration: duration)
                return
            }
            preserve(range)
        }

        let pauses = Self.merged(confirmedPauses.filter { !$0.isEmpty && $0.upperBound <= duration })
        let stable = Self.subtract(Self.merged(keep), from: pauses)
        let interiors = stable.compactMap { range -> Range<UInt64>? in
            let length = range.upperBound - range.lowerBound
            guard length >= minimumPause, margin <= (length - 1) / 2 else { return nil }
            return (range.lowerBound + margin) ..< (range.upperBound - margin)
        }
        timeMap = VideoTimeMap(
            duration: duration,
            sections: Self.subtract(Self.merged(contextWindows), from: interiors),
            accelerated: mode == .accelerated
        )
    }

    /// Both lists are ordered. Even an event with no duration splits a pause.
    private static func subtract(
        _ exclusions: [Range<UInt64>], from pauses: [Range<UInt64>]
    ) -> [Range<UInt64>] {
        var result: [Range<UInt64>] = []
        var index = 0
        for pause in pauses {
            var cursor = pause.lowerBound
            while index < exclusions.count, exclusions[index].lowerBound < pause.upperBound {
                let exclusion = exclusions[index]
                if cursor < exclusion.lowerBound { result.append(cursor ..< exclusion.lowerBound) }
                cursor = max(cursor, exclusion.upperBound)
                if cursor >= pause.upperBound { break }
                index += 1
            }
            if cursor < pause.upperBound { result.append(cursor ..< pause.upperBound) }
        }
        return result
    }

    private static func merged(_ ranges: [Range<UInt64>]) -> [Range<UInt64>] {
        var result: [Range<UInt64>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = result.last, last.upperBound >= range.lowerBound {
                result[result.count - 1] = last.lowerBound ..< max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
    }

    /// A point event splits a pause even when its duration is zero.
    /// `soundShowsSpeech`: the recorded sound holds the voice and its audible ranges are
    /// protected, so a speech event with no known end protects only its start.
    private static func activity(
        _ event: ScreenVideoEvent, duration: UInt64, soundShowsSpeech: Bool
    ) -> Range<UInt64>? {
        let start = min(duration, event.t)
        let end: UInt64
        switch event.kind {
        case .action:
            guard let action = event.action else { return nil }
            let milliseconds = max(action.durationMilliseconds ?? 0, action.points.lazy.map(\.ms).max() ?? 0)
            let length = milliseconds.multipliedReportingOverflow(by: 1_000_000)
            guard !length.overflow else { return nil }
            end = start + min(duration - start, length.partialValue)
        case .speech:
            guard let speech = event.speech else { return nil }
            // An estimate for drawing a caption cannot prove when the voice stopped; only the
            // recorded sound can, and its audible ranges already keep the voice.
            end = speech.endT.flatMap { $0 > start ? min(duration, $0) : nil } ?? (soundShowsSpeech ? start : duration)
        case .geometry, .segment, .microphone, .fold, .view:
            end = start
        }
        return start ..< end
    }
}
