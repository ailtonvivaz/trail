import Crypto
import Foundation
import TrailLogging
import TrailRuntime

/// Runs a Scenario step by step on one Session (the caller holds one owner/lease from
/// the first step to the last). The Run is written to the store and handed to `observe` after
/// every change, so `run.json` and the `scenarioRun` topic always say the same.
///
/// Rules, from the Node `.trailscn` replay and the study (§5.4, §5.5):
/// - an element action first waits for its target to be `actionable` (the resolver acts on the
///   snapshot it reads and does not wait), then acts with `completion: settled`;
/// - `waitFor` is synchronization (`sync_timeout`), `assert*` is the promised check
///   (`assertion_failed`): same engine, different verdict;
/// - the first failure stops the Run; the steps after it are `skipped`;
/// - every executed step leaves a screenshot and a perception snapshot; missing evidence is logged
///   and noted, never a failure.
public struct ScenarioRunner: Sendable {
    public struct Request: Sendable {
        public var runID: String
        public var scenario: Scenario
        public var fileName: String
        public var source: String
        public var environment: ScenarioEnvironment
        public var device: ScenarioRun.Device

        public init(
            runID: String,
            scenario: Scenario,
            fileName: String,
            source: String,
            environment: ScenarioEnvironment,
            device: ScenarioRun.Device
        ) {
            self.runID = runID
            self.scenario = scenario
            self.fileName = fileName
            self.source = source
            self.environment = environment
            self.device = device
        }
    }

    private static let logger = TrailLogger(.workspace, "scenario-run")

    public let store: ScenarioRunStore
    private let now: @Sendable () -> Date

    public init(store: ScenarioRunStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.now = now
    }

    /// The Run as it starts: every step `pending`. The caller publishes it before `run`.
    public func initialRun(_ request: Request) -> ScenarioRun {
        let mask = request.environment.mask
        return ScenarioRun(
            id: request.runID,
            scenario: .init(name: request.scenario.name, fileName: request.fileName, sha256: Self.sha256(request.source)),
            device: request.device,
            app: request.scenario.app,
            startedAt: now(),
            finishedAt: nil,
            verdict: .running,
            error: nil,
            steps: request.scenario.steps.enumerated().map { index, step in
                ScenarioRunStep(
                    index: index,
                    id: step.id,
                    title: step.title,
                    verb: step.action.verb,
                    summary: mask.apply(Self.summary(step.action)),
                    line: step.position?.line,
                    column: step.position?.column,
                    verdict: .pending
                )
            }
        )
    }

    /// Runs every step and returns the finished Run. Cancellation (the Run's task) fails the
    /// current step as `cancelled` and still writes the Run.
    public func run(
        _ request: Request,
        access: DeviceSessionAccess,
        observe: @Sendable (ScenarioRun) async -> Void
    ) async -> ScenarioRun {
        var run = initialRun(request)
        let mask = request.environment.mask
        do throws(TrailError) {
            guard request.device.id == access.deviceID.rawValue else {
                throw TrailError(code: .deviceChanged, message: "The device changed before the Run started.")
            }
            try ScenarioEffects(request.scenario).requireConfirmation(on: access.deviceID)
        } catch {
            run.error = .init(code: error.code.rawValue, message: mask.apply(error.message))
            run.verdict = .failed
            run.finishedAt = now()
            skipRemaining(&run, from: 0)
            await observe(run)
            return run
        }
        do {
            _ = try store.prepare(runID: run.id)
        } catch {
            Self.logger.error("Run folder could not be created", ["run": .id(run.id), "error": .error(error)])
            run.error = .init(code: TrailErrorCode.internal.rawValue, message: "Could not create the Run folder: \(error)")
            run.verdict = .failed
            run.finishedAt = now()
            skipRemaining(&run, from: 0)
            await publish(run, observe)
            return run
        }
        if let platform = request.scenario.platform, platform != request.device.platform {
            run.error = .init(
                code: TrailErrorCode.invalidArgument.rawValue,
                message: "The scenario is for \(platform.rawValue); the device is \(request.device.platform.rawValue)."
            )
            run.verdict = .failed
            run.finishedAt = now()
            skipRemaining(&run, from: 0)
            await publish(run, observe)
            return run
        }
        await publish(run, observe)

        for (index, step) in request.scenario.steps.enumerated() {
            if Task.isCancelled {
                run.steps[index].verdict = .failed
                run.steps[index].code = ScenarioRunStep.Code.cancelled
                run.steps[index].message = "The Run was cancelled."
                run.verdict = .cancelled
                skipRemaining(&run, from: index + 1)
                break
            }
            run.steps[index].verdict = .running
            await publish(run, observe)

            let started = DispatchTime.now().uptimeNanoseconds
            let outcome = await execute(
                step,
                scenario: request.scenario,
                platform: request.device.platform,
                values: request.environment.values,
                access: access
            )
            run.steps[index].durationMilliseconds = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            run.steps[index].resolved = outcome.resolved
            run.steps[index].evidence = await evidence(
                runID: run.id,
                index: index,
                app: request.scenario.app,
                mask: mask,
                access: access
            )
            switch outcome.failure {
            case nil:
                run.steps[index].verdict = .passed
                run.steps[index].message = outcome.note.map(mask.apply)
            case let failure?:
                run.steps[index].verdict = .failed
                run.steps[index].code = failure.code
                run.steps[index].message = mask.apply(failure.message)
                run.verdict = failure.code == ScenarioRunStep.Code.cancelled ? .cancelled : .failed
                Self.logger.info("Scenario step failed", [
                    "run": .id(run.id),
                    "step": .public(index),
                    "code": .id(failure.code),
                    "message": .private(mask.apply(failure.message)),
                ])
                skipRemaining(&run, from: index + 1)
            }
            await publish(run, observe)
            if run.verdict != .running { break }
        }
        if run.verdict == .running { run.verdict = .passed }
        run.finishedAt = now()
        await publish(run, observe)
        return run
    }

