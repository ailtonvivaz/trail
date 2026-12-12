import Foundation
import Synchronization
import Testing
import TrailIOSSimulator
import TrailRuntime
@testable import TrailIOSSimulatorTools

@Suite("iOS Simulator shared Hooks coordinator")
struct IOSSimulatorHooksCoordinatorCameraTests {
    @Test("A live microphone source changes in place and releasing it preserves Camera")
    func microphoneReconfiguration() async throws {
        let fixture = try HooksCoordinatorFixture(testName: "microphone-live")
        defer { fixture.removeTemporaryFiles() }
        let executor = StatefulHooksCommandExecutor()
        let coordinator = fixture.coordinator(executor: executor)
        let owner = HookOwnerIdentity(sessionID: "session-live", generation: 1)
        _ = try await coordinator.activateCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: owner,
            applicationID: "com.example.Camera",
            framePath: fixture.frameURL.path
        )
        let cameraEnvironment = executor.environment
        var shared = cameraEnvironment
        shared["TRAIL_HOOKS_BUNDLE_IDS"] = "com.example.Camera,com.example.Recorder"
        shared["TRAIL_MICROPHONE_CONFIG"] = fixture.paths.microphoneConfig.path

        for source in ["file", "silence"] {
            let config = Data(#"{"source":"\#(source)"}"#.utf8)
            try await coordinator.activateMicrophone(
                nativeIdentifier: fixture.nativeIdentifier,
                owner: owner,
                applicationID: "com.example.Recorder",
                config: config
            )
            #expect(try Data(contentsOf: fixture.paths.microphoneConfig) == config)
            #expect(executor.environment == shared)
        }

        try await coordinator.deactivateMicrophone(nativeIdentifier: fixture.nativeIdentifier, owner: owner)
        #expect(executor.environment == cameraEnvironment)
        #expect(!FileManager.default.fileExists(atPath: fixture.paths.microphoneConfig.path))
    }

    @Test("Failed microphone deactivation restores the config and keeps the owner for retry")
    func microphoneDeactivationRollback() async throws {
        let fixture = try HooksCoordinatorFixture(testName: "microphone-rollback")
        defer { fixture.removeTemporaryFiles() }
        let executor = StatefulHooksCommandExecutor()
        let coordinator = fixture.coordinator(executor: executor)
        let owner = HookOwnerIdentity(sessionID: "session-retry", generation: 2)
        let config = Data(#"{"source":"speech"}"#.utf8)
        try await coordinator.activateMicrophone(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: owner,
            applicationID: "com.example.Recorder",
            config: config
        )
        let environment = executor.environment
        executor.failNextMutation(of: "TRAIL_MICROPHONE_CONFIG")

        do {
            try await coordinator.deactivateMicrophone(nativeIdentifier: fixture.nativeIdentifier, owner: owner)
            Issue.record("Expected a microphone hook mutation failure")
        } catch let error as TrailError {
            #expect(error.code == .hostTransportUnavailable)
        }
        #expect(executor.environment == environment)
        #expect(try Data(contentsOf: fixture.paths.microphoneConfig) == config)

        try await coordinator.deactivateMicrophone(nativeIdentifier: fixture.nativeIdentifier, owner: owner)
        #expect(executor.environment == [:])
        #expect(!FileManager.default.fileExists(atPath: fixture.paths.microphoneConfig.path))
    }

    @Test("Camera and Network share one hook owner without clearing each other")
    func cameraAndNetworkShareDesiredState() async throws {
        let fixture = try HooksCoordinatorFixture(testName: "shared-domains")
        defer { fixture.removeTemporaryFiles() }
        let executor = StatefulHooksCommandExecutor()
        let coordinator = fixture.coordinator(executor: executor)
        let owner = HookOwnerIdentity(sessionID: "session-shared", generation: 7)

        _ = try await coordinator.activateNetwork(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: owner,
            host: "127.0.0.1",
            port: 8_888,
            trafficID: "capture-shared",
            applicationID: "com.example.Network",
            caCertificatePath: nil
        )
        let camera = try await coordinator.activateCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: owner,
            applicationID: "com.example.Camera",
            framePath: fixture.frameURL.path
        )

        #expect(camera.configPath == fixture.paths.cameraConfig.path)
        #expect(camera.handshakePath == fixture.paths.cameraHandshake.path)
        #expect(camera.requiresRelaunch)
        #expect(executor.environment["DYLD_INSERT_LIBRARIES"] == fixture.dylibURL.path)
        #expect(executor.environment["TRAIL_PROXY_CONFIG"] == fixture.paths.networkConfig.path)
        #expect(executor.environment["TRAIL_CAMERA_CONFIG"] == fixture.paths.cameraConfig.path)
        #expect(
            executor.environment["TRAIL_HOOKS_BUNDLE_IDS"]
                == "com.example.Camera,com.example.Network"
        )

