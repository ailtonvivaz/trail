import Foundation
import Synchronization
import Testing
import TrailIOSSimulator
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailIOSSimulatorTools

@Suite("iOS Simulator Network Tools")
struct IOSSimulatorNetworkToolProviderTests {
    @Test("Provider configures Network with Session identity and a fake native executor")
    func providerConfigurationPreservesSessionIdentity() async throws {
        let fixture = try NetworkCoordinatorFixture(testName: "provider-configure")
        defer { fixture.removeTemporaryFiles() }
        let executor = ScriptedNetworkCommandExecutor(
            outcomes: fiveEmptyEnvironmentReads + threeSuccesses
        )
        let coordinator = fixture.coordinator(executor: executor)
        let provider = IOSSimulatorToolsProvider(
            configuration: fixture.configuration,
            commandExecutor: executor,
            hooksCoordinator: coordinator
        )
        let toolbox = try TrailToolbox(providers: [provider])
        let runtime = try NetworkProviderRuntimeFixture(nativeIdentifier: fixture.nativeIdentifier)
        let request = try NetworkProxyConfiguration(
            host: "localhost",
            port: 8_888,
            trafficID: "traffic-provider",
            applicationID: "com.example.Provider"
        )

        let pair = try await runtime.runtime.withSession(
            deviceID: runtime.deviceID,
            owner: runtime.owner
        ) { access in
            let result = try await toolbox.configureNetworkProxy(request, using: access)
            return (access, result)
        }

        #expect(pair.1.deviceID == pair.0.deviceID)
        #expect(pair.1.sessionID == pair.0.sessionID)
        #expect(pair.1.generation == pair.0.generation)
        #expect(pair.1.proxy == "localhost:8888")
        #expect(pair.1.mechanism == "dyld-hooks")
        #expect(pair.1.caInstalled == false)
        #expect(pair.1.requiresRelaunch)
        #expect(executor.invocations.count == 8)
        #expect(executor.invocations.allSatisfy { $0.timeoutNanoseconds == fixture.timeout })

        let config = try fixture.readNetworkConfig()
        #expect(config.enabled)
        #expect(config.host == "localhost")
        #expect(config.port == 8_888)
        #expect(config.trafficID == "traffic-provider")
        #expect(config.applicationID == "com.example.Provider")
        #expect(config.handshakePath == fixture.paths.networkHandshake.path)
        _ = await runtime.runtime.shutdown()
    }

