import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

struct SimulatorLaunchdControlTests {
    @Test("Disabled labels come from the guest's own print-disabled output")
    func parsesDisabledLabels() {
        let output = """
        system/ = {
        \t"com.apple.apsd" => disabled
        \t"com.apple.triald" => true
        \t"com.apple.akd" => enabled
        }
        """

        #expect(
            SimulatorLaunchdControl.parseDisabled(output) == ["com.apple.apsd", "com.apple.triald"]
        )
    }

    @Test("A job without a PID is not running, which is what a disabled job looks like")
    func parsesRunningLabels() {
        let output = """
        PID\tStatus\tLabel
        62567\t0\tcom.apple.weatherd
        -\t78\tcom.apple.tipsd
        1\t0\tcom.apple.launchd
        """

        #expect(
            SimulatorLaunchdControl.parseRunning(output) == ["com.apple.weatherd", "com.apple.launchd"]
        )
    }

    @Test("Host pids come only from the wanted labels that have a PID")
    func parsesProcessIDs() {
        let output = """
        PID\tStatus\tLabel
        62567\t0\tcom.apple.weatherd
        -\t78\tcom.apple.tipsd
        1\t0\tcom.apple.launchd
        """

        #expect(
            SimulatorLaunchdControl.parseProcessIDs(output, labels: ["com.apple.weatherd", "com.apple.tipsd"])
                == [62567]
        )
    }

    @Test("A loaded job counts whether it runs or not: only those cost a bootout")
    func parsesLoadedLabels() {
        let output = """
        PID\tStatus\tLabel
        62567\t0\tcom.apple.weatherd
        -\t78\tcom.apple.tipsd
        """

        #expect(SimulatorLaunchdControl.parseLoaded(output) == ["com.apple.weatherd", "com.apple.tipsd"])
    }

    @Test("Booting out spends one guest call per label, because launchctl takes one target")
    func bootoutCallsOncePerLabel() async {
        let executor = ScriptedLaunchctlExecutor()
        let control = SimulatorLaunchdControl(
            udid: "SIM-A",
            commandExecutor: executor,
            parallelism: 4
        )

        let outcome = await control.bootout(labels: ["com.apple.apsd", "com.apple.triald"])

        #expect(outcome.succeeded == ["com.apple.apsd", "com.apple.triald"])
        #expect(outcome.guestCallCount == 2)
        #expect(outcome.isComplete)
        let calls = await executor.arguments()
        #expect(calls.contains(["simctl", "spawn", "SIM-A", "launchctl", "bootout", "system/com.apple.apsd"]))
    }

    @Test("A label that refuses to go is named, and the rest still go")
    func bootoutReportsFailuresByLabel() async {
        let executor = ScriptedLaunchctlExecutor(
            failures: ["system/com.apple.triald": "Boot-out failed: 3: No such process"]
        )
        let control = SimulatorLaunchdControl(udid: "SIM-A", commandExecutor: executor)

        let outcome = await control.bootout(labels: ["com.apple.apsd", "com.apple.triald"])

        #expect(outcome.succeeded == ["com.apple.apsd"])
        #expect(outcome.failures.map(\.target) == ["com.apple.triald"])
        #expect(outcome.failures.first?.reason.contains("No such process") == true)
        #expect(!outcome.isComplete)
    }

    @Test("Enabling spends one guest call per label: launchctl enable applies only the first")
    func enableCallsOncePerLabel() async {
        let executor = ScriptedLaunchctlExecutor()
        let control = SimulatorLaunchdControl(udid: "SIM-A", commandExecutor: executor)

        let outcome = await control.enable(labels: ["com.apple.apsd", "com.apple.triald"])

        #expect(outcome.guestCallCount == 2)
        let calls = await executor.arguments()
        #expect(calls.allSatisfy { $0.contains("enable") })
        #expect(calls.contains(["simctl", "spawn", "SIM-A", "launchctl", "enable", "system/com.apple.apsd"]))
    }

    @Test("Bootstrapping a whole feature is one guest call, with the runtime's own paths")
    func bootstrapBatchesIntoOneCall() async {
        let executor = ScriptedLaunchctlExecutor()
        let control = SimulatorLaunchdControl(udid: "SIM-A", commandExecutor: executor)
        let jobs = [
            RuntimeLaunchdJob(
                label: "com.apple.PosterBoard",
                plistPath: "/runtime/System/Library/LaunchAngels/com.apple.PosterBoard.plist",
                directory: "LaunchAngels"
            ),
            RuntimeLaunchdJob(
                label: "com.apple.chronod",
                plistPath: "/runtime/System/Library/LaunchDaemons/com.apple.chronod.plist",
                directory: "LaunchDaemons"
            ),
        ]

        let outcome = await control.bootstrap(jobs: jobs)

        #expect(outcome.guestCallCount == 1)
        #expect(outcome.succeeded == ["com.apple.PosterBoard", "com.apple.chronod"])
        let calls = await executor.arguments()
        #expect(calls == [[
            "simctl", "spawn", "SIM-A", "launchctl", "bootstrap", "system",
            "/runtime/System/Library/LaunchAngels/com.apple.PosterBoard.plist",
            "/runtime/System/Library/LaunchDaemons/com.apple.chronod.plist",
        ]])
    }

    @Test("A refused batch falls back to one call per job so the report names the culprit")
    func bootstrapFallsBackPerJob() async {
        let executor = ScriptedLaunchctlExecutor(
            failures: [
                "bootstrap-batch": "Bootstrap failed: 133: Multiple errors were returned",
                "/runtime/System/Library/LaunchDaemons/com.apple.chronod.plist":
                    "No such file or directory",
            ]
        )
        let control = SimulatorLaunchdControl(udid: "SIM-A", commandExecutor: executor)
        let jobs = [
            RuntimeLaunchdJob(
                label: "com.apple.PosterBoard",
                plistPath: "/runtime/System/Library/LaunchAngels/com.apple.PosterBoard.plist",
                directory: "LaunchAngels"
            ),
            RuntimeLaunchdJob(
                label: "com.apple.chronod",
                plistPath: "/runtime/System/Library/LaunchDaemons/com.apple.chronod.plist",
                directory: "LaunchDaemons"
            ),
        ]

        let outcome = await control.bootstrap(jobs: jobs)

        #expect(outcome.succeeded == ["com.apple.PosterBoard"])
        #expect(outcome.failures.map(\.target) == ["com.apple.chronod"])
        #expect(outcome.guestCallCount == 3)
    }

    @Test("Nothing to do costs no guest calls")
    func emptyWorkCostsNothing() async {
        let executor = ScriptedLaunchctlExecutor()
        let control = SimulatorLaunchdControl(udid: "SIM-A", commandExecutor: executor)

        #expect(await control.bootout(labels: []).guestCallCount == 0)
        #expect(await control.enable(labels: []).guestCallCount == 0)
        #expect(await control.bootstrap(jobs: []).guestCallCount == 0)
        #expect(await executor.arguments().isEmpty)
    }

    @Test("Never more guest calls in flight than the pool allows")
    func respectsTheParallelismBound() async {
        let executor = ScriptedLaunchctlExecutor()
        let control = SimulatorLaunchdControl(
            udid: "SIM-A",
            commandExecutor: executor,
            parallelism: 3
        )

        _ = await control.bootout(labels: (0 ..< 20).map { "com.apple.job\($0)" })

        #expect(await executor.peakConcurrency() <= 3)
        #expect(await executor.arguments().count == 20)
    }

    @Test("A guest that will not answer is an error, not a silent empty view")
    func failedReadsThrow() async {
        let executor = ScriptedLaunchctlExecutor(failures: ["launchctl list": "Could not connect"])
        let control = SimulatorLaunchdControl(udid: "SIM-A", commandExecutor: executor)

        await #expect(throws: TrailError.self) {
            try await control.runningLabels()
        }
    }
}

