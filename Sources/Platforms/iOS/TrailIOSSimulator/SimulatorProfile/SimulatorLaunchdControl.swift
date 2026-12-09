import Dispatch
import Foundation
import TrailRuntime

/// What one batch of `launchctl` work achieved, told honestly: a target that failed is named.
public struct SimulatorLaunchdOutcome: Hashable, Sendable {
    public struct Failure: Hashable, Sendable {
        public let target: String
        public let reason: String

        public init(target: String, reason: String) {
            self.target = target
            self.reason = reason
        }
    }

    public let succeeded: [String]
    public let failures: [Failure]
    public let elapsedNanoseconds: UInt64
    /// How many times Trail crossed into the guest for this batch. One is the goal; the per-target
    /// fallback pays one per target.
    public let guestCallCount: Int

    public init(
        succeeded: [String],
        failures: [Failure] = [],
        elapsedNanoseconds: UInt64 = 0,
        guestCallCount: Int = 0
    ) {
        self.succeeded = succeeded
        self.failures = failures
        self.elapsedNanoseconds = elapsedNanoseconds
        self.guestCallCount = guestCallCount
    }

    public var isComplete: Bool { failures.isEmpty }
}

/// `launchctl` inside one booted Simulator, the only way to change a running `launchd_sim`.
///
/// Every call crosses the host→guest bridge through `simctl spawn`, so the shape of a batch
/// matters more than what it does. Only `bootstrap` batches: it takes a domain and a list of job
/// paths, and loads them all in one crossing (measured: 3 jobs in 0.34 s). `bootout` and `enable`
/// take a single service target — given several, `launchctl` applies the first and returns
/// success for the lot — so those run one call per label in a bounded pool (measured: 126 labels
/// booted out in 10.0 s with eight in flight).
public struct SimulatorLaunchdControl: Sendable {
    public static let defaultParallelism = 8

    public let udid: String
    private let xcrunPath: String
    private let commandExecutor: any SimulatorCommandExecuting
    private let callTimeoutNanoseconds: UInt64
    private let parallelism: Int

    public init(
        udid: String,
        xcrunPath: String = "/usr/bin/xcrun",
        commandExecutor: any SimulatorCommandExecuting,
        callTimeoutNanoseconds: UInt64 = 30_000_000_000,
        parallelism: Int = defaultParallelism
    ) {
        self.udid = udid
        self.xcrunPath = xcrunPath
        self.commandExecutor = commandExecutor
        self.callTimeoutNanoseconds = callTimeoutNanoseconds
        self.parallelism = max(1, parallelism)
    }

    // MARK: - The runtime's own view

    /// Labels the guest's `launchd_sim` reports as disabled, from its override store in memory.
    public func disabledLabels() async throws -> Set<String> {
        let result = try await spawn(["launchctl", "print-disabled", "system"])
        guard result.termination.succeeded else {
            throw guestCommandFailed("launchctl print-disabled system", result: result)
        }
        return Self.parseDisabled(result.standardOutput)
    }

    /// Labels of jobs that have a PID right now.
    public func runningLabels() async throws -> Set<String> {
        let result = try await spawn(["launchctl", "list"])
        guard result.termination.succeeded else {
            throw guestCommandFailed("launchctl list", result: result)
        }
        return Self.parseRunning(result.standardOutput)
    }

    /// Host pids of the running jobs among `labels`. The guest's jobs are host processes
    /// (`launchd_sim` spawns them), so the pid `launchctl list` prints is the host's.
    public func runningProcessIDs(of labels: Set<String>) async throws -> Set<Int32> {
        let result = try await spawn(["launchctl", "list"])
        guard result.termination.succeeded else {
            throw guestCommandFailed("launchctl list", result: result)
        }
        return Self.parseProcessIDs(result.standardOutput, labels: labels)
    }

