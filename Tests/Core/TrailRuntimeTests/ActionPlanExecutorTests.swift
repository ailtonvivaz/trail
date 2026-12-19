import Foundation
import Synchronization
import Testing
@testable import TrailRuntime
import TrailRuntimeTestSupport

/// The executor on a real Session over the fake adapter: one app with a "Continue" button.
///
/// The Session runs on a FakeRuntimeClock: time moves only when a test advances it, to the exact
/// instants the waits sleep until (reads take no time on the fake clock). On the real clock a
/// loaded runner read the tap's target too late for its 300 ms deadline and failed the step.
@Suite("ActionPlanExecutor", .timeLimit(.minutes(1)))
struct ActionPlanExecutorTests {
    static let applicationID = "app.trail.plan"

    // MARK: Order and stop

    @Test("Steps run in order; the first failure stops the plan and skips the rest")
    func firstFailureStops() async throws {
        let fixture = try Self.makeFixture()
        let plan = try ActionPlan(steps: [
            Self.tap("Continue", index: 0, timeout: 300),
            Self.assertion("Missing", index: 1),
            Self.tap("Continue", index: 2),
        ])
        // The tap: its target read at 0 and 100 ms, then its settle polls until 400 ms. The
        // assertion: polls every 50 ms until its 200 ms deadline.
        let (result, published) = try await Self.run(
            plan,
            fixture: fixture,
            stepping: [100, 200, 300, 400, 450, 500, 550, 600]
        )

        let inputs = await fixture.adapter.recordedEvents().filter { $0.stage == .input }
        #expect(result.verdict == .failed)
        #expect(result.stoppedAt == 1)
        #expect(result.steps.map(\.verdict) == [.passed, .failed, .skipped])
        #expect(result.steps[1].code == ActionPlanStepResult.Code.assertionFailed)
        #expect(result.steps[1].message?.contains("notFound") == true)
        #expect(inputs.map(\.detail) == ["element:tap"])
        #expect(result.synchronization?.terminalSnapshot != nil)
        #expect(published.first?.steps.map(\.verdict) == [.pending, .pending, .pending])
        #expect(published.last == result)
        _ = await fixture.runtime.shutdown()
    }