    @Test("Activation orders CA and shared hook environment mutations deterministically")
    func activationOrdersCAAndEnvironmentMutations() async throws {
        let fixture = try NetworkCoordinatorFixture(testName: "activation-order")
        defer { fixture.removeTemporaryFiles() }
        try Data("stale".utf8).write(to: fixture.paths.networkHandshake)
        let previousDylib = "/previous/TrailHooks.dylib"
        let previousBundles = "com.example.Existing,com.example.Camera"
        let previousCamera = "/previous/camera.json"
        let caPath = "/tmp/trail-network-root-ca.pem"
        let executor = ScriptedNetworkCommandExecutor(outcomes: [
            .success(stdout: previousDylib + "\n"),
            .success(stdout: previousBundles + "\n"),
            .success(stdout: ""),
            .success(stdout: previousCamera + "\n"),
            .success(stdout: ""),
            .success(),
            .success(),
            .success(),
            .success(),
        ])
        let coordinator = fixture.coordinator(executor: executor)

        let activation = try await coordinator.activateNetwork(
            nativeIdentifier: fixture.nativeIdentifier,
            host: "proxy.internal",
            port: 9_999,
            trafficID: "traffic-order",
            applicationID: "com.example.Network",
            caCertificatePath: caPath
        )

        #expect(activation.proxy == "proxy.internal:9999")
        #expect(activation.caInstalled)
        #expect(!FileManager.default.fileExists(atPath: fixture.paths.networkHandshake.path))
        #expect(executor.invocations.map(\.command) == [
            fixture.launchctl(["getenv", "DYLD_INSERT_LIBRARIES"]),
            fixture.launchctl(["getenv", "TRAIL_HOOKS_BUNDLE_IDS"]),
            fixture.launchctl(["getenv", "TRAIL_PROXY_CONFIG"]),
            fixture.launchctl(["getenv", "TRAIL_CAMERA_CONFIG"]),
            fixture.launchctl(["getenv", "TRAIL_MICROPHONE_CONFIG"]),
            fixture.simctl(["keychain", fixture.nativeIdentifier, "add-root-cert", caPath]),
            fixture.launchctl([
                "setenv", "TRAIL_HOOKS_BUNDLE_IDS",
                "com.example.Camera,com.example.Existing,com.example.Network",
            ]),
            fixture.launchctl([
                "setenv", "TRAIL_PROXY_CONFIG", fixture.paths.networkConfig.path,
            ]),
            fixture.launchctl([
                "setenv", "DYLD_INSERT_LIBRARIES", fixture.dylibURL.path,
            ]),
        ])
        #expect(executor.invocations.allSatisfy { $0.command.environment.isEmpty })

        let config = try fixture.readNetworkConfig()
        #expect(config.enabled)
        #expect(config.host == "proxy.internal")
        #expect(config.port == 9_999)
        #expect(config.trafficID == "traffic-order")
        #expect(config.applicationID == "com.example.Network")
        #expect(config.handshakePath == fixture.paths.networkHandshake.path)
    }

    @Test("Clearing Network preserves a Camera-owned hook environment")
    func clearPreservesSharedCameraOwner() async throws {
        let fixture = try NetworkCoordinatorFixture(testName: "clear-shared-owner")
        defer { fixture.removeTemporaryFiles() }
        let executor = ScriptedNetworkCommandExecutor(outcomes: [
            .success(),
            .success(stdout: fixture.dylibURL.path),
            .success(stdout: "com.example.Camera,com.example.Network"),
            .success(stdout: fixture.paths.networkConfig.path),
            .success(stdout: "/active/camera.json"),
            .success(stdout: ""),
        ])
        let coordinator = fixture.coordinator(executor: executor)

        try await coordinator.deactivateNetwork(nativeIdentifier: fixture.nativeIdentifier)

        #expect(executor.invocations.map(\.command) == [
            fixture.launchctl(["unsetenv", "TRAIL_PROXY_CONFIG"]),
            fixture.launchctl(["getenv", "DYLD_INSERT_LIBRARIES"]),
            fixture.launchctl(["getenv", "TRAIL_HOOKS_BUNDLE_IDS"]),
            fixture.launchctl(["getenv", "TRAIL_PROXY_CONFIG"]),
            fixture.launchctl(["getenv", "TRAIL_CAMERA_CONFIG"]),
            fixture.launchctl(["getenv", "TRAIL_MICROPHONE_CONFIG"]),
        ])
        let config = try fixture.readNetworkConfig()
        #expect(config.enabled == false)
        #expect(config.host == nil)
        #expect(config.port == nil)
        #expect(config.trafficID == nil)
        #expect(config.applicationID == nil)
        #expect(config.handshakePath == nil)
    }

    @Test("Clearing the final hook owner removes dylib and allowlist environment")
    func clearRemovesUnownedHookEnvironment() async throws {
        let fixture = try NetworkCoordinatorFixture(testName: "clear-final-owner")
        defer { fixture.removeTemporaryFiles() }
        let executor = ScriptedNetworkCommandExecutor(outcomes: [
            .success(),
            .success(stdout: fixture.dylibURL.path),
            .success(stdout: "com.example.Network"),
            .success(stdout: fixture.paths.networkConfig.path),
            .success(stdout: ""),
            .success(stdout: ""),
            .success(),
            .success(),
        ])
        let coordinator = fixture.coordinator(executor: executor)

        try await coordinator.deactivateNetwork(nativeIdentifier: fixture.nativeIdentifier)

        #expect(executor.invocations.map(\.command) == [
            fixture.launchctl(["unsetenv", "TRAIL_PROXY_CONFIG"]),
            fixture.launchctl(["getenv", "DYLD_INSERT_LIBRARIES"]),
            fixture.launchctl(["getenv", "TRAIL_HOOKS_BUNDLE_IDS"]),
            fixture.launchctl(["getenv", "TRAIL_PROXY_CONFIG"]),
            fixture.launchctl(["getenv", "TRAIL_CAMERA_CONFIG"]),
            fixture.launchctl(["getenv", "TRAIL_MICROPHONE_CONFIG"]),
            fixture.launchctl(["unsetenv", "DYLD_INSERT_LIBRARIES"]),
            fixture.launchctl(["unsetenv", "TRAIL_HOOKS_BUNDLE_IDS"]),
        ])
        #expect(try fixture.readNetworkConfig().enabled == false)
    }

    @Test("A mutation failure restores local state and the full previous environment")
    func activationRollsBackAfterMutationFailure() async throws {
        let fixture = try NetworkCoordinatorFixture(testName: "activation-rollback")
        defer { fixture.removeTemporaryFiles() }
        let previousDylib = "/previous/hooks.dylib"
        let previousBundles = "com.example.Previous"
        let previousProxy = "/previous/network.json"
        let previousConfig = Data("previous-network-config".utf8)
        let previousHandshake = Data("previous-network-handshake".utf8)
        try previousConfig.write(to: fixture.paths.networkConfig)
        try previousHandshake.write(to: fixture.paths.networkHandshake)
        let executor = ScriptedNetworkCommandExecutor(outcomes: [
            .success(stdout: previousDylib),
            .success(stdout: previousBundles),
            .success(stdout: previousProxy),
            .success(stdout: ""),
            .success(stdout: ""),
            .success(),
            .exit(17),
            .success(),
            .success(),
            .success(),
            .success(),
            .success(),
        ])
        let coordinator = fixture.coordinator(executor: executor)

        do {
            _ = try await coordinator.activateNetwork(
                nativeIdentifier: fixture.nativeIdentifier,
                host: "proxy.failure",
                port: 8_080,
                trafficID: "traffic-failure",
                applicationID: "com.example.Failure",
                caCertificatePath: nil
            )
            Issue.record("Expected environment mutation failure")
        } catch let error as TrailError {
            #expect(error.code == .hostTransportUnavailable)
            #expect(error.retryable)
            #expect(
                error.details == [
                    .init(key: "device", value: fixture.nativeIdentifier)
                ]
            )
        }

        #expect(executor.invocations.map(\.command) == [
            fixture.launchctl(["getenv", "DYLD_INSERT_LIBRARIES"]),
            fixture.launchctl(["getenv", "TRAIL_HOOKS_BUNDLE_IDS"]),
            fixture.launchctl(["getenv", "TRAIL_PROXY_CONFIG"]),
            fixture.launchctl(["getenv", "TRAIL_CAMERA_CONFIG"]),
            fixture.launchctl(["getenv", "TRAIL_MICROPHONE_CONFIG"]),
            fixture.launchctl([
                "setenv", "TRAIL_HOOKS_BUNDLE_IDS",
                "com.example.Failure,com.example.Previous",
            ]),
            fixture.launchctl([
                "setenv", "TRAIL_PROXY_CONFIG", fixture.paths.networkConfig.path,
            ]),
            fixture.launchctl(["setenv", "TRAIL_HOOKS_BUNDLE_IDS", previousBundles]),
            fixture.launchctl(["setenv", "TRAIL_PROXY_CONFIG", previousProxy]),
            fixture.launchctl(["unsetenv", "TRAIL_CAMERA_CONFIG"]),
            fixture.launchctl(["unsetenv", "TRAIL_MICROPHONE_CONFIG"]),
            fixture.launchctl(["setenv", "DYLD_INSERT_LIBRARIES", previousDylib]),
        ])
        #expect(try Data(contentsOf: fixture.paths.networkConfig) == previousConfig)
        #expect(try Data(contentsOf: fixture.paths.networkHandshake) == previousHandshake)
    }

    @Test("Cancellation after mutation begins also performs rollback")
    func activationCancellationRollsBack() async throws {
        let fixture = try NetworkCoordinatorFixture(testName: "activation-cancel")
        defer { fixture.removeTemporaryFiles() }
        let entered = NetworkAsyncLatch()
        let previousDylib = "/previous/cancel-hooks.dylib"
        let previousBundles = "com.example.CancelPrevious"
        let previousProxy = "/previous/cancel-network.json"
        let previousCamera = "/previous/cancel-camera.json"
        let executor = ScriptedNetworkCommandExecutor(
            outcomes: [
                .success(stdout: previousDylib),
                .success(stdout: previousBundles),
                .success(stdout: previousProxy),
                .success(stdout: previousCamera),
                .success(stdout: ""),
                .suspendUntilCancelled,
                .success(),
                .success(),
                .success(),
                .success(),
                .success(),
            ],
            suspensionEntered: entered
        )
        let coordinator = fixture.coordinator(executor: executor)
        let task = Task {
            try await coordinator.activateNetwork(
                nativeIdentifier: fixture.nativeIdentifier,
                host: "proxy.cancel",
                port: 8_080,
                trafficID: "traffic-cancel",
                applicationID: "com.example.Cancel",
                caCertificatePath: nil
            )
        }

        await entered.wait()
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch is CancellationError {
            // The coordinator rolls back and preserves the cancellation identity.
        } catch {
            Issue.record("Expected CancellationError, received \(error)")
        }

        #expect(executor.invocations.map(\.command) == [
            fixture.launchctl(["getenv", "DYLD_INSERT_LIBRARIES"]),
            fixture.launchctl(["getenv", "TRAIL_HOOKS_BUNDLE_IDS"]),
            fixture.launchctl(["getenv", "TRAIL_PROXY_CONFIG"]),
            fixture.launchctl(["getenv", "TRAIL_CAMERA_CONFIG"]),
            fixture.launchctl(["getenv", "TRAIL_MICROPHONE_CONFIG"]),
            fixture.launchctl([
                "setenv", "TRAIL_HOOKS_BUNDLE_IDS",
                "com.example.Cancel,com.example.CancelPrevious",
            ]),
            fixture.launchctl(["setenv", "TRAIL_HOOKS_BUNDLE_IDS", previousBundles]),
            fixture.launchctl(["setenv", "TRAIL_PROXY_CONFIG", previousProxy]),
            fixture.launchctl(["setenv", "TRAIL_CAMERA_CONFIG", previousCamera]),
            fixture.launchctl(["unsetenv", "TRAIL_MICROPHONE_CONFIG"]),
            fixture.launchctl(["setenv", "DYLD_INSERT_LIBRARIES", previousDylib]),
        ])
        #expect(!FileManager.default.fileExists(atPath: fixture.paths.networkConfig.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.paths.networkHandshake.path))
    }

    @Test("Probe requires matching handshake identity and a live process")
    func probeValidatesHandshakeAndProcess() async throws {
        let fixture = try NetworkCoordinatorFixture(testName: "probe")
        defer { fixture.removeTemporaryFiles() }
        let executor = ScriptedNetworkCommandExecutor(outcomes: [])
        // Liveness is read on the host (pid + this Simulator's path), never spawned inside it.
        let liveness = Mutex<[Bool]>([true, false])
        let probedProcesses = Mutex<[String]>([])
        let coordinator = fixture.coordinator(executor: executor) { processID, nativeIdentifier in
            probedProcesses.withLock { $0.append("\(nativeIdentifier):\(processID)") }
            return liveness.withLock { $0.isEmpty ? false : $0.removeFirst() }
        }
        try fixture.writeHandshake(
            bundleID: "com.example.Probe",
            trafficID: "traffic-probe",
            processID: 7_777
        )

        let verified = try await coordinator.probeNetwork(
            nativeIdentifier: fixture.nativeIdentifier,
            trafficID: "traffic-probe",
            applicationID: "com.example.Probe"
        )
        #expect(verified.verified)
        #expect(verified.trafficID == "traffic-probe")
        #expect(verified.processID == 7_777)
        #expect(verified.reason == nil)

        let mismatch = try await coordinator.probeNetwork(
            nativeIdentifier: fixture.nativeIdentifier,
            trafficID: "traffic-other",
            applicationID: "com.example.Probe"
        )
        #expect(mismatch.verified == false)
        #expect(mismatch.reason == "network-handshake-mismatch")

        let stopped = try await coordinator.probeNetwork(
            nativeIdentifier: fixture.nativeIdentifier,
            trafficID: "traffic-probe",
            applicationID: "com.example.Probe"
        )
        #expect(stopped.verified == false)
        #expect(stopped.reason == "network-process-not-running")

        try FileManager.default.removeItem(at: fixture.paths.networkHandshake)
        let unavailable = try await coordinator.probeNetwork(
            nativeIdentifier: fixture.nativeIdentifier,
            trafficID: "traffic-probe",
            applicationID: "com.example.Probe"
        )
        #expect(unavailable.verified == false)
        #expect(unavailable.reason == "network-handshake-unavailable")

        #expect(executor.invocations.isEmpty)
        #expect(probedProcesses.withLock { $0 } == [
            "\(fixture.nativeIdentifier):7777",
            "\(fixture.nativeIdentifier):7777",
        ])
    }

    @Test("Provider rejects a non-iOS Network context before native work")
    func providerRejectsWrongNamespaceWithoutCommands() async throws {
        let fixture = try NetworkCoordinatorFixture(testName: "wrong-namespace")
        defer { fixture.removeTemporaryFiles() }
        let executor = ScriptedNetworkCommandExecutor(outcomes: [])
        let provider = IOSSimulatorToolsProvider(
            configuration: fixture.configuration,
            commandExecutor: executor,
            hooksCoordinator: fixture.coordinator(executor: executor)
        )
        let runtime = try NetworkProviderRuntimeFixture(
            namespace: .androidEmulator,
            nativeIdentifier: "ANDROID-NETWORK-TEST"
        )

        do {
            try await runtime.runtime.withSession(
                deviceID: runtime.deviceID,
                owner: runtime.owner
            ) { access in
                _ = try await provider.configureNetworkProxy(
                    try NetworkProxyConfiguration(
                        port: 8_080,
                        trafficID: "traffic-wrong",
                        applicationID: "com.example.Wrong"
                    ),
                    for: ToolSessionContext(access: access)
                )
            }
            Issue.record("Expected the iOS provider to reject Android")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.details == [.init(key: "deviceId", value: runtime.deviceID.rawValue)])
        }

        #expect(executor.invocations.isEmpty)
        _ = await runtime.runtime.shutdown()
    }
}