    static func parseProcessIDs(_ output: String, labels: Set<String>) -> Set<Int32> {
        var pids: Set<Int32> = []
        for line in output.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: "\t")
            guard fields.count == 3, labels.contains(String(fields[2])), let pid = Int32(fields[0]), pid > 0
            else { continue }
            pids.insert(pid)
        }
        return pids
    }

    /// Labels of every job loaded right now, running or not.
    public func loadedLabels() async throws -> Set<String> {
        let result = try await spawn(["launchctl", "list"])
        guard result.termination.succeeded else {
            throw guestCommandFailed("launchctl list", result: result)
        }
        return Self.parseLoaded(result.standardOutput)
    }

    static func parseLoaded(_ output: String) -> Set<String> {
        var labels: Set<String> = []
        for line in output.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: "\t")
            guard fields.count == 3 else { continue }
            labels.insert(String(fields[2]))
        }
        return labels
    }

    /// `"label" => disabled` (or `=> true`) lines of `launchctl print-disabled system`.
    static func parseDisabled(_ output: String) -> Set<String> {
        var labels: Set<String> = []
        for line in output.split(separator: "\n") {
            guard line.contains("=> disabled") || line.contains("=> true") else { continue }
            let quoted = line.split(separator: "\"")
            guard quoted.count >= 2 else { continue }
            labels.insert(String(quoted[1]))
        }
        return labels
    }

    /// `PID\tStatus\tLabel` rows of `launchctl list`; a row without a PID is a job that is loaded
    /// but not running, which is exactly what a disabled job should look like.
    static func parseRunning(_ output: String) -> Set<String> {
        var labels: Set<String> = []
        for line in output.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: "\t")
            guard fields.count == 3, Int(fields[0]) != nil else { continue }
            labels.insert(String(fields[2]))
        }
        return labels
    }

    // MARK: - Changing a running guest

    /// Unloads jobs without touching the override store, which is what keeps a live slim
    /// ephemeral: nothing is written, and the next boot of the device is a normal one.
    ///
    /// One crossing per label, bounded by `parallelism`. A label whose job was already unloaded
    /// comes back as a failure with `No such process`, which the caller reads as nothing to do.
    public func bootout(labels: [String]) async -> SimulatorLaunchdOutcome {
        guard !labels.isEmpty else { return SimulatorLaunchdOutcome(succeeded: []) }
        let started = DispatchTime.now().uptimeNanoseconds
        let outcome = await forEachTarget(labels) { label in
            try await self.spawn(["launchctl", "bootout", "system/\(label)"])
        }
        return outcome.withTiming(
            elapsedNanoseconds: DispatchTime.now().uptimeNanoseconds - started,
            guestCallCount: outcome.guestCallCount
        )
    }

    /// Loads jobs back into the running guest: one crossing for the whole list.
    ///
    /// The paths are the runtime's own, inside the mounted RuntimeRoot. A guest-shaped
    /// `/System/Library/…` path would resolve against the host and load macOS's job of that name
    /// into the Simulator, which `RuntimeLaunchdInventory` is what keeps from happening.
    public func bootstrap(jobs: [RuntimeLaunchdJob]) async -> SimulatorLaunchdOutcome {
        guard !jobs.isEmpty else { return SimulatorLaunchdOutcome(succeeded: []) }
        let started = DispatchTime.now().uptimeNanoseconds

        let batch = try? await spawn(["launchctl", "bootstrap", "system"] + jobs.map(\.plistPath))
        if let batch, batch.termination.succeeded {
            return SimulatorLaunchdOutcome(
                succeeded: jobs.map(\.label).sorted(),
                elapsedNanoseconds: DispatchTime.now().uptimeNanoseconds - started,
                guestCallCount: 1
            )
        }
        IOSSimulatorLog.runtime.debug(
            "Batched launchctl bootstrap was refused for \(udid, privacy: .id); falling back to one call per job. stderr=\(batch?.standardError ?? "unavailable", privacy: .private)"
        )

        let perTarget = await forEachTarget(jobs) { job in
            try await self.spawn(["launchctl", "bootstrap", "system", job.plistPath])
        } label: { $0.label }
        return perTarget.withTiming(
            elapsedNanoseconds: DispatchTime.now().uptimeNanoseconds - started,
            guestCallCount: perTarget.guestCallCount + 1
        )
    }

    /// Clears the disabled bit of each label in the running `launchd_sim`.
    ///
    /// This is the undo of a slim boot: the jobs stay unloaded for this session, and the
    /// store `launchd_sim` rewrites at shutdown has nothing of Trail's left in it. One label per
    /// call — `launchctl enable` applies only the first of several targets.
    public func enable(labels: [String]) async -> SimulatorLaunchdOutcome {
        guard !labels.isEmpty else { return SimulatorLaunchdOutcome(succeeded: []) }
        let started = DispatchTime.now().uptimeNanoseconds
        let outcome = await forEachTarget(labels) { label in
            try await self.spawn(["launchctl", "enable", "system/\(label)"])
        }
        return outcome.withTiming(
            elapsedNanoseconds: DispatchTime.now().uptimeNanoseconds - started,
            guestCallCount: outcome.guestCallCount
        )
    }

    // MARK: - Plumbing

    private func forEachTarget(
        _ targets: [String],
        _ body: @escaping @Sendable (String) async throws -> SimulatorCommandResult
    ) async -> SimulatorLaunchdOutcome {
        await forEachTarget(targets, body) { $0 }
    }

    /// Runs `body` over `targets` with at most `parallelism` crossings in flight.
    private func forEachTarget<Target: Sendable>(
        _ targets: [Target],
        _ body: @escaping @Sendable (Target) async throws -> SimulatorCommandResult,
        label: @escaping @Sendable (Target) -> String
    ) async -> SimulatorLaunchdOutcome {
        var succeeded: [String] = []
        var failures: [SimulatorLaunchdOutcome.Failure] = []
        var calls = 0

        await withTaskGroup(of: (String, Result<SimulatorCommandResult, any Error>).self) { group in
            var next = targets.startIndex
            func submit() {
                guard next < targets.endIndex else { return }
                let target = targets[next]
                next = targets.index(after: next)
                group.addTask {
                    do {
                        return (label(target), .success(try await body(target)))
                    } catch {
                        return (label(target), .failure(error))
                    }
                }
            }
            for _ in 0 ..< Swift.min(parallelism, targets.count) { submit() }

            while let (name, result) = await group.next() {
                calls += 1
                switch result {
                case let .success(command) where command.termination.succeeded:
                    succeeded.append(name)
                case let .success(command):
                    failures.append(
                        .init(target: name, reason: Self.reason(from: command))
                    )
                case let .failure(error):
                    failures.append(
                        .init(target: name, reason: String(describing: error))
                    )
                }
                submit()
            }
        }

        return SimulatorLaunchdOutcome(
            succeeded: succeeded.sorted(),
            failures: failures.sorted { $0.target < $1.target },
            guestCallCount: calls
        )
    }

    private func spawn(_ arguments: [String]) async throws -> SimulatorCommandResult {
        try await commandExecutor.run(
            SimulatorCommand(
                executable: xcrunPath,
                arguments: ["simctl", "spawn", udid] + arguments
            ),
            timeoutNanoseconds: callTimeoutNanoseconds
        )
    }

    private static func reason(from result: SimulatorCommandResult) -> String {
        let text = result.standardError.isEmpty ? result.standardOutput : result.standardError
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return String(trimmed.prefix(200)) }
        return switch result.termination {
        case let .exited(code): "exited \(code)"
        case let .signaled(signal): "signaled \(signal)"
        }
    }

    private func guestCommandFailed(
        _ command: String,
        result: SimulatorCommandResult
    ) -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: "A launchctl command failed inside the iOS Simulator.",
            retryable: true,
            details: [
                .init(key: "udid", value: udid),
                .init(key: "command", value: command),
                .init(key: "reason", value: Self.reason(from: result)),
            ]
        )
    }
}

private extension SimulatorLaunchdOutcome {
    func withTiming(elapsedNanoseconds: UInt64, guestCallCount: Int) -> SimulatorLaunchdOutcome {
        SimulatorLaunchdOutcome(
            succeeded: succeeded,
            failures: failures,
            elapsedNanoseconds: elapsedNanoseconds,
            guestCallCount: guestCallCount
        )
    }
}