    @Test("An assertion reports the read failure even after an earlier miss", arguments: [
        (TrailErrorCode?.none, false, TrailErrorCode.timeout),
        (.some(.capabilityUnavailable), false, .capabilityUnavailable),
        (.some(.runnerUnavailable), true, .runnerUnavailable),
    ])
    func unreadableAssertion(cause: TrailErrorCode?, earlierMiss: Bool, expected: TrailErrorCode) throws {
        let unreadable = SynchronizationResult(
            mode: .element,
            terminal: .timedOut,
            changed: false,
            observationCount: earlierMiss ? 1 : 0,
            timing: SynchronizationTiming(firstChangeNanoseconds: nil, settleNanoseconds: nil, totalNanoseconds: 200_000_000),
            failureCode: cause,
            element: earlierMiss ? ElementWaitOutcome(
                until: .appears, satisfied: false, state: .notFound, matchedBy: nil, candidateCount: 0, element: nil
            ) : nil
        )
        let outcome = try ActionPlanExecutor.verdict(
            of: unreadable,
            request: Self.elementWait("Continue"),
            unmetCode: ActionPlanStepResult.Code.assertionFailed
        )
        #expect(outcome.failure == ActionPlanExecutor.Failure(
            code: expected.rawValue,
            message: "The wait could not read the screen (\(expected.rawValue))."
        ))
    }

    @Test("An element step waits for its target and fails with the wait's reason before any input")
    func implicitWait() async throws {
        let fixture = try Self.makeFixture()
        let plan = try ActionPlan(steps: [Self.tap("Missing", index: 0, timeout: 200)])
        // The target read at 0, 100 and 200 ms (its deadline).
        let (result, _) = try await Self.run(plan, fixture: fixture, stepping: [100, 200])

        let inputs = await fixture.adapter.recordedEvents().filter { $0.stage == .input }
        #expect(result.steps[0].code == TrailErrorCode.targetNotFound.rawValue)
        #expect(result.steps[0].message?.contains("was not actionable after 200 ms") == true)
        #expect(inputs.isEmpty)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A target the keyboard still covers after a moment goes to its action, which can close it")
    func keyboardOverTarget() async throws {
        let performer = KeyboardCoverPerformer(closesKeyboard: true)
        let plan = try ActionPlan(steps: [Self.tap("Continue", index: 0, completion: .dispatch)])

        let result = await ActionPlanExecutor(performer: performer).run(plan)

        #expect(result.steps[0].verdict == .passed, "\(result.steps[0].message ?? "")")
        // The last wait is the final screen read.
        #expect(performer.calls.withLock { $0 } == ["wait 1000", "input", "wait 3000"])
    }

    @Test("Where the keyboard cannot be closed the step waits its whole timeout, then fails with the refusal")
    func keyboardStaysOverTarget() async throws {
        let performer = KeyboardCoverPerformer(closesKeyboard: false)
        let plan = try ActionPlan(steps: [Self.tap("Continue", index: 0, completion: .dispatch)])

        let result = await ActionPlanExecutor(performer: performer).run(plan)

        #expect(result.steps[0].code == TrailErrorCode.targetNotActionable.rawValue)
        #expect(result.steps[0].message == KeyboardCoverPerformer.refusal.message)
        #expect(!result.steps[0].effectUncertain)
        #expect(performer.calls.withLock { $0 } == ["wait 1000", "input", "wait 9000", "wait 3000"])
    }

    @Test("A reference goes straight to its action, which answers stale_ref, with no implicit wait")
    func staleReference() async throws {
        let performer = StaleReferencePerformer()
        let step = ActionPlanStep(
            index: 0,
            tool: "tap",
            summary: "tap @e9",
            timeoutMilliseconds: 10_000,
            call: .input(
                action: .element(.tap(
                    application: .identifier(Self.applicationID),
                    query: try ElementQuery(label: "Gone", stableID: "gone-element")
                )),
                completion: nil,
                scrollIntoView: false,
                expectScreenReader: nil
            )
        )
        let result = await ActionPlanExecutor(performer: performer).run(try ActionPlan(steps: [step]))

        #expect(result.steps[0].code == TrailErrorCode.targetNotFound.rawValue)
        #expect(result.steps[0].message == StaleReferencePerformer.message)
        // Then only the final screen read.
        #expect(performer.calls.withLock { $0 } == ["input", "wait"])
    }

    @Test("A screen wait that settles passes")
    func settledWaitPasses() async throws {
        let fixture = try Self.makeFixture()
        let step = ActionPlanStep(
            index: 0,
            tool: "wait_for_settled",
            summary: "wait_for_settled",
            timeoutMilliseconds: nil,
            call: .wait(try SynchronizationWaitRequest(
                applicationID: Self.applicationID,
                policy: InputCompletionPolicy(
                    mode: .settled,
                    signal: .semantic,
                    applicationID: Self.applicationID,
                    timeoutMilliseconds: 2_000,
                    pollIntervalMilliseconds: 10,
                    quietWindowMilliseconds: 30
                )
            ))
        )
        let (result, _) = try await Self.run(try ActionPlan(steps: [step]), fixture: fixture, stepping: [10, 20, 30])

        #expect(result.steps[0].verdict == .passed, "\(result.steps[0].message ?? "")")
        _ = await fixture.runtime.shutdown()
    }

    @Test("An unmet wait is sync_timeout (an unmet assertion is assertion_failed, above)")
    func unmetWait() async throws {
        let fixture = try Self.makeFixture()
        let wait = try ActionPlan(steps: [Self.waitFor("Never", index: 0)])
        let (waited, _) = try await Self.run(wait, fixture: fixture, stepping: [50, 100, 150, 200])
        #expect(waited.steps[0].code == ActionPlanStepResult.Code.syncTimeout)
        _ = await fixture.runtime.shutdown()
    }

    // MARK: Settle

    @Test("An input step without completion waits for the screen to settle")
    func settledByDefault() async throws {
        let fixture = try Self.makeFixture()
        // The fake screen never changes after the tap, so the settle ends at the step's timeout.
        let plan = try ActionPlan(steps: [Self.tap("Continue", index: 0, timeout: 300)])
        let (result, _) = try await Self.run(plan, fixture: fixture, stepping: [100, 200, 300, 400])

        guard case let .input(receipt)? = result.steps[0].detail else {
            Issue.record("No receipt")
            return
        }
        #expect(receipt.synchronization?.mode == .settled)
        #expect(result.steps[0].verdict == .passed)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A step that names no app settles on the app last seen in focus, and on the image when none was")
    func settlesOnFocusedApp() throws {
        let typing = InputAction.physical(.typeFocused(text: "Ada"))

        let focused = try ActionPlanExecutor.settledPolicy(for: typing, focused: Self.applicationID, timeout: 5_000)
        let unknown = try ActionPlanExecutor.settledPolicy(for: typing, focused: nil, timeout: 5_000)

        #expect(focused.signal == .semantic)
        #expect(focused.applicationID == Self.applicationID)
        #expect(unknown.signal == .visual)
        #expect(unknown.applicationID == nil)
    }

    @Test("A step's own completion is kept")
    func explicitCompletion() async throws {
        let fixture = try Self.makeFixture()
        let plan = try ActionPlan(steps: [Self.tap("Continue", index: 0, completion: .dispatch)])
        // The target read at 0 and 100 ms; the input does not settle.
        let (result, _) = try await Self.run(plan, fixture: fixture, stepping: [100])

        guard case let .input(receipt)? = result.steps[0].detail else {
            Issue.record("No receipt")
            return
        }
        #expect(receipt.synchronization == nil)
        _ = await fixture.runtime.shutdown()
    }

    // MARK: Uncertain effects and cancellation

    @Test("An input whose outcome is unknown stops the plan as uncertain and is not sent again")
    func uncertainInput() async throws {
        let fixture = try Self.makeFixture()
        let plan = try ActionPlan(steps: [Self.tap("Continue", index: 0), Self.tap("Continue", index: 1)])
        let result = try await Self.stepping(fixture, through: [100]) {
            try await Self.withAccess(fixture) { access in
                let performer = InterferingPerformer(
                    base: access,
                    onInput: .fail(TrailError(code: .actionOutcomeUnknown, message: "Lost after dispatch."))
                )
                return await ActionPlanExecutor(performer: performer).run(plan)
            }
        }

        #expect(result.steps.map(\.verdict) == [.failed, .skipped])
        #expect(result.steps[0].effectUncertain)
        #expect(result.steps[0].code == TrailErrorCode.actionOutcomeUnknown.rawValue)
        _ = await fixture.runtime.shutdown()
    }

    @Test("Losing the device's helper after an input left counts as an uncertain effect")
    func runnerLossIsUncertain() {
        #expect(ActionPlanExecutor.isUncertain(.runnerUnavailable))
        #expect(!ActionPlanExecutor.isUncertain(.targetNotFound))
    }

    @Test("Cancelling between steps fails the next one as cancelled and skips the rest")
    func cancellation() async throws {
        let fixture = try Self.makeFixture()
        let plan = try ActionPlan(steps: [
            Self.tap("Continue", index: 0, timeout: 300), Self.tap("Continue", index: 1), Self.tap("Continue", index: 2),
        ])
        let result = try await Self.stepping(fixture, through: [100, 200, 300, 400]) {
            try await Self.withAccess(fixture) { access in
                let performer = InterferingPerformer(base: access, onInput: .cancelTask)
                // Its own task: the performer cancels the task that runs the plan, not the test.
                return await Task { await ActionPlanExecutor(performer: performer).run(plan) }.value
            }
        }

        #expect(result.verdict == .cancelled)
        #expect(result.steps.map(\.verdict) == [.passed, .failed, .skipped])
        #expect(result.steps[1].code == ActionPlanStepResult.Code.cancelled)
        #expect(!result.steps[1].effectUncertain)
        _ = await fixture.runtime.shutdown()
    }

    @Test("Cancelled while the last step ends, the plan says cancelled, not passed")
    func cancellationOnLastStep() async throws {
        let fixture = try Self.makeFixture()
        let plan = try ActionPlan(steps: [Self.tap("Continue", index: 0, timeout: 300)])
        let result = try await Self.stepping(fixture, through: [100, 200, 300, 400]) {
            try await Self.withAccess(fixture) { access in
                let performer = InterferingPerformer(base: access, onInput: .cancelTask)
                return await Task { await ActionPlanExecutor(performer: performer).run(plan) }.value
            }
        }

        #expect(result.verdict == .cancelled)
        #expect(result.steps.map(\.verdict) == [.passed])
        _ = await fixture.runtime.shutdown()
    }

    // MARK: Secrets and effects

    @Test("A secret never reaches a step's message or summary")
    func secretsMasked() async throws {
        let fixture = try Self.makeFixture()
        let plan = try ActionPlan(steps: [Self.waitFor("hunter2", index: 0)])
        let result = try await Self.stepping(fixture, through: [50, 100, 150, 200]) {
            try await Self.withAccess(fixture) { access in
                await ActionPlanExecutor(performer: access, mask: SecretMask(secrets: ["hunter2"])).run(plan)
            }
        }

        #expect(result.steps[0].message?.contains("hunter2") == false)
        #expect(result.steps[0].message?.contains(SecretMask.placeholder) == true)
        _ = await fixture.runtime.shutdown()
    }

    @Test("Erasing app data asks only on a physical device, and only without this call's confirmation")
    func erasureConfirmation() throws {
        let erase = ActionPlan(steps: [
            ActionPlanStep(index: 0, tool: "erase_app", summary: "erase_app", call: .application(.clearData(nil))),
            ActionPlanStep(index: 1, tool: "erase_app", summary: "erase_app", call: .application(.uninstall("com.example.other"))),
        ])
        let input = try ActionPlan(steps: [Self.tap("Continue", index: 0)])
        let physical = try Self.device(.physical)

        for environment in [DeviceEnvironment.simulator, .emulator] {
            try erase.requireErasureConfirmation(on: Self.device(environment), subject: "batch")
        }
        let error = #expect(throws: TrailError.self) {
            try erase.requireErasureConfirmation(on: physical, subject: "Scenario", selectedApplication: "com.example.app")
        }
        #expect(error?.code == .confirmationRequired)
        #expect(error?.details.contains(.init(key: "deviceId", value: physical.deviceID.rawValue)) == true)
        #expect(error?.message.contains("com.example.app, com.example.other") == true)
        try SessionCallConfirmation.$isConfirmed.withValue(true) {
            try erase.requireErasureConfirmation(on: physical, subject: "batch")
        }
        try input.requireErasureConfirmation(on: physical, subject: "batch")
        #expect(erase.erasedApplications(selectedApplication: "com.example.app") == ["com.example.app", "com.example.other"])
        #expect(erase.erasedApplications() == [ActionPlan.selectedApplication, "com.example.other"].sorted())
    }

    static func device(_ environment: DeviceEnvironment) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: environment == .emulator ? .androidEmulator : environment == .physical ? .androidDevice : .iOSSimulator, nativeIdentifier: "plan"),
            platform: environment == .simulator ? .iOS : .android,
            environment: environment,
            name: "Plan device",
            runtime: "Test",
            observedState: .started,
            bootIdentity: "boot",
            physicalConnection: environment == .physical
                ? PhysicalDeviceConnection(transports: [.usb], activeTransport: .usb, hardwareModel: "Pixel")
                : nil,
            observedMonotonicNanoseconds: 1
        )
    }

    // MARK: Steps

    static func tap(
        _ label: String,
        index: Int,
        timeout: UInt64? = nil,
        completion: InputCompletionPolicy? = nil
    ) throws -> ActionPlanStep {
        ActionPlanStep(
            index: index,
            tool: "tap",
            summary: "tap \"\(label)\"",
            timeoutMilliseconds: timeout,
            call: .input(
                action: .element(.tap(application: .identifier(applicationID), query: try ElementQuery(label: label))),
                completion: completion,
                scrollIntoView: false,
                expectScreenReader: nil
            )
        )
    }

    static func elementWait(_ value: String) throws -> SynchronizationWaitRequest {
        try SynchronizationWaitRequest(
            applicationID: applicationID,
            policy: InputCompletionPolicy(
                mode: .element, applicationID: applicationID, timeoutMilliseconds: 200,
                pollIntervalMilliseconds: 50, quietWindowMilliseconds: 100
            ),
            element: ElementWaitCondition(query: ElementQuery(value: value), until: .appears)
        )
    }

    static func waitFor(_ value: String, index: Int) throws -> ActionPlanStep {
        ActionPlanStep(index: index, tool: "wait_for_element", summary: "wait_for_element", call: .wait(try elementWait(value)))
    }

    static func assertion(_ value: String, index: Int) throws -> ActionPlanStep {
        ActionPlanStep(index: index, tool: "assert_element", summary: "assert_element", call: .assertElement(try elementWait(value)))
    }

    // MARK: Fixture

    struct Fixture: Sendable {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let runtime: RuntimeCoordinator
        let clock: FakeRuntimeClock
    }

    final class Published: @unchecked Sendable {
        private let lock = NSLock()
        private var results: [ActionPlanResult] = []
        func append(_ result: ActionPlanResult) { lock.withLock { results.append(result) } }
        var all: [ActionPlanResult] { lock.withLock { results } }
    }

    static func withAccess<Result: Sendable>(
        _ fixture: Fixture,
        _ body: @Sendable (DeviceSessionAccess) async throws -> Result
    ) async throws -> Result {
        try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "action-plan",
                operation: "plan.run",
                correlationID: "action-plan"
            ),
            operation: body
        )
    }

    static func run(
        _ plan: ActionPlan,
        fixture: Fixture,
        stepping instants: [UInt64]
    ) async throws -> (ActionPlanResult, [ActionPlanResult]) {
        let published = Published()
        let result = try await stepping(fixture, through: instants) {
            try await withAccess(fixture) { access in
                await ActionPlanExecutor(performer: access).run(plan) { published.append($0) }
            }
        }
        return (result, published.all)
    }

    /// Runs `body` while moving the Session clock to each of `milliseconds` in turn, once a wait
    /// sleeps until exactly that instant: the list is the plan's timeline. A body that ends early
    /// (an error, fewer waits) returns at once; one that waits for an instant not in the list
    /// stops the test at its time limit.
    static func stepping<Result: Sendable>(
        _ fixture: Fixture,
        through milliseconds: [UInt64],
        _ body: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        let clock = fixture.clock
        let advancing = Task {
            for instant in milliseconds {
                await clock.advance(toSleepUntil: instant * 1_000_000)
            }
        }
        defer { advancing.cancel() }
        return try await body()
    }

    static func makeFixture() throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "plan-device"),
            platform: .iOS,
            environment: .simulator,
            name: "Plan Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-plan",
            observedMonotonicNanoseconds: 1
        )
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2
        )
        let observation = PlatformPerceptionObservation(
            applicationID: applicationID,
            geometry: geometry,
            nodes: [
                PlatformPerceptionNode(
                    index: 0, parentIndex: nil, role: .application, platformRole: "Application",
                    frameInScreenPoints: geometry.viewportInScreenPoints, enabled: true
                ),
                PlatformPerceptionNode(
                    index: 1, parentIndex: 0, role: .button, platformRole: "Button",
                    accessibilityIdentifier: "primary", label: "Continue",
                    frameInScreenPoints: try ScreenRect(x: 10, y: 20, width: 80, height: 44), enabled: true
                ),
            ]
        )
        let output = FakeOutputFixture(
            screen: geometry,
            screenshot: try PlatformScreenshot(
                png: Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13] + Array("IHDR".utf8) + [0, 0, 0, 200, 0, 0, 1, 144]),
                geometry: geometry,
                sha256: String(repeating: "a", count: 64)
            ),
            perceptionByApplicationID: [applicationID: observation]
        )
        let input = FakeInputFixture { action in
            var resolution = InputResolution(method: .explicitPoint)
            if case let .element(elementAction) = action {
                resolution = InputResolution(method: .nativeElement, target: elementAction.target)
            }
            return PlatformActionResult(resolution: resolution, resolutionNanoseconds: 10, dispatchNanoseconds: 20)
        }
        let adapter = FakeSessionAdapter(
            namespace: device.deviceID.namespace,
            devices: [device],
            outputFixture: output,
            inputFixture: input
        )
        let clock = FakeRuntimeClock()
        return Fixture(
            device: device,
            adapter: adapter,
            runtime: try RuntimeCoordinator(daemonBootID: "daemon-plan", adapters: [adapter], clock: clock),
            clock: clock
        )
    }
}