        try await coordinator.deactivateCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: owner
        )
        try await coordinator.deactivateCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: owner
        )

        #expect(executor.environment["DYLD_INSERT_LIBRARIES"] == fixture.dylibURL.path)
        #expect(executor.environment["TRAIL_PROXY_CONFIG"] == fixture.paths.networkConfig.path)
        #expect(executor.environment["TRAIL_CAMERA_CONFIG"] == nil)
        #expect(executor.environment["TRAIL_HOOKS_BUNDLE_IDS"] == "com.example.Network")
        #expect(try fixture.readCameraConfig().enabled == false)

        try await coordinator.deactivateNetwork(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: owner
        )
        #expect(executor.environment.isEmpty)
    }

    @Test("Camera handshake is fenced by owner, app and process generation")
    func cameraProbeValidatesIdentityAndLiveProcess() async throws {
        let fixture = try HooksCoordinatorFixture(testName: "camera-probe")
        defer { fixture.removeTemporaryFiles() }
        let executor = StatefulHooksCommandExecutor(liveProcessIDs: [4_242])
        let coordinator = fixture.coordinator(executor: executor)
        let owner = HookOwnerIdentity(sessionID: "session-probe", generation: 3)
        _ = try await coordinator.activateCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: owner,
            applicationID: "com.example.Camera",
            framePath: fixture.frameURL.path
        )
        try fixture.writeCameraHandshake(
            bundleID: "com.example.Camera",
            processID: 4_242,
            owner: owner
        )

        let verified = try await coordinator.probeCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: owner,
            applicationID: "com.example.Camera",
            expectedProcessID: 4_242
        )
        #expect(verified.verified)
        #expect(verified.processID == 4_242)
        #expect(verified.reason == nil)

        let handshakeOwnedProcess = try await coordinator.probeCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: owner,
            applicationID: "com.example.Camera"
        )
        #expect(handshakeOwnedProcess.verified)
        #expect(handshakeOwnedProcess.processID == 4_242)

        let oldProcess = try await coordinator.probeCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: owner,
            applicationID: "com.example.Camera",
            expectedProcessID: 4_243
        )
        #expect(oldProcess.verified == false)
        #expect(oldProcess.reason == "camera-handshake-mismatch")

        try fixture.writeCameraHandshake(
            bundleID: "com.example.Camera",
            processID: 4_242,
            owner: HookOwnerIdentity(sessionID: owner.sessionID, generation: owner.generation - 1)
        )
        let staleHandshake = try await coordinator.probeCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: owner,
            applicationID: "com.example.Camera",
            expectedProcessID: 4_242
        )
        #expect(staleHandshake.verified == false)
        #expect(staleHandshake.reason == "camera-handshake-mismatch")

        do {
            _ = try await coordinator.probeCamera(
                nativeIdentifier: fixture.nativeIdentifier,
                owner: HookOwnerIdentity(sessionID: "stale", generation: 2),
                applicationID: "com.example.Camera"
            )
            Issue.record("Expected stale Camera owner rejection")
        } catch let error as TrailError {
            #expect(error.code == .sessionStale)
        }
    }

    @Test("A live hook keeps its handshake across reconfiguration; any other handshake is dropped")
    func cameraReconfigurationCarriesOnlyALiveSameAppHandshake() async throws {
        let fixture = try HooksCoordinatorFixture(testName: "camera-handshake-carry")
        defer { fixture.removeTemporaryFiles() }
        let executor = StatefulHooksCommandExecutor(liveProcessIDs: [4_242])
        let first = HookOwnerIdentity(sessionID: "session-one", generation: 1)
        let second = HookOwnerIdentity(sessionID: "session-two", generation: 2)
        let original = fixture.coordinator(executor: executor)
        _ = try await original.activateCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: first,
            applicationID: "com.example.Camera",
            framePath: fixture.frameURL.path
        )
        try fixture.writeCameraHandshake(bundleID: "com.example.Camera", processID: 4_242, owner: first)

        // A restarted daemon (fresh coordinator) configures the same app for its own Session: the
        // process that loaded the hook is still there, so it is still proven, for the new owner.
        let restarted = fixture.coordinator(executor: executor)
        _ = try await restarted.activateCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: second,
            applicationID: "com.example.Camera",
            framePath: fixture.frameURL.path
        )
        let carried = try await restarted.probeCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: second,
            applicationID: "com.example.Camera"
        )
        #expect(carried.verified)
        #expect(carried.processID == 4_242)

        // Another target app: the handshake belongs to the old one and goes away.
        let third = HookOwnerIdentity(sessionID: "session-three", generation: 3)
        _ = try await restarted.activateCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: third,
            applicationID: "com.example.Other",
            framePath: fixture.frameURL.path
        )
        #expect(!FileManager.default.fileExists(atPath: fixture.paths.cameraHandshake.path))

        // The same app, but its process is gone (relaunched without the hook): nothing carries over.
        try fixture.writeCameraHandshake(bundleID: "com.example.Other", processID: 9_999, owner: third)
        let fourth = HookOwnerIdentity(sessionID: "session-four", generation: 4)
        _ = try await restarted.activateCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: fourth,
            applicationID: "com.example.Other",
            framePath: fixture.frameURL.path
        )
        #expect(!FileManager.default.fileExists(atPath: fixture.paths.cameraHandshake.path))
    }

    @Test("Older Camera generations cannot replace a live owner")
    func staleGenerationCannotReplaceCameraOwner() async throws {
        let fixture = try HooksCoordinatorFixture(testName: "generation-fence")
        defer { fixture.removeTemporaryFiles() }
        let executor = StatefulHooksCommandExecutor()
        let coordinator = fixture.coordinator(executor: executor)
        let current = HookOwnerIdentity(sessionID: "session-current", generation: 9)
        _ = try await coordinator.activateCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: current,
            applicationID: "com.example.Current",
            framePath: fixture.frameURL.path
        )
        let originalConfig = try Data(contentsOf: fixture.paths.cameraConfig)

        do {
            _ = try await coordinator.activateCamera(
                nativeIdentifier: fixture.nativeIdentifier,
                owner: HookOwnerIdentity(sessionID: "session-stale", generation: 8),
                applicationID: "com.example.Stale",
                framePath: fixture.root.appendingPathComponent("stale.bgra").path
            )
            Issue.record("Expected stale generation rejection")
        } catch let error as TrailError {
            #expect(error.code == .sessionStale)
        }

        #expect(try Data(contentsOf: fixture.paths.cameraConfig) == originalConfig)
        #expect(executor.environment["TRAIL_HOOKS_BUNDLE_IDS"] == "com.example.Current")
    }

    @Test("Camera activation failure restores Network and local Camera artifacts")
    func cameraFailureRollsBackSharedState() async throws {
        let fixture = try HooksCoordinatorFixture(testName: "camera-rollback")
        defer { fixture.removeTemporaryFiles() }
        let executor = StatefulHooksCommandExecutor()
        let coordinator = fixture.coordinator(executor: executor)
        let owner = HookOwnerIdentity(sessionID: "session-rollback", generation: 4)
        _ = try await coordinator.activateNetwork(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: owner,
            host: "localhost",
            port: 9_090,
            trafficID: "capture-rollback",
            applicationID: "com.example.Network",
            caCertificatePath: nil
        )
        executor.failNextMutation(of: "TRAIL_CAMERA_CONFIG")

        do {
            _ = try await coordinator.activateCamera(
                nativeIdentifier: fixture.nativeIdentifier,
                owner: owner,
                applicationID: "com.example.Camera",
                framePath: fixture.frameURL.path
            )
            Issue.record("Expected Camera hook mutation failure")
        } catch let error as TrailError {
            #expect(error.code == .hostTransportUnavailable)
        }

        #expect(executor.environment["TRAIL_PROXY_CONFIG"] == fixture.paths.networkConfig.path)
        #expect(executor.environment["TRAIL_CAMERA_CONFIG"] == nil)
        #expect(executor.environment["TRAIL_HOOKS_BUNDLE_IDS"] == "com.example.Network")
        #expect(!FileManager.default.fileExists(atPath: fixture.paths.cameraConfig.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.paths.cameraHandshake.path))
    }

    @Test("A fresh coordinator cannot clear hooks using environment presence as ownership")
    func restartRequiresExplicitOwnerReconciliation() async throws {
        let fixture = try HooksCoordinatorFixture(testName: "restart-owner-fence")
        defer { fixture.removeTemporaryFiles() }
        let executor = StatefulHooksCommandExecutor()
        let owner = HookOwnerIdentity(sessionID: "session-before-restart", generation: 5)
        let original = fixture.coordinator(executor: executor)
        _ = try await original.activateCamera(
            nativeIdentifier: fixture.nativeIdentifier,
            owner: owner,
            applicationID: "com.example.Camera",
            framePath: fixture.frameURL.path
        )
        let environment = executor.environment
        let restarted = fixture.coordinator(executor: executor)

        do {
            try await restarted.deactivateCamera(
                nativeIdentifier: fixture.nativeIdentifier,
                owner: owner
            )
            Issue.record("Expected owner reconciliation requirement")
        } catch let error as TrailError {
            #expect(error.code == .sessionStale)
        }
        #expect(executor.environment == environment)
    }
}

