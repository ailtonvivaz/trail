#if canImport(TrailIOSSimulator) && canImport(TrailIOSDevice)
import Foundation
import Synchronization
import Testing
import TrailIOSDevice
import TrailIOSSimulator
import TrailRuntime

@testable import TrailDaemon

/// Scripts `xcrun --find devicectl` and the install command, records every command, and can write the
/// `--json-output` file the way `devicectl` does.
private final class ScriptedExecutor: SimulatorCommandExecuting, Sendable {
    enum Step: Sendable {
        case result(SimulatorCommandTermination, stderr: String = "", json: String? = nil)
        case fail(TrailError)
        case cancel
    }

    private struct State {
        var commands: [SimulatorCommand] = []
        var timeouts: [UInt64] = []
        var find: Step
        var install: Step
        var outputPaths: [String] = []
    }

    private let state: Mutex<State>

    init(find: Step = .result(.exited(0)), install: Step = .result(.exited(0))) {
        state = Mutex(State(find: find, install: install))
    }

    var commands: [SimulatorCommand] { state.withLock { $0.commands } }
    var timeouts: [UInt64] { state.withLock { $0.timeouts } }
    var outputPaths: [String] { state.withLock { $0.outputPaths } }

    func run(_ command: SimulatorCommand, timeoutNanoseconds: UInt64) async throws -> SimulatorCommandResult {
        let step = state.withLock { state -> Step in
            state.commands.append(command)
            state.timeouts.append(timeoutNanoseconds)
            if command.arguments.first == "--find" { return state.find }
            if let index = command.arguments.firstIndex(of: "--json-output") {
                state.outputPaths.append(command.arguments[index + 1])
            }
            return state.install
        }
        switch step {
        case let .result(termination, stderr, json):
            if let json, let index = command.arguments.firstIndex(of: "--json-output") {
                try Data(json.utf8).write(to: URL(fileURLWithPath: command.arguments[index + 1]))
            }
            return SimulatorCommandResult(termination: termination, standardOutput: "", standardError: stderr)
        case let .fail(error):
            throw error
        case .cancel:
            throw CancellationError()
        }
    }

    func start(_ command: SimulatorCommand) -> any SimulatorRunningCommand { NeverStarted() }

    private struct NeverStarted: SimulatorRunningCommand {
        func wait() async throws -> SimulatorCommandResult { throw CancellationError() }
        func terminate() async -> SimulatorCommandResult? { nil }
    }
}

private let udid = "00008150-001A2B3C4D5E6F70"
private let appURL = URL(fileURLWithPath: "/tmp/ExampleApp.app")
private let timeout = TrailError(code: .timeout, message: "The operation exceeded its deadline.", retryable: true)

@Suite("devicectl installer", .timeLimit(.minutes(1)))
struct XcrunDevicectlInstallerTests {
    @Test("The arguments are an array with no shell: the device by UDID, the limit, the artifact last")
    func arguments() async throws {
        let executor = ScriptedExecutor()
        let result = try await XcrunDevicectlInstaller(executor: executor).install(at: appURL, deviceUDID: udid)
        #expect(result == .installed)

        let install = try #require(executor.commands.last)
        #expect(install.executable == "/usr/bin/xcrun")
        let output = try #require(executor.outputPaths.first)
        #expect(install.arguments == [
            "devicectl", "device", "install", "app", "--device", udid, "-q", "--timeout", "300", appURL.path,
            "--json-output", output,
        ])
        #expect(executor.commands.first?.arguments == ["--find", "devicectl"])
    }

    @Test("The command's own limit is the install limit and the process bound is a little more")
    func bounds() async throws {
        let executor = ScriptedExecutor()
        _ = try await XcrunDevicectlInstaller(executor: executor).install(at: appURL, deviceUDID: udid)
        #expect(XcrunDevicectlInstaller.installLimitSeconds == 300)
        #expect(executor.timeouts.last == UInt64(300 + XcrunDevicectlInstaller.hardBoundGraceSeconds) * 1_000_000_000)
        #expect(XcrunDevicectlInstaller.hardBoundGraceSeconds > 0)
    }

    @Test("Without devicectl nothing is installed and nothing else runs")
    func absent() async throws {
        let executor = ScriptedExecutor(find: .result(.exited(1)))
        let result = try await XcrunDevicectlInstaller(executor: executor).install(at: appURL, deviceUDID: udid)
        #expect(result == .unavailable)
        #expect(executor.commands.count == 1)
    }

    @Test("A locating timeout is not absence: a retryable error, nothing installed on either route")
    func locatingTimeout() async throws {
        let executor = ScriptedExecutor(find: .fail(timeout))
        let thrown = await #expect(throws: TrailError.self) {
            _ = try await XcrunDevicectlInstaller(executor: executor).install(at: appURL, deviceUDID: udid)
        }
        #expect(thrown?.code == .timeout)
        #expect(thrown?.retryable == true)
        #expect(executor.commands.count == 1)
    }

    @Test("A failure carries the command's output for the mapper")
    func failure() async throws {
        let json = #"{"error":{"localizedDescription":"nope"}}"#
        let executor = ScriptedExecutor(install: .result(.exited(1), stderr: "boom", json: json))
        let result = try await XcrunDevicectlInstaller(executor: executor).install(at: appURL, deviceUDID: udid)
        guard case let .failed(failure) = result else {
            Issue.record("expected a failure, got \(result)")
            return
        }
        #expect(failure.standardError == "boom")
        #expect(failure.outputJSON == Data(json.utf8))
    }

    @Test("A timeout and a cancellation after the command started are interruptions")
    func interruptions() async throws {
        let timedOut = ScriptedExecutor(install: .fail(timeout))
        await #expect(throws: IOSDeviceHostInstallInterruption.timedOut) {
            _ = try await XcrunDevicectlInstaller(executor: timedOut).install(at: appURL, deviceUDID: udid)
        }
        let cancelled = ScriptedExecutor(install: .cancel)
        await #expect(throws: IOSDeviceHostInstallInterruption.cancelled) {
            _ = try await XcrunDevicectlInstaller(executor: cancelled).install(at: appURL, deviceUDID: udid)
        }
    }

    @Test("A cancellation while locating the tool is not an interruption: nothing started")
    func cancelledWhileLocating() async throws {
        let executor = ScriptedExecutor(find: .cancel)
        await #expect(throws: CancellationError.self) {
            _ = try await XcrunDevicectlInstaller(executor: executor).install(at: appURL, deviceUDID: udid)
        }
        #expect(executor.commands.count == 1)
    }

    @Test("The temporary output file is removed after success, failure, timeout and cancellation")
    func removesOutputFile() async throws {
        let steps: [ScriptedExecutor.Step] = [
            .result(.exited(0), json: "{}"),
            .result(.exited(1), json: "{}"),
            .fail(timeout),
            .cancel,
        ]
        for step in steps {
            let executor = ScriptedExecutor(install: step)
            _ = try? await XcrunDevicectlInstaller(executor: executor).install(at: appURL, deviceUDID: udid)
            let path = try #require(executor.outputPaths.first)
            #expect(!FileManager.default.fileExists(atPath: path), "\(step)")
        }
    }
}
#endif