    // MARK: Steps

    struct Outcome {
        var failure: ScenarioRun.Failure?
        var resolved: ScenarioRunStep.Resolved?
        /// Something worth telling about a passed step (a settle that timed out).
        var note: String?
    }

    func execute(
        _ step: ScenarioStep,
        scenario: Scenario,
        platform: DevicePlatform,
        values: [String: String],
        access: DeviceSessionAccess
    ) async -> Outcome {
        let timeout = step.timeout ?? .default
        do {
            switch step.action {
            case let .launch(app, clearState, relaunch):
                if clearState { _ = try await access.clearApplicationData(app ?? scenario.app) }
                let launched = app ?? scenario.app
                _ = try await access.launchApplication(
                    launched,
                    options: ApplicationLaunchOptions(relaunch: relaunch)
                )
                // The launch returns while the system still animates the app in: the step ends
                // when the app is in front and still, like every other action.
                return try await settle(app: launched, timeout: timeout, access: access)
            case let .terminate(app):
                _ = try await access.terminateApplication(app ?? scenario.app)
                return try await settle(app: nil, timeout: timeout, access: access)
            case let .clearData(app):
                _ = try await access.clearApplicationData(app ?? scenario.app)
                return try await settle(app: nil, timeout: timeout, access: access)
            case let .openUrl(text):
                let raw = try text.resolved(values)
                guard let url = URL(string: raw), url.scheme != nil else {
                    return Outcome(failure: .init(code: TrailErrorCode.invalidArgument.rawValue, message: "\"\(raw)\" is not a URL."))
                }
                _ = try await access.openURL(url)
                // The URL may open another app: settle on the screen, not on the Scenario's app.
                return try await settle(app: nil, timeout: timeout, access: access)
            case let .tap(query), let .doubleTap(query), let .longPress(query, _), let .fill(query, _),
                 let .clear(query), let .type(query?, _):
                let elementQuery = try query.elementQuery(values)
                if let failure = try await awaitActionable(elementQuery, app: scenario.app, timeout: timeout, access: access) {
                    return Outcome(failure: failure)
                }
                return try await perform(
                    .element(elementAction(step.action, query: elementQuery, app: scenario.app, values: values)),
                    app: scenario.app,
                    timeout: timeout,
                    access: access
                )
            case let .type(nil, text):
                return try await perform(.physical(.typeFocused(text: text.resolved(values))), app: scenario.app, timeout: timeout, access: access)
            case let .pressKey(key):
                return try await perform(.physical(.pressKey(key)), app: scenario.app, timeout: timeout, access: access)
            case .back:
                // Android has a system Back; iOS only approximates it with an edge swipe that must
                // produce an observable change (same rule as ScreenStreamController).
                return try await perform(
                    .physical(.back(bestEffort: platform == .iOS)),
                    app: scenario.app,
                    timeout: timeout,
                    access: access
                )
            case .home:
                return try await perform(.physical(.home), app: nil, timeout: timeout, access: access)
            case let .swipe(from, to, duration):
                return try await perform(
                    .physical(.swipe(from: from, to: to, duration: duration ?? InputDuration(milliseconds: 300))),
                    app: scenario.app,
                    timeout: timeout,
                    access: access
                )
            case let .scroll(until, direction, within, maxSwipes):
                let result = try await access.scroll(ScrollRequest(
                    applicationID: scenario.app,
                    until: until?.condition(values),
                    direction: direction,
                    within: within?.elementQuery(values),
                    maxSwipes: maxSwipes ?? ScrollRequest.defaultMaxSwipes,
                    timeoutMilliseconds: step.timeout?.milliseconds ?? ScrollRequest.defaultTimeoutMilliseconds
                ))
                if until != nil, result.element == nil {
                    return Outcome(failure: .init(
                        code: TrailErrorCode.targetNotFound.rawValue,
                        message: "Scrolled \(direction.rawValue) without a completed read of \(until.map { Self.describe($0.query) } ?? "the target")."
                    ))
                }
                if let element = result.element, !element.satisfied {
                    return Outcome(failure: .init(
                        code: Self.code(for: element.state),
                        message: "Scrolled \(direction.rawValue) without finding \(until.map { Self.describe($0.query) } ?? "the target"): \(Self.explain(element))."
                    ))
                }
                return Outcome()
            case let .waitFor(wait):
                return try await check(wait.condition(values), app: scenario.app, timeout: timeout, failureCode: ScenarioRunStep.Code.syncTimeout, access: access)
            case let .assertVisible(query):
                return try await check(
                    ElementWaitCondition(query: query.elementQuery(values), until: .appears),
                    app: scenario.app, timeout: timeout, failureCode: ScenarioRunStep.Code.assertionFailed, access: access
                )
            case let .assertNotVisible(query):
                return try await check(
                    ElementWaitCondition(query: query.elementQuery(values), until: .disappears),
                    app: scenario.app, timeout: timeout, failureCode: ScenarioRunStep.Code.assertionFailed, access: access
                )
            case let .assertText(query, text):
                return try await check(
                    ElementWaitCondition(query: query.elementQuery(values), until: .hasText, text: text.resolved(values)),
                    app: scenario.app, timeout: timeout, failureCode: ScenarioRunStep.Code.assertionFailed, access: access
                )
            }
        } catch is CancellationError {
            return Outcome(failure: .init(code: ScenarioRunStep.Code.cancelled, message: "The Run was cancelled."))
        } catch let error as TrailError {
            if error.code == .cancelled {
                return Outcome(failure: .init(code: ScenarioRunStep.Code.cancelled, message: "The Run was cancelled."))
            }
            return Outcome(failure: .init(code: error.code.rawValue, message: error.message))
        } catch {
            return Outcome(failure: .init(code: TrailErrorCode.internal.rawValue, message: "\(error)"))
        }
    }

