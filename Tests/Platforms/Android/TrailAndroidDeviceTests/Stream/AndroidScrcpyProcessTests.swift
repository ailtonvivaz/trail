import Foundation
import TrailAndroidShared
import Testing

@testable import TrailAndroidDevice

@Suite("Android scrcpy process")
struct AndroidScrcpyProcessTests {
    @Test("Builds the pinned launch and cleans every owned resource once")
    func launchAndStop() async throws {
        let owned = "42 com.genymobile.scrcpy.Server 5.0.1 scid=01abcdef audio=false"
        let unrelated = "99 com.genymobile.scrcpy.Server 5.0.1 scid=76543210 audio=false"
        let commands = ScrcpyCommandExecutor(results: [
            .success(""),
            .success("PID ARGS\n\(owned)\n\(unrelated)\n"),
            .success(""),
            .success("PID ARGS\n\(unrelated)\n"),
            .success(""),
        ])
        let processes = ScrcpyProcessExecutor()
        let configuration = try Self.configuration()

        let lease = try await AndroidScrcpyProcessLease.start(
            configuration: configuration,
            commandExecutor: commands,
            processExecutor: processes
        )
        async let first = lease.stop()
        async let second = lease.stop()
        let reports = await [first, second]

        #expect(reports.allSatisfy { $0.isClean })
        #expect(reports.allSatisfy { $0.resourceAbsenceProven })
        #expect(await processes.process.terminationCount == 1)
        let observed = await commands.commands
        #expect(observed.map(\.arguments) == [
            configuration.pushCommand.arguments,
            configuration.guestProcessProbeCommand.arguments,
            configuration.guestProcessKillCommand(pid: 42).arguments,
            configuration.guestProcessProbeCommand.arguments,
            configuration.removeArtifactCommand.arguments,
        ])
        #expect(!observed.contains { $0.arguments == configuration.guestProcessKillCommand(pid: 99).arguments })
        #expect(processes.commands.single?.arguments == configuration.serverCommand.arguments)
        // Forward tunnel: the server listens on the device; no reverse, no port on the host.
        #expect(configuration.serverCommand.arguments.contains("tunnel_forward=true"))
        #expect(!observed.contains { $0.arguments.contains("reverse") })
    }

    @Test("A failed push starts nothing and leaves nothing to roll back")
    func rollback() async throws {
        let commands = ScrcpyCommandExecutor(results: [.failure])
        let configuration = try Self.configuration()

        await #expect(throws: AndroidScrcpyProcessError.self) {
            _ = try await AndroidScrcpyProcessLease.start(
                configuration: configuration,
                commandExecutor: commands,
                processExecutor: ScrcpyProcessExecutor()
            )
        }
        #expect(await commands.commands.map(\.arguments) == [
            configuration.pushCommand.arguments,
        ])
    }

    @Test("ADB probe failure never claims guest absence")
    func refusesUnprovenAbsence() async throws {
        let commands = ScrcpyCommandExecutor(results: [
            .success(""),
            .failure,
            .success(""),
        ])
        let lease = try await AndroidScrcpyProcessLease.start(
            configuration: Self.configuration(),
            commandExecutor: commands,
            processExecutor: ScrcpyProcessExecutor()
        )

        let report = await lease.stop()

        #expect(!report.resourceAbsenceProven)
        #expect(!report.isClean)
        #expect(report.issues.contains { $0.operation == "probe_guest" })
    }

    @Test("An inconclusive stop remains recoverable and proven recovery is cached")
    func recoversAbsenceAndCachesOnlyProof() async throws {
        let commands = ScrcpyCommandExecutor(results: [
            // start
            .success(""),
            // stop: guest probe inconclusive, the jar's removal succeeds
            .failure, .success(""),
            // first recovery: guest is still inconclusive, the jar is proven absent
            .failure, .success(""), .success(""),
            // second recovery: both scoped resources are proven absent
            .success("PID ARGS\n"), .success(""), .success(""),
        ])
        let configuration = try Self.configuration()
        let lease = try await AndroidScrcpyProcessLease.start(
            configuration: configuration,
            commandExecutor: commands,
            processExecutor: ScrcpyProcessExecutor()
        )

        let stopped = await lease.stop()
        #expect(!stopped.resourceAbsenceProven)

        let firstRecovery = await lease.recoverAbsence()
        #expect(!firstRecovery.resourceAbsenceProven)
        #expect(await commands.commands.count == 6)

        let secondRecovery = await lease.recoverAbsence()
        #expect(secondRecovery.resourceAbsenceProven)
        #expect(secondRecovery.isClean)
        #expect(await commands.commands.count == 9)

        let cached = await lease.recoverAbsence()
        #expect(cached == secondRecovery)
        #expect(await commands.commands.count == 9)
        let observed = await commands.commands.map(\.arguments)
        #expect(observed.contains(configuration.remoteArtifactAbsenceProbeCommand.arguments))
    }

    @Test("Recovery over an override serial runs every guest command on it")
    func recoversOverAnotherRoute() async throws {
        let commands = ScrcpyCommandExecutor(results: [
            // start
            .success(""),
            // stop: guest probe inconclusive, the jar's removal succeeds
            .failure, .success(""),
            // recovery over the Wi-Fi route: guest and jar proven absent
            .success("PID ARGS\n"), .success(""), .success(""),
        ])
        let lease = try await AndroidScrcpyProcessLease.start(
            configuration: Self.configuration(),
            commandExecutor: commands,
            processExecutor: ScrcpyProcessExecutor()
        )
        #expect(!(await lease.stop()).resourceAbsenceProven)
        let before = await commands.commands.count

        let recovered = await lease.recoverAbsence(guestSerial: "adb-WIFI._adb-tls-connect._tcp")

        #expect(recovered.resourceAbsenceProven)
        let recovery = await commands.commands.dropFirst(before)
        #expect(!recovery.isEmpty)
        for command in recovery {
            #expect(command.arguments.starts(with: ["-s", "adb-WIFI._adb-tls-connect._tcp"]))
        }
    }

    private static func configuration() throws -> AndroidScrcpyLaunchConfiguration {
        try AndroidScrcpyLaunchConfiguration(
            adbPath: "/sdk/adb",
            serial: "emulator-5554",
            serverArtifactURL: URL(fileURLWithPath: "/cache/scrcpy-server-v5.0.1.jar"),
            sessionID: 0x01AB_CDEF
        )
    }
}

