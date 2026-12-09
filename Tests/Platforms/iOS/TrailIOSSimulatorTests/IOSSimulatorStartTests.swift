import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

@Suite("iOS Simulator start")
struct IOSSimulatorStartTests {
    @Test("Host readiness discovers iOS devices without booting or creating a Session")
    func hostReadinessIsReadOnly() async throws {
        let executor = StartCommandExecutor(results: [
            .success(output: Self.discovery(nativeID: "READINESS-DEVICE", state: "Shutdown")),
        ])
        let configuration = IOSSimulatorConfiguration(
            dataDirectory: URL(fileURLWithPath: "/tmp/trail-ios-readiness-test")
        )
        let adapter = IOSSimulatorAdapter(
            configuration: configuration,
            commandExecutor: executor
        )

        let probe = try await adapter.probeHostReadiness()

        #expect(probe.adapterID == "ios-simulator")
        #expect(probe.platform == .iOS)
        #expect(probe.status == .ready)
        #expect(probe.availableDeviceCount == 1)
        #expect(await executor.arguments() == [["simctl", "list", "devices", "--json"]])
    }

    @Test("A stopped Simulator is booted and returned only after bootstatus succeeds")
    func bootsStoppedSimulator() async throws {
        let nativeID = "START-DEVICE"
        let executor = StartCommandExecutor(results: [
            .success(output: Self.discovery(nativeID: nativeID, state: "Shutdown")),
            .success(),
            .success(),
            .success(output: Self.discovery(
                nativeID: nativeID,
                state: "Booted",
                lastBootedAt: "2026-08-03T12:00:00Z"
            )),
        ])
        let configuration = IOSSimulatorConfiguration(
            dataDirectory: URL(fileURLWithPath: "/tmp/trail-ios-start-test")
        )
        let adapter = IOSSimulatorAdapter(
            configuration: configuration,
            commandExecutor: executor
        )
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID)

        let result = try await adapter.startDevice(deviceID)

