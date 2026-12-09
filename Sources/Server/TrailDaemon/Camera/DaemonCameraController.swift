import TrailRuntime
import TrailTools

/// What the `camera` observation topic carries for one device: the payload of the Camera health
/// route, as the last lifecycle operation of the Camera controller left it. A health read reports
/// the producer's own verdict; a mutation, a confirmation or a cleanup reports its runtime, healthy
/// unless the runtime failed.
struct DaemonCameraState: Sendable, Hashable {
    let deviceID: DeviceID
    let sessionID: String
    let generation: UInt64
    let healthy: Bool
    let runtime: CameraRuntimeSnapshot

    init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        healthy: Bool,
        runtime: CameraRuntimeSnapshot
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.healthy = healthy
        self.runtime = runtime
    }

    init(health result: CameraRuntimeHealthResult) {
        self.init(
            deviceID: result.deviceID,
            sessionID: result.sessionID,
            generation: result.generation,
            healthy: result.healthy,
            runtime: result.runtime
        )
    }

    init(mutation result: CameraMutationResult) {
        self.init(
            deviceID: result.deviceID,
            sessionID: result.sessionID,
            generation: result.generation,
            healthy: result.report.current.state != .failed,
            runtime: result.report.current
        )
    }

    init(confirmation result: CameraActivationConfirmationResult) {
        self.init(
            deviceID: result.deviceID,
            sessionID: result.sessionID,
            generation: result.generation,
            healthy: result.runtime.state != .failed,
            runtime: result.runtime
        )
    }
}