    func elementAction(_ action: ScenarioAction, query: ElementQuery, app: String, values: [String: String]) throws -> ElementInputAction {
        let application = try ApplicationTarget(identifier: app)
        switch action {
        case .tap: return .tap(application: application, query: query)
        case .doubleTap: return .doubleTap(application: application, query: query)
        case let .longPress(_, duration):
            return try .longPress(application: application, query: query, duration: duration ?? InputDuration(milliseconds: 1000))
        case let .fill(_, text): return try .fill(application: application, query: query, text: text.resolved(values))
        case .clear: return .fill(application: application, query: query, text: "")
        case let .type(_, text): return try .type(application: application, query: query, text: text.resolved(values))
        default:
            throw TrailError(code: .internal, message: "Not an element action: \(action.verb.rawValue).")
        }
    }

    /// The implicit wait before an element action. `nil` = actionable.
    func awaitActionable(
        _ query: ElementQuery,
        app: String,
        timeout: ScenarioTimeout,
        access: DeviceSessionAccess
    ) async throws -> ScenarioRun.Failure? {
        let result = try await access.waitForSynchronization(
            Self.elementWait(ElementWaitCondition(query: query, until: .actionable), app: app, timeout: timeout)
        )
        guard result.terminal != .satisfied else { return nil }
        if let failure = Self.runtimeFailure(result) { return failure }
        let explanation = result.element.map(Self.explain) ?? "no read completed"
        return .init(
            code: result.element.map { Self.code(for: $0.state) } ?? (result.failureCode ?? .targetNotFound).rawValue,
            message: "\(query.summary) was not actionable after \(timeout): \(explanation)."
        )
    }