/// The Session's own calls, with input replaced by a failure or followed by a cancellation.
private struct InterferingPerformer: ActionStepPerformer {
    enum Interference: Sendable {
        case fail(TrailError)
        case cancelTask
    }

    let base: DeviceSessionAccess
    let onInput: Interference

    func performInput(_ request: InputActionRequest) async throws -> ActionReceipt {
        switch onInput {
        case let .fail(error):
            throw error
        case .cancelTask:
            let receipt = try await base.performInput(request)
            withUnsafeCurrentTask { $0?.cancel() }
            return receipt
        }
    }

    func waitForSynchronization(_ request: SynchronizationWaitRequest) async throws -> SynchronizationResult {
        try await base.waitForSynchronization(request)
    }

    func scroll(_ request: ScrollRequest) async throws -> ScrollResult {
        try await base.scroll(request)
    }

    func performApplicationOperation(_ operation: ActionPlanApplicationOperation) async throws -> ApplicationOperationReceipt {
        try await base.performApplicationOperation(operation)
    }
}

/// A screen whose keyboard covers every target: the action closes it, or is refused because of it.
private final class KeyboardCoverPerformer: ActionStepPerformer, Sendable {
    static let refusal = TrailError(
        code: .targetNotActionable,
        message: "The keyboard is drawn over the element.",
        details: [
            .init(key: "reason", value: TapRefusalReason.covered),
            .init(key: "cause", value: "keyboard"),
        ]
    )

