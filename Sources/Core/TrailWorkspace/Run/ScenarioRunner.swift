import Crypto
import Foundation
import TrailLogging
import TrailRuntime
import TrailToolCalls

/// Runs a Scenario on one Session (the caller holds one owner from the first step to the last).
/// The steps run through `ActionPlanExecutor`, the same executor as an agent's batch: each step
/// waits for its target, acts like its own call, settles, and the first failure stops the Run.
/// What the Scenario adds is evidence (a screenshot and a snapshot after every step that ran) and
/// the Run written to the store and handed to `observe` after every change, so `run.json` and the
/// `scenarioRun` topic always say the same.
public struct ScenarioRunner: Sendable {
    public struct Request: Sendable {
        public var runID: String
        public var scenario: Scenario
        public var fileName: String
        public var source: String
        public var environment: ScenarioEnvironment
        public var device: ScenarioRun.Device
        public var startedBy: ScenarioRun.Starter?
        /// The Scenario's steps as the runtime runs them, with the Run's values in place.
        public var plan: ActionPlan

        public init(
            runID: String,
            scenario: Scenario,
            fileName: String,
            source: String,
            environment: ScenarioEnvironment,
            device: ScenarioRun.Device,
            startedBy: ScenarioRun.Starter? = nil,
            plan: ActionPlan
        ) {
            self.runID = runID
            self.scenario = scenario
            self.fileName = fileName
            self.source = source
            self.environment = environment
            self.device = device
            self.startedBy = startedBy
            self.plan = plan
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
            startedBy: request.startedBy,
            startedAt: now(),
            finishedAt: nil,
            verdict: .running,
            error: nil,
            steps: request.scenario.steps.enumerated().map { index, step in
                ScenarioRunStep(
                    index: index,
                    title: step.title,
                    tool: step.tool,
                    summary: mask.apply(step.summary),
                    arguments: step.arguments.mapValues { $0.masked(by: mask) },
                    source: mask.apply(step.source),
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
        observe: @escaping @Sendable (ScenarioRun) async -> Void
    ) async -> ScenarioRun {
        var run = initialRun(request)
        let mask = request.environment.mask
        do throws(TrailError) {
            guard request.device.id == access.deviceID.rawValue else {
                throw TrailError(code: .deviceChanged, message: "The device changed before the Run started.")
            }
            if let platform = request.scenario.platform, platform != request.device.platform {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The scenario is for \(platform.rawValue); the device is \(request.device.platform.rawValue)."
                )
            }
        } catch {
            return await refuse(run, code: error.code.rawValue, message: mask.apply(error.message), observe, write: false)
        }
        do {
            _ = try store.prepare(runID: run.id)
        } catch {
            Self.logger.error("Run folder could not be created", ["run": .id(run.id), "error": .error(error)])
            return await refuse(run, code: TrailErrorCode.internal.rawValue, message: "Could not create the Run folder (\(ActionPlanExecutor.message(error))).", observe)
        }
        await publish(run, observe)

        let progress = Progress(run: run)
        let executor = ActionPlanExecutor(performer: access, mask: mask, now: now)
        let result = await executor.run(request.plan) { result in
            var run = await progress.run
            for (position, step) in result.steps.enumerated() where position < run.steps.count {
                let finished = step.verdict == .passed || step.verdict == .failed
                if finished, run.steps[position].evidence == nil, step.durationMilliseconds != nil {
                    run.steps[position].evidence = await evidence(
                        runID: run.id,
                        index: position,
                        app: request.scenario.app,
                        access: access
                    )
                }
                Self.apply(step, to: &run.steps[position])
            }
            run.verdict = Self.verdict(result.verdict)
            if result.isFinished { run.finishedAt = result.finishedAt ?? now() }
            await progress.set(run)
            await publish(run, observe)
        }
        var finished = await progress.run
        finished.verdict = Self.verdict(result.verdict)
        finished.finishedAt = finished.finishedAt ?? now()
        return finished
    }

    /// The Run as it changes, shared between the executor's callbacks.
    private actor Progress {
        var run: ScenarioRun
        init(run: ScenarioRun) { self.run = run }
        func set(_ run: ScenarioRun) { self.run = run }
    }

    // MARK: Mapping

    static func apply(_ step: ActionPlanStepResult, to runStep: inout ScenarioRunStep) {
        runStep.verdict = switch step.verdict {
        case .pending: .pending
        case .running: .running
        case .passed: .passed
        case .failed: .failed
        case .skipped: .skipped
        }
        runStep.code = step.code
        runStep.message = step.verdict == .passed ? step.note : step.message
        runStep.durationMilliseconds = step.durationMilliseconds
        runStep.effectUncertain = step.effectUncertain ? true : nil
        if case let .input(receipt)? = step.detail, let resolution = receipt.resolution {
            runStep.resolved = .init(point: resolution.point, frameInScreenPoints: resolution.frameInScreenPoints)
        }
    }

    static func verdict(_ verdict: ActionPlanResult.Verdict) -> ScenarioRun.Verdict {
        switch verdict {
        case .running: .running
        case .passed: .passed
        case .failed: .failed
        case .cancelled: .cancelled
        }
    }

    /// The Run ends before its first step: every step skipped.
    func refuse(
        _ run: ScenarioRun,
        code: String,
        message: String,
        _ observe: @Sendable (ScenarioRun) async -> Void,
        write: Bool = true
    ) async -> ScenarioRun {
        var run = run
        run.error = .init(code: code, message: message)
        run.verdict = .failed
        run.finishedAt = now()
        for position in run.steps.indices { run.steps[position].verdict = .skipped }
        if write {
            await publish(run, observe)
        } else {
            await observe(run)
        }
        return run
    }

    // MARK: Evidence

    /// The screen after a step, as the device shows it. Missing evidence is noted, never a failure.
    func evidence(
        runID: String,
        index: Int,
        app: String,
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
            problems.append("screenshot: \(ActionPlanExecutor.message(error))")
        }
        do {
            let snapshot = try await access.capturePerceptionSnapshot(PerceptionRequest(applicationID: app))
            evidence.snapshot = try store.writeEvidence(
                try ScenarioRunStore.encoder().encode(snapshot),
                runID: runID,
                name: "\(prefix)-snapshot.json"
            )
        } catch {
            Self.logger.debug("Step snapshot not captured", ["run": .id(runID), "step": .public(index), "error": .error(error)])
            problems.append("snapshot: \(ActionPlanExecutor.message(error))")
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

    static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension ToolCallValue {
    /// The value with every secret inside its texts hidden.
    func masked(by mask: SecretMask) -> ToolCallValue {
        guard !mask.isEmpty else { return self }
        return switch self {
        case let .string(text): .string(mask.apply(text))
        case let .array(values): .array(values.map { $0.masked(by: mask) })
        case let .object(values): .object(values.mapValues { $0.masked(by: mask) })
        case .null, .bool, .integer, .number: self
        }
    }
}