private struct DecodedCameraHookConfig: Decodable {
    let enabled: Bool
    let framePath: String?
    let handshakePath: String?
    let applicationID: String?
    let sessionID: String?
    let generation: UInt64?

    private enum CodingKeys: String, CodingKey {
        case enabled, framePath, handshakePath, generation
        case applicationID = "applicationId"
        case sessionID = "sessionId"
    }
}

private struct HooksCoordinatorFixture: Sendable {
    let nativeIdentifier = "IOS-HOOKS-CAMERA-TEST"
    let root: URL
    let configuration: IOSSimulatorConfiguration
    let paths: IOSSimulatorHooksPaths
    let dylibURL: URL
    let frameURL: URL

    init(testName: String) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-ios-hooks-\(testName)-\(UUID().uuidString)",
            isDirectory: true
        )
        configuration = IOSSimulatorConfiguration(
            dataDirectory: root,
            xcrunPath: "/usr/bin/xcrun-hooks-camera-test"
        )
        paths = IOSSimulatorHooksPaths(
            configuration: configuration,
            nativeIdentifier: nativeIdentifier
        )
        dylibURL = root.appendingPathComponent("TrailHooks.dylib")
        frameURL = root.appendingPathComponent("camera-frame.bgra")
        try FileManager.default.createDirectory(
            at: paths.directory,
            withIntermediateDirectories: true
        )
    }

    func coordinator(
        executor: any SimulatorCommandExecuting
    ) -> IOSSimulatorHooksCoordinator {
        let resolvedDylibURL = dylibURL
        let live = executor as? StatefulHooksCommandExecutor
        return IOSSimulatorHooksCoordinator(
            configuration: configuration,
            commandExecutor: executor,
            timeoutNanoseconds: 123_456_789,
            resolveDylib: { resolvedDylibURL },
            processIsAlive: { processID, _ in live?.isLive(processID) ?? false }
        )
    }

    func writeCameraHandshake(
        bundleID: String,
        processID: Int,
        owner: HookOwnerIdentity
    ) throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "bundleId": bundleID,
            "pid": processID,
            "sessionId": owner.sessionID,
            "generation": owner.generation,
        ])
        try data.write(to: paths.cameraHandshake, options: .atomic)
    }

    func readCameraConfig() throws -> DecodedCameraHookConfig {
        try JSONDecoder().decode(
            DecodedCameraHookConfig.self,
            from: Data(contentsOf: paths.cameraConfig)
        )
    }

    func removeTemporaryFiles() {
        try? FileManager.default.removeItem(at: root)
    }
}

