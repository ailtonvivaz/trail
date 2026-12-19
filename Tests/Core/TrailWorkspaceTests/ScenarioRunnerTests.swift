import Foundation
import Testing
@testable import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailWorkspace

/// The runner on a real Session over the fake adapter: one app with a "Continue" button. The plans
/// are built here as the daemon would map the file; the executor's own rules (implicit wait,
/// settle, codes) are tested in `ActionPlanExecutorTests`.
///
/// The Session runs on a FakeRuntimeClock, advanced to the exact instants the waits sleep until:
/// on the real clock a loaded runner missed the 200 ms assertions, and the tap's settle took 10 s.
@Suite(.timeLimit(.minutes(1)))
struct ScenarioRunnerTests {
    static let applicationID = "app.trail.fixture"

    @Test("A system error reaches the Run by domain and code, never with a path on this Mac")
    func errorTextHasNoPath() {
        let missing = URL(filePath: "/private/secret-folder/run.json")
        let error = #expect(throws: (any Error).self) { try Data(contentsOf: missing) }
        #expect(error.map { ActionPlanExecutor.message($0) } == "NSCocoaErrorDomain 260")
        #expect(ActionPlanExecutor.message(TrailError(code: .deviceChanged, message: "The device changed.")) == "The device changed.")
    }

    @Test("Steps run in order, the first failure skips the rest, and each step that ran leaves evidence")
    func firstFailureStops() async throws {
        let fixture = try Self.makeFixture()
        let scenario = try ScenarioParser.parse("""
        name: Runner
        app: \(Self.applicationID)
        steps:
          - tap: { query: Continue }
          - assert_element: { query: Continue, until: appears }
          - assert_element: { query: Missing, until: appears }
          - tap: { query: Done }
        """).get()
        let plan = ActionPlan(steps: [
            try Self.tap("Continue", index: 0),
            try Self.assertion("Continue", index: 1),
            try Self.assertion("Missing", index: 2),
            try Self.tap("Done", index: 3),
        ])
        // The tap: its target read at 0 and 100 ms; the screen never changes, so its settle polls
        // every 100 ms until its 10 s deadline. "Continue" appears at the first read; "Missing" is
        // polled every 50 ms until its 200 ms deadline.
        let settle = Array(stride(from: UInt64(100), through: 10_100, by: 100))
        let (run, published) = try await Self.run(
            scenario,
            plan: plan,
            fixture: fixture,
            stepping: settle + [10_150, 10_200, 10_250, 10_300]
        )

        let inputs = await fixture.adapter.recordedEvents().filter { $0.stage == .input }
        #expect(run.verdict == .failed)
        #expect(run.steps.map(\.verdict) == [.passed, .passed, .failed, .skipped])
        #expect(run.steps.map(\.tool) == ["tap", "assert_element", "assert_element", "tap"])
        #expect(inputs.map(\.detail) == ["element:tap"])
        #expect(run.steps[2].code == ActionPlanStepResult.Code.assertionFailed)
        #expect(run.steps[0].evidence?.screenshot == "steps/000-screenshot.png")
        #expect(run.steps[0].evidence?.snapshot == "steps/000-snapshot.json")
        #expect(run.steps[2].evidence?.screenshot == "steps/002-screenshot.png")
        #expect(run.steps[3].evidence == nil)
        #expect(run.steps[0].line == 4)
        #expect(run.steps[0].durationMilliseconds != nil)
        #expect(run.finishedAt != nil)
        // Every change reached the observer, ending on the final Run.
        #expect(published.first?.verdict == .running)
        #expect(published.last == run)
        // run.json is the same Run.
        let stored = try fixture.store.read(runID: run.id)
        #expect(stored.verdict == run.verdict)
        #expect(stored.steps == run.steps)
        _ = await fixture.runtime.shutdown()
    }

