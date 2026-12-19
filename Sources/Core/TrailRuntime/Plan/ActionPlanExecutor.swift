import Foundation
import TrailLogging

/// Runs an `ActionPlan` step by step through an `ActionStepPerformer`, which makes each call the way
/// that tool's own call makes it.
///
/// Rules, the same for an agent's batch and a Scenario:
/// - an element step first waits for its target to be `actionable` (a single call acts on the screen
///   it reads and does not wait; in a plan no agent looks between the steps), except a reference
///   (`@e3`), which names an element of the screen already shown and answers `stale_ref` at once;
/// - a target the keyboard still covers after a moment goes to its action, which closes the keyboard
///   where the platform can; where it cannot, the step waits for its target as for any other cover;
/// - an input step without `completion` waits for the screen to settle;
/// - the first failure stops the plan and the steps after it are `skipped`; an input whose effect is
///   uncertain is never sent again;
/// - cancellation (the caller's task) fails the current step as `cancelled` and skips the rest;
/// - secrets never leave in a message.
public struct ActionPlanExecutor: Sendable {
    public static let defaultTimeoutMilliseconds: UInt64 = 10_000
    /// How long a keyboard over the target gets to leave by itself: one the last step closed is gone
    /// well before it.
    static let keyboardLeavesMilliseconds: UInt64 = 1_000

    private static let logger = TrailLogger(.runtime, "action-plan")

    private let performer: any ActionStepPerformer
    private let mask: SecretMask
    private let now: @Sendable () -> Date
    private let uptimeMilliseconds: @Sendable () -> UInt64