    let calls = Mutex<[String]>([])
    let closesKeyboard: Bool

    init(closesKeyboard: Bool) {
        self.closesKeyboard = closesKeyboard
    }

    func performInput(_ request: InputActionRequest) async throws -> ActionReceipt {
        calls.withLock { $0.append("input") }
        guard closesKeyboard else { throw Self.refusal }
        return ActionReceipt(
            actionID: request.actionID,
            deviceID: try DeviceID(namespace: .androidEmulator, nativeIdentifier: "plan-device"),
            sessionID: "session",
            generation: 1,
            sequence: 1,
            action: request.action.summary,
            resolution: nil,
            timing: ActionTiming(
                queueNanoseconds: 0, resolutionNanoseconds: 0, dispatchNanoseconds: 0, totalNanoseconds: 0
            )
        )
    }

    func waitForSynchronization(_ request: SynchronizationWaitRequest) async throws -> SynchronizationResult {
        calls.withLock { $0.append("wait \(request.policy.timeoutMilliseconds)") }
        return SynchronizationResult(
            mode: request.policy.mode,
            terminal: .timedOut,
            changed: false,
            observationCount: 1,
            timing: SynchronizationTiming(firstChangeNanoseconds: nil, settleNanoseconds: nil, totalNanoseconds: 0),
            element: request.element.map {
                ElementWaitOutcome(
                    until: $0.until, satisfied: false, state: .covered, matchedBy: .exact,
                    candidateCount: 1, element: nil, coveredBy: "keyboard"
                )
            }
        )
    }