private let fiveEmptyEnvironmentReads: [ScriptedNetworkCommandExecutor.Outcome] = [
    .success(), .success(), .success(), .success(), .success(),
]

private let threeSuccesses: [ScriptedNetworkCommandExecutor.Outcome] = [
    .success(), .success(), .success(),
]

private struct DecodedNetworkConfig: Decodable {
    let enabled: Bool
    let host: String?
    let port: Int?
    let trafficID: String?
    let applicationID: String?
    let handshakePath: String?

    private enum CodingKeys: String, CodingKey {
        case enabled, host, port, handshakePath
        case trafficID = "captureId"
        case applicationID = "applicationId"
    }
}

private struct NetworkCoordinatorFixture: Sendable {
    let nativeIdentifier = "IOS-NETWORK-TEST"
    let timeout: UInt64 = 123_456_789
    let root: URL
    let configuration: IOSSimulatorConfiguration
    let paths: IOSSimulatorHooksPaths
    let dylibURL: URL

    init(testName: String) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-ios-network-\(testName)-\(UUID().uuidString)",
            isDirectory: true
        )
        configuration = IOSSimulatorConfiguration(
            dataDirectory: root,
            xcrunPath: "/usr/bin/xcrun-network-tools-test"
        )
        paths = IOSSimulatorHooksPaths(
            configuration: configuration,
            nativeIdentifier: nativeIdentifier
        )
        dylibURL = root.appendingPathComponent("TrailHooks.dylib")
        try FileManager.default.createDirectory(
            at: paths.directory,
            withIntermediateDirectories: true
        )
    }

    func coordinator(
        executor: any SimulatorCommandExecuting,
        processIsAlive: @escaping IOSSimulatorHooksCoordinator.ProcessLiveness = { _, _ in false }
    ) -> IOSSimulatorHooksCoordinator {
        IOSSimulatorHooksCoordinator(
            configuration: configuration,
            commandExecutor: executor,
            timeoutNanoseconds: timeout,
            resolveDylib: { dylibURL },
            processIsAlive: processIsAlive
        )
    }

    func launchctl(_ arguments: [String]) -> SimulatorCommand {
        simctl(["spawn", nativeIdentifier, "launchctl"] + arguments)
    }

    func simctl(_ arguments: [String]) -> SimulatorCommand {
        SimulatorCommand(
            executable: configuration.xcrunPath,
            arguments: ["simctl"] + arguments,
            outputLimitBytes: 64 * 1_024
        )
    }

    func readNetworkConfig() throws -> DecodedNetworkConfig {
        try JSONDecoder().decode(
            DecodedNetworkConfig.self,
            from: Data(contentsOf: paths.networkConfig)
        )
    }

    func writeHandshake(bundleID: String, trafficID: String, processID: Int) throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "bundleId": bundleID,
            "captureId": trafficID,
            "pid": processID,
        ])
        try data.write(to: paths.networkHandshake, options: .atomic)
    }

    func removeTemporaryFiles() {
        try? FileManager.default.removeItem(at: root)
    }
}

