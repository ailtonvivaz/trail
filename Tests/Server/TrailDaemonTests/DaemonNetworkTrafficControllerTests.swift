import Foundation
import Testing
@testable import TrailDaemon
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

@Suite("Daemon Network traffic controller")
struct DaemonNetworkTrafficControllerTests {
    @Test("start reports reattach, status verifies traffic, and stop cleans every owner")
    func lifecycle() async throws {
        let fixture = try Self.makeFixture(suffix: "lifecycle")
        defer { Self.removeFixtureDirectory(fixture.dataDirectory) }

        let started = try await fixture.controller.start(
            deviceID: fixture.device.deviceID,
            request: NetworkTrafficStartRequest(
                applicationID: "com.example.network",
                trafficID: "traffic-lifecycle",
            ),
            owner: Self.owner(suffix: "lifecycle"),
        )
        #expect(started.lifecycle == .reattachRequired)
        #expect(started.trafficID == "traffic-lifecycle")
        #expect(started.applicationID == "com.example.network")
        #expect(started.sessionID != nil)
        #expect(started.generation != nil)
        #expect(started.proxy == "127.0.0.1:18888")
        #expect(started.mechanism == "test-hooks")
        #expect(started.caInstalled == true)
        #expect(started.requiresRelaunch == true)
        #expect(started.verified == false)

        let configuration = try #require(await fixture.provider.lastConfiguration())
        let certificatePath = try #require(configuration.caCertificatePath)
        #expect(configuration.trafficID == "traffic-lifecycle")
        #expect(configuration.applicationID == "com.example.network")
        #expect(try String(contentsOfFile: certificatePath, encoding: .utf8) == Self.certificatePEM)

        let subscription = try await fixture.broker.subscribe(
            deviceID: fixture.device.deviceID,
            trafficID: "traffic-lifecycle",
        )
        let refreshed = try await fixture.controller.state(deviceID: fixture.device.deviceID)
        #expect(refreshed.lifecycle == .intercepting)
        #expect(refreshed.verified == true)
        // Verified after the relaunch: the relaunch is done, every reader stops asking for it (B7).
        #expect(refreshed.requiresRelaunch == false)
        #expect(refreshed.openConnectionCount == 3)

        let stopped = await fixture.controller.stop(deviceID: fixture.device.deviceID)
        #expect(stopped.lifecycle == .off)
        #expect(stopped.reason == nil)
        #expect(await fixture.provider.clearCallCount() == 1)
        #expect(await fixture.proxy.stopCount == 1)
        #expect(await subscription.subscriber.next() == .closed(.trafficStopped))

        let session = try #require(await fixture.runtimeService.sessionSnapshots().first)
        #expect(session.refcount == 0)
        #expect(session.owners.isEmpty)
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("Android traffic translates the host listener to the Emulator gateway")
    func androidGuestProxyHost() async throws {
        let fixture = try Self.makeFixture(
            suffix: "android-host",
            namespace: .androidEmulator,
        )
        defer { Self.removeFixtureDirectory(fixture.dataDirectory) }

        let started = try await fixture.controller.start(
            deviceID: fixture.device.deviceID,
            request: NetworkTrafficStartRequest(
                applicationID: "com.example.network",
                trafficID: "traffic-android-host",
            ),
            owner: Self.owner(suffix: "android-host"),
        )

        #expect(started.proxy == "10.0.2.2:18888")
        let configuration = try #require(await fixture.provider.lastConfiguration())
        #expect(configuration.host == "10.0.2.2")
        #expect(configuration.port == 18888)

        _ = await fixture.controller.stop(deviceID: fixture.device.deviceID)
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("failed start rolls back guest, proxy, broker, and Runtime lease")
    func startRollback() async throws {
        let failure = TrailError(
            code: .hostTransportUnavailable,
            message: "test configure failure",
        )
        let fixture = try Self.makeFixture(suffix: "rollback", configureFailure: failure)
        defer { Self.removeFixtureDirectory(fixture.dataDirectory) }

        do {
            _ = try await fixture.controller.start(
                deviceID: fixture.device.deviceID,
                request: NetworkTrafficStartRequest(
                    applicationID: "com.example.rollback",
                    trafficID: "traffic-rollback",
                ),
                owner: Self.owner(suffix: "rollback"),
            )
            Issue.record("A failed guest configuration must fail traffic start")
        } catch let error as TrailError {
            #expect(error.code == failure.code)
        }

        #expect(await fixture.proxy.startCount == 1)
        #expect(await fixture.proxy.stopCount == 1)
        #expect(await fixture.provider.clearCallCount() == 0)
        await #expect(throws: TrailError.self) {
            _ = try await fixture.broker.subscribe(
                deviceID: fixture.device.deviceID,
                trafficID: "traffic-rollback",
            )
        }
        let session = try #require(await fixture.runtimeService.sessionSnapshots().first)
        #expect(session.refcount == 0)
        #expect(session.owners.isEmpty)
        #expect(try await fixture.controller.state(deviceID: fixture.device.deviceID).lifecycle == .off)
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("shutdown closes active traffic and permanently rejects new admission")
    func shutdown() async throws {
        let fixture = try Self.makeFixture(suffix: "shutdown")
        defer { Self.removeFixtureDirectory(fixture.dataDirectory) }
        _ = try await fixture.controller.start(
            deviceID: fixture.device.deviceID,
            request: NetworkTrafficStartRequest(
                applicationID: "com.example.shutdown",
                trafficID: "traffic-shutdown",
            ),
            owner: Self.owner(suffix: "shutdown"),
        )
        let subscription = try await fixture.broker.subscribe(
            deviceID: fixture.device.deviceID,
            trafficID: "traffic-shutdown",
        )

        await fixture.controller.shutdown()
        await fixture.controller.shutdown()

        #expect(await fixture.provider.clearCallCount() == 1)
        #expect(await fixture.proxy.stopCount == 1)
        #expect(await subscription.subscriber.next() == .closed(.daemonShutdown))
        let session = try #require(await fixture.runtimeService.sessionSnapshots().first)
        #expect(session.refcount == 0)
        #expect(session.owners.isEmpty)
        await #expect(throws: TrailError.self) {
            _ = try await fixture.controller.start(
                deviceID: fixture.device.deviceID,
                request: NetworkTrafficStartRequest(
                    applicationID: "com.example.shutdown",
                    trafficID: "traffic-after-shutdown",
                ),
                owner: Self.owner(suffix: "after-shutdown"),
            )
        }
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("condition apply, readback, reconcile, and clear target one active traffic")
    func conditionerLifecycle() async throws {
        let fixture = try Self.makeFixture(suffix: "conditioner")
        defer { Self.removeFixtureDirectory(fixture.dataDirectory) }
        _ = try await fixture.controller.start(
            deviceID: fixture.device.deviceID,
            request: NetworkTrafficStartRequest(
                applicationID: "com.example.conditioner",
                trafficID: "traffic-conditioner",
            ),
            owner: Self.owner(suffix: "conditioner"),
        )

        let edge = try NetworkCondition.preset(.edge)
        let applied = try await fixture.controller.applyCondition(
            trafficID: "traffic-conditioner",
            condition: edge,
        )
        #expect(applied.trafficID == "traffic-conditioner")
        #expect(applied.condition == edge)
        #expect(applied.generation == 1)
        #expect(try await fixture.controller.conditionState(
            trafficID: "traffic-conditioner"
        ) == applied)
        #expect(try await fixture.controller.reconcileCondition(
            trafficID: "traffic-conditioner"
        ) == applied)

        let cleared = try await fixture.controller.clearCondition(
            trafficID: "traffic-conditioner"
        )
        #expect(cleared.condition == .unlimited)
        #expect(cleared.generation == 2)

        _ = await fixture.controller.stop(deviceID: fixture.device.deviceID)
        await #expect(throws: TrailError.self) {
            _ = try await fixture.controller.conditionState(
                trafficID: "traffic-conditioner"
            )
        }
        _ = await fixture.runtimeService.shutdown()
    }

    struct Fixture: Sendable {
        let device: DeviceDescriptor
        let runtimeService: DaemonRuntimeService
        let provider: TrafficNetworkProvider
        let broker: NetworkEventBroker
        let proxy: TrafficProxy
        let controller: DaemonNetworkTrafficController
        let dataDirectory: URL
    }

    static func makeFixture(
        suffix: String,
        configureFailure: TrailError? = nil,
        namespace: DeviceNamespace = .iOSSimulator,
        locateReactNative: DaemonNetworkTrafficController.ReactNativeLocating? = { _, _ in nil },
        reactNativeSourceFactory: DaemonNetworkTrafficController.ReactNativeSourceFactory? = nil,
    ) throws -> Fixture {
        let isAndroid = namespace == .androidEmulator
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: namespace, nativeIdentifier: "traffic-\(suffix)"),
            platform: isAndroid ? .android : .iOS,
            environment: isAndroid ? .emulator : .simulator,
            name: isAndroid ? "Traffic Android" : "Traffic iPhone",
            runtime: isAndroid ? "Android Test" : "iOS Test",
            observedState: .started,
            bootIdentity: "traffic-boot-\(suffix)",
            observedMonotonicNanoseconds: 1,
        )
        let provider = TrafficNetworkProvider(
            namespace: namespace,
            configureFailure: configureFailure,
        )
        let runtimeService = try DaemonRuntimeService(
            daemonBootID: "daemon-traffic-\(suffix)",
            adapters: [FakeSessionAdapter(namespace: namespace, devices: [device])],
            toolProviders: [provider],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator(),
        )
        let broker = NetworkEventBroker()
        let proxy = TrafficProxy()
        let dataDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-network-traffic-tests-\(UUID().uuidString)", isDirectory: true)
        return Fixture(
            device: device,
            runtimeService: runtimeService,
            provider: provider,
            broker: broker,
            proxy: proxy,
            controller: DaemonNetworkTrafficController(
                runtimeService: runtimeService,
                broker: broker,
                dataDirectory: dataDirectory,
                proxyFactory: { _, _, _ in proxy },
                locateReactNative: locateReactNative,
                reactNativeSourceFactory: reactNativeSourceFactory,
            ),
            dataDirectory: dataDirectory,
        )
    }

    static func owner(suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "traffic-controller-tests",
            operation: "tools.network.traffic",
            correlationID: "traffic-\(suffix)",
        )
    }

    static func removeFixtureDirectory(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            Issue.record("Could not remove Network traffic test directory: \(error)")
        }
    }

    fileprivate static let certificatePEM = """
    -----BEGIN CERTIFICATE-----
    TRAIL-TEST
    -----END CERTIFICATE-----
    """
}