        #expect(!result.alreadyStarted)
        #expect(result.device.observedState == .started)
        #expect(result.device.bootIdentity != nil)
        #expect(await executor.arguments() == [
            ["simctl", "list", "devices", "--json"],
            ["simctl", "boot", nativeID],
            ["simctl", "bootstatus", nativeID, "-b"],
            ["simctl", "list", "devices", "--json"],
        ])
    }

    @Test("An already started Simulator does not boot again but waits for its boot to finish")
    func alreadyStartedIsIdempotent() async throws {
        let nativeID = "READY-DEVICE"
        let booted = Self.discovery(
            nativeID: nativeID,
            state: "Booted",
            lastBootedAt: "2026-08-03T12:00:00Z"
        )
        let executor = StartCommandExecutor(results: [
            .success(output: booted),
            .success(),
            .success(output: booted),
        ])
        let configuration = IOSSimulatorConfiguration(
            dataDirectory: URL(fileURLWithPath: "/tmp/trail-ios-start-idempotent")
        )
        let adapter = IOSSimulatorAdapter(
            configuration: configuration,
            commandExecutor: executor
        )
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID)

        let result = try await adapter.startDevice(deviceID)

        #expect(result.alreadyStarted)
        #expect(await executor.arguments() == [
            ["simctl", "list", "devices", "--json"],
            ["simctl", "bootstatus", nativeID, "-b"],
            ["simctl", "list", "devices", "--json"],
        ])
    }

    @Test("Device stop shuts down a booted Simulator and confirms the stopped observation")
    func deviceStopConfirmsShutdown() async throws {
        let nativeID = "STOP-DEVICE"
        let executor = StartCommandExecutor(results: [
            .success(output: Self.discovery(
                nativeID: nativeID,
                state: "Booted",
                lastBootedAt: "2026-08-03T12:00:00Z"
            )),
            .success(),
            .success(output: Self.discovery(nativeID: nativeID, state: "Shutdown")),
        ])
        let configuration = IOSSimulatorConfiguration(
            dataDirectory: URL(fileURLWithPath: "/tmp/trail-ios-stop-test"),
            stopPollIntervalNanoseconds: 1
        )
        let adapter = IOSSimulatorAdapter(
            configuration: configuration,
            commandExecutor: executor
        )
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID)

        let result = try await adapter.stopDevice(deviceID)

        #expect(!result.alreadyStopped)
        #expect(result.device.observedState == .stopped)
        #expect(await executor.arguments() == [
            ["simctl", "list", "devices", "--json"],
            ["simctl", "shutdown", nativeID],
            ["simctl", "list", "devices", "--json"],
        ])
    }

    @Test("Device stop wakes on a device-set change instead of waiting for the safety interval")
    func deviceStopWakesOnSignal() async throws {
        let nativeID = "STOP-SIGNAL"
        let booted = Self.discovery(nativeID: nativeID, state: "Booted", lastBootedAt: "2026-08-03T12:00:00Z")
        let executor = StartCommandExecutor(results: [
            .success(output: booted),
            .success(),
            .success(output: booted),
            .success(output: Self.discovery(nativeID: nativeID, state: "Shutdown")),
        ])
        // The safety interval is far beyond the test: only the signal can end the wait in time.
        let configuration = IOSSimulatorConfiguration(
            dataDirectory: URL(fileURLWithPath: "/tmp/trail-ios-stop-signal"),
            stopTimeoutNanoseconds: 120_000_000_000,
            stopPollIntervalNanoseconds: 60_000_000_000
        )
        let adapter = IOSSimulatorAdapter(
            configuration: configuration,
            commandExecutor: executor,
            displayProbe: ScriptedDisplayProbe([.attached]),
            stateChanges: {
                let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                continuation.yield()
                return stream
            }
        )
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID)

        let result = try await adapter.stopDevice(deviceID)

        #expect(result.device.observedState == .stopped)
        #expect(await executor.arguments().count == 4)
    }

    @Test("Device stop is idempotent for an already stopped Simulator")
    func deviceStopIsIdempotent() async throws {
        let nativeID = "STOPPED-DEVICE"
        let executor = StartCommandExecutor(results: [
            .success(output: Self.discovery(nativeID: nativeID, state: "Shutdown")),
        ])
        let adapter = IOSSimulatorAdapter(
            configuration: IOSSimulatorConfiguration(
                dataDirectory: URL(fileURLWithPath: "/tmp/trail-ios-stop-idempotent")
            ),
            commandExecutor: executor
        )
        let result = try await adapter.stopDevice(
            DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID)
        )

        #expect(result.alreadyStopped)
        #expect(await executor.arguments() == [["simctl", "list", "devices", "--json"]])
    }

    @Test("Boot runs under the boot deadline, not the discovery deadline")
    func bootUsesBootTimeout() async throws {
        let nativeID = "BOOT-DEADLINE"
        let executor = StartCommandExecutor(results: [
            .success(output: Self.discovery(nativeID: nativeID, state: "Shutdown")),
            .success(),
            .success(),
            .success(output: Self.discovery(
                nativeID: nativeID,
                state: "Booted",
                lastBootedAt: "2026-08-03T12:00:00Z"
            )),
        ])
        let configuration = IOSSimulatorConfiguration(
            dataDirectory: URL(fileURLWithPath: "/tmp/trail-ios-start-deadline"),
            discoveryTimeoutNanoseconds: 1_000,
            bootTimeoutNanoseconds: 9_000
        )
        let adapter = IOSSimulatorAdapter(
            configuration: configuration,
            commandExecutor: executor,
            displayProbe: ScriptedDisplayProbe([.attached])
        )

        _ = try await adapter.startDevice(
            DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID)
        )

        #expect(await executor.timeouts() == [1_000, 9_000, 9_000, 1_000])
    }

    @Test("An already booted Simulator without its display is restarted once")
    func alreadyStartedWithoutDisplayRestarts() async throws {
        let nativeID = "NO-DISPLAY"
        let booted = Self.discovery(
            nativeID: nativeID,
            state: "Booted",
            lastBootedAt: "2026-08-03T12:00:00Z"
        )
        let executor = StartCommandExecutor(results: [
            .success(output: booted),
            .success(),
            .success(output: booted),
            .success(output: booted),
            .success(),
            .success(output: Self.discovery(nativeID: nativeID, state: "Shutdown")),
            .success(),
            .success(),
            .success(output: Self.discovery(
                nativeID: nativeID,
                state: "Booted",
                lastBootedAt: "2026-08-03T12:05:00Z"
            )),
        ])
        let adapter = IOSSimulatorAdapter(
            configuration: Self.displayConfiguration("restart"),
            commandExecutor: executor,
            displayProbe: ScriptedDisplayProbe([.absent, .attached]),
            stateChanges: Self.quietChanges
        )

        let result = try await adapter.startDevice(
            DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID)
        )

        #expect(!result.alreadyStarted)
        #expect(result.device.observedState == .started)
        #expect(await executor.arguments() == [
            ["simctl", "list", "devices", "--json"],
            ["simctl", "bootstatus", nativeID, "-b"],
            ["simctl", "list", "devices", "--json"],
            ["simctl", "list", "devices", "--json"],
            ["simctl", "shutdown", nativeID],
            ["simctl", "list", "devices", "--json"],
            ["simctl", "boot", nativeID],
            ["simctl", "bootstatus", nativeID, "-b"],
            ["simctl", "list", "devices", "--json"],
        ])
    }

    @Test("A display still missing after the restart fails without asking for another restart")
    func missingDisplayAfterRestartIsTerminal() async throws {
        let nativeID = "NO-DISPLAY-AGAIN"
        let booted = Self.discovery(
            nativeID: nativeID,
            state: "Booted",
            lastBootedAt: "2026-08-03T12:00:00Z"
        )
        let executor = StartCommandExecutor(results: [
            .success(output: booted),
            .success(),
            .success(output: booted),
            .success(output: booted),
            .success(),
            .success(output: Self.discovery(nativeID: nativeID, state: "Shutdown")),
            .success(),
            .success(),
            .success(output: booted),
        ])
        let adapter = IOSSimulatorAdapter(
            configuration: Self.displayConfiguration("terminal"),
            commandExecutor: executor,
            displayProbe: ScriptedDisplayProbe([.absent]),
            stateChanges: Self.quietChanges
        )

        await #expect {
            _ = try await adapter.startDevice(
                DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID)
            )
        } throws: { error in
            guard let error = error as? TrailError else { return false }
            return error.code == .deviceNotReady
                && error.details.contains { $0.key == "cause" && $0.value == "display_unavailable" }
                && !DeviceRecovery.requiresRestart(error)
        }
    }

    @Test("An inconclusive display probe never restarts the Simulator")
    func inconclusiveProbeDoesNotRestart() async throws {
        let nativeID = "UNKNOWN-DISPLAY"
        let booted = Self.discovery(
            nativeID: nativeID,
            state: "Booted",
            lastBootedAt: "2026-08-03T12:00:00Z"
        )
        let executor = StartCommandExecutor(results: [
            .success(output: booted),
            .success(),
            .success(output: booted),
        ])
        let adapter = IOSSimulatorAdapter(
            configuration: Self.displayConfiguration("inconclusive"),
            commandExecutor: executor,
            displayProbe: ScriptedDisplayProbe([.inconclusive("no SimulatorKit")])
        )

        let result = try await adapter.startDevice(
            DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID)
        )

        #expect(result.alreadyStarted)
        #expect(await executor.arguments() == [
            ["simctl", "list", "devices", "--json"],
            ["simctl", "bootstatus", nativeID, "-b"],
            ["simctl", "list", "devices", "--json"],
        ])
    }

    @Test("Discovery names the model by its device type, reading simctl's device types once")
    func namesModelOnce() async throws {
        let typed = #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-26-0":[{"udid":"TYPED","name":"Test iPhone","state":"Shutdown","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"}]}}"#
        let types = #"{"devicetypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro","name":"iPhone 17 Pro"}]}"#
        let executor = StartCommandExecutor(results: [
            .success(output: typed),
            .success(output: types),
            .success(output: typed),
        ])
        let adapter = IOSSimulatorAdapter(
            configuration: Self.displayConfiguration("model-name"),
            commandExecutor: executor
        )

        let first = try #require(try await adapter.discoverDevices().first)
        let second = try #require(try await adapter.discoverDevices().first)

        #expect(first.name == "Test iPhone")
        #expect(first.modelName == "iPhone 17 Pro")
        #expect(second.modelName == "iPhone 17 Pro")
        #expect(await executor.arguments() == [
            ["simctl", "list", "devices", "--json"],
            ["simctl", "list", "-j", "devicetypes"],
            ["simctl", "list", "devices", "--json"],
        ])
    }

    @Test("A failed device type read is tried again on the next discovery")
    func retriesFailedDeviceTypeRead() async throws {
        let typed = #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-26-0":[{"udid":"TYPED","name":"Test iPhone","state":"Shutdown","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"}]}}"#
        let types = #"{"devicetypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro","name":"iPhone 17 Pro"}]}"#
        let executor = StartCommandExecutor(results: [
            .success(output: typed),
            StartCommandExecutor.Result(termination: .exited(1), output: ""),
            .success(output: typed),
            .success(output: types),
        ])
        let adapter = IOSSimulatorAdapter(
            configuration: Self.displayConfiguration("model-name-retry"),
            commandExecutor: executor
        )

        #expect(try await adapter.discoverDevices().first?.modelName == nil)
        #expect(try await adapter.discoverDevices().first?.modelName == "iPhone 17 Pro")
    }

    /// A change stream that never signals: waits end by their safety interval.
    private static let quietChanges: IOSSimulatorStateChanges = { AsyncStream<Void> { _ in } }

    private static func displayConfiguration(_ name: String) -> IOSSimulatorConfiguration {
        IOSSimulatorConfiguration(
            dataDirectory: URL(fileURLWithPath: "/tmp/trail-ios-display-\(name)"),
            stopPollIntervalNanoseconds: 1,
            displayGraceNanoseconds: 0,
            displayPollIntervalNanoseconds: 1
        )
    }

    private static func discovery(
        nativeID: String,
        state: String,
        lastBootedAt: String? = nil
    ) -> String {
        let lastBoot = lastBootedAt.map { #", "lastBootedAt": "\#($0)""# } ?? ""
        return #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-26-0":[{"udid":"\#(nativeID)","name":"Test iPhone","state":"\#(state)","isAvailable":true\#(lastBoot)}]}}"#
    }
}