    @Test("An unconfirmed tap is sent once and stays uncertain when the Run is read by ID")
    func uncertainTap() async throws {
        let fixture = try Self.makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.store.root) }
        let lost = TrailError(code: .actionOutcomeUnknown, message: "Lost after dispatch.")
        await fixture.adapter.setFault(FakeStageFault(error: lost), at: .input)
        let scenario = try ScenarioParser.parse("""
        name: Confirm
        app: \(Self.applicationID)
        steps:
          - tap: { query: Continue }
          - tap: { query: Continue }
        """).get()
        let plan = try ActionPlan(steps: [Self.tap("Continue", index: 0), Self.tap("Continue", index: 1)])
        let (run, published) = try await Self.run(scenario, plan: plan, fixture: fixture, stepping: [100])
        _ = await fixture.runtime.shutdown()

        #expect(run.verdict == .failed)
        #expect(run.steps.map(\.verdict) == [.failed, .skipped])
        #expect(run.steps[0].code == lost.code.rawValue)
        #expect(run.steps.map(\.effectUncertain) == [true, nil])
        #expect(published.last == run)
        let stored = try ScenarioRunStore(root: fixture.store.root).read(runID: run.id)
        #expect(stored.steps == run.steps)
        let inputs = await fixture.adapter.recordedEvents().filter { $0.stage == .input }
        #expect(inputs.map(\.detail) == ["element:tap"])
    }

    @Test("A secret never reaches run.json")
    func secretsMasked() async throws {
        let fixture = try Self.makeFixture()
        let scenario = try ScenarioParser.parse("""
        name: Secret
        app: \(Self.applicationID)
        vars:
          PASSWORD: { secret: true }
        steps:
          - assert_element: { query: "${PASSWORD}", until: appears }
        """).get()
        let plan = ActionPlan(steps: [try Self.assertion("hunter2", index: 0, summary: "assert_element \"hunter2\"")])
        let (run, _) = try await Self.run(
            scenario,
            plan: plan,
            fixture: fixture,
            env: ["PASSWORD": "hunter2"],
            stepping: [50, 100, 150, 200]
        )
        #expect(run.steps[0].verdict == .failed)
        let json = try String(contentsOf: fixture.store.directory(for: run.id).appendingPathComponent("run.json"), encoding: .utf8)
        #expect(!json.contains("hunter2"))
        _ = await fixture.runtime.shutdown()
    }

    @Test("A platform mismatch fails the Run before any step")
    func platformMismatch() async throws {
        let fixture = try Self.makeFixture()
        let scenario = try ScenarioParser.parse("""
        name: Android only
        app: \(Self.applicationID)
        platform: android
        steps:
          - tap: { query: Continue }
        """).get()
        let (run, _) = try await Self.run(scenario, plan: ActionPlan(steps: [try Self.tap("Continue", index: 0)]), fixture: fixture)
        #expect(run.verdict == .failed)
        #expect(run.error?.code == TrailErrorCode.invalidArgument.rawValue)
        #expect(run.steps.map(\.verdict) == [.skipped])
        #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .input }.isEmpty)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A Scenario that erases app data on a virtual device runs without a confirmation")
    func erase() async throws {
        let base = try Self.makeFixture(platform: .android)
        let provider = ScenarioApplications()
        let adapter = ScenarioApplicationAdapter(device: base.device, connection: provider)
        let runtime = try RuntimeCoordinator(daemonBootID: "scenario", adapters: [adapter])
        let fixture = Fixture(device: base.device, adapter: base.adapter, runtime: runtime, store: base.store, clock: base.clock)
        let scenario = try ScenarioParser.parse("""
        name: Reset
        app: \(Self.applicationID)
        steps:
          - launch_app: {}
          - erase_app: { operation: clear_data, applicationId: com.example.other }
        """).get()
        let plan = ActionPlan(steps: [
            ActionPlanStep(index: 0, tool: "launch_app", summary: "launch_app", call: .application(.launch(Self.applicationID, .init()))),
            ActionPlanStep(index: 1, tool: "erase_app", summary: "erase_app clear_data", call: .application(.clearData("com.example.other"))),
        ])
        let (run, _) = try await Self.run(scenario, plan: plan, fixture: fixture)
        #expect(run.verdict == .passed)
        #expect(run.steps.map(\.verdict) == [.passed, .passed])
        #expect(await provider.events == ["launch " + Self.applicationID, "clear com.example.other"])
        _ = await runtime.shutdown()
    }

    // MARK: Steps

    static func tap(_ label: String, index: Int) throws -> ActionPlanStep {
        ActionPlanStep(
            index: index,
            tool: "tap",
            summary: "tap \"\(label)\"",
            call: .input(
                action: .element(.tap(application: .identifier(applicationID), query: try ElementQuery(label: label))),
                completion: nil,
                scrollIntoView: false,
                expectScreenReader: nil
            )
        )
    }

    static func assertion(_ value: String, index: Int, summary: String = "assert_element") throws -> ActionPlanStep {
        ActionPlanStep(
            index: index,
            tool: "assert_element",
            summary: summary,
            call: .assertElement(try SynchronizationWaitRequest(
                applicationID: applicationID,
                policy: InputCompletionPolicy(
                    mode: .element, applicationID: applicationID, timeoutMilliseconds: 200,
                    pollIntervalMilliseconds: 50, quietWindowMilliseconds: 100
                ),
                element: ElementWaitCondition(query: ElementQuery(value: value), until: .appears)
            ))
        )
    }

    // MARK: Fixture

    struct Fixture: Sendable {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let runtime: RuntimeCoordinator
        let store: ScenarioRunStore
        let clock: FakeRuntimeClock
    }

    final class Published: @unchecked Sendable {
        private let lock = NSLock()
        private var runs: [ScenarioRun] = []
        func append(_ run: ScenarioRun) { lock.withLock { runs.append(run) } }
        var all: [ScenarioRun] { lock.withLock { runs } }
    }

    static func run(
        _ scenario: Scenario,
        plan: ActionPlan,
        fixture: Fixture,
        env: [String: String] = [:],
        stepping milliseconds: [UInt64] = []
    ) async throws -> (ScenarioRun, [ScenarioRun]) {
        let runner = ScenarioRunner(store: fixture.store)
        let request = try ScenarioRunner.Request(
            runID: UUID().uuidString.lowercased(),
            scenario: scenario,
            fileName: "runner.trail",
            source: "source",
            environment: ScenarioEnvironment(scenario: scenario, provided: env),
            device: .init(id: fixture.device.deviceID.rawValue, platform: fixture.device.platform, name: "Fake"),
            plan: plan
        )
        let published = Published()
        // An instant no wait sleeps until stops the test at its time limit: the list is the Run's
        // timeline. A Run that ends early returns at once.
        let clock = fixture.clock
        let advancing = Task {
            for instant in milliseconds {
                await clock.advance(toSleepUntil: instant * 1_000_000)
            }
        }
        defer { advancing.cancel() }
        let run = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "scenario-runner",
                operation: "scenario.run",
                correlationID: "scenario-runner"
            )
        ) { access in
            await runner.run(request, access: access) { published.append($0) }
        }
        return (run, published.all)
    }

    static func observation(button: String) throws -> PlatformPerceptionObservation {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2
        )
        return PlatformPerceptionObservation(
            applicationID: applicationID,
            geometry: geometry,
            nodes: [
                PlatformPerceptionNode(
                    index: 0,
                    parentIndex: nil,
                    role: .application,
                    platformRole: "Application",
                    frameInScreenPoints: geometry.viewportInScreenPoints,
                    enabled: true
                ),
                PlatformPerceptionNode(
                    index: 1,
                    parentIndex: 0,
                    role: .button,
                    platformRole: "Button",
                    accessibilityIdentifier: "primary",
                    label: button,
                    frameInScreenPoints: try ScreenRect(x: 10, y: 20, width: 80, height: 44),
                    enabled: true
                ),
            ]
        )
    }

    static func makeFixture(
        platform: DevicePlatform = .iOS,
        onAction: (@Sendable (PlatformInputAction) -> Void)? = nil
    ) throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(
                namespace: platform == .iOS ? .iOSSimulator : .androidEmulator,
                nativeIdentifier: "scenario-device"
            ),
            platform: platform,
            environment: platform == .iOS ? .simulator : .emulator,
            name: "Scenario Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-scenario",
            observedMonotonicNanoseconds: 1
        )
        let observation = try observation(button: "Continue")
        let geometry = observation.geometry
        let output = FakeOutputFixture(
            screen: geometry,
            screenshot: try PlatformScreenshot(
                png: pngHeader(width: 200, height: 400),
                geometry: geometry,
                sha256: String(repeating: "a", count: 64)
            ),
            perceptionByApplicationID: [applicationID: observation]
        )
        let input = FakeInputFixture { action in
            onAction?(action)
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
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-scenario-runner-\(UUID().uuidString)", isDirectory: true)
        let clock = FakeRuntimeClock()
        return Fixture(
            device: device,
            adapter: adapter,
            runtime: try RuntimeCoordinator(daemonBootID: "daemon-scenario", adapters: [adapter], clock: clock),
            store: ScenarioRunStore(root: root),
            clock: clock
        )
    }

    static func pngHeader(width: UInt32, height: UInt32) -> Data {
        func bytes(_ value: UInt32) -> [UInt8] {
            [UInt8((value >> 24) & 0xff), UInt8((value >> 16) & 0xff), UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
        }
        return Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13] + Array("IHDR".utf8) + bytes(width) + bytes(height))
    }
}

