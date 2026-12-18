import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
import TrailWorkspace
@testable import TrailDaemon

struct DaemonApplicationTests {
    @Test("A Scenario that erases app data starts on a simulator without confirmation")
    func scenarioErasesOnSimulator() async throws {
        let fixture = try Fixture.make()
        let result = try await fixture.application.startScenarioRun(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(index: 0, operation: "scenario.run"),
            source: """
            name: Example
            app: com.example.app
            steps:
              - launch_app: {}
              - erase_app: { operation: clear_data, applicationId: com.example.other }
              - erase_app: { operation: reset }
            """,
            fileName: "example.trail",
            environment: [:],
            client: .init(deviceID: fixture.device.deviceID.rawValue, kind: .test, instanceID: "scenario-test")
        )
        let started = try result.get()
        #expect(started.error == nil)
        #expect(started.steps.map(\.tool) == ["launch_app", "erase_app", "erase_app"])
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Releasing control while a Scenario still opens its Session keeps it from running")
    func releaseWithdrawsStartingScenario() async throws {
        let fixture = try Fixture.make()
        let creation = await fixture.adapter.barrier(for: .create)
        await creation.close()
        let start = Task {
            try await fixture.application.startScenarioRun(
                deviceID: fixture.device.deviceID,
                owner: Self.owner(index: 0, operation: "scenario.run"),
                source: """
                name: Example
                app: com.example.app
                steps:
                  - go_home
                """,
                fileName: "example.trail",
                environment: [:],
                client: .init(deviceID: fixture.device.deviceID.rawValue, kind: .test, instanceID: "scenario-test")
            )
        }
        await creation.waitForArrivals(1)

        _ = try await fixture.application.releaseDeviceControl(for: fixture.device.deviceID)
        await creation.open()

        let error = await #expect(throws: TrailError.self) { _ = try await start.value }
        #expect(error?.code == .cancelled)
        #expect(fixture.application.scenarioRunStates.latest(for: fixture.device.deviceID) == nil)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("A .trail file runs through the batch's mapping and the plan executor down to the Session")
    func scenarioRuns() async throws {
        let fixture = try Fixture.make()
        let changes = fixture.application.scenarioRunStates.changes(for: fixture.device.deviceID)
        let result = try await fixture.application.startScenarioRun(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(index: 0, operation: "scenario.run"),
            source: """
            name: Example
            app: com.example.app
            steps:
              - tap: { point: { x: 0.5, y: 0.5 } }
                title: Middle
            """,
            fileName: "example.trail",
            environment: [:],
            client: .init(deviceID: fixture.device.deviceID.rawValue, kind: .test, instanceID: "scenario-test")
        )
        let started = try result.get()
        #expect(started.steps.map(\.tool) == ["tap"])
        #expect(started.steps.map(\.title) == ["Middle"])
        var finished: ScenarioRun?
        for await run in changes where run.id == started.id && run.isFinished {
            finished = run
            break
        }
        let run = try #require(finished)
        // This fake Session has no input: the step reached it and carries the Session's own code.
        #expect(run.verdict == .failed)
        #expect(run.steps[0].verdict == .failed)
        #expect(run.steps[0].code == TrailErrorCode.capabilityUnavailable.rawValue)
        #expect(run.steps[0].summary == "tap 0.5,0.5")
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Health exposes one boot identity and deterministically ordered adapter descriptors")
    func healthAndDiscovery() async throws {
        let fixture = try Fixture.make()

        let health = await fixture.application.health()
        #expect(health.daemonBootID == "daemon-boot")
        #expect(health.lifecyclePhase == .accepting)
        #expect(health.isReady)
        #expect(health.adapters.map(\.adapterID) == ["fake-ios-simulator"])

        let discovery = try await fixture.application.discoverDevices()
        #expect(discovery.devices == [fixture.device])
        #expect(discovery.diagnostics.isEmpty)

        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Finite probe pings, snapshots while owned, and releases before returning")
    func finiteProbeOwnsAndReleases() async throws {
        let fixture = try Fixture.make()
        let result = try await fixture.application.probeSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner(index: 1, operation: "session.probe")
        )

        #expect(result.released)
        #expect(result.session.sessionID == result.ping.sessionID)
        #expect(result.session.generation == result.ping.generation)
        #expect(result.session.refcount == 1)
        #expect(result.session.owners.count == 1)
        #expect(result.session.owners.first?.operation == "session.probe")

        let afterProbe = try #require(
            try await fixture.application.sessionSnapshots().first
        )
        #expect(afterProbe.refcount == 0)
        #expect(afterProbe.owners.isEmpty)

        let events = await fixture.adapter.recordedEvents()
        #expect(events.filter { $0.stage == .ping }.count == 2)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Tool capability discovery uses and releases the same finite Session")
    func toolCapabilitiesOwnAndRelease() async throws {
        let fixture = try Fixture.make()

        let report = try await fixture.application.toolCapabilities(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner(index: 2, operation: "tools.capabilities")
        )

        #expect(report.providerID == "test-ios-tools")
        #expect(report.deviceID == fixture.device.deviceID)
        #expect(report.capabilities.map(\.id) == [.logs, .network])
        let snapshot = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(snapshot.refcount == 0)
        #expect(snapshot.owners.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Finite log backfill uses one Runtime Session and releases ownership before returning")
    func logBackfillOwnsAndReleases() async throws {
        let fixture = try Fixture.make()
        let request = try LogBackfillRequest(
            scope: .application,
            applicationID: "com.example.trail",
            limit: 2,
            lookbackSeconds: 12
        )

        let result = try await fixture.application.readLogBackfill(
            deviceID: fixture.device.deviceID,
            request: request,
            owner: try Self.owner(index: 3, operation: "tools.logs.backfill")
        )

        let observation = try #require(await fixture.logProbe.observation())
        #expect(observation.request == request)
        #expect(observation.context.deviceID == result.deviceID)
        #expect(observation.context.sessionID == result.sessionID)
        #expect(observation.context.generation == result.generation)
        #expect(result.entries.map(\.raw) == ["recent", "older"])
        #expect(result.diagnostics == [
            SafeDiagnostic(code: "fixture", message: "finite log backfill")
        ])

        let createEvents = await fixture.adapter.recordedEvents().filter { $0.stage == .create }
        #expect(createEvents.count == 1)
        #expect(createEvents.first?.sessionID == observation.context.sessionID)
        #expect(createEvents.first?.deviceID == fixture.device.deviceID)

        let afterBackfill = try #require(
            try await fixture.application.sessionSnapshots().first
        )
        #expect(afterBackfill.refcount == 0)
        #expect(afterBackfill.owners.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Finite Network operations preserve Session identity and release ownership")
    func networkOperationsOwnAndRelease() async throws {
        let fixture = try Fixture.make()
        let configuration = try NetworkProxyConfiguration(
            port: 8_888,
            trafficID: "capture-1",
            applicationID: "com.example.trail"
        )

        let configured = try await fixture.application.configureNetworkProxy(
            deviceID: fixture.device.deviceID,
            request: configuration,
            owner: try Self.owner(index: 4, operation: "tools.network.configure")
        )
        let probed = try await fixture.application.probeNetworkProxy(
            deviceID: fixture.device.deviceID,
            request: NetworkProxyProbeRequest(
                trafficID: "capture-1",
                applicationID: "com.example.trail"
            ),
            owner: try Self.owner(index: 5, operation: "tools.network.probe")
        )
        let cleared = try await fixture.application.clearNetworkProxy(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner(index: 6, operation: "tools.network.clear")
        )

        #expect(configured.deviceID == fixture.device.deviceID)
        #expect(configured.proxy == "127.0.0.1:8888")
        #expect(probed.verified)
        #expect(probed.trafficID == "capture-1")
        #expect(cleared.cleared)
        let snapshot = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(snapshot.refcount == 0)
        #expect(snapshot.owners.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Cancellation during a finite probe releases its lease and leaves no active resource")
    func cancelledProbeReleases() async throws {
        let fixture = try Fixture.make()
        let warmHold = try await fixture.application.openSessionHold(
            connectionID: "warm",
            deviceID: fixture.device.deviceID,
            owner: try Self.owner(index: 1, operation: "session.hold")
        )
        _ = await warmHold.close(reason: .clientRequest)

        let pingBarrier = await fixture.adapter.barrier(for: .ping)
        await pingBarrier.close()
        let probe = Task {
            try await fixture.application.probeSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner(index: 2, operation: "session.probe")
            )
        }
        await pingBarrier.waitForArrivals(2)
        probe.cancel()
        await pingBarrier.open()

        do {
            _ = try await probe.value
            Issue.record("The cancelled probe should not return a result")
        } catch let error as TrailError {
            #expect(error.code == .cancelled)
        }

        _ = await (await fixture.application.beginShutdown()).value
        #expect((await fixture.adapter.activeSessionCount()) == 0)
        let events = await fixture.adapter.recordedEvents()
        #expect(events.filter { $0.stage == .shutdown }.count == 1)
    }

    @Test("A Session hold owns one handle and its first explicit close is idempotent")
    func holdClosesIdempotently() async throws {
        let fixture = try Fixture.make()
        let hold = try await fixture.application.openSessionHold(
            connectionID: "connection-1",
            deviceID: fixture.device.deviceID,
            owner: try Self.owner(index: 1, operation: "session.hold")
        )
        #expect(hold.snapshot.refcount == 1)

        let first = await hold.close(reason: .clientRequest)
        let second = await hold.close(reason: .daemonShutdown)
        #expect(first == second)
        #expect(first.reason == .clientRequest)

        let snapshot = try #require(
            try await fixture.application.sessionSnapshots().first
        )
        #expect(snapshot.refcount == 0)
        #expect(snapshot.owners.isEmpty)

        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Shutdown drains holds, closes Runtime once, and permanently stops admission")
    func shutdownIsIdempotent() async throws {
        let fixture = try Fixture.make()
        let hold = try await fixture.application.openSessionHold(
            connectionID: "connection-1",
            deviceID: fixture.device.deviceID,
            owner: try Self.owner(index: 1, operation: "session.hold")
        )

        let first = await fixture.application.beginShutdown()
        let second = await fixture.application.beginShutdown()
        async let firstResult = first.value
        async let secondResult = second.value
        let results = await (firstResult, secondResult)

        #expect(results.0 == results.1)
        #expect(results.0.daemonBootID == "daemon-boot")
        #expect((await fixture.application.lifecyclePhase()) == .stopped)
        #expect(!(await fixture.application.health()).isReady)
        #expect((await hold.close(reason: .clientRequest)).reason == .daemonShutdown)
        #expect((await fixture.adapter.activeSessionCount()) == 0)

        let events = await fixture.adapter.recordedEvents()
        #expect(events.filter { $0.stage == .shutdown }.count == 1)
        #expect(events.filter { $0.stage == .adapterShutdown }.count == 1)

        do {
            _ = try await fixture.application.probeSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner(index: 2, operation: "session.probe")
            )
            Issue.record("A stopped daemon must reject new admission")
        } catch let error as TrailError {
            #expect(error.code == .daemonUnavailable)
        }
    }

    private static func owner(index: Int, operation: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "daemon-test-\(index)",
            operation: operation,
            correlationID: "correlation-\(index)"
        )
    }