private struct NetworkProviderRuntimeFixture: Sendable {
    let deviceID: DeviceID
    let runtime: RuntimeCoordinator
    let owner: SessionOwnerRequest

    init(
        namespace: DeviceNamespace = .iOSSimulator,
        nativeIdentifier: String
    ) throws {
        deviceID = try DeviceID(namespace: namespace, nativeIdentifier: nativeIdentifier)
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: namespace.platform,
            environment: namespace.environment,
            name: "Network Provider Test Device",
            runtime: "test-runtime",
            observedState: .started,
            bootIdentity: "boot-\(nativeIdentifier)",
            observedMonotonicNanoseconds: 1
        )
        runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-\(nativeIdentifier)",
            adapters: [FakeSessionAdapter(namespace: namespace, devices: [device])],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "ios-network-provider-tests",
            operation: "tools.network",
            correlationID: nativeIdentifier
        )
    }
}

private final class ScriptedNetworkCommandExecutor: SimulatorCommandExecuting, Sendable {
    struct Invocation: Sendable, Equatable {
        let command: SimulatorCommand
        let timeoutNanoseconds: UInt64
    }

    enum Outcome: Sendable {
        case success(stdout: String = "")
        case exit(Int32)
        case failure(TrailError)
        case suspendUntilCancelled
    }