    func scroll(_: ScrollRequest) async throws -> ScrollResult {
        throw TrailError(code: .internal, message: "No scroll in this test.")
    }

    func performApplicationOperation(_: ActionPlanApplicationOperation) async throws -> ApplicationOperationReceipt {
        throw TrailError(code: .internal, message: "No app in this test.")
    }
}

/// Answers every input with the runtime's `stale_ref` refusal and records what was called before it.
private final class StaleReferencePerformer: ActionStepPerformer, Sendable {
    static let message = "The referenced element is not on the screen any more."
    let calls = Mutex<[String]>([])

    func performInput(_: InputActionRequest) async throws -> ActionReceipt {
        calls.withLock { $0.append("input") }
        throw TrailError(code: .targetNotFound, message: Self.message, details: [.init(key: "reason", value: "stale_ref")])
    }

    func waitForSynchronization(_: SynchronizationWaitRequest) async throws -> SynchronizationResult {
        calls.withLock { $0.append("wait") }
        throw TrailError(code: .internal, message: "No screen in this test.")
    }

    func scroll(_: ScrollRequest) async throws -> ScrollResult {
        throw TrailError(code: .internal, message: "No scroll in this test.")
    }

    func performApplicationOperation(_: ActionPlanApplicationOperation) async throws -> ApplicationOperationReceipt {
        throw TrailError(code: .internal, message: "No app in this test.")
    }
}