    private struct Fixture {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let application: DaemonApplication
        let logProbe: DaemonLogBackfillProbe

        static func make() throws -> Fixture {
            let device = try DeviceDescriptor(
                deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "device"),
                platform: .iOS,
                environment: .simulator,
                name: "iPhone",
                runtime: "iOS",
                observedState: .started,
                bootIdentity: "boot-device",
                observedMonotonicNanoseconds: 1
            )
            let adapter = FakeSessionAdapter(devices: [device])
            let logProbe = DaemonLogBackfillProbe()
            let runtimeService = try DaemonRuntimeService(
                daemonBootID: "daemon-boot",
                adapters: [adapter],
                toolProviders: [TestToolProvider(logProbe: logProbe)],
                clock: FakeRuntimeClock(),
                idGenerator: FakeIDGenerator()
            )
            return Fixture(
                device: device,
                adapter: adapter,
                application: DaemonApplication(runtimeService: runtimeService),
                logProbe: logProbe
            )
        }
    }
}

private struct TestToolProvider: LogsToolProvider, NetworkToolProvider {
    let providerID = "test-ios-tools"
    let namespace = DeviceNamespace.iOSSimulator
    let logProbe: DaemonLogBackfillProbe

    func capabilities(
        for context: ToolSessionContext
    ) async throws -> [TrailTools.ToolCapabilityAvailability] {
        #expect(context.deviceID.namespace == .iOSSimulator)
        return [
            TrailTools.ToolCapabilityAvailability(
                id: .logs,
                status: .ready,
                operations: [
                    TrailTools.ToolOperationAvailability(
                        id: "backfill",
                        status: .ready
                    ),
                ]
            ),
            TrailTools.ToolCapabilityAvailability(
                id: .network,
                status: .ready,
                operations: [
                    TrailTools.ToolOperationAvailability(id: "clear", status: .ready),
                    TrailTools.ToolOperationAvailability(id: "configure", status: .ready),
                    TrailTools.ToolOperationAvailability(id: "probe", status: .ready),
                ]
            ),
        ]
    }