    func check(
        _ condition: ElementWaitCondition,
        app: String,
        timeout: ScenarioTimeout,
        failureCode: String,
        access: DeviceSessionAccess
    ) async throws -> Outcome {
        let result = try await access.waitForSynchronization(Self.elementWait(condition, app: app, timeout: timeout))
        guard result.terminal != .satisfied else { return Outcome() }
        if let failure = Self.runtimeFailure(result) { return Outcome(failure: failure) }
        let explanation = result.element.map(Self.explain) ?? "no read completed"
        let expectation = switch condition.until {
        case .appears: "to appear"
        case .disappears: "to disappear"
        case .actionable: "to be actionable"
        case .hasText: "to show \"\(condition.text ?? "")\""
        }
        return Outcome(failure: .init(
            code: failureCode,
            message: "Expected \(condition.query.summary) \(expectation) within \(timeout): \(explanation)."
        ))
    }

    func perform(_ action: InputAction, app: String?, timeout: ScenarioTimeout, access: DeviceSessionAccess) async throws -> Outcome {
        let completion = try Self.settledPolicy(app: app, timeout: timeout)
        let receipt = try await access.performInput(InputActionRequest(
            actionID: UUID().uuidString.lowercased(),
            action: action,
            completion: completion
        ))
        var outcome = Outcome()
        if let resolution = receipt.resolution {
            outcome.resolved = .init(point: resolution.point, frameInScreenPoints: resolution.frameInScreenPoints)
        }
        outcome.note = Self.settleNote(receipt.synchronization, timeout: timeout)
        return outcome
    }

    /// The settled wait after an action that is not input (launch, terminate, clear data, open
    /// URL): semantic on `app` when given, else visual. Not settling is a note, as for input.
    /// The action already ran, so a wait that cannot read the screen is a note, never a failure.
    func settle(app: String?, timeout: ScenarioTimeout, access: DeviceSessionAccess) async throws -> Outcome {
        let request = try SynchronizationWaitRequest(
            applicationID: app,
            policy: Self.settledPolicy(app: app, timeout: timeout)
        )
        do {
            return Outcome(note: Self.settleNote(try await access.waitForSynchronization(request), timeout: timeout))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.logger.debug("Settle after a lifecycle step failed", ["error": .error(error)])
            return Outcome(note: "The action ran, but reading the screen after it failed (\(Self.message(error))).")
        }
    }

    static func settleNote(_ result: SynchronizationResult?, timeout: ScenarioTimeout) -> String? {
        switch result?.terminal {
        case .timedOut?:
            "The screen did not settle within \(timeout)."
        case .failed?:
            "The action ran, but reading the screen after it failed (\(result?.failureCode?.rawValue ?? TrailErrorCode.internal.rawValue))."
        default:
            nil
        }
    }

    // MARK: Evidence

    func evidence(
        runID: String,
        index: Int,
        app: String,
        mask: ScenarioSecretMask,
        access: DeviceSessionAccess
    ) async -> ScenarioRunStep.Evidence {
        var evidence = ScenarioRunStep.Evidence()
        var problems: [String] = []
        let prefix = String(format: "%03d", index)
        do {
            let capture = try await access.captureScreenshot()
            evidence.screenshot = try store.writeEvidence(capture.png, runID: runID, name: "\(prefix)-screenshot.png")
        } catch {
            Self.logger.debug("Step screenshot not captured", ["run": .id(runID), "step": .public(index), "error": .error(error)])
            problems.append("screenshot: \(Self.message(error))")
        }
        do {
            let snapshot = try await access.capturePerceptionSnapshot(PerceptionRequest(applicationID: app))
            // A field filled with a secret shows its value in the tree: mask it like the rest.
            let json = String(decoding: try ScenarioRunStore.encoder().encode(snapshot), as: UTF8.self)
            evidence.snapshot = try store.writeEvidence(
                Data(mask.apply(json).utf8),
                runID: runID,
                name: "\(prefix)-snapshot.json"
            )
        } catch {
            Self.logger.debug("Step snapshot not captured", ["run": .id(runID), "step": .public(index), "error": .error(error)])
            problems.append("snapshot: \(Self.message(error))")
        }
        evidence.error = problems.isEmpty ? nil : problems.joined(separator: "; ")
        return evidence
    }

