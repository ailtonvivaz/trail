import DequeModule
import Foundation
import Synchronization

actor SessionSlot {
    /// How long a launch, activation or reset waits for its app to be in front and readable.
    static let foregroundConfirmationTimeoutNanoseconds: UInt64 = 5_000_000_000

    private enum VisualSampleDeadlineOutcome: Sendable {
        case sample(PlatformVisualSample)
        case timedOut
    }

    private enum Phase: Sendable {
        case vacant
        case creating
        case ready
        case retiring
        case quarantined
        case closed
    }

    private struct PlannedGeneration: Sendable {
        let attemptID: String
        let sessionID: String
        let ordinal: UInt64
        let createdAt: UInt64
        let correlationID: String
        let initiatingOwner: RuntimeLifecycleOwnerContext?
    }

    private struct CreationWaiter {
        let owner: SessionOwnerRequest
        let ownerID: String
        let requestedAt: UInt64
        let continuation: CheckedContinuation<LeaseGrant, Error>
    }

    private struct CreationContext {
        let planned: PlannedGeneration
        var acceptsWaiters: Bool
        var waiters: [String: CreationWaiter]
        var task: Task<Void, Never>?
    }

    private struct LeaseRecord: Sendable {
        let leaseID: String
        let owner: SessionOwnerSnapshot
    }

    private struct ClaimRecord: Sendable {
        let claimID: String
        let kind: SessionClaimKind
        let leaseID: String
        let ownerID: String
        let acquiredAt: UInt64
    }

    private struct LongOperationRecord: Sendable {
        let operationID: String
        let leaseID: String
        let cancel: @Sendable () -> Void
        /// The Session is retired under the operation; without it the operation is only cancelled.
        var retire: (@Sendable (TrailError, RuntimeLifecycleTerminalReason) -> Void)?
    }

    private struct ReadyContext: Sendable {
        let token: GenerationToken
        let connection: any DeviceSessionConnection
        let applicationContext: SessionApplicationContext?
        let createdAt: UInt64
        var leases: [String: LeaseRecord]
        var claims: [String: ClaimRecord]
        var longOperations: [String: LongOperationRecord]
        var idleSince: UInt64?
        var health: SessionHealth
        /// Effects the person confirmed in this Session; gone with the Session, never persisted.
        var confirmedEffects: Set<ConfirmableEffect> = []
    }

    private struct RetirementContext: Sendable {
        let token: GenerationToken
        let createdAt: UInt64
        let startedAt: UInt64
        let deadline: UInt64
        let correlationID: String
        let terminalReason: RuntimeLifecycleTerminalReason
        let triggerError: TrailError
        let triggeringOwner: RuntimeLifecycleOwnerContext?
        var task: Task<Void, Never>?
    }

    private struct QuarantineContext: Sendable {
        let planned: PlannedGeneration
        let token: GenerationToken?
        var failure: TrailError
        let correlationID: String
        var recoveryDeadline: UInt64?
        var recoveryCorrelationID: String?
        var recoveryStartedAt: UInt64?
        var recoveryTask: Task<Void, Never>?
    }

    private struct TransitionWaiter {
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct OwnerDrainWaiter {
        let continuation: CheckedContinuation<Void, Never>
    }

    private struct PendingMutation {
        let sequence: UInt64
        let lease: LeaseIdentity
        let label: String
        let enqueuedAt: UInt64
        let retireOnStructuralFailure: Bool
        /// `SessionCallConfirmation.isConfirmed` of the call that enqueued this mutation (P-b). The task that
        /// runs it is started by whoever unblocks the queue, so it must not inherit that call's value.
        let confirmed: Bool
        let operation: @Sendable (UInt64, UInt64) async throws -> SessionMutationValue
        let continuation: CheckedContinuation<SessionMutationCompletion, Error>
    }

    private struct RunningMutation {
        let item: PendingMutation
        let task: Task<Void, Never>
        let startedAt: UInt64
        var callerCancelled: Bool
    }

    private struct OrphanedMutation {
        var running: RunningMutation
        /// What the caller gets when the mutation fails short of committing.
        let error: Error
    }

    private struct DeferredInvalidation {
        let lease: LeaseIdentity
        let reason: TrailError
    }

    private enum CreationOutcome: Sendable {
        case success(
            token: GenerationToken,
            connection: any DeviceSessionConnection,
            device: DeviceDescriptor,
        )
        case failure(
            error: TrailError,
            absenceProven: Bool,
            cleanupFailures: [CleanupFailure],
        )
    }

    private enum SessionMutationValue: Sendable {
        case none
        case input(InputExecutionResult)
        case applicationSelection(ApplicationSelectionUpdate)
        case foldChange(before: DeviceFoldState, after: DeviceFoldState)
        case installedApplication(String?)
    }

    private enum ApplicationSelectionUpdate: Sendable {
        case select(String)
        /// A launch Trail performed: the caller's selection, and the people's too when an agent launched.
        case selectAfterLaunch(String)
        case clearIfMatching(String)
    }

    /// One platform dispatch and the fingers it put on the screen, for the video.
    private struct PerformedDispatch: Sendable {
        let startedAt: UInt64
        let touches: [PerformedTouch]
    }

    private struct InputExecutionResult: Sendable {
        let platform: PlatformActionResult
        var dispatches: [PerformedDispatch] = []
        let synchronization: SynchronizationResult?
        let runtimeGroundingNanoseconds: UInt64
        let postActionFailureCode: TrailErrorCode?
        var fillVerification: FillVerification? = nil
        var typedField: TypedFieldReading? = nil
    }

    private struct SessionMutationCompletion: Sendable {
        let receipt: SessionMutationReceipt
        let value: SessionMutationValue
        let selectedApplicationID: String?
        let enqueuedAt: UInt64
        let startedAt: UInt64
        let finishedAt: UInt64
    }

    private enum MutationOutcome: Sendable {
        case committed(SessionMutationValue)
        case failed(TrailError)
    }

    private let deviceID: DeviceID
    private let daemonBootID: String
    private let adapter: any SessionAdapter
    private let policy: RuntimePolicy
    private let clock: any RuntimeClock
    private let idGenerator: any RuntimeIDGenerator
    private let lifecycleSink: any RuntimeLifecycleEventSink
    private let leaseChangeSink: any SessionLeaseChangeSink
    /// Ticks when the use axis may have changed: the Session's phase, its finite operations or its
    /// client leases (`RuntimeCoordinator.usageChanges()`).
    private let usageChanged: @Sendable () -> Void
    private let ownershipRegistry: any DeviceOwnershipRegistry
    /// This daemon's hold on the device among the Trails on this Mac: taken before a generation is
    /// created and kept after its Session ends (an agent driving the device from the CLI does not lose
    /// it between commands). Given back when the slot closes (daemon shutdown, device stopped or
    /// restarted by Trail), when the device stops outside Trail (`releaseOwnershipOfStoppedDevice`),
    /// or when another Trail asks for it (`surrender`).
    private var ownership: (any DeviceOwnership)?
    /// Another Trail asked for the device: let it go as soon as no generation runs on it.
    private var surrendering = false
    /// Whether the ownership was earned: a Session reached ready on it, or this daemon booted the
    /// device. On a virtual device only earned ownership outlives the Session; an open that failed (a
    /// stopped device, a setup error) leaves nothing behind. A physical device follows `usageRequested`
    /// alone: while the user's request stands, an open that failed keeps the hold for the next try.
    /// Letting go between tries would raise a holder change per try, which wakes the keeper at once
    /// (a retry storm) and lets another Trail take the device in the gap.
    private var ownershipEarned = false
    /// Another Trail held the device, or it was disconnected, since the last generation: the next
    /// creation tells the adapter (`SessionAdapter.deviceReturned`).
    private var deviceLeftSinceLastGeneration = false
    /// Whether the user asked this daemon to keep using the device (`RuntimeCoordinator.useDevice`).
    /// A physical device's ownership is its use: with no request, a slot that goes vacant lets the
    /// device go even when the ownership was earned. A virtual device's ownership stays sticky.
    private var usageRequested = false

    private var phase: Phase = .vacant
    private var phaseEnteredAt: UInt64
    private var nextGeneration: UInt64 = 0
    private var nextMutationSequence: UInt64 = 0
    private var lastStartedMutationSequence: UInt64 = 0
    private var creation: CreationContext?
    private var ready: ReadyContext?
    private var retirement: RetirementContext?
    private var quarantine: QuarantineContext?
    private var transitionWaiters: [String: TransitionWaiter] = [:]
    /// Timelines of the videos recording this device: every input dispatched through the Session
    /// lands on them, whoever sent it.
    private var videoTimelines: [ScreenVideoTimeline] = []
    /// Pointer gestures in progress, by gesture id, until they end on a video's timeline.
    private var pointerTraces: [String: PointerTrace] = [:]

    private struct PointerTrace {
        let startedAt: UInt64
        let driver: ScreenVideoAction.Driver
        var points: [ScreenVideoAction.Point]
    }

    /// Keeps a long drag's trace bounded: once full, every other point goes (`thinned`), so the
    /// whole path stays at a coarser resolution instead of its end freezing in place.
    static let maximumPointerTracePoints = 512
    /// Gestures whose end never came (a client that went away mid-touch) cannot pile up: past
    /// this many open traces, the oldest is dropped.
    private static let maximumOpenPointerTraces = 8

    /// Every other point of a trace, keeping the first (where the finger went down) and the
    /// last; each keeps its time, so the path still plays at its pace.
    static func thinned(_ points: [ScreenVideoAction.Point]) -> [ScreenVideoAction.Point] {
        guard points.count > 2 else { return points }
        var kept = points.enumerated().filter { $0.offset.isMultiple(of: 2) }.map(\.element)
        if kept.last != points.last, let last = points.last { kept.append(last) }
        return kept
    }
    private var ownerDrainWaiters: [String: OwnerDrainWaiter] = [:]
    private var mutationQueue: Deque<PendingMutation> = []
    private var runningMutation: RunningMutation?
    /// Mutations whose generation retired while they ran, by sequence, until their task returns.
    private var orphanedMutations: [UInt64: OrphanedMutation] = [:]
    private var deferredInvalidation: DeferredInvalidation?
    /// A retirement to a better route of the device, waiting for the input mutations running or
    /// queued and the finite operations in flight to drain (never cuts an agent action or read).
    /// Cleared by any retirement or shutdown.
    private var deferredRouteRetirement: TrailError?
    /// Leases of the ready generation that carry one finite operation (`RuntimeCoordinator.withSession`):
    /// a snapshot, a tap, a wait. A route move waits for them; a long-held lease (mirror) never counts.
    private var finiteOperationLeases: Set<String> = []
    private var shutdownRequested = false
    private var shutdownError: TrailError?
    private var shutdownTerminalReason: RuntimeLifecycleTerminalReason = .daemonShutdown
    private var lastFailure: TrailError?
    private var cleanupFailures: [CleanupFailure] = []
    private var selections: [ApplicationSelectionKey: String] = [:]
    /// Fans out "the selected application changed" to the connections (`SessionConnectionContext.selectionChanges`).
    private nonisolated let selectionChanges = UsageChangeHub()
    private var staleReleaseCount: UInt64 = 0
    private var retiredLeases: [LeaseIdentity: LeaseRecord] = [:]
    /// Where this slot publishes its generations for passive companions.
    private let generationHub: SessionGenerationHub
    private var nextPassiveCallID: UInt64 = 0
    /// Calls in flight through a `PassiveSessionAccess`, cancelled when their generation retires.
    private var passiveCalls: [UInt64: PassiveCall] = [:]

    private struct PassiveCall {
        let token: GenerationToken
        let cancel: @Sendable () -> Void
    }

    init(
        deviceID: DeviceID,
        daemonBootID: String,
        adapter: any SessionAdapter,
        policy: RuntimePolicy,
        clock: any RuntimeClock,
        idGenerator: any RuntimeIDGenerator,
        lifecycleSink: any RuntimeLifecycleEventSink,
        leaseChangeSink: any SessionLeaseChangeSink = NoopSessionLeaseChangeSink(),
        ownershipRegistry: any DeviceOwnershipRegistry = UnsharedDeviceOwnershipRegistry(),
        restoreLedger: any DeviceRestoreLedger = InMemoryDeviceRestoreLedger(),
        generationHub: SessionGenerationHub = SessionGenerationHub(),
        usageChanged: @escaping @Sendable () -> Void = {},
    ) {
        self.usageChanged = usageChanged
        self.generationHub = generationHub
        self.ownershipRegistry = ownershipRegistry
        restore = DeviceRestoreCoordinator(
            deviceID: deviceID,
            ledger: restoreLedger,
            clock: clock,
            entryDeadlineNanoseconds: policy.retirementDeadlineNanoseconds
        )
        self.deviceID = deviceID
        self.daemonBootID = daemonBootID
        self.adapter = adapter
        self.policy = policy
        self.clock = clock
        self.idGenerator = idGenerator
        self.lifecycleSink = lifecycleSink
        self.leaseChangeSink = leaseChangeSink
        touchHub = ScreenTouchHub(deviceID: deviceID.rawValue)
        phaseEnteredAt = clock.now()
    }

    /// Every touch dispatched on the device, live to its open screen streams (`ScreenTouchEvent`).
    private let touchHub: ScreenTouchHub

    /// The restore ledger of this device, run at acquisition, end of the Session and
    /// daemon shutdown.
    private let restore: DeviceRestoreCoordinator

    /// What the last restore left in the ledger (`restore_pending`), for the device diagnostic.
    nonisolated var restorePendingDiagnostics: [SafeDiagnostic] {
        restore.pendingDiagnostics
    }

    /// `confirmation_required` unless confirmed now or earlier in this Session.
    func requireConfirmation(
        _ request: ConfirmationRequest,
        confirmed: Bool,
        lease: LeaseIdentity
    ) throws {
        try validate(lease: lease)
        if request.scope == .session, ready?.confirmedEffects.contains(request.effect) == true {
            return
        }
        guard confirmed else {
            throw TrailError.confirmationRequired(request)
        }
        if request.scope == .session {
            ready?.confirmedEffects.insert(request.effect)
        }
    }

    /// The view of this Session a connection of generation `token` gets (`SessionContextBindingConnection`).
    nonisolated func sessionConnectionContext(for token: GenerationToken) -> SessionConnectionContext {
        SessionConnectionContext(
            selectedApplicationID: { [weak self] in await self?.selectedApplicationID(for: token) },
            requireConfirmation: { [weak self] request in
                guard let self else { throw TrailError.confirmationRequired(request) }
                try await self.requireConfirmation(
                    request,
                    confirmed: SessionCallConfirmation.isConfirmed,
                    token: token
                )
            },
            selectionChanges: { [selectionChanges] in selectionChanges.stream() }
        )
    }

    func selectedApplicationID(for owner: SessionOwnerRequest) -> String? {
        selections[.init(kind: owner.clientKind, instanceID: owner.clientInstanceID)]
    }

    private func selectedApplicationID(for token: GenerationToken) -> String? {
        guard ready?.token == token else { return nil }
        return selections[.shared]
    }

    /// Confirmation for a connection (no lease): same memory as the lease variant, bound to the generation.
    private func requireConfirmation(
        _ request: ConfirmationRequest,
        confirmed: Bool,
        token: GenerationToken
    ) throws {
        guard phase == .ready, ready?.token == token else { throw staleSessionError() }
        if request.scope == .session, ready?.confirmedEffects.contains(request.effect) == true { return }
        guard confirmed else { throw TrailError.confirmationRequired(request) }
        if request.scope == .session { ready?.confirmedEffects.insert(request.effect) }
    }

    func confirmedEffects(lease: LeaseIdentity) -> Set<ConfirmableEffect> {
        guard (try? validate(lease: lease)) != nil else { return [] }
        return ready?.confirmedEffects ?? []
    }

    /// Writes the original BEFORE the change; the write error aborts the change.
    func recordRestore(
        _ key: DeviceRestoreKey,
        original: Data,
        lifetime: DeviceRestoreLifetime,
        lease: LeaseIdentity
    ) throws {
        try validate(lease: lease)
        guard ready?.connection is any DeviceRestoring else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This device's connection cannot undo changes; nothing was changed.",
                details: [.init(key: "capability", value: "restore")]
            )
        }
        do {
            try restore.record(
                key: key,
                original: original,
                lifetime: lifetime,
                sessionID: lease.token.sessionID
            )
        } catch {
            RuntimeLog.debug(
                category: "device-restore",
                "ledger_write_failed device=\(deviceID, privacy: .public) key=\(key.rawValue, privacy: .private) error=\(error: error)"
            )
            throw TrailError(
                code: .internal,
                message: "Trail could not save what the device has now, so it changed nothing.",
                details: [.init(key: "restoreKey", value: key.rawValue)]
            )
        }
    }

    func forgetRestore(_ key: DeviceRestoreKey, lease: LeaseIdentity) throws {
        try validate(lease: lease)
        do {
            try restore.forget(key)
        } catch {
            // The entry is undone again at the next moment, which is harmless.
            RuntimeLog.debug(
                category: "device-restore",
                "ledger_forget_failed device=\(deviceID, privacy: .public) key=\(key.rawValue, privacy: .private) error=\(error: error)"
            )
        }
    }

    /// Grants a lease on the ready generation, creating one when there is none.
    ///
    /// A ready generation whose lease fence finds its Runner gone (killed, uninstalled or replaced
    /// from outside since the last command) is retired, and the open goes on to create the next
    /// generation, which verifies and installs the Runner again. Nothing of the caller's operation
    /// ran yet, so this holds for reads and actions alike. Once per open: a fence that fails on the
    /// new generation too is the caller's error.
    func open(owner: SessionOwnerRequest) async throws -> LeaseGrant {
        var reopenedAfterRunnerLoss = false
        while true {
            try Task.checkCancellation()
            guard !shutdownRequested else {
                throw TrailError(
                    code: .daemonUnavailable,
                    message: "The Runtime is no longer admitting Sessions.",
                )
            }

            switch phase {
            case .vacant:
                if ownership == nil {
                    do {
                        ownership = try ownershipRegistry.acquire(deviceID)
                    } catch let error as TrailError where error.code == .deviceInUse {
                        deviceLeftSinceLastGeneration = true
                        throw error
                    }
                    ownershipEarned = false
                }
                return try await enqueueCreation(owner: owner)
            case .creating:
                if creation?.acceptsWaiters == true {
                    return try await enqueueCreation(owner: owner)
                }
                try await waitForTransition(correlationID: owner.correlationID)
            case .ready:
                do {
                    return try await acquireReady(owner: owner)
                } catch let retired as LeaseFenceRetiredGeneration {
                    guard !reopenedAfterRunnerLoss else { throw retired.failure }
                    reopenedAfterRunnerLoss = true
                    RuntimeLog.session.notice("Session reopens after its Runner was lost", [
                        "device": .public(deviceID),
                        "error.code": .public(retired.failure.code),
                    ])
                }
            case .retiring, .quarantined:
                try await waitForTransition(correlationID: owner.correlationID)
            case .closed:
                throw TrailError(
                    code: .daemonUnavailable,
                    message: "The Runtime is no longer admitting Sessions.",
                )
            }
        }
    }

    /// Whether this daemon holds the device.
    var holdsOwnership: Bool {
        ownership != nil
    }

    /// Keeps the device a boot by this daemon claimed (`RuntimeCoordinator.startDevice`). A slot that
    /// holds it already, or is closed, gives the claim back.
    func adoptOwnership(_ claim: any DeviceOwnership) {
        guard ownership == nil, phase != .closed else {
            claim.release()
            return
        }
        ownership = claim
        ownershipEarned = true
    }

    /// Records whether the user asked to keep using the device. Withdrawing the request on a
    /// vacant physical slot gives the ownership back at once; a Session still running hands it
    /// back when it goes vacant (`transition`).
    /// Marks the use request for the keeper's open, unless the keeper's task was cancelled. The
    /// check runs here, in the slot's isolation, in the same step as the write: a withdrawal
    /// cancels the task before it clears the flag, so a task that was already cancelled can never
    /// set it again after the clear. Throws `CancellationError` so the keeper does not open.
    func requestUsageForKeeper() throws {
        try Task.checkCancellation()
        usageRequested = true
    }

    /// Whether the user's request to keep using the device is on (the keeper's task may be opening).
    var isUsageRequested: Bool { usageRequested }

    func setUsageRequested(_ requested: Bool) {
        usageRequested = requested
        if !requested, phase == .vacant, ownership != nil, deviceID.namespace.environment == .physical {
            giveOwnershipBack()
        }
    }

    /// What the use axis reads from this slot: the Session's phase, how many finite operations
    /// run on it, and whether a client someone runs (CLI, MCP, Desktop) holds a lease that is not
    /// one finite operation.
    func usageFacts() -> SessionUsageFacts {
        let usagePhase: SessionUsageFacts.Phase = switch phase {
        case .vacant: .vacant
        case .creating: .opening
        case .ready: .ready
        case .retiring, .quarantined: .ending
        case .closed: .closed
        }
        let hasClientLease = phase == .ready && (ready?.leases.values.contains {
            $0.owner.clientKind.isPresence && !finiteOperationLeases.contains($0.leaseID)
        } ?? false)
        return SessionUsageFacts(
            phase: usagePhase,
            finiteOperations: finiteOperationLeases.count,
            hasClientLease: hasClientLease
        )
    }

    /// Whether this daemon holds the device with no generation on it.
    var holdsOwnershipWhileVacant: Bool {
        phase == .vacant && ownership != nil
    }

    /// Lets the device go for another Trail that asked for it, from any phase, without waiting: a
    /// vacant slot lets go now; a ready Session retires and a starting one is cancelled, letting go
    /// once vacant; a quarantined slot recovers and lets go when recovery ends, proven or not (the
    /// user asked for the device; the other Trail clears what is left when it opens its Session).
    /// Idempotent: the ownership watch calls it on every tick until the device is gone. Returns
    /// where the slot is, or `nil` once it no longer holds the device.
    @discardableResult
    func surrender(reason: TrailError) -> DeviceReleasePhase? {
        guard ownership != nil else {
            surrendering = false
            return nil
        }
        surrendering = true
        deviceLeftSinceLastGeneration = true
        switch phase {
        case .vacant, .closed:
            giveOwnershipBack()
            return nil
        case .ready, .creating:
            invalidate(reason: reason)
            return .retiring
        case .retiring:
            return .retiring
        case .quarantined:
            startQuarantineRecoveryIfNeeded(correlationID: idGenerator.makeID(prefix: "correlation"))
            return .recovering
        }
    }

    /// Lets the device go when it stopped outside Trail while no generation ran on it.
    func releaseOwnershipOfStoppedDevice() {
        guard phase == .vacant, ownership != nil else { return }
        giveOwnershipBack()
    }

    /// Whether the Trail that asked for the device still does: a request withdrawn or expired while
    /// the Session was ending leaves the device here, as kept ownership.
    private func surrenderStillWanted() -> Bool {
        guard surrendering else { return false }
        guard ownershipRegistry.foreignHolder(of: deviceID) != nil else {
            surrendering = false
            return false
        }
        return true
    }

    /// The registry logs each release (`FileDeviceOwnershipRegistry`); the Runtime has no logger.
    private func giveOwnershipBack() {
        guard let held = ownership else { return }
        ownership = nil
        surrendering = false
        deviceLeftSinceLastGeneration = true
        held.release()
    }

    func release(lease: LeaseIdentity) {
        guard phase == .ready,
              var context = ready,
              context.token == lease.token,
              let releasedLease = context.leases.removeValue(forKey: lease.leaseID)
        else {
            staleReleaseCount &+= 1
            let retired = retiredLeases.removeValue(forKey: lease)
            let timestamp = clock.now()
            recordLifecycle(
                transition: .leaseReleaseStale,
                token: lease.token,
                correlationID: retired?.owner.correlationID
                    ?? idGenerator.makeID(prefix: "correlation"),
                timestamp: timestamp,
                durationNanoseconds: retired.map {
                    Self.duration(from: $0.owner.acquiredMonotonicNanoseconds, to: timestamp)
                },
                owner: retired.map { Self.lifecycleOwner($0.owner) },
                leaseID: lease.leaseID,
                terminal: RuntimeLifecycleTerminal(
                    reason: .staleRelease,
                    errorCode: .sessionStale,
                ),
            )
            return
        }

        let ownedClaims = context.claims.values
            .filter { $0.leaseID == lease.leaseID }
            .sorted { $0.claimID < $1.claimID }
        for claim in ownedClaims {
            context.claims.removeValue(forKey: claim.claimID)
        }
        let ownedOperations = context.longOperations.values
            .filter { $0.leaseID == lease.leaseID }
            .sorted { $0.operationID < $1.operationID }
        for operation in ownedOperations {
            context.longOperations.removeValue(forKey: operation.operationID)
        }
        let releasedAt = clock.now()
        if context.leases.isEmpty {
            context.idleSince = releasedAt
        }
        ready = context
        for operation in ownedOperations {
            operation.cancel()
        }
        let owner = Self.lifecycleOwner(releasedLease.owner)
        for claim in ownedClaims {
            recordLifecycle(
                transition: .claimReleased,
                token: context.token,
                correlationID: releasedLease.owner.correlationID,
                timestamp: releasedAt,
                durationNanoseconds: Self.duration(from: claim.acquiredAt, to: releasedAt),
                owner: owner,
                leaseID: lease.leaseID,
                claim: Self.lifecycleClaim(claim),
                terminal: RuntimeLifecycleTerminal(reason: .claimReleased),
            )
        }
        recordLeaseChange(.released, lease: releasedLease, at: releasedAt)
        recordLifecycle(
            transition: .leaseReleased,
            token: context.token,
            correlationID: releasedLease.owner.correlationID,
            timestamp: releasedAt,
            durationNanoseconds: Self.duration(
                from: releasedLease.owner.acquiredMonotonicNanoseconds,
                to: releasedAt,
            ),
            owner: owner,
            leaseID: lease.leaseID,
            terminal: RuntimeLifecycleTerminal(reason: .leaseReleased),
        )
        if context.leases.isEmpty {
            resumeOwnerDrainWaiters()
        }
        cancelPendingMutations(for: lease)
        if finiteOperationLeases.remove(lease.leaseID) != nil {
            usageChanged()
            applyDeferredRouteRetirementIfIdle()
        }
    }

    /// `functional` proves every substrate the Session publishes (an on-demand Runner starts);
    /// `lease` proves only what a lease needs (`confirmLeaseReadiness`), for stream liveness.
    func ping(
        lease: LeaseIdentity,
        scope: SessionPingScope = .functional,
    ) async throws -> SessionPingReceipt {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              let leaseRecord = context.leases[lease.leaseID]
        else {
            throw staleSessionError()
        }

        let token = context.token
        let connection = context.connection
        let startedAt = clock.now()
        do {
            switch scope {
            case .functional:
                try await connection.ping()
            case .lease:
                try await connection.confirmLeaseReadiness()
            }
            try Task.checkCancellation()
        } catch {
            // A Runner failure the connection contained leaves the Session alive, and so does the
            // caller giving up: its cancellation says nothing about the device.
            if phase == .ready, ready?.token == token, !Self.isContained(error),
               !Self.isCallerCancellation(error) {
                // A disconnected device is said as such, here and by the quarantine after it.
                let disconnection = (error as? TrailError).flatMap { $0.isDeviceDisconnection ? $0 : nil }
                beginRetirement(
                    reason: disconnection ?? TrailError(
                        code: .runnerUnavailable,
                        message: "The Session failed its functional ping.",
                        retryable: true,
                        causes: [Self.errorCode(for: error)],
                    ),
                    correlationID: leaseRecord.owner.correlationID,
                    terminalReason: .runnerUnavailable,
                    triggeringLease: leaseRecord,
                )
            }
            throw Self.publicError(
                error,
                fallback: .runnerUnavailable,
                message: "The Session failed its functional ping.",
            )
        }

        guard phase == .ready,
              let current = ready,
              current.token == token,
              current.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        return SessionPingReceipt(
            sessionID: token.sessionID,
            generation: token.ordinal,
            roundTripNanoseconds: clock.now() &- startedAt,
        )
    }

    func withPlatformConnection<Connection: Sendable, Value: Sendable>(
        as _: Connection.Type,
        lease: LeaseIdentity,
        _ operation: @Sendable (Connection) async throws -> Value,
    ) async throws -> Value {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              let owner = context.leases[lease.leaseID]
        else {
            throw staleSessionError()
        }
        guard let connection = context.connection as? Connection else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The native Session connection does not implement the requested capability.",
                details: [.init(key: "capability", value: "platformConnection")],
            )
        }

        do {
            let value = try await operation(connection)
            try Task.checkCancellation()
            try validateCompletedOutput(lease: lease, token: context.token)
            return value
        } catch {
            throw handleOutputFailure(error, token: context.token, owner: owner)
        }
    }

    /// A read through `PassiveSessionAccess`: fenced by the generation token alone, with no
    /// lease. It does not open, keep or extend the Session, does not touch idleness, and a failure
    /// is returned to the caller and never retires the generation.
    func withPassiveConnection<Connection: Sendable, Value: Sendable>(
        as _: Connection.Type,
        token: GenerationToken,
        _ operation: @escaping @Sendable (Connection) async throws -> Value
    ) async throws -> Value {
        guard phase == .ready, let context = ready, context.token == token else {
            throw staleSessionError()
        }
        guard let connection = context.connection as? Connection else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The native Session connection does not implement the requested capability.",
                details: [.init(key: "capability", value: "platformConnection")],
            )
        }

        nextPassiveCallID &+= 1
        let callID = nextPassiveCallID
        let task = Task { try await operation(connection) }
        passiveCalls[callID] = PassiveCall(token: token, cancel: { task.cancel() })
        defer { passiveCalls[callID] = nil }
        do {
            let value = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard phase == .ready, ready?.token == token else { throw staleSessionError() }
            return value
        } catch {
            if phase != .ready || ready?.token != token { throw staleSessionError() }
            // No `beginRetirement` here, whatever the failure: a lost device reaches the Runtime
            // through its own liveness.
            throw Self.publicError(
                error,
                fallback: .runnerUnavailable,
                message: "The passive Session read failed.",
            )
        }
    }

    private func cancelPassiveCalls(of token: GenerationToken) {
        let calls = passiveCalls.filter { $0.value.token == token }
        for (id, call) in calls {
            passiveCalls[id] = nil
            call.cancel()
        }
    }

    func screenGeometry(lease: LeaseIdentity) async throws -> ScreenInfo {
        let (context, owner, output) = try screenOutput(lease: lease)
        do {
            let geometry = try await output.screenGeometry()
            try Task.checkCancellation()
            try validateCompletedOutput(lease: lease, token: context.token)
            return try ScreenInfo(
                deviceID: deviceID,
                geometry: geometry,
                sessionID: context.token.sessionID,
                generation: context.token.ordinal,
                capturedAtMonotonicNanoseconds: clock.now(),
            )
        } catch {
            throw handleOutputFailure(error, token: context.token, owner: owner)
        }
    }

    func captureScreenshot(lease: LeaseIdentity) async throws -> ScreenCapture {
        let (context, owner, output) = try screenOutput(lease: lease)
        do {
            let screenshot = try await output.captureScreenshot()
            try Task.checkCancellation()
            try validateCompletedOutput(lease: lease, token: context.token)
            return try ScreenCapture(
                deviceID: deviceID,
                platform: screenshot,
                sessionID: context.token.sessionID,
                generation: context.token.ordinal,
                capturedAtMonotonicNanoseconds: clock.now(),
            )
        } catch {
            throw handleOutputFailure(error, token: context.token, owner: owner)
        }
    }

    func resolveDeviceFrame(lease: LeaseIdentity) async throws -> DeviceFrameSnapshot? {
        let (context, owner, output) = try deviceFrameOutput(lease: lease)
        do {
            guard let frame = try await output.resolveDeviceFrame() else { return nil }
            try Task.checkCancellation()
            try validateCompletedOutput(lease: lease, token: context.token)
            return DeviceFrameSnapshot(
                deviceID: deviceID,
                frame: frame,
                sessionID: context.token.sessionID,
                generation: context.token.ordinal,
                resolvedAtMonotonicNanoseconds: clock.now()
            )
        } catch {
            throw handleOutputFailure(error, token: context.token, owner: owner)
        }
    }

    func capturePerceptionSnapshot(
        _ request: PerceptionRequest,
        lease: LeaseIdentity,
    ) async throws -> PerceptionSnapshot {
        let (context, owner, output) = try perceptionOutput(lease: lease)
        guard runningMutation == nil else {
            throw observationStaleError(reason: "mutation_in_flight")
        }
        let mutationSequence = lastStartedMutationSequence
        let snapshotID = idGenerator.makeID(prefix: "snapshot")
        do {
            // Before the read too: an app the context already puts in the background is refused
            // without paying a read.
            try await Self.requireForegroundSurface(
                request.applicationID,
                output: output,
                applicationContext: context.applicationContext,
            )
            let started = clock.now()
            let observation = try await output.capturePerception(request)
            let captured = clock.now()
            try Task.checkCancellation()
            try await Self.requireForegroundSurface(
                request.applicationID,
                output: output,
                applicationContext: context.applicationContext,
            )
            let foreground = clock.now()
            try validateCompletedOutput(lease: lease, token: context.token)
            guard runningMutation == nil,
                  lastStartedMutationSequence == mutationSequence
            else {
                throw observationStaleError(reason: "mutation_started_during_capture")
            }
            let snapshot = try PerceptionSnapshotBuilder.build(
                observation: observation,
                request: request,
                snapshotID: snapshotID,
                deviceID: deviceID,
                sessionID: context.token.sessionID,
                generation: context.token.ordinal,
                mutationSequence: mutationSequence,
                capturedAtMonotonicNanoseconds: clock.now(),
            )
            let built = clock.now()
            RuntimeLog.debug(
                category: "perception",
                "snapshot assembly: captureUs=\((captured &- started) / 1_000, privacy: .public) foregroundUs=\((foreground &- captured) / 1_000, privacy: .public) buildUs=\((built &- foreground) / 1_000, privacy: .public)"
            )
            return snapshot
        } catch {
            let named = await namingDeviceLock(error, connection: context.connection)
            throw handleOutputFailure(named, token: context.token, owner: owner)
        }
    }

    func captureVisualObservation(lease: LeaseIdentity) async throws -> VisualObservation {
        let (context, owner, output) = try visualOutput(lease: lease)
        guard runningMutation == nil else {
            throw observationStaleError(reason: "mutation_in_flight")
        }
        let mutationSequence = lastStartedMutationSequence
        let subscription: any PlatformVisualObservationSubscription
        do {
            subscription = try await output.openVisualObservation()
        } catch {
            throw handleOutputFailure(error, token: context.token, owner: owner)
        }
        defer { subscription.cancel() }

        do {
            let sample = try await subscription.latest()
            try Task.checkCancellation()
            try validateCompletedOutput(lease: lease, token: context.token)
            guard runningMutation == nil,
                  lastStartedMutationSequence == mutationSequence
            else {
                throw observationStaleError(reason: "mutation_started_during_capture")
            }
            return Self.makeVisualObservation(
                sample: sample,
                deviceID: deviceID,
                token: context.token,
                mutationSequence: mutationSequence,
            )
        } catch {
            throw handleOutputFailure(error, token: context.token, owner: owner)
        }
    }

    func listApplications(lease: LeaseIdentity) async throws -> ApplicationList {
        let (context, owner, connection) = try applicationConnection(lease: lease)
        do {
            let applications = try await connection.listInstalledApplications()
            try Task.checkCancellation()
            try validateCompletedOutput(lease: lease, token: context.token)
            return ApplicationList(
                applications: applications.sorted {
                    if $0.isSystem != $1.isSystem { return !$0.isSystem }
                    return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                },
                selectedApplicationID: selections[lease.selection],
            )
        } catch {
            throw handleOutputFailure(error, token: context.token, owner: owner)
        }
    }

    func applicationIcon(
        applicationID: String,
        lease: LeaseIdentity,
    ) async throws -> ApplicationIcon {
        guard !applicationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Application icon lookup requires an application identifier.",
                details: [.init(key: "field", value: "applicationId")],
            )
        }
        let (context, owner, connection) = try applicationConnection(lease: lease)
        do {
            let icon = try await connection.applicationIcon(applicationID)
            try Task.checkCancellation()
            guard icon.descriptor.applicationID == applicationID else {
                throw TrailError(
                    code: .protocolMismatch,
                    message: "The Application provider returned an icon for a different application.",
                    details: [
                        .init(key: "requestedApplicationId", value: applicationID),
                        .init(key: "receivedApplicationId", value: icon.descriptor.applicationID),
                    ],
                )
            }
            try validateCompletedOutput(lease: lease, token: context.token)
            return icon
        } catch {
            throw handleOutputFailure(error, token: context.token, owner: owner)
        }
    }

    /// Refuses a screen read of an application that draws no screen: in the background or not
    /// running, a capture returns an empty or stale tree labelled as that app's screen. The
    /// refusal names the presence so the caller can bring the app to the front itself — Trail
    /// never does. `obscured`, `unknown` and a Session without application context read as
    /// before. Only the explicit snapshot asks: a synchronization poll already treats an app
    /// that left as its own outcome.
    /// Returns the presence it read (`nil` without application context), for the snapshot to carry.
    @discardableResult
    func requireReadableApplication(
        _ applicationID: String,
        lease: LeaseIdentity,
    ) async throws -> ApplicationPresence? {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        guard let applicationContext = context.applicationContext,
              let presence = await applicationContext.presenceForReading(applicationID)
        else { return nil }
        try Task.checkCancellation()
        try validateCompletedOutput(lease: lease, token: context.token)
        if let error = Self.unreadableApplicationError(
            applicationID: applicationID,
            presence: presence,
        ) {
            throw error
        }
        return presence.presence
    }

    static func unreadableApplicationError(
        applicationID: String,
        presence: ApplicationPresenceSnapshot,
    ) -> TrailError? {
        let code: TrailErrorCode
        let wirePresence: String
        let state: String
        switch presence.presence {
        case .background:
            code = .applicationNotForeground
            wirePresence = "background"
            state = "is in the background"
        case .notRunning:
            code = .applicationNotRunning
            wirePresence = "not-running"
            state = "is not running"
        case .foreground, .visible, .obscured, .unknown:
            return nil
        }
        return TrailError(
            code: code,
            message: "\(applicationID) \(state), so it draws no screen to read. "
                + "Bring it to the front (launch or activate it), then read again.",
            details: [
                .init(key: "applicationId", value: applicationID),
                .init(key: "presence", value: wirePresence),
                .init(key: "presenceOrigin", value: presence.origin.rawValue),
            ] + (code == .applicationNotForeground
                ? presence.observedSurface.foregroundApplicationDetail(otherThan: applicationID)
                : []),
        )
    }

    func applicationContextSnapshot(
        lease: LeaseIdentity,
    ) async throws -> ApplicationContextSnapshot {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        guard let applicationContext = context.applicationContext else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Session does not expose application context.",
                details: [.init(key: "capability", value: "applicationContext")],
            )
        }
        let snapshot = await applicationContext.snapshot(for: lease.selection)
        try Task.checkCancellation()
        try validateCompletedOutput(lease: lease, token: context.token)
        return snapshot
    }

    func observeApplicationContext(
        lease: LeaseIdentity,
    ) async throws -> ApplicationContextSnapshotStream {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        guard let applicationContext = context.applicationContext else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Session does not expose application context.",
                details: [.init(key: "capability", value: "applicationContext")],
            )
        }
        let stream = await applicationContext.observeSnapshots(for: lease.selection)
        try Task.checkCancellation()
        try validateCompletedOutput(lease: lease, token: context.token)
        return stream
    }

    func selectApplication(
        _ applicationID: String,
        lease: LeaseIdentity,
    ) async throws -> ApplicationOperationReceipt {
        try Self.validateApplicationID(applicationID)
        let applicationCapability = try applicationConnection(lease: lease)
        let connection = applicationCapability.2
        let applicationContext = applicationCapability.0.applicationContext
        let completion = try await enqueueMutation(
            lease: lease,
            label: "application.select",
            retireOnStructuralFailure: false,
        ) { _, _ in
            guard try await connection.isApplicationInstalled(applicationID) else {
                throw TrailError(
                    code: .applicationNotInstalled,
                    message: "The application is not installed on the selected device.",
                    details: [.init(key: "applicationId", value: applicationID)],
                )
            }
            if let applicationContext {
                _ = try await applicationContext.select(.identifier(applicationID), for: lease.selection)
            }
            return .applicationSelection(.select(applicationID))
        }
        return applicationReceipt(
            .select,
            applicationID: applicationID,
            completion: completion,
            selectedApplicationID: completion.selectedApplicationID,
        )
    }

    func installApplication(
        at bundleURL: URL,
        lease: LeaseIdentity,
    ) async throws -> ApplicationOperationReceipt {
        guard bundleURL.isFileURL else {
            throw TrailError(
                code: .invalidArgument,
                message: "Application installation requires a local application artifact.",
                details: [.init(key: "field", value: "bundlePath")],
            )
        }
        let connection = try applicationConnection(lease: lease).2
        let completion = try await enqueueMutation(
            lease: lease,
            label: "application.install",
            retireOnStructuralFailure: false,
        ) { _, _ in
            return .installedApplication(try await connection.installApplication(at: bundleURL))
        }
        let installedApplicationID: String? = if case let .installedApplication(id) = completion.value {
            id
        } else {
            nil
        }
        return applicationReceipt(
            .install,
            applicationID: installedApplicationID,
            completion: completion,
            selectedApplicationID: completion.selectedApplicationID,
        )
    }

    func uninstallApplication(
        _ applicationID: String,
        lease: LeaseIdentity,
    ) async throws -> ApplicationOperationReceipt {
        try Self.validateApplicationID(applicationID)
        let applicationCapability = try applicationConnection(lease: lease)
        let connection = applicationCapability.2
        let applicationContext = applicationCapability.0.applicationContext
        let completion = try await enqueueMutation(
            lease: lease,
            label: "application.uninstall",
            retireOnStructuralFailure: false,
        ) { _, _ in
            try await connection.uninstallApplication(applicationID)
            await applicationContext?.clearSelection(ifMatching: applicationID, for: lease.selection)
            return .applicationSelection(.clearIfMatching(applicationID))
        }
        return applicationReceipt(
            .uninstall,
            applicationID: applicationID,
            completion: completion,
            selectedApplicationID: completion.selectedApplicationID,
        )
    }

    func launchApplication(
        _ requestedApplicationID: String?,
        options: ApplicationLaunchOptions,
        lease: LeaseIdentity,
    ) async throws -> ApplicationOperationReceipt {
        let applicationID = try resolvedApplicationID(requestedApplicationID, lease: lease)
        let applicationCapability = try applicationConnection(lease: lease)
        let connection = applicationCapability.2
        let applicationContext = applicationCapability.0.applicationContext
        let clock = clock
        let completion = try await enqueueMutation(
            lease: lease,
            label: "application.launch",
            retireOnStructuralFailure: false,
        ) { _, _ in
            try await connection.launchApplication(applicationID, options: options)
            if let applicationContext {
                try await LaunchReadiness.wait(
                    for: applicationID,
                    connection: connection,
                    applicationContext: applicationContext,
                    timeoutNanoseconds: Self.foregroundConfirmationTimeoutNanoseconds,
                    clock: clock
                )
                _ = try await applicationContext.select(.identifier(applicationID), for: lease.selection)
                if lease.selection != .shared {
                    _ = try await applicationContext.select(.identifier(applicationID), for: .shared)
                }
            }
            return .applicationSelection(.selectAfterLaunch(applicationID))
        }
        return applicationReceipt(
            .launch,
            applicationID: applicationID,
            completion: completion,
            selectedApplicationID: completion.selectedApplicationID,
        )
    }

    func activateApplication(
        _ requestedApplicationID: String?,
        lease: LeaseIdentity,
    ) async throws -> ApplicationOperationReceipt {
        let applicationID = try resolvedApplicationID(requestedApplicationID, lease: lease)
        let applicationCapability = try applicationConnection(lease: lease)
        let connection = applicationCapability.2
        let applicationContext = applicationCapability.0.applicationContext
        let clock = clock
        let completion = try await enqueueMutation(
            lease: lease,
            label: "application.activate",
            retireOnStructuralFailure: false,
        ) { _, _ in
            try await connection.activateApplication(applicationID)
            if let applicationContext {
                try await LaunchReadiness.wait(
                    for: applicationID,
                    connection: connection,
                    applicationContext: applicationContext,
                    timeoutNanoseconds: Self.foregroundConfirmationTimeoutNanoseconds,
                    clock: clock
                )
                _ = try await applicationContext.select(.identifier(applicationID), for: lease.selection)
            }
            return .applicationSelection(.select(applicationID))
        }
        return applicationReceipt(
            .activate,
            applicationID: applicationID,
            completion: completion,
            selectedApplicationID: completion.selectedApplicationID,
        )
    }

    func terminateApplication(
        _ requestedApplicationID: String?,
        lease: LeaseIdentity,
    ) async throws -> ApplicationOperationReceipt {
        let applicationID = try resolvedApplicationID(requestedApplicationID, lease: lease)
        let connection = try applicationConnection(lease: lease).2
        let completion = try await enqueueMutation(
            lease: lease,
            label: "application.terminate",
            retireOnStructuralFailure: false,
        ) { _, _ in
            try await connection.terminateApplication(applicationID)
            return .none
        }
        return applicationReceipt(
            .terminate,
            applicationID: applicationID,
            completion: completion,
            selectedApplicationID: completion.selectedApplicationID,
        )
    }

    func clearApplicationData(
        _ requestedApplicationID: String?,
        lease: LeaseIdentity,
    ) async throws -> ApplicationOperationReceipt {
        let applicationID = try resolvedApplicationID(requestedApplicationID, lease: lease)
        let connection = try applicationConnection(lease: lease).2
        let completion = try await enqueueMutation(
            lease: lease,
            label: "application.clear_data",
            retireOnStructuralFailure: false,
        ) { _, _ in
            try await connection.clearApplicationData(applicationID)
            return .none
        }
        return applicationReceipt(
            .clearData,
            applicationID: applicationID,
            completion: completion,
            selectedApplicationID: completion.selectedApplicationID,
        )
    }

    func applicationDetails(
        _ requestedApplicationID: String?,
        includeDataSize: Bool,
        lease: LeaseIdentity,
    ) async throws -> ApplicationDetails {
        let applicationID = try resolvedApplicationID(requestedApplicationID, lease: lease)
        let (context, owner, connection) = try applicationConnection(lease: lease)
        do {
            let details = try await connection.applicationDetails(applicationID, includeDataSize: includeDataSize)
            try Task.checkCancellation()
            try validateCompletedOutput(lease: lease, token: context.token)
            return details
        } catch {
            throw handleOutputFailure(error, token: context.token, owner: owner)
        }
    }

    func exportApplication(
        _ requestedApplicationID: String?,
        to directory: URL,
        lease: LeaseIdentity,
    ) async throws -> ApplicationExport {
        let applicationID = try resolvedApplicationID(requestedApplicationID, lease: lease)
        let (context, owner, connection) = try applicationConnection(lease: lease)
        do {
            let files = try await connection.exportApplication(applicationID, to: directory)
            try Task.checkCancellation()
            try validateCompletedOutput(lease: lease, token: context.token)
            return ApplicationExport(applicationID: applicationID, files: files.map(\.path))
        } catch {
            throw handleOutputFailure(error, token: context.token, owner: owner)
        }
    }

    func resetApplication(
        _ requestedApplicationID: String?,
        lease: LeaseIdentity,
    ) async throws -> ApplicationOperationReceipt {
        let applicationID = try resolvedApplicationID(requestedApplicationID, lease: lease)
        let applicationCapability = try applicationConnection(lease: lease)
        let connection = applicationCapability.2
        let applicationContext = applicationCapability.0.applicationContext
        let clock = clock
        let completion = try await enqueueMutation(
            lease: lease,
            label: "application.reset",
            retireOnStructuralFailure: false,
        ) { _, _ in
            try await connection.resetApplication(applicationID)
            if let applicationContext {
                try await LaunchReadiness.wait(
                    for: applicationID,
                    connection: connection,
                    applicationContext: applicationContext,
                    timeoutNanoseconds: Self.foregroundConfirmationTimeoutNanoseconds,
                    clock: clock
                )
                _ = try await applicationContext.select(.identifier(applicationID), for: lease.selection)
            }
            return .applicationSelection(.select(applicationID))
        }
        return applicationReceipt(
            .reset,
            applicationID: applicationID,
            completion: completion,
            selectedApplicationID: completion.selectedApplicationID,
        )
    }

    func openApplicationURL(
        _ url: URL,
        lease: LeaseIdentity,
    ) async throws -> ApplicationOperationReceipt {
        guard !url.absoluteString.isEmpty, url.scheme?.isEmpty == false else {
            throw TrailError(
                code: .invalidArgument,
                message: "Application URL must be absolute and include a scheme.",
                details: [.init(key: "field", value: "url")],
            )
        }
        let connection = try applicationConnection(lease: lease).2
        let completion = try await enqueueMutation(
            lease: lease,
            label: "application.open_url",
            retireOnStructuralFailure: false,
        ) { _, _ in
            try await connection.openApplicationURL(url)
            return .none
        }
        return applicationReceipt(
            .openURL,
            applicationID: nil,
            completion: completion,
            selectedApplicationID: completion.selectedApplicationID,
        )
    }

    func openScreenStream(lease: LeaseIdentity) async throws -> ScreenStream {
        let (context, owner, output) = try screenStreamOutput(lease: lease)
        let subscription: any PlatformScreenStreamSubscription
        do {
            let opened = try await output.openScreenStream()
            do {
                try Task.checkCancellation()
            } catch {
                opened.cancel()
                throw error
            }
            subscription = opened
        } catch {
            throw await handleStreamFailure(error, token: context.token, owner: owner)
        }

        guard phase == .ready,
              var current = ready,
              current.token == context.token,
              current.leases[lease.leaseID] != nil
        else {
            subscription.cancel()
            throw staleSessionError()
        }

        let operationID = idGenerator.makeID(prefix: "stream")
        let touchHub = touchHub
        let touches = touchHub.subscribe(streamID: operationID, leaseID: lease.leaseID)
        current.longOperations[operationID] = LongOperationRecord(
            operationID: operationID,
            leaseID: lease.leaseID,
            cancel: {
                subscription.cancel()
                touchHub.unsubscribe(streamID: operationID)
            },
        )
        ready = current

        let nextResultOperation: @Sendable () async -> Result<
            ScreenStreamEvent?, ScreenStreamTerminal
        > = {
            do {
                return try await .success(subscription.next())
            } catch {
                // Existential protocol dispatch currently erases typed throws. Preserve the
                // contract at this boundary if a non-conforming implementation reaches it.
                let terminal: ScreenStreamTerminal = if let typed = error as? ScreenStreamTerminal {
                    typed
                } else {
                    .producerFailure(Self.publicError(
                        error,
                        fallback: .hostTransportUnavailable,
                        message: "The Session screen stream producer terminated.",
                    ))
                }
                await self.reconcileActiveScreenStreamTerminal(
                    terminal,
                    operationID: operationID,
                    lease: lease,
                )
                return .failure(terminal)
            }
        }
        let nextOperation: @Sendable () async throws(ScreenStreamTerminal) -> ScreenStreamEvent? = {
            try await nextResultOperation().get()
        }
        return ScreenStream(
            streamID: operationID,
            deviceID: deviceID,
            sessionID: context.token.sessionID,
            generation: context.token.ordinal,
            codec: subscription.codec,
            next: nextOperation,
            touches: touches,
            requestKeyframe: { subscription.requestKeyframe() },
            // The touches end with the stream whatever state the Session is in: their reader
            // (the daemon's writer) waits on them until then.
            close: {
                touchHub.unsubscribe(streamID: operationID)
                await self.closeLongOperation(operationID, lease: lease)
            },
        )
    }

    /// Starts recording the Session's screen into `directory` (an empty folder the video owns).
    /// The video is a long operation of the lease: releasing the lease stops it and closes its files. Retiring the
    /// Session ends it with the reason and, where the provider can, holds it open for the next Session
    /// (`ScreenVideo.termination()`).
    func startScreenVideo(_ request: ScreenVideoRequest, lease: LeaseIdentity) async throws -> ScreenVideo {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              let owner = context.leases[lease.leaseID]
        else {
            throw staleSessionError()
        }
        guard let clipping = context.connection as? any ScreenVideoConnection else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Session's screen cannot be recorded.",
                details: [.init(key: "capability", value: "screenVideo")],
            )
        }
        let recording: any PlatformScreenVideoRecording
        do {
            recording = try await clipping.startScreenVideo(request)
        } catch {
            throw await handleStreamFailure(error, token: context.token, owner: owner)
        }
        let timeline = recording.timeline
        // A video that continues keeps its timeline, which this device may still be writing to.
        if !videoTimelines.contains(where: { $0 === timeline }) { videoTimelines.append(timeline) }

        guard phase == .ready,
              var current = ready,
              current.token == context.token,
              current.leases[lease.leaseID] != nil
        else {
            // The video it continues stays open for another try; a new one has nobody to go on with it.
            let continuation = request.continuing == nil ? nil : await recording.suspend().value
            if continuation == nil {
                _ = await recording.stop()
                timeline.close()
            }
            throw staleSessionError()
        }

        let operationID = idGenerator.makeID(prefix: "video")
        let ending = ScreenVideoEnding()
        current.longOperations[operationID] = LongOperationRecord(
            operationID: operationID,
            leaseID: lease.leaseID,
            // A Session going away still leaves readable files behind.
            cancel: {
                Task {
                    _ = await recording.stop()
                    timeline.close()
                    ending.resolve(nil)
                }
            },
            retire: { reason, terminalReason in
                // Before the teardown starts: the stream it takes down is then no longer this recording's.
                let suspension = terminalReason.leavesDeviceToContinue ? recording.suspend() : nil
                Task {
                    let continuation = await suspension?.value
                    if continuation == nil {
                        _ = await recording.stop()
                        timeline.close()
                    }
                    ending.resolve(ScreenVideoTermination(error: reason, continuation: continuation))
                }
            },
        )
        ready = current
        if let unexpectedTermination = recording.unexpectedTermination {
            Task {
                guard let error = await unexpectedTermination() else { return }
                let continuation = await recording.suspend().value
                // Whoever goes on with the video releases this lease, and that must not close the video.
                self.forgetLongOperation(operationID, lease: lease)
                ending.resolve(ScreenVideoTermination(error: error, continuation: continuation))
            }
        }
        return ScreenVideo(
            clipID: operationID,
            deviceID: deviceID,
            sessionID: context.token.sessionID,
            generation: context.token.ordinal,
            timeline: timeline,
            startNanoseconds: recording.startNanoseconds,
            ending: ending,
            stop: {
                await self.forgetLongOperation(operationID, lease: lease)
                let media = await recording.stop()
                timeline.close()
                ending.resolve(nil)
                return media
            },
        )
    }

    /// A person drives through the desktop's mirror; anything else (CLI, MCP, scripts) is an agent.
    private func videoDriver(lease: LeaseIdentity) -> ScreenVideoAction.Driver? {
        videoTimelines.removeAll { $0.isClosed }
        guard !videoTimelines.isEmpty else {
            // No video is recording: nothing is left to finish a trace for.
            pointerTraces.removeAll()
            return nil
        }
        return driver(lease: lease)
    }

    /// Who is behind a lease: a person through the desktop, or an agent (CLI, MCP, scripts).
    private func driver(lease: LeaseIdentity) -> ScreenVideoAction.Driver? {
        guard let owner = ready?.leases[lease.leaseID]?.owner else { return nil }
        return owner.clientKind == .desktop ? .human : .agent
    }

    /// Who a lease's touches come from, for the other mirrors: driver and client.
    private func touchOrigin(lease: LeaseIdentity) -> ScreenTouchOrigin? {
        guard let owner = ready?.leases[lease.leaseID]?.owner else { return nil }
        return ScreenTouchOrigin(
            driver: owner.clientKind == .desktop ? .human : .agent,
            author: ScreenTouchAuthor(
                kind: owner.clientKind,
                instanceID: owner.clientInstanceID,
                name: owner.clientName
            )
        )
    }

    /// Publishes the touch a physical action makes, at the moment it is dispatched, to every
    /// mirror but the sender's (`ScreenTouchHub`). Nothing waits on it.
    private static func publishTouch(
        _ action: PhysicalInputAction,
        actionID: String,
        origin: ScreenTouchOrigin?,
        originLeaseID: String,
        hub: ScreenTouchHub
    ) {
        guard let origin, let path = ScreenTouchGesture.path(for: action) else { return }
        hub.publish(
            .gesture(ScreenTouchGesture(
                touchID: actionID,
                kind: path.kind,
                driver: origin.driver,
                points: path.points,
                durationMilliseconds: path.durationMilliseconds,
                author: origin.author
            )),
            originLeaseID: originLeaseID
        )
    }

    /// Publishes what the platform reports it touched for an action whose touch was not known
    /// before the dispatch (an element action, a focus tap, Back's edge swipe), once dispatched.
    private static func publishPerformedTouches(
        _ touches: [PerformedTouch],
        action: InputAction,
        actionID: String,
        origin: ScreenTouchOrigin?,
        originLeaseID: String,
        hub: ScreenTouchHub
    ) {
        guard let origin, !ScreenTouchGesture.isKnownBeforeDispatch(action) else { return }
        for (index, touch) in touches.enumerated() {
            hub.publish(
                .gesture(ScreenTouchGesture(
                    performed: touch,
                    touchID: index == 0 ? actionID : "\(actionID)#\(index + 1)",
                    origin: origin
                )),
                originLeaseID: originLeaseID
            )
        }
    }

    /// Keeps in the video what the platform touched for an action whose touch the action itself
    /// does not carry, each at the moment its finger went down (`platformStartedAt` + its start).
    private func recordPerformedTouches(
        _ dispatches: [PerformedDispatch],
        action: InputAction,
        lease: LeaseIdentity
    ) {
        guard !ScreenTouchGesture.isKnownBeforeDispatch(action),
              !videoTimelines.isEmpty,
              let driver = videoDriver(lease: lease)
        else { return }
        for dispatch in dispatches {
            for touch in dispatch.touches {
                appendVideoAction(
                    ScreenVideoAction(
                        name: "touch",
                        driver: driver,
                        points: touch.points.map { .init(x: $0.x, y: $0.y, ms: $0.ms) },
                        durationMilliseconds: touch.durationMilliseconds,
                        text: nil
                    ),
                    at: dispatch.startedAt &+ touch.startMilliseconds &* 1_000_000
                )
            }
        }
    }

    private func appendVideoAction(_ action: ScreenVideoAction, at monotonic: UInt64) {
        for timeline in videoTimelines {
            timeline.append(ScreenVideoEvent(t: timeline.offset(monotonic), kind: .action, action: action))
        }
    }

    private func recordVideoAction(_ action: InputAction, lease: LeaseIdentity) {
        guard let driver = videoDriver(lease: lease) else { return }
        let summary = action.summary
        var points: [ScreenVideoAction.Point] = []
        if let point = summary.point {
            points.append(.init(x: point.x, y: point.y, ms: summary.holdDurationMilliseconds ?? 0))
        }
        if let end = summary.endPoint {
            let ms = (summary.holdDurationMilliseconds ?? 0) + (summary.durationMilliseconds ?? 0)
            points.append(.init(x: end.x, y: end.y, ms: ms))
        }
        // Typed text is kept, as evidence keeps it (an element tap has no point until resolved).
        let text: String? = switch action {
        case let .physical(.typeFocused(text)): text
        case let .element(.type(_, _, text)), let .element(.fill(_, _, text)): text
        default: nil
        }
        appendVideoAction(
            ScreenVideoAction(
                name: summary.kind.rawValue,
                driver: driver,
                points: points,
                durationMilliseconds: summary.durationMilliseconds,
                text: text
            ),
            at: clock.now()
        )
    }

    /// A pointer gesture becomes one `touch` action when it ends, with its whole path.
    private func recordVideoPointer(_ event: InteractivePointerEvent, lease: LeaseIdentity) {
        let now = clock.now()
        switch event.phase {
        case .began:
            guard let driver = videoDriver(lease: lease) else { return }
            while pointerTraces.count >= Self.maximumOpenPointerTraces,
                  let oldest = pointerTraces.min(by: { $0.value.startedAt < $1.value.startedAt })?.key
            {
                pointerTraces.removeValue(forKey: oldest)
            }
            pointerTraces[event.gestureID] = PointerTrace(
                startedAt: now,
                driver: driver,
                points: [.init(x: event.point.x, y: event.point.y, ms: 0)]
            )
        case .moved, .ended, .cancelled:
            guard videoDriver(lease: lease) != nil, var trace = pointerTraces[event.gestureID] else { return }
            let point = ScreenVideoAction.Point(
                x: event.point.x,
                y: event.point.y,
                ms: (now &- trace.startedAt) / 1_000_000
            )
            if trace.points.count >= Self.maximumPointerTracePoints {
                trace.points = Self.thinned(trace.points)
            }
            trace.points.append(point)
            guard event.phase != .moved else {
                pointerTraces[event.gestureID] = trace
                return
            }
            pointerTraces.removeValue(forKey: event.gestureID)
            appendVideoAction(
                ScreenVideoAction(
                    name: event.phase == .ended ? "touch" : "touchCancelled",
                    driver: trace.driver,
                    points: trace.points,
                    durationMilliseconds: point.ms
                ),
                at: trace.startedAt
            )
        }
    }

    /// Drops a long operation's record without cancelling it: its owner finishes it.
    private func forgetLongOperation(_ operationID: String, lease: LeaseIdentity) {
        guard phase == .ready,
              var context = ready,
              context.token == lease.token,
              context.longOperations[operationID]?.leaseID == lease.leaseID
        else { return }
        context.longOperations.removeValue(forKey: operationID)
        ready = context
    }

    /// Reconciles only a terminal observed by a still-owned stream. The encoded hot path invokes
    /// this actor method on failure, never for frames or statistics, so media delivery does not pay
    /// an actor hop. Requiring the long-operation record also fences a failure racing an explicit
    /// close or lease release: whichever removed ownership first wins.
    private func reconcileActiveScreenStreamTerminal(
        _ terminal: ScreenStreamTerminal,
        operationID: String,
        lease: LeaseIdentity,
    ) {
        guard phase == .ready,
              var context = ready,
              context.token == lease.token,
              let operation = context.longOperations[operationID],
              operation.leaseID == lease.leaseID,
              let owner = context.leases[lease.leaseID]
        else { return }

        switch terminal.disposition {
        case .producerFailure:
            beginRetirement(
                reason: terminal.error,
                correlationID: owner.owner.correlationID,
                terminalReason: Self.terminalReason(for: terminal.error),
                triggeringLease: owner,
            )
        case .subscriberFailure:
            context.longOperations.removeValue(forKey: operationID)
            ready = context
            operation.cancel()
        }
    }

    private func closeLongOperation(_ operationID: String, lease: LeaseIdentity) {
        guard phase == .ready,
              var context = ready,
              context.token == lease.token,
              let operation = context.longOperations[operationID],
              operation.leaseID == lease.leaseID
        else { return }
        context.longOperations.removeValue(forKey: operationID)
        ready = context
        operation.cancel()
    }

    func acquireClaim(_ kind: SessionClaimKind, lease: LeaseIdentity) throws -> String {
        guard phase == .ready,
              var context = ready,
              context.token == lease.token,
              let owner = context.leases[lease.leaseID]?.owner
        else {
            throw staleSessionError()
        }

        let holders = context.claims.values.filter { $0.kind == kind }
        guard holders.isEmpty else {
            throw TrailError(
                code: .claimConflict,
                message: "The requested Session claim conflicts with an existing holder.",
                details: holders
                    .sorted { $0.ownerID < $1.ownerID }
                    .map { TrailErrorDetail(key: "holderOwnerId", value: $0.ownerID) },
            )
        }

        let claimID = idGenerator.makeID(prefix: "claim")
        let acquiredAt = clock.now()
        let claim = ClaimRecord(
            claimID: claimID,
            kind: kind,
            leaseID: lease.leaseID,
            ownerID: owner.ownerID,
            acquiredAt: acquiredAt,
        )
        context.claims[claimID] = claim
        ready = context
        recordLifecycle(
            transition: .claimAcquired,
            token: context.token,
            correlationID: owner.correlationID,
            timestamp: acquiredAt,
            durationNanoseconds: 0,
            owner: Self.lifecycleOwner(owner),
            leaseID: lease.leaseID,
            claim: Self.lifecycleClaim(claim),
            terminal: RuntimeLifecycleTerminal(reason: .claimAcquired),
        )
        return claimID
    }

    func releaseClaim(_ claimID: String, lease: LeaseIdentity) {
        guard phase == .ready,
              var context = ready,
              context.token == lease.token,
              let claim = context.claims[claimID],
              claim.leaseID == lease.leaseID,
              let owner = context.leases[lease.leaseID]?.owner
        else {
            return
        }
        context.claims.removeValue(forKey: claimID)
        ready = context
        let releasedAt = clock.now()
        recordLifecycle(
            transition: .claimReleased,
            token: context.token,
            correlationID: owner.correlationID,
            timestamp: releasedAt,
            durationNanoseconds: Self.duration(from: claim.acquiredAt, to: releasedAt),
            owner: Self.lifecycleOwner(owner),
            leaseID: lease.leaseID,
            claim: Self.lifecycleClaim(claim),
            terminal: RuntimeLifecycleTerminal(reason: .claimReleased),
        )
    }

    func performOrderedMutation(
        lease: LeaseIdentity,
        label: String,
        operation: @Sendable @escaping () async throws -> Void,
    ) async throws -> SessionMutationReceipt {
        let completion = try await enqueueMutation(
            lease: lease,
            label: label,
            retireOnStructuralFailure: false,
        ) { _, _ in
            try await operation()
            return .none
        }
        return completion.receipt
    }

    /// Reads the fold of a multi-panel device. A single-panel device fails
    /// `capability_unavailable`.
    /// The device's lock state as the Session knows it; nil when the platform has no lock
    /// that keeps a Session from its capabilities. Read locally, never retires the Session.
    /// Restarts the device inside the ready Session when its connection can (the generation and
    /// its leases live through the reboot); nil when there is no ready Session or its platform
    /// restarts cold. Runtime-internal: the device transition fences new Sessions meanwhile.
    func canRestartInSession() -> Bool {
        phase == .ready && ready?.connection is any DeviceRestartInSessionConnection
    }

    func restartInSession() async throws -> DeviceRestartResult? {
        guard phase == .ready,
              let context = ready,
              let connection = context.connection as? any DeviceRestartInSessionConnection
        else { return nil }
        let result = try await connection.restartInSession()
        // The generation goes on over a new boot: whatever confirms the device by its boot (the
        // Android Tools before each operation) must expect this one, or it reads the restart as
        // another device and ends the Session the restart kept.
        if let boot = result.device.bootIdentity, ready?.token == context.token {
            restartedBoot.withLock { $0 = RestartedBoot(sessionID: context.token.sessionID, bootIdentity: boot) }
        }
        return result
    }

    private struct RestartedBoot: Sendable {
        let sessionID: String
        let bootIdentity: String
    }

    /// The boot a restart inside the Session brought, for its own generation only.
    private nonisolated let restartedBoot = Mutex<RestartedBoot?>(nil)

    /// The boot `token`'s generation runs on now: the token's own until a restart inside the
    /// Session boots the device again.
    nonisolated func currentBootIdentity(for token: GenerationToken) -> String {
        let restarted = restartedBoot.withLock { $0 }
        guard let restarted, restarted.sessionID == token.sessionID else { return token.bootIdentity }
        return restarted.bootIdentity
    }

    func deviceLockState(lease: LeaseIdentity) async throws -> DeviceLockState? {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        guard let lock = context.connection as? any DeviceLockConnection else { return nil }
        let state = await lock.deviceLockState()
        try Task.checkCancellation()
        try validateCompletedOutput(lease: lease, token: context.token)
        return state
    }

    /// The protected screen the guest shows now (read on the host, never retires the Session).
    /// A platform without protected screens answers nil: its capture shows everything.
    func protectedScreen(lease: LeaseIdentity) async throws -> ProtectedScreenObservation {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        let screen: ProtectedScreen?
        var captureShowsProtectedScreens = true
        if let protected = context.connection as? any ProtectedScreenConnection {
            captureShowsProtectedScreens = protected.captureShowsProtectedScreens
            do {
                screen = try await protected.protectedScreen()
            } catch {
                // Read over the host substrate: a failed read says nothing about the Runner,
                // so it never retires the Session.
                throw Self.publicError(
                    error,
                    fallback: .deviceNotReady,
                    message: "The protected screen state could not be read."
                )
            }
        } else {
            screen = nil
        }
        try Task.checkCancellation()
        try validateCompletedOutput(lease: lease, token: context.token)
        return ProtectedScreenObservation(
            deviceID: deviceID,
            sessionID: context.token.sessionID,
            generation: context.token.ordinal,
            protectedScreen: screen,
            captureShowsProtectedScreens: captureShowsProtectedScreens
        )
    }

    /// The device's screen reader, read through the platform's cheap observation; nil when the
    /// platform has no reader. Read on the host, so a failed read never retires the Session.
    func screenReaderState(lease: LeaseIdentity) async throws -> ScreenReaderState? {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        guard let reader = context.connection as? any ScreenReaderStateConnection else { return nil }
        do {
            return try await reader.screenReaderState()
        } catch {
            throw Self.publicError(
                error,
                fallback: .deviceNotReady,
                message: "The screen reader state could not be read."
            )
        }
    }

    /// Lets a ready connection put back what Trail changed before the daemon stops.
    func prepareForRuntimeShutdown() async {
        guard phase == .ready, let connection = ready?.connection else { return }
        if let preparing = connection as? any RuntimeShutdownPreparingConnection {
            await preparing.prepareForRuntimeShutdown()
        }
        // Every entry of this process, while the connection still answers.
        if let restoring = connection as? any DeviceRestoring {
            await restore.apply(.runtimeShutdown, to: restoring)
        }
    }

    /// The reader of a ready Session, read without a lease for the device list: `nil`
    /// when no Session is ready, the platform has no reader, or the read failed (logged).
    func observedScreenReaderState() async -> ScreenReaderState? {
        guard phase == .ready,
              let reader = ready?.connection as? any ScreenReaderStateConnection
        else { return nil }
        do {
            return try await reader.screenReaderState()
        } catch {
            RuntimeLog.debug(
                category: "session",
                "screen_reader_list_read_failed device=\(deviceID, privacy: .id) error=\(error: error)"
            )
            return nil
        }
    }

    func foldState(lease: LeaseIdentity) async throws -> DeviceFoldObservation {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        guard let fold = context.connection as? any DeviceFoldConnection else {
            throw Self.foldUnavailableError()
        }
        do {
            let state = try await fold.foldState()
            try Task.checkCancellation()
            try validateCompletedOutput(lease: lease, token: context.token)
            return DeviceFoldObservation(
                deviceID: deviceID,
                sessionID: context.token.sessionID,
                generation: context.token.ordinal,
                state: state
            )
        } catch {
            // The fold is read on the host, without the Runner: a failed read says nothing about
            // the Runner, so it never retires the Session.
            throw Self.publicError(
                error,
                fallback: .deviceNotReady,
                message: "The fold state could not be read."
            )
        }
    }

    /// The connection's fold change signal (see `DeviceFoldChangeObserving`), borrowed under the
    /// caller's lease: the caller keeps that lease while it consumes the stream, which ends with
    /// the generation. A connection that does not signal fails `capability_unavailable`.
    func observeFoldChanges(lease: LeaseIdentity) async throws -> AsyncStream<Void> {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        guard let fold = context.connection as? any DeviceFoldChangeObserving else {
            throw Self.foldUnavailableError()
        }
        let changes: AsyncStream<Void>
        do {
            changes = try await fold.foldChanges()
        } catch {
            // Host-side, like the fold read: it never retires the Session.
            throw Self.publicError(
                error,
                fallback: .deviceNotReady,
                message: "The fold change signal could not be opened."
            )
        }
        try Task.checkCancellation()
        try validateCompletedOutput(lease: lease, token: context.token)
        return changes
    }

    /// The connection's screen content change signal (see `ScreenContentChangeObserving`),
    /// borrowed under the caller's lease like `observeFoldChanges`.
    func observeScreenContentChanges(lease: LeaseIdentity) async throws -> AsyncStream<Void> {
        try await observeConnectionSignal(
            lease: lease,
            unavailable: "This device does not signal screen content changes.",
            failure: "The screen content change signal could not be opened."
        ) { connection in
            guard let observing = connection as? any ScreenContentChangeObserving else { return nil }
            return try await observing.screenContentChanges()
        }
    }

    /// The connection's device lock change signal (see `DeviceLockChangeObserving`), borrowed
    /// under the caller's lease like `observeFoldChanges`.
    func observeDeviceLockChanges(lease: LeaseIdentity) async throws -> AsyncStream<Void> {
        try await observeConnectionSignal(
            lease: lease,
            unavailable: "This device does not signal lock changes.",
            failure: "The device lock change signal could not be opened."
        ) { connection in
            guard let observing = connection as? any DeviceLockChangeObserving else { return nil }
            return try await observing.deviceLockChanges()
        }
    }

    /// The connection's screen geometry change signal (see `ScreenGeometryChangeObserving`),
    /// borrowed under the caller's lease like `observeFoldChanges`.
    func observeScreenGeometryChanges(lease: LeaseIdentity) async throws -> AsyncStream<Void> {
        try await observeConnectionSignal(
            lease: lease,
            unavailable: "This device does not signal screen geometry changes.",
            failure: "The screen geometry change signal could not be opened."
        ) { connection in
            guard let observing = connection as? any ScreenGeometryChangeObserving else { return nil }
            return try await observing.screenGeometryChanges()
        }
    }

    /// The connection's runtime permission change signal (see `RuntimePermissionChangeObserving`),
    /// borrowed under the caller's lease like `observeFoldChanges`.
    func observeRuntimePermissionChanges(lease: LeaseIdentity) async throws -> AsyncStream<Void> {
        try await observeConnectionSignal(
            lease: lease,
            unavailable: "This device does not signal permission changes.",
            failure: "The permission change signal could not be opened."
        ) { connection in
            guard let observing = connection as? any RuntimePermissionChangeObserving else { return nil }
            return try await observing.runtimePermissionChanges()
        }
    }

    /// The connection's application inventory change signal (see
    /// `ApplicationInventoryChangeObserving`), borrowed under the caller's lease.
    func observeApplicationInventoryChanges(lease: LeaseIdentity) async throws -> AsyncStream<Void> {
        try await observeConnectionSignal(
            lease: lease,
            unavailable: "This device does not signal application changes.",
            failure: "The application change signal could not be opened."
        ) { connection in
            guard let observing = connection as? any ApplicationInventoryChangeObserving else { return nil }
            return try await observing.applicationInventoryChanges()
        }
    }

    /// The connection's regional settings change signal (see `RegionalSettingsChangeObserving`),
    /// borrowed under the caller's lease.
    func observeRegionalSettingsChanges(lease: LeaseIdentity) async throws -> AsyncStream<Void> {
        try await observeConnectionSignal(
            lease: lease,
            unavailable: "This device does not signal regional changes.",
            failure: "The regional change signal could not be opened."
        ) { connection in
            guard let observing = connection as? any RegionalSettingsChangeObserving else { return nil }
            return try await observing.regionalSettingsChanges()
        }
    }

    /// The connection's accessibility, display and screen reader settings change signal (see
    /// `SystemSettingsChangeObserving`), borrowed under the caller's lease.
    func observeSystemSettingsChanges(lease: LeaseIdentity) async throws -> AsyncStream<Void> {
        try await observeConnectionSignal(
            lease: lease,
            unavailable: "This device does not signal settings changes.",
            failure: "The settings change signal could not be opened."
        ) { connection in
            guard let observing = connection as? any SystemSettingsChangeObserving else { return nil }
            return try await observing.systemSettingsChanges()
        }
    }

    /// The connection's location fix change signal (see `DeviceLocationChangeObserving`),
    /// borrowed under the caller's lease.
    func observeDeviceLocationChanges(lease: LeaseIdentity) async throws -> AsyncStream<Void> {
        try await observeConnectionSignal(
            lease: lease,
            unavailable: "This device does not signal location changes.",
            failure: "The location change signal could not be opened."
        ) { connection in
            guard let observing = connection as? any DeviceLocationChangeObserving else { return nil }
            return try await observing.deviceLocationChanges()
        }
    }

    /// The connection's screen reader speech signal (see `DeviceScreenReaderSpeechChangeObserving`),
    /// borrowed under the caller's lease.
    func observeScreenReaderSpeechChanges(lease: LeaseIdentity) async throws -> AsyncStream<Void> {
        try await observeConnectionSignal(
            lease: lease,
            unavailable: "This device does not signal screen reader speech.",
            failure: "The screen reader speech signal could not be opened."
        ) { connection in
            guard let observing = connection as? any DeviceScreenReaderSpeechChangeObserving else { return nil }
            return try await observing.screenReaderSpeechChanges()
        }
    }

    /// A change signal the ready connection opens (`open` answers nil when it has none: then
    /// `capability_unavailable`). A failure never retires the Session: the observer falls back
    /// to its interval.
    private func observeConnectionSignal(
        lease: LeaseIdentity,
        unavailable: String,
        failure: String,
        open: (any DeviceSessionConnection) async throws -> AsyncStream<Void>?
    ) async throws -> AsyncStream<Void> {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        let changes: AsyncStream<Void>?
        do {
            changes = try await open(context.connection)
        } catch {
            throw Self.publicError(error, fallback: .deviceNotReady, message: failure)
        }
        guard let changes else {
            throw TrailError(code: .capabilityUnavailable, message: unavailable)
        }
        try Task.checkCancellation()
        try validateCompletedOutput(lease: lease, token: context.token)
        return changes
    }

    /// Turns the device, ordered with every other mutation but returning as soon as the platform
    /// took the turn: the guest redraws after it, which the screen stream and geometry report.
    func setDeviceOrientation(
        _ orientation: DevicePhysicalOrientation,
        lease: LeaseIdentity
    ) async throws -> SessionMutationReceipt {
        let orientation = try orientation.validatedHeld()
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        guard let turning = context.connection as? any DeviceOrientationConnection else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Session's device cannot be turned.",
                details: [.init(key: "capability", value: "orientation")]
            )
        }
        return try await performOrderedMutation(lease: lease, label: "device.orientation.set") {
            try await turning.setDeviceOrientation(orientation)
        }
    }

    /// The device's rotation lock, read on the host (never retires the Session).
    func rotationLock(lease: LeaseIdentity) async throws -> DeviceRotationLockObservation {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        guard let locking = context.connection as? any DeviceRotationLockConnection else {
            throw Self.rotationLockUnavailableError()
        }
        do {
            let state = try await locking.rotationLock()
            try Task.checkCancellation()
            try validateCompletedOutput(lease: lease, token: context.token)
            return DeviceRotationLockObservation(
                deviceID: deviceID,
                sessionID: context.token.sessionID,
                generation: context.token.ordinal,
                state: state
            )
        } catch {
            // Read over the host substrate: a failed read says nothing about the Runner, so it
            // never retires the Session.
            throw Self.publicError(
                error,
                fallback: .deviceNotReady,
                message: "The rotation lock could not be read."
            )
        }
    }

    /// Turns the rotation automatic or locks it, ordered with every other mutation.
    func setRotationAutomatic(
        _ automatic: Bool,
        lease: LeaseIdentity
    ) async throws -> SessionMutationReceipt {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        guard let locking = context.connection as? any DeviceRotationLockConnection else {
            throw Self.rotationLockUnavailableError()
        }
        return try await performOrderedMutation(lease: lease, label: "device.rotation-lock.set") {
            try await locking.setRotationAutomatic(automatic)
        }
    }

    /// The connection's rotation lock change signal (see `DeviceRotationLockChangeObserving`),
    /// borrowed under the caller's lease like `observeFoldChanges`.
    func observeRotationLockChanges(lease: LeaseIdentity) async throws -> AsyncStream<Void> {
        try await observeConnectionSignal(
            lease: lease,
            unavailable: "This device does not signal rotation lock changes.",
            failure: "The rotation lock change signal could not be opened."
        ) { connection in
            guard let observing = connection as? any DeviceRotationLockChangeObserving else { return nil }
            return try await observing.rotationLockChanges()
        }
    }

    private static func rotationLockUnavailableError() -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "This device has no rotation lock of its own; turn it with the device orientation.",
            details: [.init(key: "capability", value: "rotationLock")]
        )
    }

    /// Continuous fold drive (the hinge), ordered with every other mutation but
    /// returning as soon as the platform accepted the value: the lit panel may change after it,
    /// which the screen stream and geometry observers report.
    func driveFold(
        _ drive: DeviceFoldDrive,
        lease: LeaseIdentity
    ) async throws -> SessionMutationReceipt {
        let drive = try drive.validated()
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        guard let fold = context.connection as? any DeviceFoldConnection else {
            throw Self.foldUnavailableError()
        }
        return try await performOrderedMutation(lease: lease, label: "device.fold.drive") {
            try await fold.driveFold(drive)
        }
    }

    /// Explicit fold change (posture, pose or angle), ordered with every other mutation. A
    /// posture change lights another panel, so geometry and semantic fingerprints taken before it
    /// no longer describe the screen; the mutation sequence makes observations in flight stale.
    func changeFold(
        _ request: DeviceFoldChangeRequest,
        lease: LeaseIdentity
    ) async throws -> DeviceFoldReceipt {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        guard let fold = context.connection as? any DeviceFoldConnection else {
            throw Self.foldUnavailableError()
        }
        let completion = try await enqueueMutation(
            lease: lease,
            label: "device.fold",
            retireOnStructuralFailure: false
        ) { [clock, deviceID] _, _ in
            let before = try await fold.foldState()
            let after = try await Self.changeFold(request, on: fold, clock: clock, deviceID: deviceID)
            return .foldChange(before: before, after: after)
        }
        guard case let .foldChange(before, after) = completion.value else {
            throw TrailError(
                code: .internal,
                message: "The fold change completed without a fold result."
            )
        }
        if let expected = request.target.expectedPosture, after.posture != expected {
            // The connection fails `timeout` when the panel does not light; a different panel
            // here is a connection that broke its contract.
            throw TrailError(
                code: .protocolMismatch,
                message: "The fold change completed on a panel other than the one it waited for.",
                details: [
                    .init(key: "expectedPosture", value: expected.rawValue),
                    .init(key: "posture", value: after.posture.rawValue),
                ]
            )
        }
        return DeviceFoldReceipt(
            deviceID: deviceID,
            sessionID: completion.receipt.sessionID,
            generation: completion.receipt.generation,
            sequence: completion.receipt.sequence,
            before: before,
            after: after,
            durationNanoseconds: Self.duration(
                from: completion.startedAt,
                to: completion.finishedAt
            )
        )
    }

    /// Reads left after a change times out waiting for its panel, and the time between them.
    static let foldLateArrivalReads = 3
    static let foldLateArrivalIntervalNanoseconds: UInt64 = 700_000_000

    /// The guest can light the panel a moment after the connection's wait gives up: a timed-out
    /// change whose panel lights within a few reads is no failure. Every client (CLI, MCP, the
    /// desktop) gets the same grace.
    private static func changeFold(
        _ request: DeviceFoldChangeRequest,
        on fold: any DeviceFoldConnection,
        clock: any RuntimeClock,
        deviceID: DeviceID
    ) async throws -> DeviceFoldState {
        do {
            return try await fold.changeFold(request)
        } catch let error as TrailError where error.code == .timeout {
            guard let expected = request.target.expectedPosture else { throw error }
            for attempt in 1 ... foldLateArrivalReads {
                try await clock.sleep(
                    untilMonotonicNanoseconds: clock.now() &+ foldLateArrivalIntervalNanoseconds
                )
                let state = try await fold.foldState()
                if state.posture == expected {
                    RuntimeLog.debug(
                        category: "fold",
                        "Fold panel lit after the change timed out device=\(deviceID, privacy: .id) posture=\(expected, privacy: .public) attempt=\(attempt, privacy: .public)"
                    )
                    return state
                }
            }
            RuntimeLog.debug(
                category: "fold",
                "Fold panel still unlit after the late reads device=\(deviceID, privacy: .id) posture=\(expected, privacy: .public)"
            )
            throw error
        }
    }

    private static func foldUnavailableError() -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "This Session's device has no hinge to read or move.",
            details: [.init(key: "capability", value: "fold")]
        )
    }

    func operationFocus(_ requested: String?, reading: Bool, lease: LeaseIdentity) async throws -> ApplicationFocus {
        try validate(lease: lease)
        guard let ready else { throw staleSessionError() }
        guard let context = ready.applicationContext else {
            guard let requested else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "Foreground application context is unavailable for this session.",
                    details: [.init(key: "capability", value: "applicationContext")]
                )
            }
            return ApplicationFocus(identifier: requested, context: nil, revision: nil)
        }
        let snapshot = try await context.operationSnapshot(for: lease.selection, requested: requested)
        try validate(lease: lease)
        do {
            return try snapshot.focus(requested: requested, reading: reading, context: context)
        } catch {
            throw await Self.namingDeviceLock(error, connection: ready.connection)
        }
    }

    func performInput(
        _ request: InputActionRequest,
        focus: ApplicationFocus?,
        lease: LeaseIdentity,
    ) async throws -> ActionReceipt {
        recordVideoAction(request.action, lease: lease)
        if request.completion.mode == .dispatch,
           case .physical = request.action
        {
            return try await performDispatchInput(request, focus: focus, lease: lease)
        }

        let (context, input, perception, visual) = try synchronizationConnections(
            for: request,
            lease: lease,
        )
        try await focus?.check()
        let applicationID = focus?.identifier ?? request.completion.applicationID
        let perceptionRequest = try applicationID.map(PerceptionRequest.init(applicationID:))
        let deadline = runtimeDeadline(
            after: request.completion.timeoutNanoseconds,
            clock: clock,
        )
        let deviceID = deviceID
        let clock = clock
        let idGenerator = idGenerator
        let token = context.token
        let applicationContext = context.applicationContext
        let touchOrigin = self.touchOrigin(lease: lease)
        let touchHub = touchHub
        let completion = try await enqueueMutation(
            lease: lease,
            label: "input.\(request.action.summary.kind.rawValue)",
            retireOnStructuralFailure: true,
        ) { mutationSequence, priorMutationSequence in
            guard clock.now() < deadline else {
                throw TrailError(
                    code: .timeout,
                    message: "The synchronized action exhausted its deadline before grounding.",
                )
            }
            let visualSubscription = try await visual?.openVisualObservation()
            defer { visualSubscription?.cancel() }

            let groundingStartedAt = clock.now()
            // Grounding in the Runtime resolves the query against the same Perception snapshot the
            // caller reads, so what the snapshot shows and what the tap reaches are one element
            // (iOS: the host accessibility tree for both). A platform that resolves on its own
            // surface (Android's Runner) needs no snapshot before the action.
            // A multi-finger element action always grounds here: it needs the element's frame to
            // turn into a physical gesture, whatever the platform's own resolver.
            let groundsInRuntime: Bool = if case let .element(element) = request.action {
                input.elementGrounding == .runtime || element.isMultiTouch
            } else {
                false
            }
            // `dispatch` returns right after the action and never compares, whatever the signal
            // says, so it has no use for a baseline either.
            let needsPerceptionBaseline = groundsInRuntime
                || (request.completion.mode != .dispatch && request.completion.signal.includesSemantic)
            let captureBaseline: @Sendable () async throws -> PerceptionSnapshot? = {
                guard let perception, let perceptionRequest else { return nil }
                return try await Self.capturePerceptionSnapshot(
                    output: perception,
                    request: perceptionRequest,
                    deviceID: deviceID,
                    token: token,
                    mutationSequence: priorMutationSequence,
                    clock: clock,
                    idGenerator: idGenerator,
                    applicationContext: applicationContext,
                )
            }
            let initialBaseline = try await needsPerceptionBaseline ? captureBaseline() : nil
            let platformRequest: PlatformInputActionRequest
            // What the action is grounded on and its effect is compared with: the initial read, or the
            // screen left after the keyboard over the target closed.
            let groundingBaseline: PerceptionSnapshot?
            if case .element = request.action {
                guard let applicationID else {
                    throw TrailError(
                        code: .applicationNotForeground,
                        message: "Semantic input did not resolve an application.",
                    )
                }
                if !groundsInRuntime {
                    // The platform resolves the query on its own surface.
                    platformRequest = try Self.ungroundedPlatformRequest(
                        request,
                        applicationID: applicationID,
                    )
                    groundingBaseline = initialBaseline
                } else {
                    guard let initialBaseline else {
                        throw TrailError(
                            code: .capabilityUnavailable,
                            message: "Element Input requires Perception output for grounding.",
                        )
                    }
                    if let keyboardInput = input as? any KeyboardDismissingInput {
                        let dismissal = KeyboardDismissal(
                            input: keyboardInput,
                            deadline: deadline,
                            clock: clock,
                            willDismiss: {
                                if let focus { try await focus.check() }
                            },
                            capture: { try await captureBaseline() ?? initialBaseline },
                        )
                        let result = try await dismissal.ground(in: initialBaseline) {
                            try Self.groundedPlatformRequest(request, applicationID: applicationID, in: $0)
                        }
                        platformRequest = result.grounded
                        groundingBaseline = result.snapshot
                    } else {
                        platformRequest = try Self.groundedPlatformRequest(
                            request,
                            applicationID: applicationID,
                            in: initialBaseline,
                        )
                        groundingBaseline = initialBaseline
                    }
                }
            } else {
                platformRequest = Self.platformRequest(for: request)
                groundingBaseline = initialBaseline
            }
            let semanticBaseline = request.completion.signal.includesSemantic
                ? groundingBaseline
                : nil
            // The baseline the visual signal compares against is read before anything is sent. A
            // device whose sample takes longer than the wait can afford (a screenshot over USB)
            // never gets a baseline (it may take half the wait): with a semantic signal beside it
            // the wait goes on without the visual one, and without it nothing was sent, so the
            // action fails untouched.
            let visualBaseline: VisualObservation?
            let settleSubscription: (any PlatformVisualObservationSubscription)?
            let settlePolicy: InputCompletionPolicy
            if let visualSubscription {
                do {
                    visualBaseline = try await Self.makeVisualObservation(
                        sample: Self.latestVisualSample(
                            from: visualSubscription,
                            deadline: Self.visualBaselineDeadline(now: clock.now(), deadline: deadline),
                            clock: clock,
                        ),
                        deviceID: deviceID,
                        token: token,
                        mutationSequence: priorMutationSequence,
                    )
                    settleSubscription = visualSubscription
                    settlePolicy = request.completion
                } catch let error as TrailError where error.code == .timeout {
                    guard let semanticOnly = request.completion.droppingVisualSignal() else {
                        throw error.beforeDispatch().generationIntact()
                    }
                    RuntimeLog.debug(
                        category: "synchronization",
                        "visual_baseline_unavailable continuing=semantic"
                    )
                    visualBaseline = nil
                    settleSubscription = nil
                    settlePolicy = semanticOnly
                }
            } else {
                visualBaseline = nil
                settleSubscription = nil
                settlePolicy = request.completion
            }
            let groundingFinishedAt = clock.now()
            guard groundingFinishedAt < deadline else {
                throw TrailError(
                    code: .timeout,
                    message: "The synchronized action exhausted its deadline before dispatch.",
                )
            }
            try await focus?.check()
            if case let .physical(action) = request.action {
                Self.publishTouch(
                    action,
                    actionID: request.actionID,
                    origin: touchOrigin,
                    originLeaseID: lease.leaseID,
                    hub: touchHub
                )
            }
            var dispatches: [PerformedDispatch] = []
            let platformStartedAt = clock.now()
            let platform = try await Self.performElementMatchingInput(
                platformRequest,
                focus: focus,
                request: request,
                applicationID: applicationID,
                groundingBaseline: groundingBaseline,
                input: input,
                perception: perception,
                perceptionRequest: perceptionRequest,
                deviceID: deviceID,
                token: token,
                mutationSequence: priorMutationSequence,
                clock: clock,
                idGenerator: idGenerator,
            )
            dispatches.append(PerformedDispatch(startedAt: platformStartedAt, touches: platform.touches))
            Self.publishPerformedTouches(
                platform.touches,
                action: request.action,
                actionID: request.actionID,
                origin: touchOrigin,
                originLeaseID: lease.leaseID,
                hub: touchHub
            )
            var synchronization: SynchronizationResult? = nil
            if request.completion.mode != .dispatch {
                let settleStartedAt = clock.now()
                do {
                    let observe: @Sendable () async throws
                        -> SynchronizationEngine.ObservationSet = {
                        let semantic: PerceptionSnapshot? = if request.completion.signal.includesSemantic,
                                                               let perception,
                                                               let perceptionRequest
                        {
                            try await Self.capturePerceptionSnapshot(
                                output: perception,
                                request: perceptionRequest,
                                deviceID: deviceID,
                                token: token,
                                mutationSequence: mutationSequence,
                                clock: clock,
                                idGenerator: idGenerator,
                                applicationContext: applicationContext,
                            )
                        } else {
                            nil
                        }
                        let currentVisual: VisualObservation? = if let settleSubscription {
                            try await Self.makeVisualObservation(
                                sample: Self.latestVisualSample(
                                    from: settleSubscription,
                                    deadline: deadline,
                                    clock: clock,
                                ),
                                deviceID: deviceID,
                                token: token,
                                mutationSequence: mutationSequence,
                            )
                        } else {
                            nil
                        }
                        return SynchronizationEngine.ObservationSet(
                            semantic: semantic,
                            visual: currentVisual,
                        )
                    }
                    synchronization = try await SynchronizationEngine.observeSignals(
                        policy: settlePolicy,
                        semanticBaseline: semanticBaseline,
                        visualBaseline: visualBaseline,
                        deadline: deadline,
                        clock: clock,
                        expectsApplicationToLeave: Self.expectsApplicationToLeave(request.action),
                        capture: observe,
                    )
                } catch is CancellationError {
                    // Only retirement cancels a running mutation (a caller's cancellation never
                    // does, see `cancelMutation`). The action was already dispatched and
                    // acknowledged: it happened. What it did to the screen can no longer be
                    // observed on this generation, so the receipt says so instead of the whole
                    // action failing as stale.
                    synchronization = Self.interruptedSynchronization(
                        policy: settlePolicy,
                        semanticBaseline: semanticBaseline,
                        visualBaseline: visualBaseline,
                        startedAt: settleStartedAt,
                        finishedAt: clock.now(),
                    )
                }
            }
            let editor: DirectedTextField?
            if case let .element(action) = platformRequest.action,
               let groundingBaseline, platformRequest.grounding != nil,
               platform.resolution?.target == action.target
            {
                editor = DirectedTextField(target: action.target, in: groundingBaseline)
            } else {
                editor = nil
            }
            var fillVerification: FillVerification? = nil
            if !Task.isCancelled,
               case let .element(.fill(_, query, text)) = request.action,
               case let .element(dispatched) = platformRequest.action
            {
                // After the settle, so a mask that rewrites the field asynchronously has had its
                // turn. A read-back that settles on a wrong value gets one more clear-and-insert
                // (`FillVerifier.maximumAttempts`); a second mismatch is reported.
                let readRequest = PlatformElementTextReadRequest(
                    applicationID: dispatched.applicationID,
                    target: dispatched.target,
                    query: query,
                    frameInScreenPoints: platform.resolution?.frameInScreenPoints,
                )
                var attempt = 1
                while true {
                    let readBack = try await Self.verifyFill(
                        expected: text,
                        canRetry: attempt < FillVerifier.maximumAttempts,
                        read: readRequest,
                        editor: editor,
                        applicationContext: applicationContext,
                        actionID: request.actionID,
                        input: input,
                        perception: perception,
                        deviceID: deviceID,
                        token: token,
                        mutationSequence: mutationSequence,
                        clock: clock,
                        idGenerator: idGenerator,
                    )
                    switch readBack {
                    case let .verified(verification):
                        fillVerification = verification.withAttempts(attempt)
                    case let .mismatch(observed, retryGrounding):
                        guard let retryGrounding,
                              !Task.isCancelled,
                              clock.now() < deadline
                        else {
                            throw FillVerifier.failure(
                                expected: text,
                                observed: observed,
                                actionID: request.actionID,
                                attempts: attempt,
                            )
                        }
                        attempt += 1
                        RuntimeLog.debug(
                            category: "input",
                            "Fill read-back settled on a different value; filling again. actionId=\(request.actionID, privacy: .id) attempt=\(attempt, privacy: .public) observedLength=\(observed.count, privacy: .private) expectedLength=\(text.count, privacy: .private)"
                        )
                        // Keep the original target even if the query named its old value.
                        let refillRequest = PlatformInputActionRequest(
                            actionID: request.actionID, action: platformRequest.action, grounding: retryGrounding
                        )
                        try await focus?.check()
                        let refillStartedAt = clock.now()
                        let refill = try await Self.performElementMatchingInput(
                            refillRequest,
                            focus: focus,
                            request: request,
                            applicationID: applicationID,
                            groundingBaseline: groundingBaseline,
                            input: input,
                            perception: perception,
                            perceptionRequest: perceptionRequest,
                            deviceID: deviceID,
                            token: token,
                            mutationSequence: mutationSequence,
                            clock: clock,
                            idGenerator: idGenerator,
                        )
                        guard refill.resolution?.target == dispatched.target else {
                            throw TrailError(code: .actionOutcomeUnknown,
                                             message: "Trail couldn’t verify which field changed. Check the screen before trying again.")
                        }
                        dispatches.append(PerformedDispatch(startedAt: refillStartedAt, touches: refill.touches))
                        Self.publishPerformedTouches(
                            refill.touches,
                            action: request.action,
                            actionID: "\(request.actionID)-refill\(attempt)",
                            origin: touchOrigin,
                            originLeaseID: lease.leaseID,
                            hub: touchHub
                        )
                        continue
                    }
                    break
                }
            }
            var typedField: TypedFieldReading? = nil
            if case .element(.type) = request.action, let editor {
                // The settle already read the screen after the last key: echo the field from that
                // read instead of asking the device again.
                typedField = TypedFieldReading.read(
                    field: editor,
                    synchronization: synchronization,
                )
            }
            return .input(InputExecutionResult(
                platform: platform,
                dispatches: dispatches,
                synchronization: synchronization,
                runtimeGroundingNanoseconds: Self.duration(
                    from: groundingStartedAt,
                    to: groundingFinishedAt,
                ),
                postActionFailureCode: synchronization?.failureContained == true
                    ? nil
                    : synchronization?.failureCode,
                fillVerification: fillVerification,
                typedField: typedField,
            ))
        }
        guard case let .input(result) = completion.value else {
            throw TrailError(
                code: .internal,
                message: "The Input mutation completed without an Input result.",
            )
        }
        recordPerformedTouches(result.dispatches, action: request.action, lease: lease)
        if case .physical(.back(bestEffort: true)) = request.action,
           result.synchronization?.changed != true,
           // Interrupted by retirement: the gesture was dispatched, its effect is unknown.
           result.synchronization?.failureCode != .sessionStale
        {
            throw TrailError(
                code: result.synchronization?.failureCode ?? .timeout,
                message: "The best-effort iOS Back gesture produced no observable change.",
                details: [.init(key: "actionId", value: request.actionID)],
            )
        }
        let total = Self.duration(from: completion.enqueuedAt, to: completion.finishedAt)
        let queue = Self.duration(from: completion.enqueuedAt, to: completion.startedAt)
        return ActionReceipt(
            actionID: request.actionID,
            deviceID: lease.token.deviceID,
            sessionID: completion.receipt.sessionID,
            generation: completion.receipt.generation,
            sequence: completion.receipt.sequence,
            action: request.action.summary,
            resolution: result.platform.resolution,
            timing: ActionTiming(
                queueNanoseconds: queue,
                resolutionNanoseconds: Self.addingDurations(
                    result.runtimeGroundingNanoseconds,
                    result.platform.resolutionNanoseconds,
                ),
                dispatchNanoseconds: result.platform.dispatchNanoseconds,
                totalNanoseconds: total,
            ),
            synchronization: result.synchronization,
            fillVerification: result.fillVerification,
            typedField: result.typedField,
        )
    }

    /// How long a fill's read-back keeps looking for the requested text before it settles on a
    /// mismatch. A controlled field (React Native) or a mask applies its value a few frames
    /// after the last key; reading once right away would call a correct field wrong. An app
    /// whose JavaScript lagged behind the keys replays them late, so a wrong value is only final
    /// once it stopped changing for `fillVerificationStableNanoseconds`.
    static let fillVerificationWindowNanoseconds: UInt64 = 3_000_000_000
    static let fillVerificationStableNanoseconds: UInt64 = 600_000_000
    static let fillVerificationIntervalNanoseconds: UInt64 = 150_000_000

    enum FillReadBack: Sendable, Equatable {
        case verified(FillVerification)
        /// The field settled on (or still held, at the window's end) this other value.
        case mismatch(String, retryGrounding: GroundedElement?)
    }

    /// The one fill verification, for every platform: read the same field again and classify.
    /// An exact match returns at once; a masked (`transformed`) value or a mismatch is returned
    /// once the field stopped changing for `fillVerificationStableNanoseconds`, or when the
    /// window ends.
    static func verifyFill(
        expected: String,
        canRetry: Bool,
        read request: PlatformElementTextReadRequest,
        editor: DirectedTextField?,
        applicationContext: SessionApplicationContext?,
        actionID: String,
        input: any InputConnection,
        perception: (any PerceptionOutputConnection)?,
        deviceID: DeviceID,
        token: GenerationToken,
        mutationSequence: UInt64,
        clock: any RuntimeClock,
        idGenerator: any RuntimeIDGenerator,
    ) async throws -> FillReadBack {
        guard let editor else {
            return .verified(.init(outcome: .unverifiable, unverifiableReason: .targetNotFound))
        }
        if request.target.role == .secureTextField {
            return .verified(.init(outcome: .unverifiable, unverifiableReason: .secureField))
        }
        let giveUpAt = clock.now() &+ fillVerificationWindowNanoseconds
        var lastObserved: String? = nil
        var lastChangedAt = clock.now()
        var settledMismatch: String?
        while true {
            let reading = await readFilledField(
                request,
                editor: editor,
                applicationContext: applicationContext,
                input: input,
                perception: perception,
                deviceID: deviceID,
                token: token,
                mutationSequence: mutationSequence,
                clock: clock,
                idGenerator: idGenerator,
            )
            switch reading {
            case let .notFound(cause):
                RuntimeLog.debug(
                    category: "input",
                    "Fill read-back could not find the field; actionId=\(actionID, privacy: .id) cause=\(cause, privacy: .private)"
                )
                return .verified(FillVerification(outcome: .unverifiable, unverifiableReason: .targetNotFound))
            case let .failed(cause):
                RuntimeLog.debug(
                    category: "input",
                    "Fill read-back failed; actionId=\(actionID, privacy: .id) cause=\(cause, privacy: .private)"
                )
                return .verified(FillVerification(outcome: .unverifiable, unverifiableReason: .unreadable))
            case let .read(element, snapshot):
                // An exact match (or an unreadable field) is final at once. A masked value and a
                // mismatch are final only once the field stopped changing: a mask rewrites in
                // steps (a mask hyphen lands after the digits, measured on a production iOS app), and a late
                // app re-render rewrites the keys.
                let classified = FillVerifier.classify(expected: expected, reading: FillVerifier.reading(of: element))
                let observed: String
                switch classified {
                case let .verified(verification) where verification.outcome != .transformed:
                    return .verified(verification)
                case let .verified(verification):
                    observed = verification.observedValue ?? ""
                case let .mismatch(text):
                    if let settledMismatch {
                        guard element.focused == true, !snapshot.elements.contains(where: {
                            $0.elementID != element.elementID && $0.focused == true && FillVerifier.isTextEntry($0.role)
                        }) else {
                            return .verified(.init(outcome: .unverifiable, unverifiableReason: .targetNotFound))
                        }
                        let grounding = text == settledMismatch
                            ? ElementQueryResolver.grounding(for: element, in: snapshot) : nil
                        return .mismatch(text, retryGrounding: grounding)
                    }
                    observed = text
                }
                let now = clock.now()
                if observed != lastObserved {
                    lastObserved = observed
                    lastChangedAt = now
                }
                if now >= giveUpAt || now &- lastChangedAt >= fillVerificationStableNanoseconds {
                    switch classified {
                    case let .verified(verification): return .verified(verification)
                    case .mismatch:
                        guard canRetry else { return .mismatch(observed, retryGrounding: nil) }
                        // Recheck identity, focus and the settled value on a fresh tree before writing again.
                        settledMismatch = observed
                        continue
                    }
                }
                try await clock.sleep(untilMonotonicNanoseconds: min(
                    giveUpAt,
                    now &+ fillVerificationIntervalNanoseconds,
                ))
            }
        }
    }

    private enum FilledFieldReading: Sendable {
        case read(PerceptionElement, PerceptionSnapshot)
        case notFound(String)
        case failed(String)
    }

    private static func readFilledField(
        _ request: PlatformElementTextReadRequest,
        editor: DirectedTextField,
        applicationContext: SessionApplicationContext?,
        input: any InputConnection,
        perception: (any PerceptionOutputConnection)?,
        deviceID: DeviceID,
        token: GenerationToken,
        mutationSequence: UInt64,
        clock: any RuntimeClock,
        idGenerator: any RuntimeIDGenerator,
    ) async -> FilledFieldReading {
        do {
            switch try await input.readElementText(request) {
            case .observed:
                // A value alone cannot identify the field that supplied it.
                return .failed("unbound_reading")
            case .viaPerception:
                guard let perception else { return .failed("perception_unavailable") }
                let snapshot = try await capturePerceptionSnapshot(
                    output: perception,
                    request: PerceptionRequest(applicationID: request.applicationID),
                    deviceID: deviceID,
                    token: token,
                    mutationSequence: mutationSequence,
                    clock: clock,
                    idGenerator: idGenerator,
                    applicationContext: applicationContext,
                )
                guard let element = editor.locate(in: snapshot) else {
                    return .notFound("perception_\(snapshot.snapshotID)")
                }
                return .read(element, snapshot)
            }
        } catch let error as TrailError where error.code == .targetNotFound {
            return .notFound(error.code.rawValue)
        } catch {
            return .failed((error as? TrailError)?.code.rawValue ?? String(describing: type(of: error)))
        }
    }

    func performInteractivePointer(
        _ event: InteractivePointerEvent,
        lease: LeaseIdentity
    ) async throws {
        let input = try inputConnection(lease: lease)
        recordVideoPointer(event, lease: lease)
        let touchOrigin = self.touchOrigin(lease: lease)
        let touchHub = touchHub
        _ = try await enqueueMutation(
            lease: lease,
            label: "input.pointer.\(event.phase.rawValue)",
            retireOnStructuralFailure: true
        ) { _, _ in
            if let touchOrigin {
                // The other mirrors follow the pointer live; the one that sent it draws its own.
                // One event per frame, with every finger and its own phase.
                touchHub.publish(
                    .pointer(ScreenTouchPointer(
                        gestureID: event.gestureID,
                        contacts: event.contacts,
                        driver: touchOrigin.driver,
                        author: touchOrigin.author
                    )),
                    originLeaseID: lease.leaseID
                )
            }
            try await input.performInteractivePointer(event)
            return .none
        }
    }

    func performHardwareButton(
        _ button: HardwareButton,
        phase: HardwareButtonPhase,
        lease: LeaseIdentity
    ) async throws {
        let input = try inputConnection(lease: lease)
        _ = try await enqueueMutation(
            lease: lease,
            label: "input.button.\(button.rawValue).\(phase.rawValue)",
            retireOnStructuralFailure: true
        ) { _, _ in
            try await input.performHardwareButton(button, phase: phase)
            return .none
        }
    }

    func waitForSynchronization(
        _ request: SynchronizationWaitRequest,
        lease: LeaseIdentity,
    ) async throws -> SynchronizationResult {
        try validate(lease: lease)
        // An image-only provider can observe the whole display without an app context.
        // Any app, semantic baseline or selection still requires a resolved target.
        let focus: ApplicationFocus?
        if request.policy.signal == .visual, request.applicationID == nil, request.baseline == nil,
           ready?.applicationContext == nil, selections[lease.selection] == nil {
            focus = nil
        } else {
            focus = try await operationFocus(request.applicationID, reading: false, lease: lease)
        }
        let deadline = runtimeDeadline(after: request.policy.timeoutNanoseconds, clock: clock)
        if let reference = request.baseline, let focus {
            try validate(reference: reference, applicationID: focus.identifier, lease: lease)
        }
        if let reference = request.visualBaseline {
            try validate(reference: reference, lease: lease)
        }

        let semanticRequest: PerceptionRequest? = if request.policy.signal.includesSemantic, let focus {
            try PerceptionRequest(applicationID: focus.identifier)
        } else {
            nil
        }
        let semanticBaseline: PerceptionSnapshot? = if let semanticRequest {
            try await capturePerceptionSnapshot(semanticRequest, lease: lease)
        } else {
            nil
        }
        if let reference = request.baseline,
           semanticBaseline?.semanticFingerprint != reference.semanticFingerprint
        {
            throw observationStaleError(reason: "baseline_fingerprint_changed")
        }

        let visualConnection = request.policy.signal.includesVisual
            ? try visualOutput(lease: lease).2
            : nil
        let visualSubscription = try await visualConnection?.openVisualObservation()
        defer { visualSubscription?.cancel() }
        let visualBaseline: VisualObservation? = if let visualSubscription {
            try await Self.makeVisualObservation(
                sample: Self.latestVisualSample(
                    from: visualSubscription,
                    deadline: deadline,
                    clock: clock,
                ),
                deviceID: deviceID,
                token: lease.token,
                mutationSequence: lastStartedMutationSequence,
            )
        } else {
            nil
        }
        if let reference = request.visualBaseline,
           visualBaseline?.fingerprint != reference.fingerprint
        {
            throw observationStaleError(reason: "visual_baseline_fingerprint_changed")
        }

        try await focus?.check()
        let observe: @Sendable () async throws
            -> SynchronizationEngine.ObservationSet = {
            try await focus?.check()
            let semantic: PerceptionSnapshot? = if let semanticRequest {
                try await self.capturePerceptionSnapshot(semanticRequest, lease: lease)
            } else {
                nil
            }
            let visual: VisualObservation?
            if let visualSubscription {
                let sample = try await Self.latestVisualSample(
                    from: visualSubscription,
                    deadline: deadline,
                    clock: self.clock,
                )
                visual = await Self.makeVisualObservation(
                    sample: sample,
                    deviceID: self.deviceID,
                    token: lease.token,
                    mutationSequence: self.lastStartedMutationSequenceValue(),
                )
            } else {
                visual = nil
            }
            try await focus?.check()
            return SynchronizationEngine.ObservationSet(semantic: semantic, visual: visual)
        }
        return try await SynchronizationEngine.observeSignals(
            policy: request.policy,
            semanticBaseline: semanticBaseline,
            semanticBaselineReference: request.baseline,
            visualBaseline: visualBaseline,
            visualBaselineReference: request.visualBaseline,
            deadline: deadline,
            clock: clock,
            // A settled wait with no baseline from the caller answers "is the screen still?":
            // the baseline taken here is just the first read, so no change is owed to it.
            requiresChange: request.policy.mode != .settled
                || request.baseline != nil
                || request.visualBaseline != nil,
            capture: observe,
        )
    }

    private func lastStartedMutationSequenceValue() -> UInt64 {
        lastStartedMutationSequence
    }

    private func performDispatchInput(
        _ request: InputActionRequest,
        focus: ApplicationFocus?,
        lease: LeaseIdentity,
    ) async throws -> ActionReceipt {
        let input = try inputConnection(lease: lease)
        let touchOrigin = self.touchOrigin(lease: lease)
        let touchHub = touchHub
        let clock = clock
        let completion = try await enqueueMutation(
            lease: lease,
            label: "input.\(request.action.summary.kind.rawValue)",
            retireOnStructuralFailure: true,
        ) { _, _ in
            try await focus?.check()
            if case let .physical(action) = request.action {
                Self.publishTouch(
                    action,
                    actionID: request.actionID,
                    origin: touchOrigin,
                    originLeaseID: lease.leaseID,
                    hub: touchHub
                )
            }
            let platformStartedAt = clock.now()
            let platform = try await input.performInput(Self.platformRequest(for: request))
            Self.publishPerformedTouches(
                platform.touches,
                action: request.action,
                actionID: request.actionID,
                origin: touchOrigin,
                originLeaseID: lease.leaseID,
                hub: touchHub
            )
            return .input(InputExecutionResult(
                platform: platform,
                dispatches: [PerformedDispatch(startedAt: platformStartedAt, touches: platform.touches)],
                synchronization: nil,
                runtimeGroundingNanoseconds: 0,
                postActionFailureCode: nil,
            ))
        }
        guard case let .input(result) = completion.value else {
            throw TrailError(
                code: .internal,
                message: "The Input mutation completed without an Input result.",
            )
        }
        recordPerformedTouches(result.dispatches, action: request.action, lease: lease)
        let total = Self.duration(from: completion.enqueuedAt, to: completion.finishedAt)
        let queue = Self.duration(from: completion.enqueuedAt, to: completion.startedAt)
        return ActionReceipt(
            actionID: request.actionID,
            deviceID: lease.token.deviceID,
            sessionID: completion.receipt.sessionID,
            generation: completion.receipt.generation,
            sequence: completion.receipt.sequence,
            action: request.action.summary,
            resolution: result.platform.resolution,
            timing: ActionTiming(
                queueNanoseconds: queue,
                resolutionNanoseconds: result.platform.resolutionNanoseconds,
                dispatchNanoseconds: result.platform.dispatchNanoseconds,
                totalNanoseconds: total,
            ),
        )
    }

    private func enqueueMutation(
        lease: LeaseIdentity,
        label: String,
        retireOnStructuralFailure: Bool,
        operation: @Sendable @escaping (UInt64, UInt64) async throws -> SessionMutationValue,
    ) async throws -> SessionMutationCompletion {
        guard !label.isEmpty else {
            throw TrailError(code: .invalidArgument, message: "Mutation label must not be empty.")
        }
        try validate(lease: lease)
        try Task.checkCancellation()
        nextMutationSequence &+= 1
        let sequence = nextMutationSequence
        let enqueuedAt = clock.now()
        let confirmed = SessionCallConfirmation.isConfirmed

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                mutationQueue.append(
                    PendingMutation(
                        sequence: sequence,
                        lease: lease,
                        label: label,
                        enqueuedAt: enqueuedAt,
                        retireOnStructuralFailure: retireOnStructuralFailure,
                        confirmed: confirmed,
                        operation: operation,
                        continuation: continuation,
                    ),
                )
                startNextMutationIfNeeded()
            }
        } onCancel: {
            Task { await self.cancelMutation(sequence: sequence) }
        }
    }

    func retireIfIdle(at now: UInt64) {
        guard phase == .ready,
              let context = ready,
              context.leases.isEmpty,
              let idleSince = context.idleSince,
              now >= idleSince,
              now - idleSince >= policy.idleRetentionNanoseconds
        else {
            return
        }
        beginRetirement(
            reason: TrailError(code: .cancelled, message: "The idle Session was retired."),
            correlationID: idGenerator.makeID(prefix: "correlation"),
            terminalReason: .idleRetentionExpired,
        )
    }

    func snapshot() -> SessionSnapshot? {
        switch phase {
        case .vacant, .closed:
            nil
        case .creating:
            creation.map {
                SessionSnapshot(
                    deviceID: deviceID,
                    sessionID: $0.planned.sessionID,
                    daemonBootID: daemonBootID,
                    generation: $0.planned.ordinal,
                    bootIdentity: nil,
                    state: .creating,
                    readiness: .probing,
                    owners: [],
                    claims: [],
                    refcount: 0,
                    health: .unknown,
                    createdMonotonicNanoseconds: $0.planned.createdAt,
                    idleSinceMonotonicNanoseconds: nil,
                    lastFailure: lastFailure?.code,
                    staleReleaseCount: staleReleaseCount,
                    passiveCompanions: 0,
                )
            }
        case .ready:
            ready.map { context in
                SessionSnapshot(
                    deviceID: deviceID,
                    sessionID: context.token.sessionID,
                    daemonBootID: daemonBootID,
                    generation: context.token.ordinal,
                    bootIdentity: context.token.bootIdentity,
                    state: .ready,
                    readiness: .ready,
                    owners: context.leases.values.map(\.owner).sorted { $0.ownerID < $1.ownerID },
                    claims: context.claims.values.map {
                        SessionClaimSnapshot(
                            claimID: $0.claimID,
                            kind: $0.kind,
                            ownerID: $0.ownerID,
                        )
                    }.sorted { $0.claimID < $1.claimID },
                    refcount: context.leases.count,
                    health: context.health,
                    createdMonotonicNanoseconds: context.createdAt,
                    idleSinceMonotonicNanoseconds: context.idleSince,
                    lastFailure: lastFailure?.code,
                    staleReleaseCount: staleReleaseCount,
                    passiveCompanions: generationHub.companionCount(deviceID: deviceID),
                )
            }
        case .retiring:
            retirement.map {
                SessionSnapshot(
                    deviceID: deviceID,
                    sessionID: $0.token.sessionID,
                    daemonBootID: daemonBootID,
                    generation: $0.token.ordinal,
                    bootIdentity: $0.token.bootIdentity,
                    state: .retiring,
                    readiness: .failed,
                    owners: [],
                    claims: [],
                    refcount: 0,
                    health: .degraded,
                    createdMonotonicNanoseconds: $0.createdAt,
                    idleSinceMonotonicNanoseconds: $0.startedAt,
                    lastFailure: lastFailure?.code,
                    staleReleaseCount: staleReleaseCount,
                    passiveCompanions: 0,
                )
            }
        case .quarantined:
            quarantine.map {
                SessionSnapshot(
                    deviceID: deviceID,
                    sessionID: $0.planned.sessionID,
                    daemonBootID: daemonBootID,
                    generation: $0.planned.ordinal,
                    bootIdentity: $0.token?.bootIdentity,
                    state: .quarantined,
                    readiness: .failed,
                    owners: [],
                    claims: [],
                    refcount: 0,
                    health: .failed,
                    createdMonotonicNanoseconds: $0.planned.createdAt,
                    idleSinceMonotonicNanoseconds: nil,
                    lastFailure: $0.failure.code,
                    staleReleaseCount: staleReleaseCount,
                    passiveCompanions: 0,
                )
            }
        }
    }

    func shutdown(
        error: TrailError = TrailError(
            code: .daemonUnavailable,
            message: "The daemon is shutting down."
        ),
        terminalReason: RuntimeLifecycleTerminalReason = .daemonShutdown
    ) async -> [CleanupFailure] {
        if phase == .closed {
            return cleanupFailures
        }
        shutdownRequested = true
        shutdownError = error
        shutdownTerminalReason = terminalReason

        if phase == .creating, var context = creation {
            context.acceptsWaiters = false
            context.task?.cancel()
            for waiter in context.waiters.values {
                waiter.continuation.resume(throwing: error)
            }
            context.waiters.removeAll()
            creation = context
        }

        if phase == .ready, ready?.leases.isEmpty == false {
            let ownerDrainDeadline = runtimeDeadline(
                after: policy.shutdownOwnerDrainNanoseconds,
                clock: clock,
            )
            switch await withRuntimeDeadline(
                until: ownerDrainDeadline,
                clock: clock,
                operation: { await self.waitForOwnersToDrain() },
            ) {
            case .completed:
                break
            case .timedOut:
                cleanupFailures.append(
                    CleanupFailure(
                        resource: deviceID.rawValue,
                        code: .timeout,
                        message: "Session owners did not drain before shutdown.",
                    ),
                )
            }
        }

        let teardownDeadline = runtimeDeadline(
            after: policy.shutdownSlotTeardownNanoseconds,
            clock: clock,
        )

        if phase == .creating, let task = creation?.task {
            switch await withRuntimeDeadline(
                until: teardownDeadline,
                clock: clock,
                operation: { await task.value },
            ) {
            case .completed:
                break
            case .timedOut:
                task.cancel()
                cleanupFailures.append(slotTeardownTimeoutFailure())
                await closeForShutdown()
                return cleanupFailures
            }
        }

        if phase == .ready {
            beginRetirement(
                reason: error,
                correlationID: idGenerator.makeID(prefix: "correlation"),
                terminalReason: terminalReason,
                noLaterThan: teardownDeadline,
            )
        }
        if phase == .retiring, let context = retirement, let task = context.task {
            if context.deadline <= teardownDeadline {
                await task.value
            } else {
                switch await withRuntimeDeadline(
                    until: teardownDeadline,
                    clock: clock,
                    operation: { await task.value },
                ) {
                case .completed:
                    break
                case .timedOut:
                    task.cancel()
                    await task.value
                    cleanupFailures.append(slotTeardownTimeoutFailure())
                    await closeForShutdown()
                    return cleanupFailures
                }
            }
        }
        if phase == .quarantined {
            if let recoveryTask = quarantine?.recoveryTask,
               let recoveryDeadline = quarantine?.recoveryDeadline
            {
                if recoveryDeadline <= teardownDeadline {
                    await recoveryTask.value
                } else {
                    switch await withRuntimeDeadline(
                        until: teardownDeadline,
                        clock: clock,
                        operation: { await recoveryTask.value },
                    ) {
                    case .completed:
                        break
                    case .timedOut:
                        recoveryTask.cancel()
                        cleanupFailures.append(slotTeardownTimeoutFailure())
                        await closeForShutdown()
                        return cleanupFailures
                    }
                }
            }

            if phase == .quarantined {
                let adapter = adapter
                let deviceID = deviceID
                switch await withRuntimeDeadline(
                    until: teardownDeadline,
                    clock: clock,
                    operation: { await adapter.recoverSessionAbsence(for: deviceID) },
                ) {
                case let .completed(report):
                    cleanupFailures.append(contentsOf: report.failures)
                    if !report.resourceAbsenceProven {
                        cleanupFailures.append(
                            CleanupFailure(
                                resource: deviceID.rawValue,
                                code: .runnerUnavailable,
                                message: "Shutdown could not prove that quarantined resources are absent.",
                            ),
                        )
                    }
                case .timedOut:
                    cleanupFailures.append(slotTeardownTimeoutFailure())
                }
            }
        }

        if phase != .closed, clock.now() >= teardownDeadline {
            let timeout = slotTeardownTimeoutFailure()
            if !cleanupFailures.contains(timeout) {
                cleanupFailures.append(
                    timeout,
                )
            }
        }

        await closeForShutdown()
        return cleanupFailures
    }

    private func waitForOwnersToDrain() async {
        guard phase == .ready, ready?.leases.isEmpty == false, !Task.isCancelled else {
            return
        }

        let waiterID = idGenerator.makeID(prefix: "owner-drain")
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard phase == .ready,
                      ready?.leases.isEmpty == false,
                      !Task.isCancelled
                else {
                    continuation.resume()
                    return
                }
                ownerDrainWaiters[waiterID] = OwnerDrainWaiter(continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelOwnerDrainWaiter(waiterID) }
        }
    }

    private func cancelOwnerDrainWaiter(_ waiterID: String) {
        guard let waiter = ownerDrainWaiters.removeValue(forKey: waiterID) else { return }
        waiter.continuation.resume()
    }

    private func resumeOwnerDrainWaiters() {
        let waiters = ownerDrainWaiters.values
        ownerDrainWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume()
        }
    }

    private func slotTeardownTimeoutFailure() -> CleanupFailure {
        CleanupFailure(
            resource: deviceID.rawValue,
            code: .timeout,
            message: "Session slot teardown exceeded its shutdown deadline.",
        )
    }

    private func closeForShutdown() async {
        let shutdownError = self.shutdownError ?? TrailError(
            code: .daemonUnavailable,
            message: "The daemon is shut down."
        )
        if let context = creation {
            context.task?.cancel()
            for waiter in context.waiters.values {
                waiter.continuation.resume(throwing: shutdownError)
            }
        }
        retirement?.task?.cancel()
        quarantine?.recoveryTask?.cancel()

        if let applicationContext = ready?.applicationContext {
            await applicationContext.stop()
        }
        if phase != .closed {
            let identity = currentLifecycleIdentity()
            transition(
                to: .closed,
                sessionID: identity.sessionID,
                generation: identity.generation,
                correlationID: currentLifecycleCorrelationID(),
                terminal: RuntimeLifecycleTerminal(
                    reason: shutdownTerminalReason,
                    errorCode: cleanupFailures.first?.code,
                    causeCodes: cleanupFailures.map(\.code),
                ),
            )
        }
        ready = nil
        creation = nil
        retirement = nil
        quarantine = nil
        retiredLeases.removeAll(keepingCapacity: false)
        deferredInvalidation = nil
        deferredRouteRetirement = nil
        finiteOperationLeases.removeAll()
        failTransitionWaiters(with: shutdownError)
        resumeOwnerDrainWaiters()
        cancelAllMutations(with: staleSessionError())
    }

    func invalidate(reason: TrailError) {
        switch phase {
        case .ready:
            beginRetirement(
                reason: reason,
                correlationID: idGenerator.makeID(prefix: "correlation"),
                terminalReason: Self.terminalReason(for: reason),
            )
        case .creating:
            guard var context = creation else { return }
            lastFailure = reason
            context.acceptsWaiters = false
            context.task?.cancel()
            for waiter in context.waiters.values {
                waiter.continuation.resume(throwing: reason)
            }
            context.waiters.removeAll()
            creation = context
        case .vacant, .retiring, .quarantined, .closed:
            lastFailure = reason
        }
    }

    /// Ends the live generation because a better route of the same device is usable (the cable
    /// plugged in under a Wi-Fi Session) so the next lease opens on it. Only a `.ready` Session
    /// moves; while an input mutation runs or waits the retirement is remembered and applied when
    /// they drain. Observation and stream leases do not hold it back: they are long-lived and
    /// reconnect on their own.
    func retireForPreferredRoute(reason: TrailError) {
        guard phase == .ready else { return }
        guard isIdleForRouteMove else {
            if deferredRouteRetirement == nil { deferredRouteRetirement = reason }
            return
        }
        invalidate(reason: reason)
    }

    /// Marks `lease` as carrying one finite operation until it is released: a route move waits for it.
    func markFiniteOperation(lease: LeaseIdentity) {
        guard phase == .ready, let context = ready, context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else { return }
        finiteOperationLeases.insert(lease.leaseID)
        usageChanged()
    }

    private var isIdleForRouteMove: Bool {
        runningMutation == nil && mutationQueue.isEmpty && finiteOperationLeases.isEmpty
    }

    /// Applies a remembered preferred-route retirement once no mutation runs or waits and no finite
    /// operation is in flight.
    private func applyDeferredRouteRetirementIfIdle() {
        guard let reason = deferredRouteRetirement, phase == .ready, isIdleForRouteMove else { return }
        deferredRouteRetirement = nil
        invalidate(reason: reason)
    }

    func invalidate(reason: TrailError, lease: LeaseIdentity) {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil || runningMutation?.item.lease == lease
        else {
            return
        }
        if runningMutation?.item.lease == lease {
            if deferredInvalidation == nil {
                deferredInvalidation = DeferredInvalidation(lease: lease, reason: reason)
            }
            return
        }
        invalidate(reason: reason)
    }

    private func enqueueCreation(owner: SessionOwnerRequest) async throws -> LeaseGrant {
        let waiterID = idGenerator.makeID(prefix: "waiter")
        let ownerID = idGenerator.makeID(prefix: "owner")
        let requestedAt = clock.now()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if phase == .vacant {
                    startCreation(
                        correlationID: owner.correlationID,
                        initiatingOwner: RuntimeLifecycleOwnerContext(
                            ownerID: ownerID,
                            clientKind: owner.clientKind,
                        ),
                    )
                }
                guard phase == .creating,
                      var context = creation,
                      context.acceptsWaiters
                else {
                    continuation.resume(throwing: staleSessionError())
                    return
                }
                context.waiters[waiterID] = CreationWaiter(
                    owner: owner,
                    ownerID: ownerID,
                    requestedAt: requestedAt,
                    continuation: continuation,
                )
                creation = context
            }
        } onCancel: {
            Task { await self.cancelCreationWaiter(waiterID) }
        }
    }

    private func startCreation(
        correlationID: String,
        initiatingOwner: RuntimeLifecycleOwnerContext,
    ) {
        precondition(phase == .vacant)
        nextGeneration &+= 1
        let planned = PlannedGeneration(
            attemptID: idGenerator.makeID(prefix: "attempt"),
            sessionID: idGenerator.makeID(prefix: "session"),
            ordinal: nextGeneration,
            createdAt: clock.now(),
            correlationID: correlationID,
            initiatingOwner: initiatingOwner,
        )
        creation = CreationContext(
            planned: planned,
            acceptsWaiters: true,
            waiters: [:],
            task: nil,
        )
        transition(
            to: .creating,
            sessionID: planned.sessionID,
            generation: planned.ordinal,
            correlationID: correlationID,
            owner: initiatingOwner,
        )

        let adapter = adapter
        let deviceID = deviceID
        let daemonBootID = daemonBootID
        let policy = policy
        let clock = clock
        let restore = restore
        let deviceReturned = deviceLeftSinceLastGeneration
        deviceLeftSinceLastGeneration = false
        let bindingContext: @Sendable (GenerationToken) -> SessionConnectionContext = { [weak self] token in
            self?.sessionConnectionContext(for: token) ?? SessionConnectionContext(
                selectedApplicationID: { nil },
                requireConfirmation: { throw TrailError.confirmationRequired($0) }
            )
        }
        let task = Task { [weak self] in
            if deviceReturned { await adapter.deviceReturned(deviceID) }
            let outcome = await Self.buildSession(
                adapter: adapter,
                deviceID: deviceID,
                daemonBootID: daemonBootID,
                planned: planned,
                policy: policy,
                clock: clock,
                restore: restore,
                bindingContext: bindingContext,
            )
            await self?.finishCreation(attemptID: planned.attemptID, outcome: outcome)
        }
        creation?.task = task
    }

    private static func buildSession(
        adapter: any SessionAdapter,
        deviceID: DeviceID,
        daemonBootID: String,
        planned: PlannedGeneration,
        policy: RuntimePolicy,
        clock: any RuntimeClock,
        restore: DeviceRestoreCoordinator,
        bindingContext: @Sendable (GenerationToken) -> SessionConnectionContext,
    ) async -> CreationOutcome {
        let device: DeviceDescriptor
        do {
            try Task.checkCancellation()
            device = try await adapter.resolveDevice(deviceID)
            try Task.checkCancellation()
            guard device.observedState == .started,
                  let bootIdentity = device.bootIdentity
            else {
                return .failure(
                    error: TrailError(
                        code: .deviceNotReady,
                        message: "The selected device is not already started.",
                        retryable: true,
                        details: [.init(key: "deviceId", value: deviceID.rawValue)],
                    ),
                    absenceProven: true,
                    cleanupFailures: [],
                )
            }

            let token = GenerationToken(
                daemonBootID: daemonBootID,
                deviceID: deviceID,
                bootIdentity: bootIdentity,
                ordinal: planned.ordinal,
                sessionID: planned.sessionID,
            )

            let connection: any DeviceSessionConnection
            do {
                connection = try await adapter.createSession(
                    for: device,
                    token: token,
                    policy: policy,
                )
            } catch let failure as SessionSetupFailure {
                return .failure(
                    error: failure.error,
                    absenceProven: failure.resourceAbsenceProven,
                    cleanupFailures: [],
                )
            } catch {
                return .failure(
                    error: publicError(
                        error,
                        fallback: .runnerUnavailable,
                        message: "The adapter could not create a Session.",
                    ),
                    absenceProven: false,
                    cleanupFailures: [],
                )
            }

            do {
                try Task.checkCancellation()
                // Platform policy that needs the Session (app under test, confirmation); closures
                // answer for this generation only and do not keep the slot alive.
                (connection as? any SessionContextBindingConnection)?.bindSession(bindingContext(token))
                try await connection.confirmLeaseReadiness()
                try Task.checkCancellation()
                // Before the Session is published: what a dead daemon, an earlier Session
                // that could not undo, or a device that vanished left behind.
                if let restoring = connection as? any DeviceRestoring {
                    await restore.apply(.acquisition(sessionID: token.sessionID), to: restoring)
                }
                return .success(token: token, connection: connection, device: device)
            } catch {
                let report = await shutdownConnection(
                    connection,
                    token: token,
                    deadline: runtimeDeadline(
                        after: policy.retirementDeadlineNanoseconds,
                        clock: clock,
                    ),
                    clock: clock,
                )
                return .failure(
                    error: publicError(
                        error,
                        fallback: .runnerUnavailable,
                        message: "The new Session failed its functional readiness ping.",
                    ),
                    absenceProven: report.resourceAbsenceProven,
                    cleanupFailures: report.failures,
                )
            }
        } catch is CancellationError {
            return .failure(
                error: TrailError(code: .cancelled, message: "Session creation was cancelled."),
                absenceProven: true,
                cleanupFailures: [],
            )
        } catch {
            return .failure(
                error: publicError(
                    error,
                    fallback: .deviceNotReady,
                    message: "The selected device could not be revalidated.",
                ),
                absenceProven: true,
                cleanupFailures: [],
            )
        }
    }

    /// The waiters of a creation attempt as they stand now, which an invalidation may have
    /// answered and removed since the attempt was read.
    private func currentCreationWaiters(attemptID: String) -> [CreationWaiter] {
        guard let creation, creation.planned.attemptID == attemptID else { return [] }
        return Array(creation.waiters.values)
    }

    private func finishCreation(attemptID: String, outcome: CreationOutcome) async {
        guard phase == .creating,
              let context = creation,
              context.planned.attemptID == attemptID
        else {
            if case let .success(token, connection, _) = outcome {
                let report = await Self.shutdownConnection(
                    connection,
                    token: token,
                    deadline: runtimeDeadline(
                        after: policy.retirementDeadlineNanoseconds,
                        clock: clock,
                    ),
                    clock: clock,
                )
                if phase != .closed {
                    cleanupFailures.append(contentsOf: report.failures)
                }
            }
            return
        }

        switch outcome {
        case let .success(token, connection, _):
            if shutdownRequested || context.waiters.isEmpty || !context.acceptsWaiters {
                let error = shutdownRequested
                    ? shutdownError ?? TrailError(
                        code: .daemonUnavailable,
                        message: "The daemon is shutting down."
                    )
                    : TrailError(code: .cancelled, message: "All Session waiters cancelled.")
                for waiter in context.waiters.values {
                    waiter.continuation.resume(throwing: error)
                }
                creation = nil
                startRetirement(
                    token: token,
                    connection: connection,
                    createdAt: context.planned.createdAt,
                    reason: error,
                    correlationID: context.planned.correlationID,
                    terminalReason: shutdownRequested ? shutdownTerminalReason : .cancelled,
                )
                return
            }

            let applicationContext: SessionApplicationContext?
            if let provider = connection as? any ApplicationContextConnection {
                let contextActor = SessionApplicationContext(
                    connection: provider,
                    clock: clock,
                    heartbeatIntervalNanoseconds: policy.applicationContextHeartbeatNanoseconds,
                    degradedIntervalNanoseconds: policy.applicationContextDegradedPollNanoseconds,
                    degradedCeilingNanoseconds: policy.applicationContextDegradedCeilingNanoseconds
                )
                do {
                    await contextActor.restoreSelections(selections)
                    try await contextActor.start()
                    applicationContext = contextActor
                } catch {
                    let failure = Self.publicError(
                        error,
                        fallback: .hostTransportUnavailable,
                        message: "The Session could not bootstrap application context.",
                    )
                    // The waiters as they are now: an invalidation during the start answered
                    // and removed its own.
                    for waiter in currentCreationWaiters(attemptID: attemptID) {
                        waiter.continuation.resume(throwing: failure)
                    }
                    creation = nil
                    startRetirement(
                        token: token,
                        connection: connection,
                        createdAt: context.planned.createdAt,
                        reason: failure,
                        correlationID: context.planned.correlationID,
                        terminalReason: .setupFailed,
                    )
                    return
                }
            } else {
                applicationContext = nil
            }

            // The application context start suspends; an invalidation in that window already
            // answered the waiters it held, so the Session never publishes and none is answered
            // twice.
            guard let latest = creation,
                  latest.planned.attemptID == attemptID,
                  latest.acceptsWaiters,
                  !latest.waiters.isEmpty,
                  !shutdownRequested
            else {
                let error = lastFailure ?? TrailError(
                    code: .cancelled,
                    message: "The Session was invalidated while it was created."
                )
                for waiter in currentCreationWaiters(attemptID: attemptID) {
                    waiter.continuation.resume(throwing: error)
                }
                creation = nil
                startRetirement(
                    token: token,
                    connection: connection,
                    createdAt: context.planned.createdAt,
                    reason: error,
                    correlationID: context.planned.correlationID,
                    terminalReason: shutdownRequested ? shutdownTerminalReason : .cancelled,
                    applicationContext: applicationContext,
                )
                return
            }

            var leases: [String: LeaseRecord] = [:]
            var grants: [(CheckedContinuation<LeaseGrant, Error>, LeaseGrant)] = []
            var acquisitions: [(record: LeaseRecord, requestedAt: UInt64)] = []
            for waiterID in latest.waiters.keys.sorted() {
                guard let waiter = latest.waiters[waiterID] else { continue }
                let leaseID = idGenerator.makeID(prefix: "lease")
                let acquiredAt = clock.now()
                let owner = SessionOwnerSnapshot(
                    ownerID: waiter.ownerID,
                    clientKind: waiter.owner.clientKind,
                    clientInstanceID: waiter.owner.clientInstanceID,
                    operation: waiter.owner.operation,
                    correlationID: waiter.owner.correlationID,
                    acquiredMonotonicNanoseconds: acquiredAt,
                    clientName: waiter.owner.clientName,
                    leaseID: leaseID,
                )
                let identity = LeaseIdentity(selection: .init(owner), token: token, leaseID: leaseID)
                let record = LeaseRecord(leaseID: leaseID, owner: owner)
                leases[leaseID] = record
                acquisitions.append((record: record, requestedAt: waiter.requestedAt))
                grants.append((
                    waiter.continuation,
                    LeaseGrant(
                        identity: identity,
                        access: DeviceSessionAccess(slot: self, lease: identity),
                    )
                ))
            }

            ready = ReadyContext(
                token: token,
                connection: connection,
                applicationContext: applicationContext,
                createdAt: context.planned.createdAt,
                leases: leases,
                claims: [:],
                longOperations: [:],
                idleSince: leases.isEmpty ? clock.now() : nil,
                health: .healthy,
            )
            creation = nil
            transition(
                to: .ready,
                sessionID: token.sessionID,
                generation: token.ordinal,
                correlationID: context.planned.correlationID,
                owner: context.planned.initiatingOwner,
                terminal: RuntimeLifecycleTerminal(reason: .setupCompleted),
            )
            // Passive companions see the generation as soon as it is ready (after the restore ledger), before any
            // owner is handed the Session; no suspension separates this from the publication.
            generationHub.publish(PassiveSessionAccess(slot: self, token: token))
            for acquisition in acquisitions {
                let emittedAt = clock.now()
                recordLeaseChange(.acquired, lease: acquisition.record, at: acquisition.record.owner.acquiredMonotonicNanoseconds)
                recordLifecycle(
                    transition: .leaseAcquired,
                    token: token,
                    correlationID: acquisition.record.owner.correlationID,
                    timestamp: emittedAt,
                    durationNanoseconds: Self.duration(
                        from: acquisition.requestedAt,
                        to: emittedAt,
                    ),
                    owner: Self.lifecycleOwner(acquisition.record.owner),
                    leaseID: acquisition.record.leaseID,
                    terminal: RuntimeLifecycleTerminal(reason: .leaseAcquired),
                )
            }
            for (continuation, grant) in grants {
                continuation.resume(returning: grant)
            }

        case let .failure(error, absenceProven, failures):
            lastFailure = error
            cleanupFailures.append(contentsOf: failures)
            let waiters = context.waiters.values
            creation = nil
            for waiter in waiters {
                waiter.continuation.resume(throwing: error)
            }

            if absenceProven {
                let destination: Phase = shutdownRequested ? .closed : .vacant
                transition(
                    to: destination,
                    sessionID: context.planned.sessionID,
                    generation: context.planned.ordinal,
                    correlationID: context.planned.correlationID,
                    owner: context.planned.initiatingOwner,
                    terminal: RuntimeLifecycleTerminal(
                        reason: .setupFailed,
                        errorCode: error.code,
                        causeCodes: error.causes,
                        resourceAbsenceProven: true,
                    ),
                )
                if destination == .vacant {
                    resumeTransitionWaiters()
                } else {
                    failTransitionWaiters(with: error)
                }
            } else {
                quarantine = QuarantineContext(
                    planned: context.planned,
                    token: nil,
                    failure: error,
                    correlationID: context.planned.correlationID,
                    recoveryDeadline: nil,
                    recoveryCorrelationID: nil,
                    recoveryStartedAt: nil,
                    recoveryTask: nil,
                )
                transition(
                    to: .quarantined,
                    sessionID: context.planned.sessionID,
                    generation: context.planned.ordinal,
                    correlationID: context.planned.correlationID,
                    owner: context.planned.initiatingOwner,
                    terminal: RuntimeLifecycleTerminal(
                        reason: .setupFailed,
                        errorCode: error.code,
                        causeCodes: error.causes,
                        resourceAbsenceProven: false,
                    ),
                )
                // Waiters that arrived after creation stopped accepting belong to the next
                // admission attempt. Wake them so they can enter the explicit recovery path.
                resumeTransitionWaiters()
            }
        }
    }

    private func cancelCreationWaiter(_ waiterID: String) {
        guard phase == .creating,
              var context = creation,
              let waiter = context.waiters.removeValue(forKey: waiterID)
        else {
            return
        }
        waiter.continuation.resume(throwing: CancellationError())
        if context.waiters.isEmpty {
            context.acceptsWaiters = false
            context.task?.cancel()
        }
        creation = context
    }

    private func acquireReady(owner: SessionOwnerRequest) async throws -> LeaseGrant {
        guard let initial = ready else {
            throw staleSessionError()
        }
        let expected = initial.token
        let connection = initial.connection
        let requestedAt = clock.now()
        let ownerID = idGenerator.makeID(prefix: "owner")
        let lifecycleOwner = RuntimeLifecycleOwnerContext(
            ownerID: ownerID,
            clientKind: owner.clientKind,
        )

        do {
            // The ready connection is authenticated and bound to this generation's boot
            // identity. Its functional ping is the authoritative, low-latency reacquire fence;
            // rediscovery belongs to creation and explicit discovery, not every finite action.
            try await connection.confirmLeaseReadiness()
            try Task.checkCancellation()
        } catch {
            let failure = Self.publicError(
                error,
                fallback: .runnerUnavailable,
                message: "The ready Session could not prove readiness.",
            )
            // A caller that gave up (a Desktop tab closed mid-acquire) proves nothing about the
            // device: retiring here dropped a physical iPhone's Session on every such close,
            // because its readiness fence is a tunnel round trip, slow enough to be
            // cancelled mid-flight.
            if phase == .ready, ready?.token == expected, !failure.sparesSession,
               !Self.isCallerCancellation(error) {
                beginRetirement(
                    reason: failure,
                    correlationID: owner.correlationID,
                    terminalReason: .runnerUnavailable,
                    triggeringOwner: lifecycleOwner,
                )
                if Self.newGenerationMayRecover(failure) {
                    throw LeaseFenceRetiredGeneration(failure: failure)
                }
            }
            throw failure
        }

        guard !shutdownRequested,
              phase == .ready,
              var context = ready,
              context.token == expected
        else {
            if shutdownRequested {
                throw TrailError(
                    code: .daemonUnavailable,
                    message: "The Runtime is no longer admitting Sessions.",
                )
            }
            throw staleSessionError()
        }
        let leaseID = idGenerator.makeID(prefix: "lease")
        let acquiredAt = clock.now()
        let ownerSnapshot = SessionOwnerSnapshot(
            ownerID: ownerID,
            clientKind: owner.clientKind,
            clientInstanceID: owner.clientInstanceID,
            operation: owner.operation,
            correlationID: owner.correlationID,
            acquiredMonotonicNanoseconds: acquiredAt,
            clientName: owner.clientName,
            leaseID: leaseID,
        )
        let identity = LeaseIdentity(selection: .init(ownerSnapshot), token: expected, leaseID: leaseID)
        let record = LeaseRecord(leaseID: leaseID, owner: ownerSnapshot)
        context.leases[leaseID] = record
        context.idleSince = nil
        ready = context
        recordLeaseChange(.acquired, lease: record, at: acquiredAt)
        recordLifecycle(
            transition: .leaseAcquired,
            token: expected,
            correlationID: owner.correlationID,
            timestamp: acquiredAt,
            durationNanoseconds: Self.duration(from: requestedAt, to: acquiredAt),
            owner: lifecycleOwner,
            leaseID: leaseID,
            terminal: RuntimeLifecycleTerminal(reason: .leaseAcquired),
        )
        return LeaseGrant(
            identity: identity,
            access: DeviceSessionAccess(slot: self, lease: identity),
        )
    }

    private func beginRetirement(
        reason: TrailError,
        correlationID: String,
        terminalReason: RuntimeLifecycleTerminalReason,
        triggeringOwner: RuntimeLifecycleOwnerContext? = nil,
        triggeringLease: LeaseRecord? = nil,
        noLaterThan shutdownDeadline: UInt64? = nil,
        expected: Bool = false,
    ) {
        // Why a Session ends is the first question when the mirror reconnects or the Runner dies.
        // The reason and the code are Trail's and always written. The message and the details
        // are text, which can repeat what the app showed: a release build hides them.
        let retiringFields: TrailLogFields = [
            "device": .public(self.deviceID),
            "reason": .public(terminalReason),
            "error.code": .public(reason.code),
            "message": .private(reason.message),
            "details": .private(reason.details.map { "\($0.key)=\($0.value)" }.joined(separator: ",")),
        ]
        if expected {
            RuntimeLog.session.debug("Session retiring (expected USB reconfiguration)", retiringFields)
        } else {
            RuntimeLog.session.notice("Session retiring", retiringFields)
        }
        guard phase == .ready, let context = ready else { return }
        if reason.isDeviceDisconnection { deviceLeftSinceLastGeneration = true }
        lastFailure = reason
        deferredInvalidation = nil
        deferredRouteRetirement = nil
        finiteOperationLeases.removeAll()
        cancelAllMutations(with: staleSessionError())
        resumeOwnerDrainWaiters()
        for operation in context.longOperations.values {
            if let retire = operation.retire { retire(reason, terminalReason) } else { operation.cancel() }
        }
        for (leaseID, record) in context.leases {
            retiredLeases[LeaseIdentity(selection: .init(record.owner), token: context.token, leaseID: leaseID)] = record
        }
        ready = nil
        let retiredAt = startRetirement(
            token: context.token,
            connection: context.connection,
            createdAt: context.createdAt,
            reason: reason,
            correlationID: correlationID,
            terminalReason: terminalReason,
            triggeringOwner: triggeringOwner ?? triggeringLease.map { Self.lifecycleOwner($0.owner) },
            triggeringLeaseID: triggeringLease?.leaseID,
            applicationContext: context.applicationContext,
            noLaterThan: shutdownDeadline,
        )
        for claim in context.claims.values.sorted(by: { $0.claimID < $1.claimID }) {
            guard let lease = context.leases[claim.leaseID] else { continue }
            recordLifecycle(
                transition: .claimReleased,
                token: context.token,
                correlationID: lease.owner.correlationID,
                timestamp: retiredAt,
                durationNanoseconds: Self.duration(from: claim.acquiredAt, to: retiredAt),
                owner: Self.lifecycleOwner(lease.owner),
                leaseID: lease.leaseID,
                claim: Self.lifecycleClaim(claim),
                terminal: RuntimeLifecycleTerminal(
                    reason: terminalReason,
                    errorCode: reason.code,
                    causeCodes: reason.causes,
                ),
            )
        }
        for lease in context.leases.values.sorted(by: { $0.leaseID < $1.leaseID }) {
            recordLeaseChange(.released, lease: lease, at: retiredAt)
            recordLifecycle(
                transition: .leaseReleased,
                token: context.token,
                correlationID: lease.owner.correlationID,
                timestamp: retiredAt,
                durationNanoseconds: Self.duration(
                    from: lease.owner.acquiredMonotonicNanoseconds,
                    to: retiredAt,
                ),
                owner: Self.lifecycleOwner(lease.owner),
                leaseID: lease.leaseID,
                terminal: RuntimeLifecycleTerminal(
                    reason: terminalReason,
                    errorCode: reason.code,
                    causeCodes: reason.causes,
                ),
            )
        }
    }

    @discardableResult
    private func startRetirement(
        token: GenerationToken,
        connection: any DeviceSessionConnection,
        createdAt: UInt64,
        reason: TrailError,
        correlationID: String,
        terminalReason: RuntimeLifecycleTerminalReason,
        triggeringOwner: RuntimeLifecycleOwnerContext? = nil,
        triggeringLeaseID: String? = nil,
        applicationContext: SessionApplicationContext? = nil,
        noLaterThan shutdownDeadline: UInt64? = nil,
    ) -> UInt64 {
        lastFailure = reason
        // Fence passive access and tell companions BEFORE the teardown (`sessionEnd`,
        // connection shutdown) starts; calls in flight are aborted, not waited for. A generation
        // that never reached ready was never published, so this is then a no-op.
        generationHub.end(deviceID: token.deviceID, sessionID: token.sessionID, generation: token.ordinal)
        cancelPassiveCalls(of: token)
        let startedAt = clock.now()
        let policyDeadline = runtimeDeadline(
            after: policy.retirementDeadlineNanoseconds,
            clock: clock,
        )
        let deadline = shutdownDeadline.map { min($0, policyDeadline) } ?? policyDeadline
        retirement = RetirementContext(
            token: token,
            createdAt: createdAt,
            startedAt: startedAt,
            deadline: deadline,
            correlationID: correlationID,
            terminalReason: terminalReason,
            triggerError: reason,
            triggeringOwner: triggeringOwner,
            task: nil,
        )
        transition(
            to: .retiring,
            sessionID: token.sessionID,
            generation: token.ordinal,
            correlationID: correlationID,
            timestamp: startedAt,
            owner: triggeringOwner,
            leaseID: triggeringLeaseID,
            terminal: RuntimeLifecycleTerminal(
                reason: terminalReason,
                errorCode: reason.code,
                causeCodes: reason.causes,
            ),
        )
        let clock = clock
        let restore = restore
        let task = Task { [weak self] in
            await applicationContext?.stop()
            // Before the connection goes: the `.session` entries of this Session. A
            // connection already gone leaves them for the next acquisition.
            if let restoring = connection as? any DeviceRestoring {
                await restore.apply(.sessionEnd(sessionID: token.sessionID), to: restoring)
            }
            let report = await Self.shutdownConnection(
                connection,
                token: token,
                deadline: deadline,
                clock: clock,
            )
            await self?.finishRetirement(token: token, report: report)
        }
        retirement?.task = task
        return startedAt
    }

    private func finishRetirement(token: GenerationToken, report: SessionTeardownReport) {
        guard phase == .retiring, let context = retirement, context.token == token else {
            return
        }
        cleanupFailures.append(contentsOf: report.failures)
        retirement = nil
        if report.resourceAbsenceProven {
            let destination: Phase = shutdownRequested ? .closed : .vacant
            transition(
                to: destination,
                sessionID: token.sessionID,
                generation: token.ordinal,
                correlationID: context.correlationID,
                owner: context.triggeringOwner,
                terminal: RuntimeLifecycleTerminal(
                    reason: .cleanupProven,
                    errorCode: report.failures.first?.code,
                    causeCodes: report.failures.map(\.code),
                    resourceAbsenceProven: true,
                ),
            )
            if destination == .vacant {
                resumeTransitionWaiters()
            } else {
                failTransitionWaiters(
                    with: shutdownError ?? TrailError(
                        code: .daemonUnavailable,
                        message: "The daemon is shut down."
                    ),
                )
            }
        } else {
            // A generation retired because its physical device was disconnected cannot prove the
            // guest side gone (it is out of reach): say so, not a Runner failure. The next
            // generation's setup retires what it left on the device.
            let failure = context.triggerError.isDeviceDisconnection
                ? TrailError(
                    code: context.triggerError.code,
                    message: context.triggerError.message,
                    retryable: true,
                    details: context.triggerError.details,
                    causes: report.failures.map(\.code),
                )
                : TrailError(
                    code: .runnerUnavailable,
                    message: "Session teardown could not prove resource absence.",
                    retryable: true,
                    causes: report.failures.map(\.code),
                )
            quarantine = QuarantineContext(
                planned: PlannedGeneration(
                    attemptID: idGenerator.makeID(prefix: "retired"),
                    sessionID: token.sessionID,
                    ordinal: token.ordinal,
                    createdAt: context.createdAt,
                    correlationID: context.correlationID,
                    initiatingOwner: context.triggeringOwner,
                ),
                token: token,
                failure: failure,
                correlationID: context.correlationID,
                recoveryDeadline: nil,
                recoveryCorrelationID: nil,
                recoveryStartedAt: nil,
                recoveryTask: nil,
            )
            transition(
                to: .quarantined,
                sessionID: token.sessionID,
                generation: token.ordinal,
                correlationID: context.correlationID,
                owner: context.triggeringOwner,
                terminal: RuntimeLifecycleTerminal(
                    reason: .cleanupUncertain,
                    errorCode: failure.code,
                    causeCodes: failure.causes,
                    resourceAbsenceProven: false,
                ),
            )
            // Acquires already waiting on retirement must observe quarantine and initiate its
            // proof-of-absence recovery instead of failing before recovery gets a chance to run.
            resumeTransitionWaiters()
        }
    }

    private func waitForTransition(correlationID: String) async throws {
        let waiterID = idGenerator.makeID(prefix: "transition")
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transitionWaiters[waiterID] = TransitionWaiter(continuation: continuation)
                if phase == .quarantined {
                    startQuarantineRecoveryIfNeeded(correlationID: correlationID)
                }
            }
        } onCancel: {
            Task { await self.cancelTransitionWaiter(waiterID) }
        }
    }

    private func cancelTransitionWaiter(_ waiterID: String) {
        guard let waiter = transitionWaiters.removeValue(forKey: waiterID) else { return }
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func startQuarantineRecoveryIfNeeded(correlationID: String) {
        guard phase == .quarantined,
              var context = quarantine,
              context.recoveryTask == nil
        else {
            return
        }
        let adapter = adapter
        let deviceID = deviceID
        let clock = clock
        let deadline = runtimeDeadline(
            after: policy.retirementDeadlineNanoseconds,
            clock: clock,
        )
        let startedAt = clock.now()
        let task = Task { [weak self] in
            let report: SessionTeardownReport = switch await withRuntimeDeadline(
                until: deadline,
                clock: clock,
                operation: { await adapter.recoverSessionAbsence(for: deviceID) },
            ) {
            case let .completed(value):
                value
            case .timedOut:
                SessionTeardownReport(
                    resourceAbsenceProven: false,
                    failures: [
                        CleanupFailure(
                            resource: deviceID.rawValue,
                            code: .timeout,
                            message: "Session recovery exceeded its retirement deadline.",
                        ),
                    ],
                )
            }
            await self?.finishQuarantineRecovery(report)
        }
        context.recoveryDeadline = deadline
        context.recoveryCorrelationID = correlationID
        context.recoveryStartedAt = startedAt
        context.recoveryTask = task
        quarantine = context
        recordLifecycle(
            transition: .quarantineRecoveryStarted,
            token: context.token,
            sessionID: context.planned.sessionID,
            generation: context.planned.ordinal,
            correlationID: correlationID,
            timestamp: startedAt,
            durationNanoseconds: Self.duration(from: phaseEnteredAt, to: startedAt),
            owner: context.planned.initiatingOwner,
        )
    }

    private func finishQuarantineRecovery(_ report: SessionTeardownReport) {
        guard phase == .quarantined, var context = quarantine else { return }
        cleanupFailures.append(contentsOf: report.failures)
        let finishedAt = clock.now()
        let correlationID = context.recoveryCorrelationID ?? context.correlationID
        let terminal = RuntimeLifecycleTerminal(
            reason: report.resourceAbsenceProven ? .recoveryProven : .recoveryFailed,
            errorCode: report.failures.first?.code
                ?? (report.resourceAbsenceProven ? nil : context.failure.code),
            causeCodes: report.failures.map(\.code),
            resourceAbsenceProven: report.resourceAbsenceProven,
        )
        recordLifecycle(
            transition: .quarantineRecoveryFinished,
            token: context.token,
            sessionID: context.planned.sessionID,
            generation: context.planned.ordinal,
            correlationID: correlationID,
            timestamp: finishedAt,
            durationNanoseconds: context.recoveryStartedAt.map {
                Self.duration(from: $0, to: finishedAt)
            },
            owner: context.planned.initiatingOwner,
            terminal: terminal,
        )
        if report.resourceAbsenceProven {
            quarantine = nil
            let destination: Phase = shutdownRequested ? .closed : .vacant
            transition(
                to: destination,
                sessionID: context.planned.sessionID,
                generation: context.planned.ordinal,
                correlationID: correlationID,
                timestamp: finishedAt,
                owner: context.planned.initiatingOwner,
                terminal: terminal,
            )
            if destination == .vacant {
                resumeTransitionWaiters()
            } else {
                failTransitionWaiters(with: context.failure)
            }
        } else {
            context.recoveryDeadline = nil
            context.recoveryCorrelationID = nil
            context.recoveryStartedAt = nil
            context.recoveryTask = nil
            // A disconnect quarantine whose device is back but still cannot prove absence fails
            // for the recovery's own cause: "reconnect it" no longer helps.
            if context.failure.isDeviceDisconnection,
               !report.failures.contains(where: { $0.code == .deviceNotReady })
            {
                context.failure = TrailError(
                    code: .runnerUnavailable,
                    message: "Session teardown could not prove resource absence.",
                    retryable: true,
                    causes: report.failures.map(\.code),
                )
            }
            quarantine = context
            if surrenderStillWanted() {
                giveOwnershipBack()
            }
            failTransitionWaiters(with: context.failure)
        }
    }

    private func resumeTransitionWaiters() {
        let waiters = transitionWaiters.values
        transitionWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume()
        }
    }

    private func failTransitionWaiters(with error: Error) {
        let waiters = transitionWaiters.values
        transitionWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(throwing: error)
        }
    }

    private struct LifecycleIdentity {
        let sessionID: String?
        let generation: UInt64?
    }

    private func transition(
        to destination: Phase,
        sessionID: String?,
        generation: UInt64?,
        correlationID: String,
        timestamp: UInt64? = nil,
        owner: RuntimeLifecycleOwnerContext? = nil,
        leaseID: String? = nil,
        terminal: RuntimeLifecycleTerminal? = nil,
    ) {
        guard phase != destination else { return }
        if destination == .ready {
            ownershipEarned = true
        }
        if destination == .closed
            || (destination == .vacant && (
                surrenderStillWanted()
                    || (deviceID.namespace.environment == .physical ? !usageRequested : !ownershipEarned)
            ))
        {
            giveOwnershipBack()
        }
        let occurredAt = timestamp ?? clock.now()
        let source = phase
        let transitionDuration = Self.duration(from: phaseEnteredAt, to: occurredAt)
        phase = destination
        phaseEnteredAt = occurredAt
        usageChanged()
        recordLifecycle(
            transition: .session(
                from: Self.lifecyclePhase(source),
                to: Self.lifecyclePhase(destination),
            ),
            sessionID: sessionID,
            generation: generation,
            correlationID: correlationID,
            timestamp: occurredAt,
            durationNanoseconds: transitionDuration,
            owner: owner,
            leaseID: leaseID,
            terminal: terminal,
        )
    }

    /// Who-uses-the-device's record of a lease starting or ending (`SessionLeaseChange`).
    private func recordLeaseChange(_ kind: SessionLeaseChange.Kind, lease: LeaseRecord, at timestamp: UInt64) {
        usageChanged()
        leaseChangeSink.record(SessionLeaseChange(
            kind: kind,
            deviceID: deviceID,
            leaseID: lease.leaseID,
            owner: lease.owner,
            timestampMonotonicNanoseconds: timestamp
        ))
    }

    private func recordLifecycle(
        transition: RuntimeLifecycleTransition,
        token: GenerationToken? = nil,
        sessionID: String? = nil,
        generation: UInt64? = nil,
        correlationID: String,
        timestamp: UInt64? = nil,
        durationNanoseconds: UInt64? = nil,
        owner: RuntimeLifecycleOwnerContext? = nil,
        leaseID: String? = nil,
        claim: RuntimeLifecycleClaimContext? = nil,
        terminal: RuntimeLifecycleTerminal? = nil,
    ) {
        lifecycleSink.record(
            RuntimeLifecycleEvent(
                timestampMonotonicNanoseconds: timestamp ?? clock.now(),
                durationNanoseconds: durationNanoseconds,
                daemonBootID: daemonBootID,
                deviceID: deviceID,
                sessionID: token?.sessionID ?? sessionID,
                generation: token?.ordinal ?? generation,
                correlationID: correlationID,
                owner: owner,
                leaseID: leaseID,
                claim: claim,
                transition: transition,
                terminal: terminal,
            ),
        )
    }

    private func currentLifecycleIdentity() -> LifecycleIdentity {
        switch phase {
        case .creating:
            LifecycleIdentity(
                sessionID: creation?.planned.sessionID,
                generation: creation?.planned.ordinal,
            )
        case .ready:
            LifecycleIdentity(
                sessionID: ready?.token.sessionID,
                generation: ready?.token.ordinal,
            )
        case .retiring:
            LifecycleIdentity(
                sessionID: retirement?.token.sessionID,
                generation: retirement?.token.ordinal,
            )
        case .quarantined:
            LifecycleIdentity(
                sessionID: quarantine?.planned.sessionID,
                generation: quarantine?.planned.ordinal,
            )
        case .vacant, .closed:
            LifecycleIdentity(sessionID: nil, generation: nil)
        }
    }

    private func currentLifecycleCorrelationID() -> String {
        switch phase {
        case .creating:
            creation?.planned.correlationID
                ?? idGenerator.makeID(prefix: "correlation")
        case .ready:
            ready?.leases.values
                .sorted { $0.leaseID < $1.leaseID }
                .first?.owner.correlationID
                ?? idGenerator.makeID(prefix: "correlation")
        case .retiring:
            retirement?.correlationID
                ?? idGenerator.makeID(prefix: "correlation")
        case .quarantined:
            quarantine?.recoveryCorrelationID
                ?? quarantine?.correlationID
                ?? idGenerator.makeID(prefix: "correlation")
        case .vacant, .closed:
            idGenerator.makeID(prefix: "correlation")
        }
    }

    private static func lifecyclePhase(_ phase: Phase) -> RuntimeSessionLifecyclePhase {
        switch phase {
        case .vacant: .vacant
        case .creating: .creating
        case .ready: .ready
        case .retiring: .retiring
        case .quarantined: .quarantined
        case .closed: .closed
        }
    }

    private static func lifecycleOwner(
        _ owner: SessionOwnerSnapshot,
    ) -> RuntimeLifecycleOwnerContext {
        RuntimeLifecycleOwnerContext(ownerID: owner.ownerID, clientKind: owner.clientKind)
    }

    private static func lifecycleClaim(
        _ claim: ClaimRecord,
    ) -> RuntimeLifecycleClaimContext {
        RuntimeLifecycleClaimContext(claimID: claim.claimID, kind: claim.kind)
    }

    private static func duration(from start: UInt64, to end: UInt64) -> UInt64 {
        end >= start ? end - start : 0
    }

    private static func terminalReason(
        for error: TrailError,
    ) -> RuntimeLifecycleTerminalReason {
        switch error.code {
        case .cancelled:
            .cancelled
        case .daemonUnavailable:
            .daemonShutdown
        case .deviceChanged, .deviceNotFound, .deviceNotReady:
            .deviceChanged
        case .runnerBuildFailed, .runnerInstallFailed, .runnerUnavailable, .runnerIncompatible:
            .runnerUnavailable
        default:
            .invalidated
        }
    }

    /// Whether `lease`'s generation is still the ready one (it was not retired under the lease).
    func generationIsLive(lease: LeaseIdentity) -> Bool {
        phase == .ready && ready?.token == lease.token
    }

    private func validate(lease: LeaseIdentity) throws {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
    }

    private func screenOutput(
        lease: LeaseIdentity,
    ) throws -> (ReadyContext, LeaseRecord, any ScreenOutputConnection) {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              let owner = context.leases[lease.leaseID]
        else {
            throw staleSessionError()
        }
        guard let output = context.connection as? any ScreenOutputConnection else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Screen output is unavailable for this Session.",
                details: [.init(key: "capability", value: "screen")],
            )
        }
        return (context, owner, output)
    }

    private func deviceFrameOutput(
        lease: LeaseIdentity
    ) throws -> (ReadyContext, LeaseRecord, any DeviceFrameOutputConnection) {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              let owner = context.leases[lease.leaseID]
        else {
            throw staleSessionError()
        }
        guard let output = context.connection as? any DeviceFrameOutputConnection else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Device frame output is unavailable for this Session.",
                details: [.init(key: "capability", value: "deviceFrame")]
            )
        }
        return (context, owner, output)
    }

    private func perceptionOutput(
        lease: LeaseIdentity,
    ) throws -> (ReadyContext, LeaseRecord, any PerceptionOutputConnection) {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              let owner = context.leases[lease.leaseID]
        else {
            throw staleSessionError()
        }
        guard let output = context.connection as? any PerceptionOutputConnection else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Perception output is unavailable for this Session.",
                details: [.init(key: "capability", value: "perception")],
            )
        }
        return (context, owner, output)
    }

    private func screenStreamOutput(
        lease: LeaseIdentity,
    ) throws -> (ReadyContext, LeaseRecord, any ScreenStreamOutputConnection) {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              let owner = context.leases[lease.leaseID]
        else {
            throw staleSessionError()
        }
        guard let output = context.connection as? any ScreenStreamOutputConnection else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Screen stream output is unavailable for this Session.",
                details: [.init(key: "capability", value: "screenStream")],
            )
        }
        return (context, owner, output)
    }

    private func visualOutput(
        lease: LeaseIdentity,
    ) throws -> (ReadyContext, LeaseRecord, any VisualOutputConnection) {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              let owner = context.leases[lease.leaseID]
        else {
            throw staleSessionError()
        }
        guard let output = context.connection as? any VisualOutputConnection else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Visual output is unavailable for this Session.",
                details: [.init(key: "capability", value: "visual")],
            )
        }
        return (context, owner, output)
    }

    private func applicationConnection(
        lease: LeaseIdentity,
    ) throws -> (ReadyContext, LeaseRecord, any ApplicationConnection) {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              let owner = context.leases[lease.leaseID]
        else {
            throw staleSessionError()
        }
        guard let application = context.connection as? any ApplicationConnection else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Application control is unavailable for this Session.",
                details: [.init(key: "capability", value: "application")],
            )
        }
        return (context, owner, application)
    }

    private func resolvedApplicationID(_ requested: String?, lease: LeaseIdentity) throws -> String {
        if let requested {
            try Self.validateApplicationID(requested)
            return requested
        }
        guard let selectedApplicationID = selections[lease.selection] else {
            throw TrailError(
                code: .invalidArgument,
                message: "An application identifier or prior application selection is required.",
                details: [.init(key: "field", value: "applicationId")],
            )
        }
        return selectedApplicationID
    }

    private static func validateApplicationID(_ applicationID: String) throws {
        guard !applicationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              applicationID.lengthOfBytes(using: .utf8) <= 255
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Application identifier is invalid.",
                details: [.init(key: "field", value: "applicationId")],
            )
        }
    }

    private func applicationReceipt(
        _ operation: ApplicationOperation,
        applicationID: String?,
        completion: SessionMutationCompletion,
        selectedApplicationID: String?,
    ) -> ApplicationOperationReceipt {
        ApplicationOperationReceipt(
            operation: operation,
            deviceID: deviceID,
            applicationID: applicationID,
            selectedApplicationID: selectedApplicationID,
            sessionID: completion.receipt.sessionID,
            generation: completion.receipt.generation,
            sequence: completion.receipt.sequence,
        )
    }

    private func handleStreamFailure(
        _ error: any Error,
        token: GenerationToken,
        owner: LeaseRecord,
    ) async -> TrailError {
        let publicError = Self.publicError(
            error,
            fallback: .capabilityUnavailable,
            message: "The Session screen stream could not be opened.",
        )
        switch publicError.code {
        case .deviceChanged, .deviceNotFound, .deviceNotReady, .sessionStale:
            // A cold iOS 26 USB capture start makes macOS switch the device's USB configuration and kills
            // the Session's sockets 30 ms later; the adapter says so (`expectsTransientReconnect`). The
            // Session still has to be rebuilt, but that is the expected path of the first open, not an
            // incident: it is written at debug, not as the notice that means "something ended a Session".
            guard phase == .ready, ready?.token == token else {
                return publicError
            }
            let expected = await adapter.expectsTransientReconnect(of: deviceID)
            guard phase == .ready, ready?.token == token else {
                return publicError
            }
            beginRetirement(
                reason: publicError,
                correlationID: owner.owner.correlationID,
                terminalReason: .deviceChanged,
                triggeringLease: owner,
                expected: expected,
            )
        default:
            break
        }
        return publicError
    }

    private func inputConnection(lease: LeaseIdentity) throws -> any InputConnection {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        guard let input = context.connection as? any InputConnection else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Input is unavailable for this Session.",
                details: [.init(key: "capability", value: "input")],
            )
        }
        let conflictingClaims = context.claims.values.filter {
            $0.kind == .interactiveInput && $0.leaseID != lease.leaseID
        }
        guard conflictingClaims.isEmpty else {
            throw TrailError(
                code: .claimConflict,
                message: "Interactive input is owned by another Session lease.",
                details: conflictingClaims
                    .sorted { $0.ownerID < $1.ownerID }
                    .map { TrailErrorDetail(key: "holderOwnerId", value: $0.ownerID) }
            )
        }
        return input
    }

    private func synchronizationConnections(
        for request: InputActionRequest,
        lease: LeaseIdentity,
    ) throws -> (
        ReadyContext,
        any InputConnection,
        (any PerceptionOutputConnection)?,
        (any VisualOutputConnection)?
    ) {
        guard phase == .ready,
              let context = ready,
              context.token == lease.token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
        guard let input = context.connection as? any InputConnection else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Input is unavailable for this Session.",
                details: [.init(key: "capability", value: "input")],
            )
        }
        let requiresPerception: Bool = switch request.action {
        case .element:
            true
        case .physical:
            request.completion.signal.includesSemantic
        }
        let perception = context.connection as? any PerceptionOutputConnection
        guard !requiresPerception || perception != nil else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Perception output is unavailable for synchronized Input.",
                details: [.init(key: "capability", value: "perception")],
            )
        }
        let visualCapability = context.connection as? any VisualOutputConnection
        guard !request.completion.signal.includesVisual || visualCapability != nil else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Visual output is unavailable for synchronized Input.",
                details: [.init(key: "capability", value: "visual")],
            )
        }
        let visual = request.completion.signal.includesVisual ? visualCapability : nil
        return (context, input, perception, visual)
    }

    private func validateCompletedOutput(lease: LeaseIdentity, token: GenerationToken) throws {
        guard phase == .ready,
              let context = ready,
              context.token == token,
              context.leases[lease.leaseID] != nil
        else {
            throw staleSessionError()
        }
    }

    private func handleOutputFailure(
        _ error: any Error,
        token: GenerationToken,
        owner: LeaseRecord,
    ) -> TrailError {
        let publicError = Self.publicError(
            error,
            fallback: .runnerUnavailable,
            message: "The Session output operation failed.",
        )
        // A caller that gave up (the observation of a Desktop tab or an agent ended mid-sample) proves
        // nothing about the device or its Runner: the Session is not retired for the cancellation alone.
        guard phase == .ready, ready?.token == token, !publicError.sparesSession,
              !Self.isCallerCancellation(error)
        else {
            return publicError
        }
        let retires: Bool = switch publicError.code {
        case .runnerUnavailable, .runnerIncompatible, .protocolMismatch, .timeout, .cancelled: true
        default: publicError.isDeviceDisconnection
        }
        if retires {
            beginRetirement(
                reason: publicError,
                correlationID: owner.owner.correlationID,
                terminalReason: .runnerUnavailable,
                triggeringLease: owner,
            )
        }
        return publicError
    }

    private func startNextMutationIfNeeded() {
        guard runningMutation == nil, phase == .ready else { return }

        while let item = mutationQueue.popFirst() {
            guard (try? validate(lease: item.lease)) != nil else {
                item.continuation.resume(throwing: staleSessionError())
                continue
            }

            let startedAt = clock.now()
            let priorMutationSequence = lastStartedMutationSequence
            lastStartedMutationSequence = item.sequence
            let task = Task { [weak self] in
                let outcome: MutationOutcome
                do {
                    let value = try await SessionCallConfirmation.$isConfirmed.withValue(item.confirmed) {
                        try await item.operation(item.sequence, priorMutationSequence)
                    }
                    outcome = .committed(value)
                } catch {
                    outcome = .failed(
                        Self.publicError(
                            error,
                            fallback: .internal,
                            message: "The ordered Session mutation failed.",
                        ),
                    )
                }
                await self?.finishMutation(sequence: item.sequence, outcome: outcome)
            }
            runningMutation = RunningMutation(
                item: item,
                task: task,
                startedAt: startedAt,
                callerCancelled: false,
            )
            return
        }
    }

    private func finishMutation(sequence: UInt64, outcome: MutationOutcome) {
        if let orphan = orphanedMutations.removeValue(forKey: sequence) {
            finishOrphanedMutation(orphan, sequence: sequence, outcome: outcome)
            return
        }
        guard let running = runningMutation, running.item.sequence == sequence else { return }
        runningMutation = nil

        if let invalidation = deferredInvalidation,
           invalidation.lease == running.item.lease
        {
            deferredInvalidation = nil
            let surfacedError: TrailError = switch outcome {
            case let .failed(error): error
            case .committed: invalidation.reason
            }
            if phase == .ready,
               let context = ready,
               context.token == running.item.lease.token
            {
                let owner = context.leases[running.item.lease.leaseID]
                beginRetirement(
                    reason: invalidation.reason,
                    correlationID: owner?.owner.correlationID
                        ?? idGenerator.makeID(prefix: "correlation"),
                    terminalReason: Self.terminalReason(for: invalidation.reason),
                    triggeringLease: owner,
                )
            }
            running.item.continuation.resume(throwing: surfacedError)
            return
        }

        guard phase == .ready,
              let context = ready,
              context.token == running.item.lease.token,
              context.leases[running.item.lease.leaseID] != nil
        else {
            running.item.continuation.resume(throwing: staleSessionError())
            startNextMutationIfNeeded()
            applyDeferredRouteRetirementIfIdle()
            return
        }

        let finishedAt = clock.now()
        switch outcome {
        case let .committed(value):
            applyApplicationSelectionUpdate(from: value, key: running.item.lease.selection)
            let postActionFailureCode: TrailErrorCode? = if case let .input(result) = value {
                result.postActionFailureCode
            } else {
                nil
            }
            if running.callerCancelled {
                running.item.continuation.resume(throwing: CancellationError())
            } else {
                running.item.continuation.resume(
                    returning: SessionMutationCompletion(
                        receipt: SessionMutationReceipt(
                            sessionID: context.token.sessionID,
                            generation: context.token.ordinal,
                            sequence: sequence,
                            label: running.item.label,
                            committed: true,
                        ),
                        value: value,
                        selectedApplicationID: selections[running.item.lease.selection],
                        enqueuedAt: running.item.enqueuedAt,
                        startedAt: running.startedAt,
                        finishedAt: finishedAt,
                    ),
                )
            }
            if let postActionFailureCode,
               running.item.retireOnStructuralFailure,
               Self.inputFailureRequiresRetirement(postActionFailureCode),
               let owner = context.leases[running.item.lease.leaseID]
            {
                beginRetirement(
                    reason: TrailError(
                        code: postActionFailureCode,
                        message: "Post-action synchronization invalidated the Session generation.",
                        retryable: true,
                    ),
                    correlationID: owner.owner.correlationID,
                    terminalReason: .runnerUnavailable,
                    triggeringLease: owner,
                )
                return
            }
        case let .failed(error):
            if running.item.retireOnStructuralFailure,
               !error.sparesSession,
               Self.inputFailureRequiresRetirement(error.code) || error.isDeviceDisconnection,
               let owner = context.leases[running.item.lease.leaseID]
            {
                beginRetirement(
                    reason: error,
                    correlationID: owner.owner.correlationID,
                    terminalReason: .runnerUnavailable,
                    triggeringLease: owner,
                )
                if running.callerCancelled {
                    running.item.continuation.resume(throwing: CancellationError())
                } else {
                    running.item.continuation.resume(throwing: error)
                }
                return
            }
            if running.callerCancelled {
                running.item.continuation.resume(throwing: CancellationError())
            } else {
                running.item.continuation.resume(throwing: error)
            }
        }
        startNextMutationIfNeeded()
        applyDeferredRouteRetirementIfIdle()
    }

    private func applyApplicationSelectionUpdate(from value: SessionMutationValue, key: ApplicationSelectionKey) {
        guard case let .applicationSelection(update) = value else { return }
        switch update {
        case let .select(applicationID):
            selections[key] = applicationID
        case let .selectAfterLaunch(applicationID):
            selections[key] = applicationID
            selections[.shared] = applicationID
        case let .clearIfMatching(applicationID):
            if selections[key] == applicationID { selections[key] = nil }
        }
        selectionChanges.notify()
    }

    /// The synchronization of an action whose generation retired after its dispatch: nothing
    /// after the action was observed.
    static func interruptedSynchronization(
        policy: InputCompletionPolicy,
        semanticBaseline: PerceptionSnapshot?,
        visualBaseline: VisualObservation?,
        startedAt: UInt64,
        finishedAt: UInt64,
    ) -> SynchronizationResult {
        SynchronizationResult(
            mode: policy.mode,
            signal: policy.signal,
            terminal: .failed,
            changed: false,
            observationCount: 0,
            baseline: semanticBaseline?.reference,
            visualBaseline: visualBaseline?.reference,
            timing: SynchronizationTiming(
                firstChangeNanoseconds: nil,
                settleNanoseconds: nil,
                totalNanoseconds: duration(from: startedAt, to: finishedAt),
            ),
            failureCode: .sessionStale,
        )
    }

    private static func inputFailureRequiresRetirement(_ code: TrailErrorCode) -> Bool {
        switch code {
        case .actionOutcomeUnknown, .runnerUnavailable, .runnerIncompatible,
             .protocolMismatch, .timeout, .unauthenticated:
            true
        default:
            false
        }
    }

    private func cancelMutation(sequence: UInt64) {
        if let index = mutationQueue.firstIndex(where: { $0.sequence == sequence }) {
            let item = mutationQueue.remove(at: index)
            item.continuation.resume(throwing: CancellationError())
            return
        }
        if var running = runningMutation, running.item.sequence == sequence {
            running.callerCancelled = true
            runningMutation = running
        }
        orphanedMutations[sequence]?.running.callerCancelled = true
    }

    private func cancelPendingMutations(for lease: LeaseIdentity) {
        var retained: Deque<PendingMutation> = []
        while let item = mutationQueue.popFirst() {
            if item.lease == lease {
                item.continuation.resume(throwing: staleSessionError())
            } else {
                retained.append(item)
            }
        }
        mutationQueue = retained
        if var running = runningMutation, running.item.lease == lease {
            running.callerCancelled = true
            runningMutation = running
        }
        for (sequence, orphan) in orphanedMutations where orphan.running.item.lease == lease {
            orphanedMutations[sequence]?.running.callerCancelled = true
        }
    }

    private func cancelAllMutations(with error: Error) {
        while let item = mutationQueue.popFirst() {
            item.continuation.resume(throwing: error)
        }
        if let running = runningMutation {
            runningMutation = nil
            running.task.cancel()
            // The running mutation may already have reached the device (an action dispatched and
            // acknowledged, now settling). Its caller waits for the task to observe the
            // cancellation: a committed outcome is still reported as committed, and only a
            // mutation that failed short of committing reports `error`.
            orphanedMutations[running.item.sequence] = OrphanedMutation(
                running: running,
                error: error,
            )
        }
    }

    /// Resolves a mutation whose generation retired while it ran (see `cancelAllMutations`).
    private func finishOrphanedMutation(
        _ orphan: OrphanedMutation,
        sequence: UInt64,
        outcome: MutationOutcome,
    ) {
        let running = orphan.running
        if running.callerCancelled {
            running.item.continuation.resume(throwing: CancellationError())
            return
        }
        switch outcome {
        case let .committed(value):
            RuntimeLog.notice(
                category: "session",
                "Session mutation committed after retirement device=\(self.deviceID, privacy: .id) label=\(running.item.label, privacy: .private) generation=\(running.item.lease.token.ordinal, privacy: .public)"
            )
            let token = running.item.lease.token
            running.item.continuation.resume(
                returning: SessionMutationCompletion(
                    receipt: SessionMutationReceipt(
                        sessionID: token.sessionID,
                        generation: token.ordinal,
                        sequence: sequence,
                        label: running.item.label,
                        committed: true,
                    ),
                    value: value,
                    selectedApplicationID: selections[running.item.lease.selection],
                    enqueuedAt: running.item.enqueuedAt,
                    startedAt: running.startedAt,
                    finishedAt: clock.now(),
                ),
            )
        case let .failed(failure):
            // Cancelled by the retirement before it committed: the lease's generation is gone.
            // Any other failure (an action whose outcome is unknown) says more than stale.
            if failure.code == .cancelled {
                running.item.continuation.resume(throwing: orphan.error)
            } else {
                running.item.continuation.resume(throwing: failure)
            }
        }
    }

    /*
     * Mutation cancellation deliberately differs from a caller Task cancellation: once a
     * mutation is running, its device-side terminal must be observed before another mutation
     * advances. Retirement/shutdown may cancel the operation because that generation will never
     * admit a successor on the same connection.
     */

    private func staleSessionError() -> TrailError {
        TrailError(
            code: .sessionStale,
            message: "The Session lease no longer belongs to the active generation.",
            details: [.init(key: "deviceId", value: deviceID.rawValue)],
        )
    }

    private func observationStaleError(reason: String) -> TrailError {
        TrailError(
            code: .observationStale,
            message: "The perception observation overlapped a Session mutation.",
            retryable: true,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "reason", value: reason),
            ],
        )
    }

    private func validate(
        reference: ObservationReference,
        applicationID: String,
        lease: LeaseIdentity,
    ) throws {
        guard reference.deviceID == deviceID,
              reference.applicationID == applicationID,
              reference.sessionID == lease.token.sessionID,
              reference.generation == lease.token.ordinal,
              reference.mutationSequence == lastStartedMutationSequence
        else {
            throw observationStaleError(reason: "baseline_provenance_changed")
        }
    }

    private func validate(
        reference: VisualObservationReference,
        lease: LeaseIdentity,
    ) throws {
        guard reference.deviceID == deviceID,
              reference.sessionID == lease.token.sessionID,
              reference.generation == lease.token.ordinal,
              reference.mutationSequence == lastStartedMutationSequence
        else {
            throw observationStaleError(reason: "visual_baseline_provenance_changed")
        }
    }

    private static func groundedPlatformRequest(
        _ request: InputActionRequest,
        applicationID: String,
        in snapshot: PerceptionSnapshot,
    ) throws -> PlatformInputActionRequest {
        guard case let .element(action) = request.action else {
            return platformRequest(for: request)
        }
        let grounded: ResolvedElementQuery
        switch action {
        case .fill, .type:
            grounded = try ElementQueryResolver.resolveEditor(action.query, in: snapshot)
        default:
            grounded = try ElementQueryResolver.resolve(action.query, in: snapshot)
        }
        if case let .multiTouch(_, _, gesture) = action {
            // Same resolution as a tap; the fingers then go around the element's center.
            let center = try elementCenter(of: grounded, in: snapshot)
            return PlatformInputActionRequest(
                actionID: request.actionID,
                action: .physical(.multiTouch(gesture.gesture(around: center))),
                grounding: grounded.grounding,
            )
        }
        let target = grounded.nativeTarget
        let groundedAction: PlatformElementInputAction = switch action {
        case .tap: .tap(applicationID: applicationID, target: target)
        case .doubleTap: .doubleTap(applicationID: applicationID, target: target)
        case let .longPress(_, _, duration):
            .longPress(applicationID: applicationID, target: target, duration: duration)
        case let .type(_, _, text): .type(applicationID: applicationID, target: target, text: text)
        case let .fill(_, _, text): .fill(applicationID: applicationID, target: target, text: text)
        case .multiTouch: throw TrailError(code: .internal, message: "A multi-touch element action was not grounded to a physical gesture.")
        }
        return PlatformInputActionRequest(
            actionID: request.actionID,
            action: .element(groundedAction),
            grounding: grounded.grounding,
        )
    }

    /// The center of the resolved element's frame, normalized to the viewport. Resolution already refused
    /// an off-screen element (`target_not_actionable`), so the clamp only absorbs the half point of
    /// rounding slack the on-screen rule allows (`AgentPerceptionProjector.onScreenSlackPoints`).
    private static func elementCenter(
        of grounded: ResolvedElementQuery,
        in snapshot: PerceptionSnapshot
    ) throws -> NormalizedPoint {
        let frame = grounded.element.frameInScreenPoints
        let viewport = snapshot.geometry.viewportInScreenPoints
        guard viewport.width > 0, viewport.height > 0 else {
            throw TrailError(code: .deviceNotReady, message: "The screen has no size yet.")
        }
        return try NormalizedPoint(
            x: min(max((frame.x + frame.width / 2 - viewport.x) / viewport.width, 0), 1),
            y: min(max((frame.y + frame.height / 2 - viewport.y) / viewport.height, 0), 1)
        )
    }

    /// The query, handed to the platform as written. The accessibility path resolves it against
    /// the host's accessibility tree, which is a different tree from Perception's — grounding it
    /// here would translate the query through a surface that does not answer it.
    private static func ungroundedPlatformRequest(
        _ request: InputActionRequest,
        applicationID: String,
    ) throws -> PlatformInputActionRequest {
        guard case let .element(action) = request.action else {
            return platformRequest(for: request)
        }
        let query = action.query
        let target = try ElementTarget(
            accessibilityIdentifier: query.accessibilityIdentifier,
            label: query.label ?? query.value,
            role: query.role,
            ordinal: query.index,
        )
        let platformAction: PlatformElementInputAction = switch action {
        case .tap: .tap(applicationID: applicationID, target: target)
        case .doubleTap: .doubleTap(applicationID: applicationID, target: target)
        case let .longPress(_, _, duration):
            .longPress(applicationID: applicationID, target: target, duration: duration)
        case let .type(_, _, text):
            .type(applicationID: applicationID, target: target, text: text)
        case let .fill(_, _, text):
            .fill(applicationID: applicationID, target: target, text: text)
        case .multiTouch:
            // Multi-touch grounds in the Runtime (`groundsInRuntime`), never here.
            throw TrailError(code: .internal, message: "A multi-touch element action must be grounded in the Runtime.")
        }
        return PlatformInputActionRequest(
            actionID: request.actionID,
            action: .element(platformAction),
        )
    }

    /// A capture that reads the frontmost app's tree is that app's only if the application context
    /// says it is in front. Another app or Home in front means the read was someone else's:
    /// `application_not_foreground`, the same answer an app-scoped capture gives (and the one the
    /// synchronization engine reads as "Home took the app away"). An unknown context cannot
    /// refute the read; it goes ahead and the log says so.
    static func requireForegroundSurface(
        _ applicationID: String,
        output: any PerceptionOutputConnection,
        applicationContext: SessionApplicationContext?,
    ) async throws {
        guard output.perceptionScope == .foregroundSurface else { return }
        guard let applicationContext else {
            RuntimeLog.debug(
                category: "perception",
                "Foreground-scoped capture without an application context; applicationId=\(applicationID, privacy: .hash)"
            )
            return
        }
        var context = await applicationContext.snapshot()
        let refutes: Bool = switch context.surface {
        case let .application(identifier): identifier != applicationID
        case .home: context.homeApplicationID != applicationID
        default: false
        }
        if refutes, await applicationContext.confirmForeground(applicationID) {
            // The cache trailed a relaunch made outside Trail; a fresh read has it.
            context = await applicationContext.snapshot()
        }
        let surface = context.surface
        switch surface {
        case let .application(identifier) where identifier == applicationID:
            return
        case .home where context.homeApplicationID == applicationID:
            // Reading the Home screen itself (to open an app from it).
            return
        case let .systemUI(owner?) where owner == applicationID:
            return
        case .unknown, .systemUI(nil):
            RuntimeLog.debug(
                category: "perception",
                "Application context cannot confirm the foreground; applicationId=\(applicationID, privacy: .hash) surface=\(surface.diagnosticValue, privacy: .private)"
            )
            return
        default:
            throw TrailError(
                code: .applicationNotForeground,
                message: "The requested application is not in the foreground.",
                details: [
                    .init(key: "expected", value: applicationID),
                    .init(key: "observed", value: surface.diagnosticValue),
                ] + surface.foregroundApplicationDetail(otherThan: applicationID),
            )
        }
    }

    /// Actions whose purpose is to take the target app out of the foreground.
    static func expectsApplicationToLeave(_ action: InputAction) -> Bool {
        guard case let .physical(physical) = action else { return false }
        switch physical {
        case .home, .appSwitcher: return true
        default: return false
        }
    }

    private static func platformRequest(for request: InputActionRequest) -> PlatformInputActionRequest {
        guard case let .physical(action) = request.action else {
            preconditionFailure("Semantic input must be grounded before platform dispatch.")
        }
        return PlatformInputActionRequest(
            actionID: request.actionID,
            action: .physical(action),
            scrollsPastScreenReader: request.scrollsPastScreenReader
        )
    }

    private static func capturePerceptionSnapshot(
        output: any PerceptionOutputConnection,
        request: PerceptionRequest,
        deviceID: DeviceID,
        token: GenerationToken,
        mutationSequence: UInt64,
        clock: any RuntimeClock,
        idGenerator: any RuntimeIDGenerator,
        applicationContext: SessionApplicationContext? = nil,
    ) async throws -> PerceptionSnapshot {
        let observation = try await output.capturePerception(request)
        try Task.checkCancellation()
        try await requireForegroundSurface(
            request.applicationID,
            output: output,
            applicationContext: applicationContext,
        )
        return try PerceptionSnapshotBuilder.build(
            observation: observation,
            request: request,
            snapshotID: idGenerator.makeID(prefix: "snapshot"),
            deviceID: deviceID,
            sessionID: token.sessionID,
            generation: token.ordinal,
            mutationSequence: mutationSequence,
            capturedAtMonotonicNanoseconds: clock.now(),
        )
    }

    private static func makeVisualObservation(
        sample: PlatformVisualSample,
        deviceID: DeviceID,
        token: GenerationToken,
        mutationSequence: UInt64,
    ) -> VisualObservation {
        VisualObservation(
            sample: sample,
            deviceID: deviceID,
            sessionID: token.sessionID,
            generation: token.ordinal,
            mutationSequence: mutationSequence,
        )
    }

    /// Races one visual wait against the synchronization deadline. The race is structured: after
    /// either branch wins, the other child is cancelled and awaited before this scope returns.
    /// The deadline branch yields once after waking so an already-available latest sample wins a
    /// tie, including under deterministic clocks that advance directly to the deadline.
    static func latestVisualSample(
        from subscription: any PlatformVisualObservationSubscription,
        deadline: UInt64,
        clock: any RuntimeClock,
    ) async throws -> PlatformVisualSample {
        try await withThrowingTaskGroup(of: VisualSampleDeadlineOutcome.self) { group in
            group.addTask {
                try await .sample(subscription.latest())
            }
            group.addTask {
                try await clock.sleep(untilMonotonicNanoseconds: deadline)
                try Task.checkCancellation()
                await Task.yield()
                return .timedOut
            }

            guard let outcome = try await group.next() else {
                throw TrailError(
                    code: .internal,
                    message: "The visual observation deadline race produced no outcome.",
                )
            }
            group.cancelAll()
            switch outcome {
            case let .sample(sample):
                return sample
            case .timedOut:
                throw TrailError(
                    code: .timeout,
                    message: "The visual observation exceeded the synchronization deadline.",
                    retryable: true,
                )
            }
        }
    }

    /// When the pre-dispatch visual baseline must have arrived: at most half of what is left of
    /// the wait, because the settle that follows needs the rest. A device that cannot sample that
    /// fast is better served by the semantic signal alone, or, with none beside it, by an action
    /// that fails before anything is sent instead of one sent with no time left to settle.
    static func visualBaselineDeadline(now: UInt64, deadline: UInt64) -> UInt64 {
        let remaining = deadline > now ? deadline - now : 0
        return now + remaining / 2
    }

    private static func addingDurations(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let sum = lhs.addingReportingOverflow(rhs)
        return sum.overflow ? UInt64.max : sum.partialValue
    }

    private static func shutdownConnection(
        _ connection: any DeviceSessionConnection,
        token: GenerationToken,
        deadline: UInt64,
        clock: any RuntimeClock,
    ) async -> SessionTeardownReport {
        switch await withRuntimeDeadline(
            until: deadline,
            clock: clock,
            operation: { await connection.shutdown() },
        ) {
        case let .completed(report):
            report
        case .timedOut:
            SessionTeardownReport(
                resourceAbsenceProven: false,
                failures: [
                    CleanupFailure(
                        resource: token.sessionID,
                        code: .timeout,
                        message: "Session teardown exceeded its retirement deadline.",
                    ),
                ],
            )
        }
    }

    private static func errorCode(for error: Error) -> TrailErrorCode {
        if let error = error as? TrailError {
            return error.code
        }
        if let error = error as? SessionSetupFailure {
            return error.error.code
        }
        if error is CancellationError {
            return .cancelled
        }
        return .internal
    }

    /// `application_not_foreground` while the keyguard is up is not about the app. Says which:
    /// `reason=keyguard_showing` + `deviceLocked=false` (a swipe continues) or
    /// `reason=device_locked` + `deviceLocked=true` (a credential is needed). Trail never unlocks
    /// the device by itself. Best effort: a failed read
    /// leaves the error as it was, with a debug line.
    private func namingDeviceLock(
        _ error: Error,
        connection: any DeviceSessionConnection
    ) async -> Error {
        await Self.namingDeviceLock(error, connection: connection)
    }

    static func namingDeviceLock(
        _ error: Error,
        connection: any DeviceSessionConnection
    ) async -> Error {
        guard let error = error as? TrailError,
              error.code == .applicationNotForeground,
              !error.details.contains(where: { $0.key == "reason" }),
              let protected = connection as? any ProtectedScreenConnection
        else { return error }
        let screen: ProtectedScreen?
        do {
            screen = try await protected.protectedScreen()
        } catch let readError {
            RuntimeLog.debug(
                category: "session",
                "device_lock_read_failed error=\(error: readError)"
            )
            return error
        }
        guard let screen, screen.kind == .lockScreen else { return error }
        let locked = !screen.isSwipeLock
        var details = error.details + [
            .init(key: "reason", value: locked ? "device_locked" : "keyguard_showing"),
            .init(key: "deviceLocked", value: locked ? "true" : "false"),
        ]
        if let credential = screen.credential, locked {
            details.append(.init(key: "credential", value: credential.rawValue))
        }
        return TrailError(
            code: error.code,
            message: locked
                ? "The device is locked, so the application is not in the foreground. "
                    + "Trail never unlocks the device; ask the user to unlock it."
                : "The keyguard is up (swipe up to continue, no credential asked), so the application "
                    + "is not in the foreground. Trail never unlocks the device; ask the user to swipe up.",
            retryable: error.retryable,
            details: details,
            causes: error.causes,
        )
    }

    /// Whether a generation retired for `failure` can be replaced by a working one: its Runner is
    /// gone, answers another build or broke its channel, and the next generation installs and
    /// starts it again. A device that went away, or a fence that ran out of time, is not fixed by
    /// opening once more, and the caller hears about it at once.
    static func newGenerationMayRecover(_ failure: TrailError) -> Bool {
        guard !failure.isDeviceDisconnection else { return false }
        switch failure.code {
        case .runnerUnavailable, .runnerIncompatible, .protocolMismatch, .unauthenticated:
            return true
        default:
            return false
        }
    }

    private static func isContained(_ error: any Error) -> Bool {
        (error as? TrailError)?.sparesSession == true
    }

    /// The current caller's task was cancelled and the failure is that cancellation.
    private static func isCallerCancellation(_ error: any Error) -> Bool {
        guard Task.isCancelled else { return false }
        return error is CancellationError || (error as? TrailError)?.code == .cancelled
    }

    private static func publicError(
        _ error: Error,
        fallback: TrailErrorCode,
        message: String,
    ) -> TrailError {
        if let error = error as? TrailError {
            return error
        }
        if let error = error as? SessionSetupFailure {
            return error.error
        }
        if error is CancellationError {
            return TrailError(code: .cancelled, message: "The operation was cancelled.")
        }
        return TrailError(
            code: fallback,
            message: message,
            retryable: fallback != .invalidArgument,
            causes: [.internal],
        )
    }
}