private actor StartCommandExecutor: SimulatorCommandExecuting {
    struct Result: Sendable {
        let termination: SimulatorCommandTermination
        let output: String

        static func success(output: String = "") -> Result {
            Result(termination: .exited(0), output: output)
        }
    }

    private var results: [Result]
    private var observedArguments: [[String]] = []
    private var observedTimeouts: [UInt64] = []

    init(results: [Result]) {
        self.results = results
    }

    func run(
        _ command: SimulatorCommand,
        timeoutNanoseconds: UInt64
    ) throws -> SimulatorCommandResult {
        observedArguments.append(command.arguments)
        observedTimeouts.append(timeoutNanoseconds)
        guard !results.isEmpty else {
            throw TrailError(code: .internal, message: "Unexpected Simulator command.")
        }
        let result = results.removeFirst()
        return SimulatorCommandResult(
            termination: result.termination,
            standardOutput: result.output,
            standardError: ""
        )
    }

    nonisolated func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        preconditionFailure("Device start uses only finite Simulator commands.")
    }

    func arguments() -> [[String]] { observedArguments }

    func timeouts() -> [UInt64] { observedTimeouts }
}

/// Replays observations in order and repeats the last one.
private final class ScriptedDisplayProbe: IOSSimulatorDisplayProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var observations: [IOSSimulatorDisplayObservation]

    init(_ observations: [IOSSimulatorDisplayObservation]) {
        self.observations = observations
    }

    func observe(udid _: String) async -> IOSSimulatorDisplayObservation {
        lock.withLock {
            observations.count > 1 ? observations.removeFirst() : observations[0]
        }
    }
}
