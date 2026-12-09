import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

struct SimulatorProfileReconcilerTests {
    @Test("A boot the guest honored reports slim")
    func honoredBootIsSlim() async {
        let guestView = LaunchctlGuest(
            disabled: ["com.apple.apsd", "com.apple.triald"],
            running: ["com.apple.SpringBoard"]
        )
        let reconciler = SimulatorProfileReconciler(control: guestView.control(), settleNanoseconds: [])

        let state = await reconciler.reconcile(
            desiredDisabled: ["com.apple.apsd", "com.apple.triald"],
            phase: .boot,
            catalogVersion: 1,
            runtimeBuild: "24B114"
        )

        #expect(state.condition == .slim)
        #expect(state.effectiveDisabled == ["com.apple.apsd", "com.apple.triald"])
        #expect(state.lost == [])
        #expect(state.runningButDisabled == [])
    }

    @Test("An override the first-boot setup wrote back is lost, and the profile is not slim")
    func overridesRewrittenByTheRuntimeAreLost() async {
        let guestView = LaunchctlGuest(disabled: ["com.apple.apsd"], running: [])
        let reconciler = SimulatorProfileReconciler(control: guestView.control(), settleNanoseconds: [])

        let state = await reconciler.reconcile(
            desiredDisabled: ["com.apple.apsd", "com.apple.companionappd"],
            phase: .boot,
            catalogVersion: 1,
            runtimeBuild: "24B114"
        )

        #expect(state.condition == .ineffective)
        #expect(state.lost == ["com.apple.companionappd"])
        #expect(state.effectiveDisabled == ["com.apple.apsd"])
    }

    @Test("A live slim proves itself by absent processes, not by the store")
    func liveSlimIgnoresTheStore() async {
        let guestView = LaunchctlGuest(disabled: [], running: ["com.apple.SpringBoard"])
        let reconciler = SimulatorProfileReconciler(control: guestView.control(), settleNanoseconds: [])

        let state = await reconciler.reconcile(
            desiredDisabled: ["com.apple.apsd"],
            phase: .live,
            catalogVersion: 1,
            runtimeBuild: "24B114"
        )

        #expect(state.condition == .slim)
        #expect(state.phase == .live)
        #expect(state.lost == [])
    }

    @Test("A disabled job still alive is chased, and a successful chase still reports slim")
    func chasesJobsThatSurviveTheirDisable() async {
        let guestView = LaunchctlGuest(
            disabled: ["com.apple.siriknowledged"],
            running: ["com.apple.siriknowledged"],
            bootoutRemovesFromRunning: true
        )
        let reconciler = SimulatorProfileReconciler(control: guestView.control(), settleNanoseconds: [])

        let state = await reconciler.reconcile(
            desiredDisabled: ["com.apple.siriknowledged"],
            phase: .boot,
            catalogVersion: 1,
            runtimeBuild: "24B114"
        )

        #expect(state.condition == .slim)
        #expect(state.runningButDisabled == [])
        #expect(await guestView.bootoutCount() == 1)
    }

    @Test("A job that outlives its retries is reported, never hidden behind slim")
    func reportsJobsThatSurviveEveryRetry() async {
        let guestView = LaunchctlGuest(
            disabled: ["com.apple.siriknowledged"],
            running: ["com.apple.siriknowledged"],
            bootoutRemovesFromRunning: false
        )
        let reconciler = SimulatorProfileReconciler(control: guestView.control(), bootoutAttempts: 2, settleNanoseconds: [])

        let state = await reconciler.reconcile(
            desiredDisabled: ["com.apple.siriknowledged"],
            phase: .boot,
            catalogVersion: 1,
            runtimeBuild: "24B114"
        )

        #expect(state.condition == .ineffective)
        #expect(state.runningButDisabled == ["com.apple.siriknowledged"])
        #expect(await guestView.bootoutCount() == 2)
    }

    @Test("Asking for nothing is stock, and costs no guest calls")
    func noDesiredLabelsIsStock() async {
        let guestView = LaunchctlGuest(disabled: [], running: [])
        let reconciler = SimulatorProfileReconciler(control: guestView.control(), settleNanoseconds: [])

        let state = await reconciler.reconcile(
            desiredDisabled: [],
            phase: .boot,
            missingInRuntime: ["com.apple.siri.context.service"],
            catalogVersion: 1,
            runtimeBuild: "24B114"
        )

        #expect(state.condition == .stock)
        #expect(state.missingInRuntime == ["com.apple.siri.context.service"])
        #expect(await guestView.callCount() == 0)
    }

    @Test("A guest that cannot be read is ineffective, never slim on faith")
    func unreadableGuestIsIneffective() async {
        let guestView = LaunchctlGuest(disabled: [], running: [], readsFail: true)
        let reconciler = SimulatorProfileReconciler(control: guestView.control(), settleNanoseconds: [])

        let state = await reconciler.reconcile(
            desiredDisabled: ["com.apple.apsd"],
            phase: .boot,
            catalogVersion: 1,
            runtimeBuild: "24B114"
        )

        #expect(state.condition == .ineffective)
        #expect(state.effectiveDisabled == [])
    }
}

/// A `launchd_sim` whose disabled set and process list the test chooses.
private actor LaunchctlGuest: SimulatorCommandExecuting {
    private let disabled: Set<String>
    private var running: Set<String>
    private let bootoutRemovesFromRunning: Bool
    private let readsFail: Bool
    private var bootouts = 0
    private var calls = 0

    init(
        disabled: Set<String>,
        running: Set<String>,
        bootoutRemovesFromRunning: Bool = true,
        readsFail: Bool = false
    ) {
        self.disabled = disabled
        self.running = running
        self.bootoutRemovesFromRunning = bootoutRemovesFromRunning
        self.readsFail = readsFail
    }

    nonisolated func control() -> SimulatorLaunchdControl {
        SimulatorLaunchdControl(udid: "SIM-A", commandExecutor: self)
    }

    func bootoutCount() -> Int { bootouts }

    func callCount() -> Int { calls }

    func run(
        _ command: SimulatorCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> SimulatorCommandResult {
        calls += 1
        let arguments = command.arguments
        if arguments.contains("print-disabled") {
            guard !readsFail else { return failed() }
            let body = disabled.sorted().map { "\t\"\($0)\" => disabled" }.joined(separator: "\n")
            return succeeded("system/ = {\n\(body)\n}")
        }
        if arguments.last == "list" {
            guard !readsFail else { return failed() }
            var pid = 100
            var lines = ["PID\tStatus\tLabel"]
            for label in running.sorted() {
                pid += 1
                lines.append("\(pid)\t0\t\(label)")
            }
            return succeeded(lines.joined(separator: "\n"))
        }
        if arguments.contains("bootout") {
            bootouts += 1
            if bootoutRemovesFromRunning,
               let target = arguments.last?.split(separator: "/").last
            {
                running.remove(String(target))
            }
            return succeeded("")
        }
        return succeeded("")
    }

    private func succeeded(_ output: String) -> SimulatorCommandResult {
        SimulatorCommandResult(termination: .exited(0), standardOutput: output, standardError: "")
    }

    private func failed() -> SimulatorCommandResult {
        SimulatorCommandResult(
            termination: .exited(1),
            standardOutput: "",
            standardError: "Could not connect to the Simulator."
        )
    }

    nonisolated func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        preconditionFailure("Reconciliation uses only finite Simulator commands.")
    }
}