    func readLogBackfill(
        _ request: LogBackfillRequest,
        for context: ToolSessionContext
    ) async throws -> LogBackfillProviderPayload {
        await logProbe.record(request: request, context: context)
        return LogBackfillProviderPayload(
            entries: [
                daemonTestLogEntry(raw: "recent", message: "recent log"),
                daemonTestLogEntry(raw: "older", message: "older log"),
            ],
            diagnostics: [
                SafeDiagnostic(code: "fixture", message: "finite log backfill")
            ]
        )
    }

    func configureNetworkProxy(
        _ request: NetworkProxyConfiguration,
        for context: ToolSessionContext
    ) async throws -> NetworkProxyConfigurationPayload {
        NetworkProxyConfigurationPayload(
            proxy: "\(request.host):\(request.port)",
            mechanism: "test",
            caInstalled: request.caCertificatePath != nil,
            requiresRelaunch: true
        )
    }

    func clearNetworkProxy(for context: ToolSessionContext) async throws {}

    func probeNetworkProxy(
        _ request: NetworkProxyProbeRequest,
        for context: ToolSessionContext
    ) async throws -> NetworkProxyProbePayload {
        NetworkProxyProbePayload(
            verified: true,
            trafficID: request.trafficID,
            processID: 42
        )
    }
}