private actor ScrcpyCommandExecutor: AndroidCommandExecuting {
    enum Result { case success(String), failure }
    private var results: [Result]
    private(set) var commands: [AndroidCommand] = []

    init(results: [Result]) { self.results = results }

    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        commands.append(command)
        let result = results.removeFirst()
        let output: String
        let succeeded: Bool
        switch result {
        case let .success(value):
            output = value
            succeeded = true
        case .failure:
            output = ""
            succeeded = false
        }
        return AndroidCommandResult(
            termination: succeeded ? .exited(0) : .exited(1),
            standardOutput: output,
            standardError: succeeded ? "" : "failed"
        )
    }
}

private final class ScrcpyProcessExecutor: AndroidRunnerProcessExecuting, @unchecked Sendable {
    let process = ScrcpyRunningProcess()
    private let lock = NSLock()
    private var recordedCommands: [AndroidCommand] = []

    var commands: [AndroidCommand] { lock.withLock { recordedCommands } }

    func start(_ command: AndroidCommand) -> any AndroidRunnerRunningProcess {
        lock.withLock { recordedCommands.append(command) }
        return process
    }
}

private actor ScrcpyRunningProcess: AndroidRunnerRunningProcess {
    nonisolated let identity = UUID()
    private(set) var terminationCount = 0

    func wait() async throws -> AndroidCommandResult {
        AndroidCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }

    func waitUntilTerminal() async {}

    func terminate() async -> AndroidCommandResult? {
        terminationCount += 1
        return AndroidCommandResult(termination: .signaled(2), standardOutput: "", standardError: "")
    }
}

private extension Array {
    var single: Element? { count == 1 ? self[0] : nil }
}
