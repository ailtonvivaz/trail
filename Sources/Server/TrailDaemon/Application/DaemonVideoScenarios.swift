import TrailRuntime
import TrailWorkspace

/// A device runs one Scenario at a time. Keep just the observed transitions on the
/// recording clock, without copying titles, arguments, error messages or evidence.
struct DaemonVideoScenarios: Sendable {
    private struct Open: Sendable {
        let index: Int
        let tool: String
        let start: UInt64
        let partial: Bool
    }

    private var completed: [VideoScenarioStep] = []
    private var currentID: String?
    private var open: Open?
    private var lastIndex = -1
    private var finished = false

    /// The end of a step includes collecting its evidence. A later publication of
    /// the Run's final verdict must not extend or repeat the last step.
    mutating func observe(_ run: ScenarioRun, at time: UInt64, joining: Bool = false) {
        if joining, run.isFinished || currentID != nil { return }
        if currentID != run.id {
            if let pending = incomplete(through: time) { completed.append(pending) }
            open = nil
            currentID = run.id
            finished = false
            lastIndex = -1
        }
        guard !finished else { return }

        if let step = run.steps.last(where: { $0.verdict == .passed || $0.verdict == .failed }),
           step.index > lastIndex {
            if !joining {
                let start = open?.index == step.index ? open : nil
                let outcome: VideoScenarioStep.Outcome = if step.verdict == .passed {
                    .passed
                } else if run.verdict == .cancelled || step.code == TrailErrorCode.cancelled.rawValue {
                    .cancelled
                } else {
                    .failed
                }
                // Cancellation can be observed before the executor starts this step.
                // No earlier portion of the recording belongs to that operation.
                let neverStarted = outcome == .cancelled && start == nil && step.durationMilliseconds == nil
                completed.append(VideoScenarioStep(
                    runID: run.id, index: step.index, tool: step.tool, outcome: outcome,
                    partial: start?.partial ?? !neverStarted, effectUncertain: step.effectUncertain == true,
                    startNanoseconds: min(time, start?.start ?? (neverStarted ? time : 0)), endNanoseconds: time
                ))
            }
            lastIndex = step.index
            open = nil
        }
        if let step = run.steps.first(where: { $0.verdict == .running }),
           step.index > lastIndex, step.index != open?.index {
            open = Open(index: step.index, tool: step.tool, start: joining ? 0 : time, partial: joining)
        }
        guard run.isFinished else { return }
        finished = true
        if let pending = incomplete(through: time) { completed.append(pending) }
        open = nil
        // A refusal before any step, or cancellation after the last successful step.
        if (run.verdict == .failed || run.verdict == .cancelled),
           !run.steps.contains(where: { $0.verdict == .failed }) {
            completed.append(VideoScenarioStep(
                runID: run.id, index: nil, tool: nil, outcome: run.verdict == .cancelled ? .cancelled : .failed,
                partial: false, effectUncertain: false, startNanoseconds: time, endNanoseconds: time
            ))
        }
    }

    func steps(through duration: UInt64) -> [VideoScenarioStep] {
        var result = completed.compactMap { step -> VideoScenarioStep? in
            guard step.startNanoseconds <= duration else { return nil }
            guard step.endNanoseconds > duration else { return step }
            return VideoScenarioStep(
                runID: step.runID, index: step.index, tool: step.tool, outcome: .incomplete,
                partial: true, effectUncertain: step.effectUncertain,
                startNanoseconds: step.startNanoseconds, endNanoseconds: duration
            )
        }
        if let pending = incomplete(through: duration) { result.append(pending) }
        return result
    }

    private func incomplete(through duration: UInt64) -> VideoScenarioStep? {
        guard let currentID, let open, open.start <= duration else { return nil }
        return VideoScenarioStep(
            runID: currentID, index: open.index, tool: open.tool, outcome: .incomplete,
            partial: true, effectUncertain: false, startNanoseconds: open.start, endNanoseconds: duration
        )
    }
}