    public init(
        performer: any ActionStepPerformer,
        mask: SecretMask = .none,
        now: @escaping @Sendable () -> Date = { Date() },
        uptimeMilliseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds / 1_000_000 }
    ) {
        self.performer = performer
        self.mask = mask
        self.now = now
        self.uptimeMilliseconds = uptimeMilliseconds
    }

    /// The plan as it starts: every step `pending`.
    public func initialResult(_ plan: ActionPlan) -> ActionPlanResult {
        ActionPlanResult(
            verdict: .running,
            startedAt: now(),
            finishedAt: nil,
            stoppedAt: nil,
            steps: plan.steps.map { step in
                ActionPlanStepResult(
                    index: step.index,
                    tool: step.tool,
                    title: step.title,
                    summary: mask.apply(step.summary),
                    verdict: .pending,
                    effectUncertain: false
                )
            },
            synchronization: nil
        )
    }

    /// Runs every step. `observe` gets the result after every change, awaited before the next step
    /// starts (a Scenario captures its evidence there). Never throws: every problem is a step's verdict.
    public func run(
        _ plan: ActionPlan,
        observe: @Sendable (ActionPlanResult) async -> Void = { _ in }
    ) async -> ActionPlanResult {
        var result = initialResult(plan)
        await observe(result)
        // The app the last read screen showed: a step that names none settles on it.
        var application: String?
        for (position, step) in plan.steps.enumerated() {
            if Task.isCancelled {
                fail(&result, at: position, code: ActionPlanStepResult.Code.cancelled, message: "The plan was cancelled.")
                break
            }
            result.steps[position].verdict = .running
            await observe(result)
            let started = uptimeMilliseconds()
            let outcome = await execute(step, application: application)
            application = outcome.synchronization?.terminalSnapshot?.applicationID ?? outcome.application ?? application
            result.steps[position].durationMilliseconds = uptimeMilliseconds() &- started
            result.steps[position].detail = outcome.detail
            if let synchronization = outcome.synchronization {
                result.synchronization = synchronization
            }
            if let failure = outcome.failure {
                result.steps[position].effectUncertain = failure.effectUncertain
                fail(&result, at: position, code: failure.code, message: failure.message)
                Self.logger.info("Plan step failed", [
                    "step": .public(position),
                    "code": .id(failure.code),
                    "message": .private(mask.apply(failure.message)),
                ])
            } else {
                result.steps[position].verdict = .passed
                result.steps[position].note = outcome.note.map(mask.apply)
            }
            await observe(result)
            if result.verdict != .running { break }
        }
        // Cancelled while the last step read its screen: every step ran, but the caller stopped the plan.
        if result.verdict == .running { result.verdict = Task.isCancelled ? .cancelled : .passed }
        if result.synchronization?.terminalSnapshot == nil, result.verdict != .cancelled {
            result.synchronization = await finalScreen() ?? result.synchronization
        }
        result.finishedAt = now()
        await observe(result)
        return result
    }

    // MARK: Steps

    struct Failure: Sendable, Hashable {
        var code: String
        var message: String
        var effectUncertain = false
    }

    struct Outcome: Sendable {
        var failure: Failure?
        var note: String?
        var detail: ActionPlanStepDetail?
        /// The screen this step left, when it read one.
        var synchronization: SynchronizationResult?
        /// The app in focus when the step read the screen before acting.
        var application: String?
    }

    /// `application`: the app the last read screen showed, for a step that names none.
    func execute(_ step: ActionPlanStep, application: String?) async -> Outcome {
        let timeout = step.timeoutMilliseconds ?? Self.defaultTimeoutMilliseconds
        var sent = false
        do {
            switch step.call {
            case let .input(action, completion, scrollIntoView, expectScreenReader):
                var focused = application
                var uncovering: UInt64?
                // A reference (`@e3`) names one element of the screen the caller was shown: it does
                // not come back by waiting, and the action itself answers `stale_ref` at once.
                if case let .element(element) = action, !scrollIntoView, element.query.stableID == nil {
                    let actionable = try await awaitActionable(element, timeout: timeout)
                    if let failure = actionable.failure {
                        return Outcome(failure: failure)
                    }
                    focused = actionable.application ?? focused
                    uncovering = actionable.remainingUnderKeyboard
                }
                let policy = try completion ?? Self.settledPolicy(for: action, focused: focused, timeout: timeout)
                func perform() async throws -> ActionReceipt {
                    let request = try InputActionRequest(
                        actionID: UUID().uuidString.lowercased(),
                        action: action,
                        completion: policy,
                        scrollIntoView: scrollIntoView,
                        expectScreenReader: expectScreenReader
                    )
                    sent = true
                    return try await performer.performInput(request)
                }
                let receipt: ActionReceipt
                do {
                    receipt = try await perform()
                } catch let error as TrailError where Self.isCoveredByKeyboard(error) {
                    // Refused before anything reached the element, so waiting and asking again is safe.
                    guard let uncovering, uncovering > 0, case let .element(element) = action else { throw error }
                    sent = false
                    let waited = try await wait(for: element, timeout: uncovering)
                    if let failure = Self.unmet(waited, element: element, timeout: timeout) {
                        // Still the keyboard: the refusal says what to do about it.
                        if waited.terminal == .timedOut, waited.element?.coveredBy == Self.keyboardCover { throw error }
                        return Outcome(failure: failure)
                    }
                    receipt = try await perform()
                }
                return Outcome(
                    note: Self.settleNote(receipt.synchronization, timeout: timeout),
                    detail: .input(receipt),
                    synchronization: receipt.synchronization
                )
            case let .wait(request):
                let result = try await performer.waitForSynchronization(request)
                return Self.verdict(of: result, request: request, unmetCode: ActionPlanStepResult.Code.syncTimeout)
            case let .assertElement(request):
                let result = try await performer.waitForSynchronization(request)
                return Self.verdict(of: result, request: request, unmetCode: ActionPlanStepResult.Code.assertionFailed)
            case let .scroll(request):
                sent = true
                let result = try await performer.scroll(request)
                var outcome = Outcome(detail: .scroll(result))
                if let until = request.until {
                    if let element = result.element, !element.satisfied {
                        outcome.failure = Failure(
                            code: Self.code(for: element.state),
                            message: "Scrolled \(result.outcome.direction.rawValue) without finding \(until.query.summary): \(Self.explain(element))."
                        )
                    } else if result.element == nil {
                        outcome.failure = Failure(
                            code: TrailErrorCode.targetNotFound.rawValue,
                            message: "Scrolled \(result.outcome.direction.rawValue) without a completed read of \(until.query.summary)."
                        )
                    }
                }
                return outcome
            case let .application(operation):
                sent = true
                let receipt = try await performer.performApplicationOperation(operation)
                let settled = await settleAfter(operation, receipt: receipt, timeout: timeout)
                return Outcome(
                    note: settled.note,
                    detail: .application(receipt, settled: settled.result),
                    synchronization: settled.result
                )
            }
        } catch is CancellationError {
            return Outcome(failure: Self.cancelled(sent: sent, step: step))
        } catch let error as TrailError {
            if error.code == .cancelled {
                return Outcome(failure: Self.cancelled(sent: sent, step: step))
            }
            return Outcome(failure: Failure(
                code: error.code.rawValue,
                message: error.message,
                effectUncertain: sent && Self.isUncertain(error.code)
            ))
        } catch {
            Self.logger.debug("Plan step ended with an unexpected error", ["step": .public(step.index), "error": .error(error)])
            return Outcome(failure: Failure(
                code: TrailErrorCode.internal.rawValue,
                message: Self.message(error),
                effectUncertain: sent
            ))
        }
    }

    struct Readiness: Sendable {
        var failure: Failure?
        /// The app the screen showed.
        var application: String?
        /// Only the keyboard is over the target: what is left of the step's timeout, in milliseconds.
        var remainingUnderKeyboard: UInt64?
    }

    /// The implicit wait before an element step.
    func awaitActionable(_ element: ElementInputAction, timeout: UInt64) async throws -> Readiness {
        // In two parts, so a keyboard that stays over the target does not cost the whole timeout.
        let first = min(timeout, Self.keyboardLeavesMilliseconds)
        var result = try await wait(for: element, timeout: first)
        if result.terminal == .timedOut {
            if result.element?.coveredBy == Self.keyboardCover {
                return Readiness(
                    application: result.terminalSnapshot?.applicationID,
                    remainingUnderKeyboard: timeout - first
                )
            }
            if timeout > first { result = try await wait(for: element, timeout: timeout - first) }
        }
        if let failure = Self.unmet(result, element: element, timeout: timeout) {
            return Readiness(failure: failure)
        }
        return Readiness(application: result.terminalSnapshot?.applicationID)
    }

    /// How a wait and a refusal name the system keyboard as the cover (`ElementQueryResolver`).
    static let keyboardCover = "keyboard"

    static func isCoveredByKeyboard(_ error: TrailError) -> Bool {
        error.code == .targetNotActionable
            && error.details.contains(.init(key: "reason", value: TapRefusalReason.covered))
            && error.details.contains(.init(key: "cause", value: keyboardCover))
    }

    private func wait(for element: ElementInputAction, timeout: UInt64) async throws -> SynchronizationResult {
        let request = try Self.elementWait(
            ElementWaitCondition(query: element.query, until: .actionable),
            application: element.application,
            timeout: timeout
        )
        return try await performer.waitForSynchronization(request)
    }

    /// Why the target was not actionable within the step's `timeout`; nil when it was.
    private static func unmet(
        _ result: SynchronizationResult,
        element: ElementInputAction,
        timeout: UInt64
    ) -> Failure? {
        guard result.terminal != .satisfied else { return nil }
        if let failure = runtimeFailure(result) { return failure }
        let explanation = result.element.map(explain) ?? "no read completed"
        return Failure(
            code: result.element.map { code(for: $0.state) } ?? (result.failureCode ?? .targetNotFound).rawValue,
            message: "\(element.query.summary) was not actionable after \(timeout) ms: \(explanation)."
        )
    }

    /// The settled wait after an application operation: semantic on the launched app, else visual.
    /// The operation already ran, so a wait that cannot read the screen is a note, never a failure.
    func settleAfter(
        _ operation: ActionPlanApplicationOperation,
        receipt: ApplicationOperationReceipt,
        timeout: UInt64
    ) async -> (result: SynchronizationResult?, note: String?) {
        let application: String? = switch operation {
        case .launch, .activate: receipt.applicationID
        default: nil
        }
        do {
            let request = try SynchronizationWaitRequest(
                applicationID: application,
                policy: Self.settledPolicy(application: application, timeout: timeout)
            )
            let result = try await performer.waitForSynchronization(request)
            return (result, Self.settleNote(result, timeout: timeout))
        } catch {
            Self.logger.debug("Settle after an application step failed", ["error": .error(error)])
            return (nil, "The step ran; the screen after it could not be read: \(mask.apply(Self.message(error)))")
        }
    }

    /// The screen when the last step that ran did not read it (a scroll, a failure before reading).
    func finalScreen() async -> SynchronizationResult? {
        do {
            return try await performer.waitForSynchronization(SynchronizationWaitRequest(
                policy: Self.settledPolicy(application: nil, timeout: 3_000)
            ))
        } catch {
            Self.logger.debug("Final screen of the plan not read", ["error": .error(error)])
            return nil
        }
    }

    // MARK: Verdicts

    static func verdict(
        of result: SynchronizationResult,
        request: SynchronizationWaitRequest,
        unmetCode: String
    ) -> Outcome {
        var outcome = Outcome(detail: .synchronization(result), synchronization: result)
        // An element wait is met when its condition held; a screen wait when the screen settled or changed.
        let met: Set<SynchronizationTerminal> = request.element == nil ? [.settled, .changed] : [.satisfied]
        guard !met.contains(result.terminal) else { return outcome }
        if let failure = runtimeFailure(result) {
            outcome.failure = failure
            return outcome
        }
        let timeout = request.policy.timeoutMilliseconds
        if let condition = request.element {
            let expectation = switch condition.until {
            case .appears: "to appear"
            case .disappears: "to disappear"
            case .actionable: "to be actionable"
            case .hasText: "to show \"\(condition.text ?? "")\""
            }
            let explanation = result.element.map(explain) ?? "no read completed"
            outcome.failure = Failure(
                code: unmetCode,
                message: "Expected \(condition.query.summary) \(expectation) within \(timeout) ms: \(explanation)."
            )
        } else {
            outcome.failure = Failure(code: unmetCode, message: "The screen did not settle within \(timeout) ms.")
        }
        return outcome
    }

    func fail(_ result: inout ActionPlanResult, at position: Int, code: String, message: String) {
        result.steps[position].verdict = .failed
        result.steps[position].code = code
        result.steps[position].message = mask.apply(message)
        result.verdict = code == ActionPlanStepResult.Code.cancelled ? .cancelled : .failed
        result.stoppedAt = position
        for later in (position + 1) ..< result.steps.count where result.steps[later].verdict == .pending {
            result.steps[later].verdict = .skipped
        }
    }

    static func cancelled(sent: Bool, step: ActionPlanStep) -> Failure {
        let input: Bool = switch step.call {
        case .input, .scroll, .application: true
        case .wait, .assertElement: false
        }
        return Failure(code: ActionPlanStepResult.Code.cancelled, message: "The plan was cancelled.", effectUncertain: sent && input)
    }

    /// An error after the input left: the device may have it.
    static func isUncertain(_ code: TrailErrorCode) -> Bool {
        switch code {
        case .actionOutcomeUnknown, .sessionStale, .timeout, .applicationCrashed, .applicationNotResponding, .runnerUnavailable:
            true
        default:
            false
        }
    }

    // MARK: Policies

    /// The default completion of an input step: settled on an app's accessibility tree (the one the
    /// step names, else the one in focus when the screen was last read), else on the screen image.
    /// The image never settles while a text cursor blinks, so the tree is preferred whenever an app is known.
    static func settledPolicy(
        for action: InputAction,
        focused: String?,
        timeout: UInt64
    ) throws -> InputCompletionPolicy {
        var application = focused
        if case let .element(element) = action, case let .identifier(identifier) = element.application {
            application = identifier
        }
        return try settledPolicy(application: application, timeout: timeout)
    }

    static func settledPolicy(application: String?, timeout: UInt64) throws -> InputCompletionPolicy {
        try InputCompletionPolicy(
            mode: .settled,
            signal: application == nil ? .visual : .semantic,
            applicationID: application,
            timeoutMilliseconds: timeout,
            pollIntervalMilliseconds: min(100, timeout),
            quietWindowMilliseconds: min(300, timeout)
        )
    }

    static func elementWait(
        _ condition: ElementWaitCondition,
        application: ApplicationTarget,
        timeout: UInt64
    ) throws -> SynchronizationWaitRequest {
        var applicationID: String?
        if case let .identifier(identifier) = application { applicationID = identifier }
        return try SynchronizationWaitRequest(
            applicationID: applicationID,
            policy: InputCompletionPolicy(
                mode: .element,
                applicationID: applicationID,
                timeoutMilliseconds: timeout,
                pollIntervalMilliseconds: min(100, timeout),
                quietWindowMilliseconds: min(300, timeout)
            ),
            element: condition
        )
    }

    static func settleNote(_ result: SynchronizationResult?, timeout: UInt64) -> String? {
        switch result?.terminal {
        case .timedOut?:
            "The screen did not settle within \(timeout) ms."
        case .failed?:
            "The step ran; the screen after it could not be read (\(result?.failureCode?.rawValue ?? TrailErrorCode.internal.rawValue))."
        default:
            nil
        }
    }

    /// The wait could not read the screen (app gone, Session lost): a runtime failure with its own
    /// code, never an unmet condition.
    static func runtimeFailure(_ result: SynchronizationResult) -> Failure? {
        // A timeout can retain an older sighting when the last read failed.
        let unreadable = result.mode == .element && result.terminal == .timedOut
            && (result.element == nil || result.failureCode != nil)
        guard result.terminal == .failed || unreadable else { return nil }
        let code = result.failureCode ?? (unreadable ? .timeout : .internal)
        return Failure(code: code.rawValue, message: "The wait could not read the screen (\(code.rawValue)).")
    }

    static func code(for state: ElementWaitState) -> String {
        switch state {
        case .notFound, .offscreen: TrailErrorCode.targetNotFound.rawValue
        case .ambiguous: TrailErrorCode.targetAmbiguous.rawValue
        case .systemOverlay: TrailErrorCode.systemOverlayPresent.rawValue
        case .disabled, .moving, .covered, .textMismatch, .present, .actionable: TrailErrorCode.targetNotActionable.rawValue
        }
    }

    /// Why an element never qualified, from the wait's last read.
    static func explain(_ outcome: ElementWaitOutcome) -> String {
        var text = "last seen \(outcome.state.rawValue)"
        if outcome.candidateCount > 1 { text += ", \(outcome.candidateCount) candidates" }
        if let coveredBy = outcome.coveredBy { text += ", covered by \(coveredBy)" }
        if let systemOwner = outcome.systemOwner { text += ", system surface \(systemOwner) on top" }
        return text
    }

    /// What a result says of an error. A system error may name files on this Mac and a result can
    /// reach a paired device, so only its domain and code go in; the log has the rest.
    package static func message(_ error: any Error) -> String {
        if let error = error as? TrailError { return error.message }
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }
}