actor TrafficProxy: NetworkProxyServing {
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private var running = false
    private var condition = NetworkConditionRuntimeState(
        condition: .unlimited,
        generation: 0
    )

    func start() async throws -> NetworkProxyServerEndpoint {
        startCount += 1
        running = true
        return NetworkProxyServerEndpoint(
            host: "127.0.0.1",
            port: 18888,
            certificateAuthorityPEM: DaemonNetworkTrafficControllerTests.certificatePEM,
        )
    }

    func probe() async -> NetworkProxyServerProbe {
        NetworkProxyServerProbe(
            running: running,
            host: running ? "127.0.0.1" : nil,
            port: running ? 18888 : nil,
            openConnectionCount: running ? 3 : 0,
        )
    }

    func applyNetworkCondition(
        _ condition: NetworkCondition
    ) async throws -> NetworkConditionRuntimeState {
        try requireRunning()
        self.condition = NetworkConditionRuntimeState(
            condition: condition,
            generation: self.condition.generation + 1
        )
        return self.condition
    }

    func clearNetworkCondition() async throws -> NetworkConditionRuntimeState {
        try await applyNetworkCondition(.unlimited)
    }

    func currentNetworkCondition() async throws -> NetworkConditionRuntimeState {
        try requireRunning()
        return condition
    }

    func reconcileNetworkCondition() async throws -> NetworkConditionRuntimeState {
        try await currentNetworkCondition()
    }

    func stop() async {
        guard running else { return }
        running = false
        stopCount += 1
    }

    private func requireRunning() throws {
        guard running else {
            throw TrailError(code: .capabilityUnavailable, message: "Test proxy is stopped.")
        }
    }
}