/// Answers `simctl spawn … launchctl …` from a table keyed by the last argument, by the whole
/// command, or by `bootstrap-batch`, and records how many calls overlapped.
private actor ScriptedLaunchctlExecutor: SimulatorCommandExecuting {
    private let failures: [String: String]
    private var observedArguments: [[String]] = []
    private var inFlight = 0
    private var peak = 0

    init(failures: [String: String] = [:]) {
        self.failures = failures
    }

    func run(
        _ command: SimulatorCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> SimulatorCommandResult {
        observedArguments.append(command.arguments)
        inFlight += 1
        peak = Swift.max(peak, inFlight)
        defer { inFlight -= 1 }
        await Task.yield()

        if let reason = failure(for: command.arguments) {
            return SimulatorCommandResult(
                termination: .exited(1),
                standardOutput: "",
                standardError: reason
            )
        }
        return SimulatorCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }

    private func failure(for arguments: [String]) -> String? {
        if let last = arguments.last, let reason = failures[last] { return reason }
        if arguments.contains("bootstrap"),
           arguments.filter({ $0.hasSuffix(".plist") }).count > 1,
           let reason = failures["bootstrap-batch"]
        {
            return reason
        }
        let joined = arguments.suffix(2).joined(separator: " ")
        return failures[joined]
    }

    nonisolated func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        preconditionFailure("launchctl control uses only finite Simulator commands.")
    }

    func arguments() -> [[String]] { observedArguments }

    func peakConcurrency() -> Int { peak }
}
