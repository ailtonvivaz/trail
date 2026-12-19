/// An observed Scenario step on a recording's monotonic clock. A run-level event
/// has neither an index nor a tool. Only the verb is recorded, never its arguments.
public struct VideoScenarioStep: Codable, Hashable, Sendable {
    public enum Outcome: String, Codable, Hashable, Sendable {
        case passed
        case failed
        case cancelled
        case incomplete
    }

    public let runID: String
    public let index: Int?
    public let tool: String?
    public let outcome: Outcome
    public let partial: Bool
    public let effectUncertain: Bool
    public let startNanoseconds: UInt64
    public let endNanoseconds: UInt64

    public init(
        runID: String,
        index: Int?,
        tool: String?,
        outcome: Outcome,
        partial: Bool,
        effectUncertain: Bool,
        startNanoseconds: UInt64,
        endNanoseconds: UInt64
    ) {
        self.runID = runID
        self.index = index
        self.tool = tool
        self.outcome = outcome
        self.partial = partial
        self.effectUncertain = effectUncertain
        self.startNanoseconds = startNanoseconds
        self.endNanoseconds = endNanoseconds
    }

    /// A step keeps the same length on both clocks. A failure before the first
    /// step can be an instant, represented by two empty ranges.
    public struct Mapped: Codable, Hashable, Sendable {
        public let step: VideoScenarioStep
        public let source: Range<UInt64>
        public let output: Range<UInt64>
    }

    func interval(in duration: UInt64) -> Range<UInt64>? {
        guard !runID.isEmpty, !runID.contains(where: \.isWhitespace),
              startNanoseconds <= endNanoseconds, endNanoseconds <= duration,
              (index == nil) == (tool == nil) else { return nil }
        if let index, let tool {
            guard index >= 0, !tool.isEmpty, !tool.contains(where: \.isWhitespace) else { return nil }
        }
        return startNanoseconds ..< endNanoseconds
    }
}

extension VideoEditPlan {
    /// Preserve observation order, including on an unedited recording. An invalid
    /// interval or one that crosses an unrelated edit has no faithful mapping.
    public func mappedSteps(_ steps: [VideoScenarioStep]) -> [VideoScenarioStep.Mapped] {
        steps.compactMap { step in
            guard let source = step.interval(in: duration),
                  let start = outputTime(source.lowerBound),
                  let end = outputTime(source.upperBound),
                  start <= end, end - start == source.upperBound - source.lowerBound else { return nil }
            return VideoScenarioStep.Mapped(step: step, source: source, output: start ..< end)
        }
    }
}