    // MARK: Helpers

    func publish(_ run: ScenarioRun, _ observe: @Sendable (ScenarioRun) async -> Void) async {
        do {
            try store.write(run)
        } catch {
            Self.logger.error("run.json not written", ["run": .id(run.id), "error": .error(error)])
        }
        await observe(run)
    }

    func skipRemaining(_ run: inout ScenarioRun, from index: Int) {
        for position in index ..< run.steps.count where run.steps[position].verdict == .pending {
            run.steps[position].verdict = .skipped
        }
    }

    static func elementWait(_ condition: ElementWaitCondition, app: String, timeout: ScenarioTimeout) throws -> SynchronizationWaitRequest {
        try SynchronizationWaitRequest(
            applicationID: app,
            policy: InputCompletionPolicy(
                mode: .element,
                timeoutMilliseconds: timeout.milliseconds,
                pollIntervalMilliseconds: min(100, timeout.milliseconds),
                quietWindowMilliseconds: min(300, timeout.milliseconds)
            ),
            element: condition
        )
    }

    static func settledPolicy(app: String?, timeout: ScenarioTimeout) throws -> InputCompletionPolicy {
        try InputCompletionPolicy(
            mode: .settled,
            signal: app == nil ? .visual : .semantic,
            applicationID: app,
            timeoutMilliseconds: timeout.milliseconds,
            pollIntervalMilliseconds: min(100, timeout.milliseconds),
            quietWindowMilliseconds: min(300, timeout.milliseconds)
        )
    }

    /// The wait could not read the screen (app gone, Session lost): a runtime failure with its own
    /// code, never an unmet condition.
    static func runtimeFailure(_ result: SynchronizationResult) -> ScenarioRun.Failure? {
        guard result.terminal == .failed else { return nil }
        let code = result.failureCode ?? .internal
        return .init(code: code.rawValue, message: "The wait could not read the screen (\(code.rawValue)).")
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

    static func describe(_ query: ScenarioQuery) -> String {
        var parts: [String] = []
        if let value = query.value { parts.append("value \"\(value)\"") }
        if let label = query.label { parts.append("label \"\(label)\"") }
        if let id = query.id { parts.append("id \"\(id)\"") }
        if let role = query.role { parts.append("role \(role.rawValue)") }
        if let index = query.index { parts.append("index \(index)") }
        return parts.joined(separator: " ")
    }

    /// The step as written, with variables still as `${NAME}` (the mask then hides literal secrets).
    static func summary(_ action: ScenarioAction) -> String {
        let verb = action.verb.rawValue
        switch action {
        case let .launch(app, clearState, relaunch):
            return [verb, app, clearState ? "clearState" : nil, relaunch ? "relaunch" : nil].compactMap(\.self).joined(separator: " ")
        case let .terminate(app), let .clearData(app):
            return [verb, app].compactMap(\.self).joined(separator: " ")
        case let .openUrl(url):
            return "\(verb) \(url)"
        case let .tap(query), let .doubleTap(query), let .longPress(query, _), let .clear(query),
             let .assertVisible(query), let .assertNotVisible(query):
            return "\(verb) \(describe(query))"
        case let .fill(query, text), let .assertText(query, text):
            return "\(verb) \(describe(query)) text \"\(text)\""
        case let .type(query, text):
            return [verb, query.map(describe), "text \"\(text)\""].compactMap(\.self).joined(separator: " ")
        case let .pressKey(key):
            return "\(verb) \(key.rawValue)"
        case .back, .home:
            return verb
        case let .swipe(from, to, _):
            return "\(verb) \(from.x),\(from.y) → \(to.x),\(to.y)"
        case let .scroll(until, direction, _, _):
            return [verb, direction.rawValue, until.map { "to \(describe($0.query))" }].compactMap(\.self).joined(separator: " ")
        case let .waitFor(wait):
            return "\(verb) \(describe(wait.query)) \(wait.until.rawValue)"
        }
    }

    static func message(_ error: any Error) -> String {
        (error as? TrailError)?.message ?? "\(error)"
    }

    static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