extension SessionSlot {
    /// The Session's clock, for operations built on `DeviceSessionAccess` (the element wait) that
    /// share the synchronization engine and must keep its time base.
    nonisolated var runtimeClock: any RuntimeClock { clock }
}

extension SessionSlot {
    /// Dispatches one input and says, on its receipt, how an element query found its element.
    ///
    /// A provider that resolves `accessibility` element input on Perception's own tree
    /// (`PerceptionTreeElementInput`, Android) matches exactly on the device. When it answers
    /// `target_not_found`, the query is grounded tolerantly on a fresh Perception snapshot — the
    /// same tree — and sent again as the element's exact target. No mutation ran in between: the
    /// platform refuses an absent target before touching anything.
    static func performElementMatchingInput(
        _ platformRequest: PlatformInputActionRequest,
        focus: ApplicationFocus? = nil,
        request: InputActionRequest,
        applicationID: String?,
        groundingBaseline: PerceptionSnapshot?,
        input: any InputConnection,
        perception: (any PerceptionOutputConnection)?,
        perceptionRequest: PerceptionRequest?,
        deviceID: DeviceID,
        token: GenerationToken,
        mutationSequence: UInt64,
        clock: any RuntimeClock,
        idGenerator: any RuntimeIDGenerator,
    ) async throws -> PlatformActionResult {
        guard case let .element(action) = request.action else {
            return try await input.performInput(platformRequest)
        }
        do {
            let result = try await input.performInput(platformRequest)
            if result.resolution?.matchedBy != nil { return result }
            let kind = groundingBaseline.flatMap {
                TolerantElementRegrounding.matchKind(action.query, in: $0)
            } ?? .exact
            return result.matched(by: kind)
        } catch let error as TrailError where error.code == .targetNotFound {
            guard input is any PerceptionTreeElementInput,
                  let applicationID,
                  let perception,
                  let perceptionRequest
            else { throw error }
            let snapshot: PerceptionSnapshot
            do {
                snapshot = try await capturePerceptionSnapshot(
                    output: perception,
                    request: perceptionRequest,
                    deviceID: deviceID,
                    token: token,
                    mutationSequence: mutationSequence,
                    clock: clock,
                    idGenerator: idGenerator,
                )
            } catch {
                RuntimeLog.debug(
                    category: "input",
                    "tolerant_regrounding_unavailable actionId=\(request.actionID, privacy: .id) error=\((error as? TrailError)?.code.rawValue ?? String(describing: type(of: error)), privacy: .private)"
                )
                throw error
            }
            guard let retry = try TolerantElementRegrounding.retryRequest(
                for: request,
                applicationID: applicationID,
                in: snapshot,
            ) else { throw error }
            RuntimeLog.debug(
                category: "input",
                "tolerant_regrounding actionId=\(request.actionID, privacy: .id) snapshotId=\(snapshot.snapshotID, privacy: .id)"
            )
            try await focus?.check()
            return try await input.performInput(retry).matched(by: .tolerant)
        }
    }
}

private extension TrailError {
    /// This failure, said to have happened before the action reached the device: the caller can
    /// repeat the call without sending anything twice. Nothing was torn down either: only a sample
    /// that is slow to arrive ran out of time.
    func beforeDispatch() -> TrailError {
        TrailError(
            code: code,
            message: "The screen could not be sampled in time, so nothing was sent to the device.",
            retryable: true,
            details: details + [.init(key: "reason", value: "action_not_dispatched")],
            causes: causes
        )
    }
}

/// The lease fence of a ready generation failed and retired it for a cause the next generation may
/// fix (`SessionSlot.newGenerationMayRecover`). Internal to `SessionSlot.open`, which creates that
/// generation once instead of failing the caller.
private struct LeaseFenceRetiredGeneration: Error {
    let failure: TrailError
}