private final class StatefulHooksCommandExecutor: SimulatorCommandExecuting, Sendable {
    private struct State: Sendable {
        var environment: [String: String] = [:]
        var liveProcessIDs: Set<Int>
        var failureVariable: String?
    }

    private let state: Mutex<State>

    init(liveProcessIDs: Set<Int> = []) {
        state = Mutex(State(liveProcessIDs: liveProcessIDs))
    }

    var environment: [String: String] {
        state.withLock { $0.environment }
    }

    func isLive(_ processID: Int) -> Bool {
        state.withLock { $0.liveProcessIDs.contains(processID) }
    }

    func failNextMutation(of variable: String) {
        state.withLock { $0.failureVariable = variable }
    }

    func run(
        _ command: SimulatorCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> SimulatorCommandResult {
        let arguments = command.arguments
        let outcome = state.withLock { state -> (Int32, String) in
            if let launchctl = arguments.firstIndex(of: "launchctl"),
               arguments.indices.contains(launchctl + 2)
            {
                let operation = arguments[launchctl + 1]
                let variable = arguments[launchctl + 2]
                switch operation {
                case "getenv":
                    return (0, state.environment[variable] ?? "")
                case "setenv":
                    if state.failureVariable == variable {
                        state.failureVariable = nil
                        return (17, "")
                    }
                    guard arguments.indices.contains(launchctl + 3) else { return (2, "") }
                    state.environment[variable] = arguments[launchctl + 3]
                    return (0, "")
                case "unsetenv":
                    if state.failureVariable == variable {
                        state.failureVariable = nil
                        return (17, "")
                    }
                    state.environment.removeValue(forKey: variable)
                    return (0, "")
                default:
                    return (2, "")
                }
            }
            return (0, "")
        }
        return SimulatorCommandResult(
            termination: .exited(outcome.0),
            standardOutput: outcome.1,
            standardError: outcome.0 == 0 ? "" : "private native failure"
        )
    }

    func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        CompletedHooksRunningCommand()
    }
}

private struct CompletedHooksRunningCommand: SimulatorRunningCommand {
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
