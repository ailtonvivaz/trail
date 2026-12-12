import Foundation
import Testing
@testable import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailWorkspace

/// The runner on a real Session over the fake adapter: one app with a "Continue" button.
struct ScenarioRunnerTests {
    static let applicationID = "app.trail.fixture"

    @Test("Steps run in order and the first failure skips later input while preserving evidence")
    func firstFailureStops() async throws {
        let (taps, input) = AsyncStream<Void>.makeStream()
        let fixture = try Self.makeFixture(onAction: { _ in input.yield(()) })
        let next = try Self.observation(button: "Done")
        // Advance the fake screen on dispatch, independent of how many reads grounding needs.
        async let update: Void = {
            for await _ in taps {
                await fixture.adapter.setPerceptionSequence([next], applicationID: Self.applicationID)
            }
        }()
        let scenario = try ScenarioParser.parse("""
        name: Runner
        app: \(Self.applicationID)
        env:
          SECRET: { secret: true, required: true }
        steps:
          - tap: Continue
          - assertVisible: { id: primary, role: button }
          - assertText: { id: primary, text: Done }
          - assertVisible: Missing
            timeout: 200ms
          - tap: Done
        """).get()
        let (run, published) = try await Self.run(scenario, fixture: fixture, env: ["SECRET": "hunter2"])

        input.finish()
        await update
        let inputs = await fixture.adapter.recordedEvents().filter { $0.stage == .input }
        #expect(run.verdict == .failed)
        #expect(run.steps.map(\.verdict) == [.passed, .passed, .passed, .failed, .skipped])
        #expect(inputs.map(\.detail) == ["element:tap"])
        #expect(run.steps[0].message == nil)
        #expect(run.steps[3].code == ScenarioRunStep.Code.assertionFailed)
        #expect(run.steps[3].message?.contains("notFound") == true)
        #expect(run.steps[0].evidence?.screenshot == "steps/000-screenshot.png")
        #expect(run.steps[0].evidence?.snapshot == "steps/000-snapshot.json")
        #expect(run.steps[0].line == 6)
        // Every change reached the observer, ending on the final Run.
        #expect(published.first?.verdict == .running)
        #expect(published.last == run)
        // run.json is the same Run.
        let stored = try fixture.store.read(runID: run.id)
        #expect(stored.verdict == run.verdict)
        #expect(stored.steps.map(\.verdict) == run.steps.map(\.verdict))
        _ = await fixture.runtime.shutdown()
    }