actor TrafficNetworkProvider: NetworkToolProvider {
    nonisolated let providerID = "traffic-network-provider"
    nonisolated let namespace: DeviceNamespace

    private let configureFailure: TrailError?
    private var configurations: [NetworkProxyConfiguration] = []
    private var clearCalls = 0

    init(namespace: DeviceNamespace, configureFailure: TrailError?) {
        self.namespace = namespace
        self.configureFailure = configureFailure
    }

    func capabilities(for _: ToolSessionContext) async throws -> [ToolCapabilityAvailability] {
        [
            ToolCapabilityAvailability(
                id: .network,
                status: .ready,
                operations: [
                    ToolOperationAvailability(id: "clear", status: .ready),
                    ToolOperationAvailability(id: "configure", status: .ready),
                    ToolOperationAvailability(id: "probe", status: .ready),
                ],
            ),
        ]
    }

    func configureNetworkProxy(
        _ request: NetworkProxyConfiguration,
        for _: ToolSessionContext,
    ) async throws -> NetworkProxyConfigurationPayload {
        configurations.append(request)
        if let configureFailure { throw configureFailure }
        return NetworkProxyConfigurationPayload(
            proxy: "\(request.host):\(request.port)",
            mechanism: "test-hooks",
            caInstalled: request.caCertificatePath != nil,
            requiresRelaunch: true,
        )
    }

    func clearNetworkProxy(for _: ToolSessionContext) async throws {
        clearCalls += 1
    }

    func probeNetworkProxy(
        _ request: NetworkProxyProbeRequest,
        for _: ToolSessionContext,
    ) async throws -> NetworkProxyProbePayload {
        NetworkProxyProbePayload(
            verified: true,
            trafficID: request.trafficID,
            processID: 42,
        )
    }

    func lastConfiguration() -> NetworkProxyConfiguration? {
        configurations.last
    }

    func clearCallCount() -> Int {
        clearCalls
    }
}