    private struct State: Sendable {
        var outcomes: [Outcome]
        var invocations: [Invocation] = []
    }

    private let state: Mutex<State>
    private let suspensionEntered: NetworkAsyncLatch?

    init(outcomes: [Outcome], suspensionEntered: NetworkAsyncLatch? = nil) {
        state = Mutex(State(outcomes: outcomes))
        self.suspensionEntered = suspensionEntered
    }

    var invocations: [Invocation] {
        state.withLock { $0.invocations }
    }

    func run(
        _ command: SimulatorCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> SimulatorCommandResult {
        let outcome = state.withLock { state in
            state.invocations.append(
                Invocation(command: command, timeoutNanoseconds: timeoutNanoseconds)
            )
            guard !state.outcomes.isEmpty else {
                return Outcome.failure(
                    TrailError(
                        code: .internal,
                        message: "The Network test executor ran out of outcomes."
                    )
                )
            }
            return state.outcomes.removeFirst()
        }

        switch outcome {
        case let .success(stdout):
            return SimulatorCommandResult(
                termination: .exited(0),
                standardOutput: stdout,
                standardError: ""
            )
        case let .exit(code):
            return SimulatorCommandResult(
                termination: .exited(code),
                standardOutput: "",
                standardError: "private native failure"
            )
        case let .failure(error):
            throw error
        case .suspendUntilCancelled:
            await suspensionEntered?.signal()
            try await Task.sleep(nanoseconds: 60_000_000_000)
            throw CancellationError()
        }
    }

    func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        CompletedNetworkRunningCommand()
    }
}

private struct CompletedNetworkRunningCommand: SimulatorRunningCommand {
    func wait() async throws -> SimulatorCommandResult {
        SimulatorCommandResult(
            termination: .exited(0),
            standardOutput: "",
            standardError: ""
        )
    }

    func terminate() async -> SimulatorCommandResult? {
        try? await wait()
    }
}

private actor NetworkAsyncLatch {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        guard !signaled else { return }
        signaled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        guard !signaled else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}
