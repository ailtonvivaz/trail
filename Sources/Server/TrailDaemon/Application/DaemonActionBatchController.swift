import Foundation
import TrailLogging
import TrailRuntime

/// The action batches of this daemon: at most one running per device, each answered when its last
/// step ends. Finished batches stay readable by id for a while, in memory only: the last
/// `retainedPerDevice` of each device, for `retention`.
actor DaemonActionBatchController {
    private static let logger = TrailLogger(.daemon, "action-batch")

    static let retainedPerDevice = 20
    static let retention: TimeInterval = 60 * 60
    /// The longest a batch runs. It stays under the clients' 300 s request budget, so a caller always
    /// gets the answer instead of a transport timeout while the device goes on.
    static let defaultBudget: Duration = .seconds(240)

    struct Entry: Sendable {
        let deviceID: DeviceID
        var result: ActionPlanResult
        let mask: SecretMask
        var finishedAt: Date?
    }

    private var entries: [String: Entry] = [:]
    private var tasks: [String: Task<ActionPlanResult, Never>] = [:]
    private var runningByDevice: [DeviceID: String] = [:]
    private var closed = false
    private var overBudget: Set<String> = []
    private let now: @Sendable () -> Date
    private let budget: Duration

    init(budget: Duration = defaultBudget, now: @escaping @Sendable () -> Date = { Date() }) {
        self.budget = budget
        self.now = now
    }

    /// Runs a checked plan and answers with its result. Cancelling the calling task cancels the
    /// batch, as the cancellation route does.
    func run(
        batchID: String,
        deviceID: DeviceID,
        validated: DaemonActionBatchWire.Validated,
        performer: any ActionStepPerformer
    ) async throws -> ActionPlanResult {
        guard !closed else {
            throw TrailError(code: .daemonUnavailable, message: "The daemon is shutting down.")
        }
        guard entries[batchID] == nil else {
            throw TrailError(
                code: .invalidArgument,
                message: "A batch with this id already ran; send a new batchId.",
                details: [.init(key: "batchId", value: batchID)]
            )
        }
        if let running = runningByDevice[deviceID] {
            throw TrailError(
                code: .claimConflict,
                message: "A batch is already running on this device.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        let executor = ActionPlanExecutor(performer: performer, mask: validated.mask, now: now)
        prune()
        runningByDevice[deviceID] = batchID
        entries[batchID] = Entry(
            deviceID: deviceID,
            result: executor.initialResult(validated.plan),
            mask: validated.mask
        )
        let plan = validated.plan
        let task = Task<ActionPlanResult, Never> {
            await executor.run(plan) { result in
                await self.update(batchID: batchID, result: result)
            }
        }
        tasks[batchID] = task
        let budget = budget
        let watchdog = Task {
            do {
                try await Task.sleep(for: budget)
            } catch {
                return
            }
            await self.stopOverBudget(batchID: batchID)
        }
        Self.logger.info("Action batch started", [
            "batch": .id(batchID),
            "device": .id(deviceID.rawValue),
            "steps": .public(plan.steps.count),
        ])
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        watchdog.cancel()
        let answered = overBudget.remove(batchID) == nil ? result : Self.overBudget(result, budget: budget)
        finish(batchID: batchID, deviceID: deviceID, result: answered)
        return answered
    }

    private func stopOverBudget(batchID: String) {
        guard let task = tasks[batchID] else { return }
        overBudget.insert(batchID)
        Self.logger.info("Action batch ran past its budget", ["batch": .id(batchID)])
        task.cancel()
    }

    static func seconds(_ duration: Duration) -> String {
        let value = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return value.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US_POSIX")))
    }

    /// A batch stopped for running too long fails at the step it was on, with a timeout.
    static func overBudget(_ result: ActionPlanResult, budget: Duration) -> ActionPlanResult {
        guard result.verdict == .cancelled else { return result }
        var answered = result
        answered.verdict = .failed
        if let index = answered.steps.firstIndex(where: { $0.code == ActionPlanStepResult.Code.cancelled }) {
            answered.steps[index].verdict = .failed
            answered.steps[index].code = TrailErrorCode.timeout.rawValue
            answered.steps[index].message = "The batch ran longer than \(Self.seconds(budget)) s, so it stopped here; split it into shorter batches."
        }
        return answered
    }

    /// A batch by id: the live one while it runs, else the kept result.
    func read(batchID: String) throws -> Entry {
        prune()
        guard let entry = entries[batchID] else {
            throw TrailError(
                code: .invalidArgument,
                message: "No recent batch with this id; the daemon keeps the last \(Self.retainedPerDevice) of each device for an hour.",
                details: [.init(key: "batchId", value: batchID)]
            )
        }
        return entry
    }

    /// Cancels a running batch and waits for its result; a finished one is returned as is.
    func cancel(batchID: String) async throws -> Entry {
        if let task = tasks[batchID] {
            task.cancel()
            _ = await task.value
        }
        return try read(batchID: batchID)
    }

    /// Daemon shutdown: cancel every batch and wait for each.
    func shutdown() async {
        closed = true
        let running = Array(tasks.values)
        for task in running { task.cancel() }
        for task in running { _ = await task.value }
    }

    private func update(batchID: String, result: ActionPlanResult) {
        entries[batchID]?.result = result
    }

    private func finish(batchID: String, deviceID: DeviceID, result: ActionPlanResult) {
        entries[batchID]?.result = result
        entries[batchID]?.finishedAt = now()
        tasks[batchID] = nil
        if runningByDevice[deviceID] == batchID { runningByDevice[deviceID] = nil }
        Self.logger.info("Action batch finished", [
            "batch": .id(batchID),
            "verdict": .id(result.verdict.rawValue),
        ])
    }

    /// Drops finished batches past the retention, and the oldest beyond the per-device limit.
    private func prune() {
        let cutoff = now().addingTimeInterval(-Self.retention)
        for (batchID, entry) in entries {
            if let finishedAt = entry.finishedAt, finishedAt < cutoff { entries[batchID] = nil }
        }
        let byDevice = Dictionary(grouping: entries.filter { $0.value.finishedAt != nil }, by: \.value.deviceID)
        for (_, finished) in byDevice where finished.count > Self.retainedPerDevice {
            let oldest = finished.sorted { $0.value.finishedAt! < $1.value.finishedAt! }
            for (batchID, _) in oldest.prefix(finished.count - Self.retainedPerDevice) {
                entries[batchID] = nil
            }
        }
    }
}

/// Each step of a batch through the daemon's own path for that call, under the batch's client.
struct DaemonActionBatchPerformer: ActionStepPerformer {
    let application: DaemonApplication
    let deviceID: DeviceID
    let owner: SessionOwnerRequest

    private func owner(_ operation: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: owner.clientKind,
            clientInstanceID: owner.clientInstanceID,
            operation: "batch.\(operation)",
            correlationID: owner.correlationID,
            clientName: owner.clientName
        )
    }

    func performInput(_ request: InputActionRequest) async throws -> ActionReceipt {
        try await application.performInput(
            deviceID: deviceID,
            owner: try owner("input.\(request.action.summary.kind.rawValue)"),
            request: request
        )
    }

    func waitForSynchronization(_ request: SynchronizationWaitRequest) async throws -> SynchronizationResult {
        try await application.waitForSynchronization(
            deviceID: deviceID,
            owner: try owner("synchronization.\(request.policy.mode.rawValue)"),
            request: request
        )
    }

    func scroll(_ request: ScrollRequest) async throws -> ScrollResult {
        try await application.scroll(deviceID: deviceID, owner: try owner("scroll"), request: request)
    }

    func performApplicationOperation(_ operation: ActionPlanApplicationOperation) async throws -> ApplicationOperationReceipt {
        let daemonOperation: DaemonApplicationOperation = switch operation {
        case let .launch(applicationID, options): .launch(applicationID, options)
        case let .activate(applicationID): .activate(applicationID)
        case let .terminate(applicationID): .terminate(applicationID)
        case let .uninstall(applicationID): .uninstall(applicationID)
        case let .reset(applicationID): .reset(applicationID)
        case let .clearData(applicationID): .clearData(applicationID)
        case let .openURL(url): .openURL(url)
        }
        return try await application.performApplicationOperation(
            deviceID: deviceID,
            operation: daemonOperation,
            owner: try owner("application")
        )
    }
}