/// Process-scoped owner of Camera intent and its Runtime Session lease.
///
/// Video, webcam, and pending intent retain exactly one Session handle. A committed static image
/// may detach because it has no producer. `releaseRuntime` is the explicit terminal for a producer
/// lease: it preserves provider intent/configuration as detached state, while `restartRuntime`
/// reacquires the lease when a producer is needed. Clear, cancellation, and daemon shutdown all
/// converge on the same idempotent provider cleanup.
actor DaemonCameraController {
    struct Backend: Sendable {
        typealias Mutation = @Sendable (DeviceSessionAccess) async throws -> CameraMutationResult
        typealias Health = @Sendable (DeviceSessionAccess) async throws -> CameraRuntimeHealthResult
        typealias Confirmation = @Sendable (
            DeviceSessionAccess
        ) async throws -> CameraActivationConfirmationResult
        /// The provider's producer health events for a retained lease (`TrailToolbox
        /// .observeCameraHealthChanges`); throws `capability_unavailable` without them.
        typealias HealthChanges = @Sendable (
            DeviceSessionAccess
        ) async throws -> AsyncStream<CameraRuntimeHealthResult>

        let setSource: @Sendable (CameraSourceSelection, DeviceSessionAccess) async throws
            -> CameraMutationResult
        let clear: Mutation
        /// The clear of a cleanup nobody asked for (shutdown, Session retiring): off, with the
        /// person's chosen source kept for the next daemon. Defaults to `clear`.
        let cleanup: Mutation
        let health: Health
        let restartRuntime: Mutation
        let releaseRuntime: Mutation
        let confirmActive: Confirmation
        let healthChanges: HealthChanges

        init(
            setSource: @escaping @Sendable (
                CameraSourceSelection,
                DeviceSessionAccess
            ) async throws -> CameraMutationResult,
            clear: @escaping Mutation,
            cleanup: Mutation? = nil,
            health: @escaping Health,
            restartRuntime: @escaping Mutation,
            releaseRuntime: @escaping Mutation,
            confirmActive: @escaping Confirmation,
            healthChanges: @escaping HealthChanges = Backend.healthChangesUnavailable
        ) {
            self.setSource = setSource
            self.clear = clear
            self.cleanup = cleanup ?? clear
            self.health = health
            self.restartRuntime = restartRuntime
            self.releaseRuntime = releaseRuntime
            self.confirmActive = confirmActive
            self.healthChanges = healthChanges
        }

        /// A backend whose producers report nothing on their own: the topic then follows the
        /// lifecycle operations and each observer's first read only.
        static let healthChangesUnavailable: HealthChanges = { access in
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Camera backend does not signal producer health changes.",
                details: [.init(key: "deviceId", value: access.deviceID.rawValue)]
            )
        }
    }

    struct LeaseOwnership: Sendable, Hashable {
        let deviceID: DeviceID
        let daemonBootID: String
        let sessionID: String
        let generation: UInt64
    }

    private struct RetainedIntent: Sendable {
        let openedSession: DaemonRuntimeService.OpenedSession
        let owner: SessionOwnerRequest
        let ownership: LeaseOwnership
    }

    private struct DetachedIntent: Sendable {
        let owner: SessionOwnerRequest
        let ownership: LeaseOwnership
    }

    private enum StableEntry: Sendable {
        case retained(RetainedIntent)
        case detached(DetachedIntent)

        var ownership: LeaseOwnership {
            switch self {
            case let .retained(intent): intent.ownership
            case let .detached(intent): intent.ownership
            }
        }

        var owner: SessionOwnerRequest {
            switch self {
            case let .retained(intent): intent.owner
            case let .detached(intent): intent.owner
            }
        }

        /// The lease this entry retains, if it retains one.
        var retainedOwnership: LeaseOwnership? {
            if case let .retained(intent) = self { return intent.ownership }
            return nil
        }
    }

    private struct Transition: Sendable {
        let id: UInt64
        let previous: StableEntry?
        /// An observer's first read (`observedState`), or the release of a lease whose device
        /// stopped or rebooted (`releaseLeaseOfEndedSession`): a lifecycle request waits for it
        /// instead of answering `claimConflict`.
        let passive: Bool
    }

    private enum Entry: Sendable {
        case transition(Transition)
        case stable(StableEntry)
    }

    private enum MutationCompletion: Sendable {
        case sourceDriven(CameraSourceKind?)
        case detachWhenConfigured
        case remove
    }

    private enum CleanupOutcome: Sendable {
        case success(CameraMutationResult)
        case failure(TrailError)

        func get() throws -> CameraMutationResult {
            switch self {
            case let .success(result): result
            case let .failure(error): throw error
            }
        }
    }

    private let runtimeService: DaemonRuntimeService
    private let backend: Backend
    private let logger: TrailLogger
    private var entries: [DeviceID: Entry] = [:]
    private var nextTransitionID: UInt64 = 0
    private var terminationRequests: Set<DeviceID> = []
    private var deviceTransitionReleaseRequests: Set<DeviceID> = []
    private var deviceTransitionWaiters: [
        DeviceID: [CheckedContinuation<CleanupOutcome?, Never>]
    ] = [:]
    private var allTransitionWaiters: [CheckedContinuation<Void, Never>] = []
    private var shutdownTask: Task<Void, Never>?
    private var shutdownComplete = false
    private var closing = false
    /// Every Camera state this controller leaves a device in, as it leaves it: the source of the
    /// `camera` observation topic, which never reads the device on a timer (a read takes the
    /// lifecycle slot above, so a poll would turn the person's own changes into conflicts).
    nonisolated let states = DaemonDeviceStateBoard<DaemonCameraState>()
    /// Devices whose published state has a live producer (`active`): the ones a device that stops
    /// or restarts outside an operation leaves with a dead source (`devicesObserved`).
    private var liveDevices: Set<DeviceID> = []
    /// Each started device's boot identity as the device catalog last reported it.
    private var observedBoots: [DeviceID: String] = [:]
    /// The producer health events of each retained lease (`reconcileProducerWatch`): a producer
    /// that dies between operations reaches the topic without a read and without a timer.
    private var producerWatches: [DeviceID: ProducerWatch] = [:]
    /// Releases of the leases a device that stopped by itself left behind (`devicesObserved`).
    private var deviceStopReleases: [UInt64: Task<Void, Never>] = [:]
    private var nextDeviceStopReleaseID: UInt64 = 0
    /// A producer health event that arrived while an operation held the lease it belongs to
    /// (`producerHealthChanged`): the operation may publish a verdict older than the event, so
    /// the lease's health is read again once the operation ends (`finishTransition`).
    private var producerHealthDirty: [DeviceID: LeaseOwnership] = [:]

    private struct ProducerWatch {
        let ownership: LeaseOwnership
        let task: Task<Void, Never>
    }

    init(
        runtimeService: DaemonRuntimeService,
        backend: Backend,
        logger: TrailLogger = TrailLogger(.daemon, "camera")
    ) {
        self.runtimeService = runtimeService
        self.backend = backend
        self.logger = logger
    }

    func setSource(
        deviceID: DeviceID,
        selection: CameraSourceSelection,
        owner: SessionOwnerRequest,
        expectedOwnership: LeaseOwnership? = nil
    ) async throws -> CameraMutationResult {
        try await mutate(
            deviceID: deviceID,
            owner: owner,
            expectedOwnership: expectedOwnership,
            completion: .sourceDriven(selection.source.kind)
        ) { [backend] access in
            try await backend.setSource(selection, access)
        }
    }

    func swapSource(
        deviceID: DeviceID,
        selection: CameraSourceSelection,
        owner: SessionOwnerRequest,
        expectedOwnership: LeaseOwnership? = nil
    ) async throws -> CameraMutationResult {
        try await setSource(
            deviceID: deviceID,
            selection: selection,
            owner: owner,
            expectedOwnership: expectedOwnership
        )
    }

    func runtimeHealth(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        expectedOwnership: LeaseOwnership? = nil
    ) async throws -> CameraRuntimeHealthResult {
        try await waitForPassiveRead(deviceID: deviceID)
        let result = try await readHealth(
            deviceID: deviceID,
            owner: owner,
            expectedOwnership: expectedOwnership,
            passive: false
        )
        publish(DaemonCameraState(health: result), for: deviceID)
        return result
    }

    /// The Camera state of `deviceID` for an observer that just subscribed, read now: a state
    /// published earlier may be stale (a producer that died between operations), so it is never
    /// trusted on its own. The read never conflicts with the person: it waits for a running
    /// operation (which publishes when it ends), and an operation that arrives during it waits.
    func observedState(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DaemonCameraState {
        try Task.checkCancellation()
        while case .transition? = entries[deviceID] {
            _ = await waitForDeviceTransition(deviceID: deviceID)
            try Task.checkCancellation()
        }
        let result = try await readHealth(
            deviceID: deviceID,
            owner: owner,
            expectedOwnership: nil,
            passive: true,
            adoptsRestoredSource: true
        )
        let state = DaemonCameraState(health: result)
        publish(state, for: deviceID)
        return state
    }

    private func readHealth(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        expectedOwnership: LeaseOwnership?,
        passive: Bool,
        adoptsRestoredSource: Bool = false
    ) async throws -> CameraRuntimeHealthResult {
        try await observe(
            deviceID: deviceID,
            owner: owner,
            expectedOwnership: expectedOwnership,
            passive: passive,
            adoptLeaseWhen: { adoptsRestoredSource && Self.requiresRetainedLease($0.runtime, requestedKind: nil) },
            validate: { result, access in
                try Self.validate(result: result, using: access)
            }
        ) { [backend] access in
            try await backend.health(access)
        }
    }

    func confirmActive(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        expectedOwnership: LeaseOwnership? = nil
    ) async throws -> CameraActivationConfirmationResult {
        try await waitForPassiveRead(deviceID: deviceID)
        let confirmation: CameraActivationConfirmationResult = try await observe(
            deviceID: deviceID,
            owner: owner,
            expectedOwnership: expectedOwnership,
            detachRetainedLeaseWhen: { result in
                result.confirmed
                    && result.runtime.state == .active
                    && result.runtime.activeSource?.kind == .image
            },
            validate: { result, access in
                try Self.validate(result: result, using: access)
            }
        ) { [backend] access in
            try await backend.confirmActive(access)
        }
        publish(DaemonCameraState(confirmation: confirmation), for: deviceID)
        return confirmation
    }

    func restartRuntime(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        expectedOwnership: LeaseOwnership? = nil
    ) async throws -> CameraMutationResult {
        try await mutate(
            deviceID: deviceID,
            owner: owner,
            expectedOwnership: expectedOwnership,
            completion: .sourceDriven(nil),
            operation: backend.restartRuntime
        )
    }

    /// Stops the producer and releases its Session while preserving provider intent/configuration.
    func releaseRuntime(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        expectedOwnership: LeaseOwnership? = nil
    ) async throws -> CameraMutationResult {
        try await mutate(
            deviceID: deviceID,
            owner: owner,
            expectedOwnership: expectedOwnership,
            completion: .detachWhenConfigured,
            operation: backend.releaseRuntime
        )
    }

    /// Removes Camera intent/configuration and closes its Session lease.
    func clear(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        expectedOwnership: LeaseOwnership? = nil
    ) async throws -> CameraMutationResult {
        try await waitForPassiveRead(deviceID: deviceID)
        if case let .transition(transition)? = entries[deviceID] {
            try validate(expectedOwnership, against: transition.previous?.ownership, deviceID: deviceID)
            terminationRequests.insert(deviceID)
            if let outcome = await waitForDeviceTransition(deviceID: deviceID) {
                return try outcome.get()
            }
        }

        return try await mutate(
            deviceID: deviceID,
            owner: owner,
            expectedOwnership: expectedOwnership,
            completion: .remove,
            operation: backend.clear
        )
    }

    /// Cancels a pending mutation or clears a live intent, without creating work when already off.
    func cancel(
        deviceID: DeviceID,
        expectedOwnership: LeaseOwnership? = nil
    ) async throws {
        try await waitForPassiveRead(deviceID: deviceID)
        if case let .transition(transition)? = entries[deviceID] {
            try validate(expectedOwnership, against: transition.previous?.ownership, deviceID: deviceID)
            terminationRequests.insert(deviceID)
            if case let .failure(error)? = await waitForDeviceTransition(deviceID: deviceID) {
                throw error
            }
            return
        }
        guard case let .stable(stable)? = entries[deviceID] else { return }
        _ = try await clear(
            deviceID: deviceID,
            owner: stable.owner,
            expectedOwnership: expectedOwnership
        )
    }

    /// Removes all retained or detached Camera state for one device before a lifecycle stop.
    func prepareForDeviceTransition(deviceID: DeviceID) async throws {
        if case .transition? = entries[deviceID] {
            deviceTransitionReleaseRequests.insert(deviceID)
            terminationRequests.insert(deviceID)
            if case let .failure(error)? = await waitForDeviceTransition(deviceID: deviceID) {
                throw error
            }
        }

        guard case let .stable(stable)? = entries[deviceID] else { return }
        guard case let .retained(intent) = stable else {
            // Detached static-image intent owns no producer or Session. Stopping the device is
            // its terminal and no privileged Session may be created after the Runtime fence.
            entries.removeValue(forKey: deviceID)
            reconcileProducerWatch(deviceID: deviceID)
            publish(
                DaemonCameraState(
                    deviceID: deviceID,
                    sessionID: stable.ownership.sessionID,
                    generation: stable.ownership.generation,
                    healthy: true,
                    runtime: CameraRuntimeSnapshot(state: .off)
                ),
                for: deviceID
            )
            return
        }
        let opened = intent.openedSession
        let outcome = await runDeviceTransitionRelease(
            access: opened.handle.access,
            deviceID: deviceID
        )
        switch outcome {
        case .success:
            await opened.handle.close()
            entries.removeValue(forKey: deviceID)
            reconcileProducerWatch(deviceID: deviceID)
        case let .failure(error):
            entries[deviceID] = .stable(.retained(RetainedIntent(
                openedSession: opened,
                owner: stable.owner,
                ownership: Self.ownership(for: opened)
            )))
            reconcileProducerWatch(deviceID: deviceID)
            throw error
        }
    }

    /// Stops admission and drains every retained or detached Camera intent exactly once.
    func shutdown() async {
        if shutdownComplete { return }
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        closing = true
        for (deviceID, entry) in entries {
            if case .transition = entry { terminationRequests.insert(deviceID) }
        }
        let task = Task { await self.performShutdown() }
        shutdownTask = task
        await task.value
        shutdownTask = nil
        shutdownComplete = true
    }

    private func performShutdown() async {
        await waitForAllTransitions()
        await waitForDeviceStopReleases()
        for deviceID in entries.keys.sorted() {
            guard case let .stable(stable)? = entries[deviceID] else { continue }
            await terminateDuringShutdown(deviceID: deviceID, stable: stable)
        }
        for watch in producerWatches.values { watch.task.cancel() }
        producerWatches.removeAll()
    }

    func ownership(deviceID: DeviceID) -> LeaseOwnership? {
        guard case let .stable(stable)? = entries[deviceID] else { return nil }
        return stable.ownership
    }

    func hasRetainedLease(deviceID: DeviceID) -> Bool {
        guard case let .stable(stable)? = entries[deviceID] else { return false }
        if case .retained = stable { return true }
        return false
    }

    func isTerminationPending(deviceID: DeviceID) -> Bool {
        terminationRequests.contains(deviceID)
    }

    /// Whether a producer health event waits for the operation holding its lease to end (tests).
    func isProducerHealthDirty(deviceID: DeviceID) -> Bool {
        producerHealthDirty[deviceID] != nil
    }

    private func mutate(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        expectedOwnership: LeaseOwnership?,
        completion: MutationCompletion,
        operation: @Sendable (DeviceSessionAccess) async throws -> CameraMutationResult
    ) async throws -> CameraMutationResult {
        try await waitForPassiveRead(deviceID: deviceID)
        let transition = try beginTransition(
            deviceID: deviceID,
            expectedOwnership: expectedOwnership
        )
        let opened: DaemonRuntimeService.OpenedSession
        let reusedRetainedLease: Bool
        do {
            if case let .retained(intent)? = transition.previous {
                opened = intent.openedSession
                reusedRetainedLease = true
            } else {
                opened = try await runtimeService.openSession(deviceID: deviceID, owner: owner)
                reusedRetainedLease = false
            }
        } catch {
            finishTransition(deviceID: deviceID, transitionID: transition.id, restoring: transition.previous)
            throw error
        }

        if shouldTerminate(deviceID: deviceID, transitionID: transition.id) {
            let outcome = await runTermination(access: opened.handle.access, deviceID: deviceID)
            await opened.handle.close()
            finishTransition(
                deviceID: deviceID,
                transitionID: transition.id,
                restoring: nil,
                terminalOutcome: outcome
            )
            throw cancelled(deviceID: deviceID)
        }

        let result: CameraMutationResult
        do {
            result = try await operation(opened.handle.access)
            try Self.validate(result: result, using: opened.handle.access)
            try Self.validate(result: result, completion: completion)
        } catch {
            if shouldTerminate(deviceID: deviceID, transitionID: transition.id) {
                let outcome = await runTermination(access: opened.handle.access, deviceID: deviceID)
                await opened.handle.close()
                finishTransition(
                    deviceID: deviceID,
                    transitionID: transition.id,
                    restoring: nil,
                    terminalOutcome: outcome
                )
                throw cancelled(deviceID: deviceID)
            }
            if !reusedRetainedLease { await opened.handle.close() }
            finishTransition(
                deviceID: deviceID,
                transitionID: transition.id,
                restoring: transition.previous
            )
            throw error
        }

        if shouldTerminate(deviceID: deviceID, transitionID: transition.id) {
            if case .remove = completion {
                await opened.handle.close()
                finishTransition(
                    deviceID: deviceID,
                    transitionID: transition.id,
                    restoring: nil,
                    terminalOutcome: .success(result)
                )
                publish(DaemonCameraState(mutation: result), for: deviceID)
                return result
            }
            let outcome = await runTermination(access: opened.handle.access, deviceID: deviceID)
            await opened.handle.close()
            finishTransition(
                deviceID: deviceID,
                transitionID: transition.id,
                restoring: nil,
                terminalOutcome: outcome
            )
            throw cancelled(deviceID: deviceID)
        }

        let ownership = Self.ownership(for: opened)
        switch completion {
        case let .sourceDriven(requestedKind)
            where Self.requiresRetainedLease(
                result.report.current,
                requestedKind: requestedKind
            ):
            finishTransition(
                deviceID: deviceID,
                transitionID: transition.id,
                restoring: .retained(RetainedIntent(
                    openedSession: opened,
                    owner: owner,
                    ownership: ownership
                ))
            )

        case .sourceDriven(_) where result.report.current.state != .off,
             .detachWhenConfigured where result.report.current.state != .off:
            await opened.handle.close()
            if shouldTerminate(deviceID: deviceID, transitionID: transition.id) {
                let outcome = await cleanDetachedIntent(
                    deviceID: deviceID,
                    owner: owner,
                    ownership: ownership
                )
                finishTransition(
                    deviceID: deviceID,
                    transitionID: transition.id,
                    restoring: nil,
                    terminalOutcome: outcome
                )
                throw cancelled(deviceID: deviceID)
            }
            finishTransition(
                deviceID: deviceID,
                transitionID: transition.id,
                restoring: .detached(DetachedIntent(owner: owner, ownership: ownership))
            )

        case .sourceDriven(_), .detachWhenConfigured, .remove:
            await opened.handle.close()
            finishTransition(deviceID: deviceID, transitionID: transition.id, restoring: nil)
        }
        publish(DaemonCameraState(mutation: result), for: deviceID)
        return result
    }

    private func observe<Value: Sendable>(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        expectedOwnership: LeaseOwnership?,
        passive: Bool = false,
        detachRetainedLeaseWhen: @Sendable (Value) -> Bool = { _ in false },
        adoptLeaseWhen: @Sendable (Value) -> Bool = { _ in false },
        validate: @Sendable (Value, DeviceSessionAccess) throws -> Void,
        operation: @Sendable (DeviceSessionAccess) async throws -> Value
    ) async throws -> Value {
        let transition = try beginTransition(
            deviceID: deviceID,
            expectedOwnership: expectedOwnership,
            passive: passive
        )
        let opened: DaemonRuntimeService.OpenedSession
        let reusedRetainedLease: Bool
        do {
            if case let .retained(intent)? = transition.previous {
                opened = intent.openedSession
                reusedRetainedLease = true
            } else {
                opened = try await runtimeService.openSession(deviceID: deviceID, owner: owner)
                reusedRetainedLease = false
            }
        } catch {
            finishTransition(deviceID: deviceID, transitionID: transition.id, restoring: transition.previous)
            throw error
        }

        let value: Value
        do {
            value = try await operation(opened.handle.access)
            try validate(value, opened.handle.access)
        } catch {
            if shouldTerminate(deviceID: deviceID, transitionID: transition.id) {
                let outcome = await runTermination(access: opened.handle.access, deviceID: deviceID)
                await opened.handle.close()
                finishTransition(
                    deviceID: deviceID,
                    transitionID: transition.id,
                    restoring: nil,
                    terminalOutcome: outcome
                )
                throw cancelled(deviceID: deviceID)
            }
            if !reusedRetainedLease { await opened.handle.close() }
            finishTransition(
                deviceID: deviceID,
                transitionID: transition.id,
                restoring: transition.previous
            )
            throw error
        }

        if shouldTerminate(deviceID: deviceID, transitionID: transition.id) {
            let outcome = await runTermination(access: opened.handle.access, deviceID: deviceID)
            await opened.handle.close()
            finishTransition(
                deviceID: deviceID,
                transitionID: transition.id,
                restoring: nil,
                terminalOutcome: outcome
            )
            throw cancelled(deviceID: deviceID)
        }
        if !reusedRetainedLease, case .none = transition.previous, adoptLeaseWhen(value) {
            // A read found a source this controller holds no lease for (the provider restored it
            // after a daemon restart): the Session that just read it becomes the lease, so the
            // producer is held, watched and released like one the person started here.
            finishTransition(
                deviceID: deviceID,
                transitionID: transition.id,
                restoring: .retained(RetainedIntent(
                    openedSession: opened,
                    owner: owner,
                    ownership: Self.ownership(for: opened)
                ))
            )
            return value
        }
        if reusedRetainedLease,
           detachRetainedLeaseWhen(value),
           case let .retained(intent)? = transition.previous
        {
            await opened.handle.close()
            finishTransition(
                deviceID: deviceID,
                transitionID: transition.id,
                restoring: .detached(DetachedIntent(
                    owner: intent.owner,
                    ownership: intent.ownership
                ))
            )
        } else {
            if !reusedRetainedLease { await opened.handle.close() }
            finishTransition(
                deviceID: deviceID,
                transitionID: transition.id,
                restoring: transition.previous
            )
        }
        return value
    }

    private func beginTransition(
        deviceID: DeviceID,
        expectedOwnership: LeaseOwnership?,
        passive: Bool = false
    ) throws -> Transition {
        guard !closing else { throw unavailable() }
        let previous: StableEntry?
        switch entries[deviceID] {
        case let .stable(stable):
            try validate(expectedOwnership, against: stable.ownership, deviceID: deviceID)
            previous = stable
        case .transition:
            throw TrailError(
                code: .claimConflict,
                message: "Another Camera lifecycle mutation already owns this device.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        case nil:
            try validate(expectedOwnership, against: nil, deviceID: deviceID)
            previous = nil
        }
        nextTransitionID &+= 1
        if nextTransitionID == 0 { nextTransitionID = 1 }
        let transition = Transition(id: nextTransitionID, previous: previous, passive: passive)
        entries[deviceID] = .transition(transition)
        return transition
    }

    private func finishTransition(
        deviceID: DeviceID,
        transitionID: UInt64,
        restoring stable: StableEntry?,
        terminalOutcome: CleanupOutcome? = nil
    ) {
        guard case let .transition(current)? = entries[deviceID], current.id == transitionID else {
            return
        }
        if let stable {
            entries[deviceID] = .stable(stable)
        } else {
            entries.removeValue(forKey: deviceID)
        }
        reconcileProducerWatch(deviceID: deviceID)
        if let dirty = producerHealthDirty.removeValue(forKey: deviceID),
           case let .stable(.retained(intent))? = entries[deviceID],
           intent.ownership == dirty
        {
            scheduleProducerHealthReread(deviceID: deviceID, ownership: dirty)
        }
        terminationRequests.remove(deviceID)
        deviceTransitionReleaseRequests.remove(deviceID)
        let deviceWaiters = deviceTransitionWaiters.removeValue(forKey: deviceID) ?? []
        for waiter in deviceWaiters { waiter.resume(returning: terminalOutcome) }
        resumeAllTransitionWaitersIfReady()
    }

    private func shouldTerminate(deviceID: DeviceID, transitionID: UInt64) -> Bool {
        guard case let .transition(current)? = entries[deviceID], current.id == transitionID else {
            return true
        }
        return closing || terminationRequests.contains(deviceID)
    }

    private func terminateDuringShutdown(deviceID: DeviceID, stable: StableEntry) async {
        let opened: DaemonRuntimeService.OpenedSession
        do {
            if case let .retained(intent) = stable {
                opened = intent.openedSession
            } else {
                opened = try await runtimeService.openSession(deviceID: deviceID, owner: stable.owner)
            }
        } catch {
            logCleanupFailure(error, deviceID: deviceID, context: "open cleanup Session")
            entries.removeValue(forKey: deviceID)
            reconcileProducerWatch(deviceID: deviceID)
            publishCleanupUnknown(
                deviceID: deviceID,
                sessionID: stable.ownership.sessionID,
                generation: stable.ownership.generation,
                error: Self.publicError(error, operation: "open Camera cleanup Session"),
                context: "shutdown"
            )
            return
        }
        let outcome = await runCleanup(access: opened.handle.access, deviceID: deviceID)
        if case let .failure(error) = outcome {
            logCleanupFailure(error, deviceID: deviceID, context: "shutdown")
        }
        await opened.handle.close()
        entries.removeValue(forKey: deviceID)
        reconcileProducerWatch(deviceID: deviceID)
    }

    private func runCleanup(
        access: DeviceSessionAccess,
        deviceID: DeviceID
    ) async -> CleanupOutcome {
        // The request that triggered cleanup may already be cancelled. This short-lived task is
        // deliberately unstructured as a cancellation barrier and is always awaited here.
        let clear = backend.cleanup
        let task = Task { try await clear(access) }
        do {
            let result = try await task.value
            try Self.validate(result: result, using: access)
            try Self.validate(result: result, completion: .remove)
            publish(DaemonCameraState(mutation: result), for: deviceID)
            return .success(result)
        } catch {
            let publicError = Self.publicError(error, operation: "clear Camera state")
            logCleanupFailure(publicError, deviceID: deviceID, context: "cleanup")
            // Every caller drops the device's entry after a cleanup: the source it leaves is
            // unknown, so the topic must not keep showing the one before.
            publishCleanupUnknown(
                deviceID: deviceID,
                sessionID: access.sessionID,
                generation: access.generation,
                error: publicError,
                context: "cleanup"
            )
            return .failure(publicError)
        }
    }

    private func runTermination(
        access: DeviceSessionAccess,
        deviceID: DeviceID
    ) async -> CleanupOutcome {
        if deviceTransitionReleaseRequests.contains(deviceID), !closing {
            // A termination drops the entry whatever the release did: a failed release leaves an
            // unknown source (a `prepareForDeviceTransition` that keeps its entry publishes nothing).
            let outcome = await runDeviceTransitionRelease(access: access, deviceID: deviceID)
            if case let .failure(error) = outcome {
                publishCleanupUnknown(
                    deviceID: deviceID,
                    sessionID: access.sessionID,
                    generation: access.generation,
                    error: error,
                    context: "device transition release"
                )
            }
            return outcome
        }
        return await runCleanup(access: access, deviceID: deviceID)
    }

    private func runDeviceTransitionRelease(
        access: DeviceSessionAccess,
        deviceID: DeviceID
    ) async -> CleanupOutcome {
        // A device restart is the application boundary for Android's cold-boot Camera
        // configuration. Release the live producer while preserving the durable source intent
        // that the next launcher consumes; clearing here would erase the requested source.
        let releaseRuntime = backend.releaseRuntime
        let task = Task { try await releaseRuntime(access) }
        do {
            let result = try await task.value
            try Self.validate(result: result, using: access)
            try Self.validate(result: result, completion: .detachWhenConfigured)
            publish(DaemonCameraState(mutation: result), for: deviceID)
            return .success(result)
        } catch {
            let publicError = Self.publicError(error, operation: "release Camera runtime")
            logCleanupFailure(
                publicError,
                deviceID: deviceID,
                context: "device transition release"
            )
            return .failure(publicError)
        }
    }

    private func cleanDetachedIntent(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        ownership: LeaseOwnership
    ) async -> CleanupOutcome {
        do {
            let opened = try await runtimeService.openSession(deviceID: deviceID, owner: owner)
            let outcome = await runCleanup(access: opened.handle.access, deviceID: deviceID)
            await opened.handle.close()
            return outcome
        } catch {
            let publicError = Self.publicError(error, operation: "open Camera cleanup Session")
            logCleanupFailure(publicError, deviceID: deviceID, context: "late cancellation")
            publishCleanupUnknown(
                deviceID: deviceID,
                sessionID: ownership.sessionID,
                generation: ownership.generation,
                error: publicError,
                context: "late cancellation"
            )
            return .failure(publicError)
        }
    }

    private func validate(
        _ expected: LeaseOwnership?,
        against current: LeaseOwnership?,
        deviceID: DeviceID
    ) throws {
        guard let expected else { return }
        guard expected == current else { throw Self.stale(deviceID: deviceID) }
    }

    private static func validate(
        result: CameraMutationResult,
        using access: DeviceSessionAccess
    ) throws {
        guard result.deviceID == access.deviceID,
              result.sessionID == access.sessionID,
              result.generation == access.generation
        else {
            throw Self.stale(deviceID: access.deviceID)
        }
    }

    private static func validate(
        result: CameraMutationResult,
        completion: MutationCompletion
    ) throws {
        switch completion {
        case .remove:
            // A boot-time source (Android webcam/video) cannot leave the running device: the
            // clear stages the neutral boot and reports the source live until the restart.
            let waitsForRestart = result.report.current.diagnostic?.code
                .hasSuffix("_clear_requires_cold_boot") == true
            guard result.report.current.state == .off || waitsForRestart else {
                throw TrailError(
                    code: .internal,
                    message: "Camera clear returned without removing Camera intent."
                )
            }
        case .detachWhenConfigured:
            guard result.report.current.state != .active else {
                throw TrailError(
                    code: .internal,
                    message: "Camera release returned with a producer still active."
                )
            }
        case .sourceDriven(_):
            break
        }
    }

    private static func validate(
        result: CameraRuntimeHealthResult,
        using access: DeviceSessionAccess
    ) throws {
        guard result.deviceID == access.deviceID,
              result.sessionID == access.sessionID,
              result.generation == access.generation
        else {
            throw TrailError(
                code: .sessionStale,
                message: "The Camera health result belongs to a stale Session generation."
            )
        }
    }

    private static func validate(
        result: CameraActivationConfirmationResult,
        using access: DeviceSessionAccess
    ) throws {
        guard result.deviceID == access.deviceID,
              result.sessionID == access.sessionID,
              result.generation == access.generation
        else {
            throw TrailError(
                code: .sessionStale,
                message: "The Camera confirmation belongs to a stale Session generation."
            )
        }
    }

    /// Records `state` as the device's Camera state on the `camera` topic.
    private func publish(_ state: DaemonCameraState, for deviceID: DeviceID) {
        if state.runtime.state == .active {
            liveDevices.insert(deviceID)
        } else {
            liveDevices.remove(deviceID)
        }
        states.publish(state, for: deviceID)
    }

    /// A cleanup that failed and dropped the device's entry: the source the device keeps is not
    /// known, so the topic says so (failed, unhealthy) instead of keeping the state before it.
    private func publishCleanupUnknown(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        error: TrailError,
        context: String
    ) {
        let previous = states.latest(for: deviceID)?.runtime
        publish(
            DaemonCameraState(
                deviceID: deviceID,
                sessionID: sessionID,
                generation: generation,
                healthy: false,
                runtime: CameraRuntimeSnapshot(
                    state: .failed,
                    activeSource: previous?.activeSource,
                    pendingSource: previous?.pendingSource,
                    applicationID: previous?.applicationID,
                    diagnostic: SafeDiagnostic(
                        code: Self.cleanupUnknownCode,
                        message: "Camera cleanup failed; the source the device keeps is unknown.",
                        fields: [
                            .init(key: "context", value: context),
                            .init(key: "errorCode", value: error.code.rawValue),
                        ]
                    )
                )
            ),
            for: deviceID
        )
    }

    static let cleanupUnknownCode = "camera_cleanup_failed"
    static let deviceStoppedCode = "camera_device_stopped"
    static let deviceRestartedCode = "camera_device_restarted"

    /// The device catalog changed (the daemon's device follow): a device that stopped or booted
    /// again outside a Camera operation took its live producer with it, and no operation will
    /// say so. Its state becomes failed and unhealthy; the next operation or health read
    /// publishes the truth again. A device that stopped also ended the Session its lease holds:
    /// the entry is dropped and the lease released (`releaseLeaseOfEndedSession`); a reboot ends the
    /// Session of a retained lease the same way. A device in
    /// a Camera operation is left to that operation, and one the catalog does not list (a
    /// discovery that failed) is left as it is.
    func devicesObserved(_ snapshot: DeviceDiscoverySnapshot) {
        var boots: [DeviceID: String] = [:]
        var power: [DeviceID: DeviceObservedState] = [:]
        for device in snapshot.devices {
            power[device.deviceID] = device.observedState
            if device.observedState == .started, let boot = device.bootIdentity {
                boots[device.deviceID] = boot
            }
        }
        let previousBoots = observedBoots
        observedBoots = boots
        var stableDevices: Set<DeviceID> = []
        for (deviceID, entry) in entries {
            if case .stable = entry { stableDevices.insert(deviceID) }
        }
        for deviceID in liveDevices.union(stableDevices).sorted() {
            if case .transition? = entries[deviceID] { continue }
            let code: String
            switch power[deviceID] {
            case .stopped?:
                code = Self.deviceStoppedCode
            case .started?:
                guard let before = previousBoots[deviceID],
                      let now = boots[deviceID],
                      before != now,
                      liveDevices.contains(deviceID) || hasRetainedLease(deviceID: deviceID)
                else { continue }
                code = Self.deviceRestartedCode
            case nil, .transitioning?, .unavailable?, .unknown?:
                continue
            }
            if let latest = states.latest(for: deviceID), latest.runtime.state != .off {
                logger.debug(
                    "Camera producer gone with its device",
                    ["device_id": .id(deviceID.rawValue), "reason": .private(code)]
                )
                publish(
                    DaemonCameraState(
                        deviceID: deviceID,
                        sessionID: latest.sessionID,
                        generation: latest.generation,
                        healthy: false,
                        runtime: CameraRuntimeSnapshot(
                            state: .failed,
                            activeSource: latest.runtime.activeSource,
                            pendingSource: latest.runtime.pendingSource,
                            applicationID: latest.runtime.applicationID,
                            diagnostic: SafeDiagnostic(
                                code: code,
                                message: "The device stopped or restarted; the Camera source no longer runs."
                            )
                        )
                    ),
                    for: deviceID
                )
            }
            if code == Self.deviceStoppedCode {
                releaseLeaseOfEndedSession(deviceID: deviceID, reason: code)
            } else if hasRetainedLease(deviceID: deviceID) {
                // A reboot ended the Session the retained lease holds, as a stop does: the lease
                // goes. A detached static image owns no Session and keeps its intent.
                releaseLeaseOfEndedSession(deviceID: deviceID, reason: code)
            }
        }
    }

    /// A device that stopped or rebooted by itself ended the Session behind its Camera entry: the
    /// entry goes (a stop is the Camera terminal, as in `prepareForDeviceTransition`) and a
    /// retained lease is released. The provider is asked, best effort, to stop its host-side
    /// producer through that lease first, off this actor, since its Session may already be gone.
    /// Until that release ends, the device holds a passive transition: an operation that arrives
    /// meanwhile waits for it instead of starting a producer the late release would stop.
    private func releaseLeaseOfEndedSession(deviceID: DeviceID, reason: String) {
        guard case let .stable(stable)? = entries[deviceID] else { return }
        guard case let .retained(intent) = stable else {
            entries.removeValue(forKey: deviceID)
            reconcileProducerWatch(deviceID: deviceID)
            return
        }
        nextTransitionID &+= 1
        if nextTransitionID == 0 { nextTransitionID = 1 }
        let transitionID = nextTransitionID
        entries[deviceID] = .transition(Transition(id: transitionID, previous: nil, passive: true))
        // The lease's producer events end with it; a transition alone keeps the watch.
        producerWatches.removeValue(forKey: deviceID)?.task.cancel()
        producerHealthDirty.removeValue(forKey: deviceID)
        nextDeviceStopReleaseID &+= 1
        let releaseID = nextDeviceStopReleaseID
        let opened = intent.openedSession
        let releaseRuntime = backend.releaseRuntime
        let logger = logger
        deviceStopReleases[releaseID] = Task { [weak self] in
            do {
                _ = try await releaseRuntime(opened.handle.access)
            } catch {
                logger.debug(
                    "Camera producer release after the device stopped or rebooted failed",
                    [
                        "device_id": .id(deviceID.rawValue),
                        "reason": .private(reason),
                        "error.type": .type(of: error),
                    ]
                )
            }
            await opened.handle.close()
            await self?.deviceStopReleaseFinished(
                releaseID,
                deviceID: deviceID,
                transitionID: transitionID
            )
        }
    }

    private func deviceStopReleaseFinished(
        _ releaseID: UInt64,
        deviceID: DeviceID,
        transitionID: UInt64
    ) {
        deviceStopReleases.removeValue(forKey: releaseID)
        finishTransition(deviceID: deviceID, transitionID: transitionID, restoring: nil)
    }

    /// Waits for the lease releases of devices that stopped by themselves (shutdown, tests).
    func waitForDeviceStopReleases() async {
        while let release = deviceStopReleases.first {
            await release.value.value
            deviceStopReleases.removeValue(forKey: release.key)
        }
    }

    /// Keeps one producer health watch per retained lease: started when a lease is retained,
    /// kept while the same lease stays (across the operations that reuse it), cancelled when the
    /// entry detaches or goes. A transition keeps the watch; the operation publishes on its own.
    private func reconcileProducerWatch(deviceID: DeviceID) {
        switch entries[deviceID] {
        case .transition?:
            return
        case let .stable(.retained(intent))?:
            if producerWatches[deviceID]?.ownership == intent.ownership { return }
            producerWatches.removeValue(forKey: deviceID)?.task.cancel()
            startProducerWatch(deviceID: deviceID, intent: intent)
        case .stable(.detached)?, nil:
            producerWatches.removeValue(forKey: deviceID)?.task.cancel()
        }
    }

    private func startProducerWatch(deviceID: DeviceID, intent: RetainedIntent) {
        let access = intent.openedSession.handle.access
        let ownership = intent.ownership
        let healthChanges = backend.healthChanges
        let logger = logger
        let task = Task { [weak self] in
            let changes: AsyncStream<CameraRuntimeHealthResult>
            do {
                changes = try await healthChanges(access)
            } catch {
                // A provider without producer events (Android: the source lives in the emulator)
                // leaves the topic to its operations and to each observer's first read.
                logger.debug(
                    "Camera producer health events unavailable",
                    [
                        "device_id": .id(deviceID.rawValue),
                        "error.type": .type(of: error),
                    ]
                )
                return
            }
            for await result in changes {
                guard let self else { return }
                await self.producerHealthChanged(result, deviceID: deviceID, ownership: ownership)
            }
        }
        producerWatches[deviceID] = ProducerWatch(ownership: ownership, task: task)
    }

    /// A producer changed on its own (failed, recovered): the topic carries the provider's
    /// verdict as a health read would, without taking the lifecycle slot. A change for a lease that
    /// moved on is dropped. One that arrives while an operation holds the same lease is deferred:
    /// the operation may publish a verdict read before the change, so the lease is read again when
    /// it ends (`producerHealthDirty`).
    private func producerHealthChanged(
        _ result: CameraRuntimeHealthResult,
        deviceID: DeviceID,
        ownership: LeaseOwnership
    ) {
        let matchesLease = result.deviceID == deviceID
            && result.sessionID == ownership.sessionID
            && result.generation == ownership.generation
        switch entries[deviceID] {
        case let .stable(.retained(intent))? where matchesLease && intent.ownership == ownership:
            logger.debug(
                "Camera producer health changed",
                [
                    "device_id": .id(deviceID.rawValue),
                    "healthy": .public(result.healthy),
                    "state": .public(result.runtime.state),
                ]
            )
            publish(DaemonCameraState(health: result), for: deviceID)
        case let .transition(transition)?
            where matchesLease && transition.previous?.retainedOwnership == ownership:
            logger.debug(
                "Camera producer health change deferred",
                [
                    "device_id": .id(deviceID.rawValue),
                    "reason": .public("operation in progress"),
                    "healthy": .public(result.healthy),
                ]
            )
            producerHealthDirty[deviceID] = ownership
        default:
            logger.debug(
                "Camera producer health change dropped",
                [
                    "device_id": .id(deviceID.rawValue),
                    "reason": .public("stale lease"),
                ]
            )
        }
    }

    /// Reads the health of a lease whose producer changed during an operation, after it ended. The
    /// read is an observer's (passive): it never conflicts with the person, and an operation that
    /// takes the device first leaves the change for its own end.
    private func scheduleProducerHealthReread(deviceID: DeviceID, ownership: LeaseOwnership) {
        Task { [weak self] in
            await self?.rereadProducerHealth(deviceID: deviceID, ownership: ownership)
        }
    }

    private func rereadProducerHealth(deviceID: DeviceID, ownership: LeaseOwnership) async {
        switch entries[deviceID] {
        case let .stable(.retained(intent))? where intent.ownership == ownership:
            do {
                let result = try await readHealth(
                    deviceID: deviceID,
                    owner: intent.owner,
                    expectedOwnership: ownership,
                    passive: true
                )
                publish(DaemonCameraState(health: result), for: deviceID)
            } catch {
                logger.debug(
                    "Camera producer health reread failed",
                    [
                        "device_id": .id(deviceID.rawValue),
                        "error.type": .type(of: error),
                    ]
                )
            }
        case let .transition(transition)? where transition.previous?.retainedOwnership == ownership:
            // Another operation took the lease first: its end reads again.
            producerHealthDirty[deviceID] = ownership
        default:
            logger.debug(
                "Camera producer health reread skipped",
                ["device_id": .id(deviceID.rawValue), "reason": .public("lease moved on")]
            )
        }
    }

    /// Lets an observer's first read (a passive transition) finish before a lifecycle request
    /// takes the slot, so the observer never makes the person's own change a `claimConflict`.
    /// A request cancelled while it waited (Ctrl-C in the CLI) stops here instead of applying.
    private func waitForPassiveRead(deviceID: DeviceID) async throws {
        try Task.checkCancellation()
        while case let .transition(current)? = entries[deviceID], current.passive {
            _ = await waitForDeviceTransition(deviceID: deviceID)
            try Task.checkCancellation()
        }
    }

    private func waitForDeviceTransition(deviceID: DeviceID) async -> CleanupOutcome? {
        guard case .transition? = entries[deviceID] else { return nil }
        return await withCheckedContinuation { continuation in
            deviceTransitionWaiters[deviceID, default: []].append(continuation)
        }
    }

    private func waitForAllTransitions() async {
        guard entries.values.contains(where: {
            if case .transition = $0 { return true }
            return false
        }) else { return }
        await withCheckedContinuation { continuation in
            allTransitionWaiters.append(continuation)
        }
    }

    private func resumeAllTransitionWaitersIfReady() {
        guard !entries.values.contains(where: {
            if case .transition = $0 { return true }
            return false
        }) else { return }
        let waiters = allTransitionWaiters
        allTransitionWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume() }
    }

    private func logCleanupFailure(
        _ error: any Error,
        deviceID: DeviceID,
        context: String
    ) {
        logger.debug(
            "Camera cleanup failed",
            [
                "context": .private(context),
                "device": .public(deviceID),
                "error.type": .type(of: error),
            ]
        )
    }

    private static func stale(deviceID: DeviceID) -> TrailError {
        TrailError(
            code: .sessionStale,
            message: "The Camera lifecycle request targets a stale Session generation.",
            details: [.init(key: "deviceId", value: deviceID.rawValue)]
        )
    }

    private func cancelled(deviceID: DeviceID) -> TrailError {
        TrailError(
            code: .cancelled,
            message: "The Camera lifecycle mutation was cancelled.",
            details: [.init(key: "deviceId", value: deviceID.rawValue)]
        )
    }

    private func unavailable() -> TrailError {
        TrailError(
            code: .daemonUnavailable,
            message: "The daemon is stopping Camera lifecycle admission.",
            retryable: true
        )
    }

    private static func ownership(
        for opened: DaemonRuntimeService.OpenedSession
    ) -> LeaseOwnership {
        LeaseOwnership(
            deviceID: opened.snapshot.deviceID,
            daemonBootID: opened.snapshot.daemonBootID,
            sessionID: opened.snapshot.sessionID,
            generation: opened.snapshot.generation
        )
    }

    private static func requiresRetainedLease(
        _ runtime: CameraRuntimeSnapshot,
        requestedKind: CameraSourceKind?
    ) -> Bool {
        guard runtime.state != .off else { return false }
        if runtime.state == .pending || runtime.pendingSource != nil { return true }
        let kind = requestedKind ?? runtime.activeSource?.kind ?? runtime.pendingSource?.kind
        return kind != .image
    }

    private static func publicError(_ error: any Error, operation: String) -> TrailError {
        if let error = error as? TrailError { return error }
        if error is CancellationError {
            return TrailError(
                code: .cancelled,
                message: "The Camera operation was cancelled.",
                details: [.init(key: "operation", value: operation)]
            )
        }
        return TrailError(
            code: .internal,
            message: "The daemon could not \(operation).",
            causes: [.internal]
        )
    }
}
