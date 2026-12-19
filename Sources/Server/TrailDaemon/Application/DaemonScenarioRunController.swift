import Foundation
import TrailLogging
import TrailRuntime
import TrailWorkspace

/// The Scenario Runs of this daemon: at most one running per device, each holding one
/// Session owner from its first step to its verdict. Every change of a device's latest
/// Run is published to `states` (the `scenarioRun` topic) as the runner makes it. The Session holds
/// the `scenarioRun` claim meanwhile, so no other client changes the device, the one that started
/// the Run included; everyone still reads it.
actor DaemonScenarioRunController {
    private static let logger = TrailLogger(.daemon, "scenario-run")

    struct Active {
        let deviceID: DeviceID
        let task: Task<ScenarioRun, Never>
    }

    /// A Run whose Session is still opening (seconds on a cold device).
    private struct Starting {
        let cancel: @Sendable () -> Void
        let opened: @Sendable () async -> Void
        /// Cancelled before its first step: `start` gives up instead of running.
        var withdrawn = false
    }

    private static let withdrawnError = TrailError(
        code: .cancelled,
        message: "The Scenario was cancelled before its first step."
    )

    nonisolated let states: DaemonDeviceStateBoard<ScenarioRun>
    nonisolated let store: ScenarioRunStore
    private let runtimeService: DaemonRuntimeService
    private let recording: @Sendable (DeviceID, ScenarioRun, UInt64) async -> Void
    private var active: [String: Active] = [:]
    private var starting: [String: Starting] = [:]
    private var runningByDevice: [DeviceID: String] = [:]
    /// Set by `shutdown`: a start still opening its Session gives up instead of running.
    private var closed = false

    init(
        runtimeService: DaemonRuntimeService, store: ScenarioRunStore, states: DaemonDeviceStateBoard<ScenarioRun>,
        recording: @escaping @Sendable (DeviceID, ScenarioRun, UInt64) async -> Void = { _, _, _ in }
    ) {
        self.runtimeService = runtimeService
        self.store = store
        self.states = states
        self.recording = recording
    }

    /// Starts a Run of an already parsed Scenario and returns it as it starts (every step
    /// `pending`). The Session is opened here, so a busy or absent device fails the request itself.
    func start(
        scenario: Scenario,
        source: String,
        fileName: String,
        provided: [String: String],
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        client: DaemonActionBatchWire.Client
    ) async throws -> ScenarioRun {
        guard !closed else {
            throw TrailError(code: .daemonUnavailable, message: "The daemon is shutting down.")
        }
        if let running = runningByDevice[deviceID] {
            throw TrailError(
                code: .claimConflict,
                message: "A Scenario Run is already running on this device.",
                details: [.init(key: "runId", value: running)]
            )
        }
        let environment = try ScenarioEnvironment(scenario: scenario, provided: provided)
        let plan = try DaemonScenarioWire.plan(scenario, values: environment.values, client: client)
        // Reserve the device before the first suspension: a second start (reentrant actor) for
        // the same device must see it busy.
        let runID = UUID().uuidString.lowercased()
        runningByDevice[deviceID] = runID
        let runtimeService = runtimeService
        let opening = Task {
            guard let known = await runtimeService.knownDevice(deviceID) else {
                throw TrailError(code: .deviceNotFound, message: "The device is not known to Trail.")
            }
            try plan.requireErasureConfirmation(on: known, subject: "Scenario", selectedApplication: scenario.app)
            let session = try await runtimeService.openSession(deviceID: deviceID, owner: owner)
            do {
                // Released with the Session's lease.
                _ = try await session.handle.acquireClaim(.scenarioRun)
            } catch {
                await session.handle.close()
                throw error
            }
            return (descriptor: known, session: session)
        }
        starting[runID] = Starting(cancel: { opening.cancel() }, opened: { _ = await opening.result })
        let opened = await withTaskCancellationHandler { await opening.result } onCancel: { opening.cancel() }
        // No suspension from here to `active`: a cancel finds the Run either starting or running.
        let withdrawn = starting.removeValue(forKey: runID)?.withdrawn ?? false
        let descriptor: DeviceDescriptor
        let session: DaemonRuntimeService.OpenedSession
        switch opened {
        case let .success(value):
            (descriptor, session) = value
            guard !closed, !withdrawn else {
                runningByDevice[deviceID] = nil
                await session.handle.close()
                throw closed
                    ? TrailError(code: .daemonUnavailable, message: "The daemon is shutting down.")
                    : Self.withdrawnError
            }
        case let .failure(error):
            runningByDevice[deviceID] = nil
            throw withdrawn ? Self.withdrawnError : error
        }
        let runner = ScenarioRunner(store: store)
        let request = ScenarioRunner.Request(
            runID: runID,
            scenario: scenario,
            fileName: fileName,
            source: source,
            environment: environment,
            device: .init(id: deviceID.rawValue, platform: descriptor.platform, name: descriptor.name),
            startedBy: .init(clientKind: owner.clientKind, clientName: owner.clientName),
            plan: plan
        )
        let initial = runner.initialRun(request)
        states.publish(initial, for: deviceID)
        let states = states
        let recording = recording
        let task = Task<ScenarioRun, Never> {
            let run = await runner.run(request, access: session.handle.access) { run in
                // Capture every transition directly. Topic subscribers may coalesce updates.
                let time = ContinuousRuntimeClock().now()
                states.publish(run, for: deviceID)
                await recording(deviceID, run, time)
            }
            await session.handle.close()
            await self.finished(runID: runID, deviceID: deviceID)
            return run
        }
        active[runID] = Active(deviceID: deviceID, task: task)
        Self.logger.info("Scenario Run started", [
            "run": .id(runID),
            "device": .id(deviceID.rawValue),
            "steps": .public(scenario.steps.count),
        ])
        return initial
    }

    /// A Run by id: the live one while it runs, else its run.json.
    func read(runID: String) throws -> ScenarioRun {
        guard ScenarioRunStore.isValidRunID(runID) else {
            throw TrailError(
                code: .invalidArgument,
                message: "A Run id is a lowercase UUID.",
                details: [.init(key: "runId", value: runID)]
            )
        }
        if let deviceID = active[runID]?.deviceID, let latest = states.latest(for: deviceID), latest.id == runID {
            return latest
        }
        do {
            return try store.read(runID: runID)
        } catch {
            Self.logger.debug("Scenario Run not readable", ["run": .id(runID), "error": .error(error)])
            throw TrailError(
                code: .invalidArgument,
                message: "No Scenario Run with this id.",
                details: [.init(key: "runId", value: runID)]
            )
        }
    }

    /// The Run on a device now, else the last one there since the daemon started.
    func read(deviceID: DeviceID) throws -> ScenarioRun {
        guard let latest = states.latest(for: deviceID) else {
            throw TrailError(
                code: .invalidArgument,
                message: "No Scenario ran on this device since the daemon started.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return latest
    }

    /// Cancels the Run on a device; without one running, the last one is returned as is.
    func cancel(deviceID: DeviceID) async throws -> ScenarioRun {
        guard let runID = runningByDevice[deviceID] else { return try read(deviceID: deviceID) }
        if await withdrawStart(runID) { return try read(deviceID: deviceID) }
        return try await cancel(runID: runID)
    }

    /// The person takes the device back: a Run on it ends first.
    func yield(deviceID: DeviceID) async {
        guard let runID = runningByDevice[deviceID] else { return }
        if await withdrawStart(runID) { return }
        guard let running = active[runID] else { return }
        running.task.cancel()
        _ = await running.task.value
    }

    /// Keeps a Run still opening its Session from ever starting. Waits for the opening to end, so
    /// nothing it took is taken after this returns. False when the Run is not in that phase.
    private func withdrawStart(_ runID: String) async -> Bool {
        guard let start = starting[runID] else { return false }
        starting[runID]?.withdrawn = true
        start.cancel()
        await start.opened()
        return true
    }

    /// Cancels a running Run and waits for its verdict; a finished one is returned as is.
    func cancel(runID: String) async throws -> ScenarioRun {
        guard let running = active[runID] else { return try read(runID: runID) }
        running.task.cancel()
        return await running.task.value
    }

    /// Daemon shutdown: cancel every Run and wait for each to write its verdict.
    func shutdown() async {
        closed = true
        let tasks = active.values.map(\.task)
        for task in tasks { task.cancel() }
        for task in tasks { _ = await task.value }
    }

    nonisolated func runDirectory(_ runID: String) -> URL {
        store.directory(for: runID)
    }

    private func finished(runID: String, deviceID: DeviceID) {
        active[runID] = nil
        if runningByDevice[deviceID] == runID { runningByDevice[deviceID] = nil }
        Self.logger.info("Scenario Run finished", ["run": .id(runID)])
    }
}