    @Test("waitFor fails as sync_timeout, not as an assertion")
    func waitForIsSynchronization() async throws {
        let fixture = try Self.makeFixture()
        let scenario = try ScenarioParser.parse("""
        name: Wait
        app: \(Self.applicationID)
        steps:
          - waitFor: Never
            timeout: 200ms
        """).get()
        let (run, _) = try await Self.run(scenario, fixture: fixture)
        #expect(run.steps[0].code == ScenarioRunStep.Code.syncTimeout)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A missing element action target fails with the wait's reason before any input")
    func implicitWait() async throws {
        let fixture = try Self.makeFixture()
        let scenario = try ScenarioParser.parse("""
        name: Implicit
        app: \(Self.applicationID)
        steps:
          - tap: Nowhere
            timeout: 200ms
        """).get()
        let (run, _) = try await Self.run(scenario, fixture: fixture)
        #expect(run.steps[0].verdict == .failed)
        #expect(run.steps[0].code == TrailErrorCode.targetNotFound.rawValue)
        #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .input }.isEmpty)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A secret never reaches run.json")
    func secretsMasked() async throws {
        let fixture = try Self.makeFixture()
        let scenario = try ScenarioParser.parse("""
        name: Secret
        app: \(Self.applicationID)
        env:
          PASSWORD: { required: true, secret: true }
        steps:
          - assertText: { id: primary, text: "${PASSWORD}" }
            timeout: 200ms
        """).get()
        let (run, _) = try await Self.run(scenario, fixture: fixture, env: ["PASSWORD": "hunter2"])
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
          - tap: Continue
        """).get()
        let (run, _) = try await Self.run(scenario, fixture: fixture)
        #expect(run.verdict == .failed)
        #expect(run.error?.code == TrailErrorCode.invalidArgument.rawValue)
        #expect(run.steps.map(\.verdict) == [.skipped])
        _ = await fixture.runtime.shutdown()
    }

    @Test("Launch, terminate, clear data and open URL end with a settled wait (semantic on the app, else visual)")
    func lifecycleSettles() async throws {
        let fixture = try Self.makeFixture()
        let runner = ScenarioRunner(store: fixture.store)
        let timeout = try ScenarioTimeout(milliseconds: 2_000)
        let (semantic, visual) = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "scenario-runner",
                operation: "scenario.run",
                correlationID: "scenario-runner"
            )
        ) { access in
            (
                try await runner.settle(app: Self.applicationID, timeout: timeout, access: access),
                try await runner.settle(app: nil, timeout: timeout, access: access)
            )
        }
        #expect(semantic.note == nil)
        // The fake has no visual reading: the action stands, the unread screen is a note.
        #expect(visual.failure == nil)
        #expect(visual.note?.contains("reading the screen after it failed") == true)
        _ = await fixture.runtime.shutdown()
    }

    @Test("back uses bestEffort on iOS and system Back on Android")
    func backPlatformBehavior() async throws {
        let scenario = try ScenarioParser.parse("""
        name: Back
        app: \(Self.applicationID)
        steps:
          - back: {}
            timeout: 200ms
        """).get()
        for (platform, expectedBestEffort) in [(DevicePlatform.iOS, true), (DevicePlatform.android, false)] {
            let actions = RecordedActions()
            let fixture = try Self.makeFixture(platform: platform, onAction: { actions.append($0) })
            _ = try await Self.run(scenario, fixture: fixture)
            #expect(actions.all == [.physical(.back(bestEffort: expectedBestEffort))])
            _ = await fixture.runtime.shutdown()
        }
    }

    // MARK: Fixture

    struct Fixture: Sendable {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let runtime: RuntimeCoordinator
        let store: ScenarioRunStore
    }

    final class Published: @unchecked Sendable {
        private let lock = NSLock()
        private var runs: [ScenarioRun] = []
        func append(_ run: ScenarioRun) { lock.withLock { runs.append(run) } }
        var all: [ScenarioRun] { lock.withLock { runs } }
    }

    final class RecordedActions: @unchecked Sendable {
        private let lock = NSLock()
        private var actions: [PlatformInputAction] = []
        func append(_ action: PlatformInputAction) { lock.withLock { actions.append(action) } }
        var all: [PlatformInputAction] { lock.withLock { actions } }
    }

    static func run(
        _ scenario: Scenario,
        fixture: Fixture,
        env: [String: String] = [:]
    ) async throws -> (ScenarioRun, [ScenarioRun]) {
        let runner = ScenarioRunner(store: fixture.store)
        let request = try ScenarioRunner.Request(
            runID: UUID().uuidString.lowercased(),
            scenario: scenario,
            fileName: "runner.trailscn",
            source: "source",
            environment: ScenarioEnvironment(scenario: scenario, provided: env),
            device: .init(id: fixture.device.deviceID.rawValue, platform: fixture.device.platform, name: "Fake")
        )
        let published = Published()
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
        return Fixture(
            device: device,
            adapter: adapter,
            runtime: try RuntimeCoordinator(daemonBootID: "daemon-scenario", adapters: [adapter]),
            store: ScenarioRunStore(root: root)
        )
    }

    static func pngHeader(width: UInt32, height: UInt32) -> Data {
        func bytes(_ value: UInt32) -> [UInt8] {
            [UInt8((value >> 24) & 0xff), UInt8((value >> 16) & 0xff), UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
        }
        return Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13] + Array("IHDR".utf8) + bytes(width) + bytes(height))
    }
}