private struct ScenarioApplicationAdapter: SessionAdapter {
    let adapterID = "scenario-application"
    let namespace = DeviceNamespace.androidEmulator
    let device: DeviceDescriptor
    let connection: ScenarioApplications

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }
    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor { device }
    func createSession(
        for device: DeviceDescriptor, token: GenerationToken, policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection { connection }
    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }
    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

private actor ScenarioApplications: ApplicationConnection {
    private(set) var events: [String] = []
    private let unused = TrailError(code: .capabilityUnavailable, message: "Unsupported application operation.")

    func ping() async throws {}
    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
    func launchApplication(_ applicationID: String, options: ApplicationLaunchOptions) async throws {
        events.append("launch " + applicationID)
    }
    func clearApplicationData(_ applicationID: String) async throws { events.append("clear " + applicationID) }
    func listInstalledApplications() async throws -> [InstalledApplication] { [] }
    func applicationIcon(_ applicationID: String) async throws -> ApplicationIcon { throw unused }
    func installApplication(at bundleURL: URL) async throws -> String? { throw unused }
    func uninstallApplication(_ applicationID: String) async throws { throw unused }
    func activateApplication(_ applicationID: String) async throws { throw unused }
    func terminateApplication(_ applicationID: String) async throws { throw unused }
    func resetApplication(_ applicationID: String) async throws { throw unused }
    func openApplicationURL(_ url: URL) async throws { throw unused }
    func applicationDetails(_ applicationID: String, includeDataSize: Bool) async throws -> ApplicationDetails { throw unused }
    func exportApplication(_ applicationID: String, to directory: URL) async throws -> [URL] { throw unused }
}
