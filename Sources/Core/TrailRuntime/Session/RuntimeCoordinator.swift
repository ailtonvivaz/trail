import Synchronization

public final class RuntimeCoordinator: Sendable {
    private enum AdmissionPhase: Sendable {
        case accepting
        case draining
        case closed
    }

    private struct AdmissionState: Sendable {
        var phase: AdmissionPhase = .accepting
        var slots: [DeviceID: SessionSlot] = [:]
        var deviceTransitions: Set<DeviceID> = []
        var shutdownTask: Task<RuntimeShutdownReport, Never>?
        var powerWatch: Task<Void, Never>?
    }

    private let daemonBootID: String
    private let adapters: [DeviceNamespace: any SessionAdapter]
    private let discovery: DeviceDiscovery
    private let policy: RuntimePolicy
    private let clock: any RuntimeClock
    private let idGenerator: any RuntimeIDGenerator
    private let lifecycleSink: any RuntimeLifecycleEventSink
    private let leaseChangeSink: any SessionLeaseChangeSink
    private let deviceControl: DeviceControlCoordinator
    private let ownership: any DeviceOwnershipRegistry
    /// What Trail changed on devices and must put back; shared by every device's Session slot.
    private let restoreLedger: any DeviceRestoreLedger
    /// Generations of every device's Session for passive companions; outlives replaced slots.
    private let generationHub = SessionGenerationHub()
    private let deviceLifecycle = DeviceLifecycleCoordinator()
    private let admission = Mutex(AdmissionState())
    /// Created on the first use request (it needs `self`), then kept for the Runtime's life.
    private let usageKeeperBox = Mutex<DeviceUsageKeeper?>(nil)
    /// A tick when a device may be reachable again, for the keeper's reconnection.
    private let deviceAvailability = DeviceAvailabilitySignal()
    /// A tick when a use request or its state changed (`usageChanges()`).
    private let usageHub = UsageChangeHub()
    private let sessionOpeningHub = UsageChangeHub()
    /// The operation of the lease the use request holds.
    private static let useOperation = "device.use"

    public init(
        daemonBootID: String,
        adapters: [any SessionAdapter],
        policy: RuntimePolicy = .default,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        idGenerator: any RuntimeIDGenerator = UUIDRuntimeIDGenerator(),
        lifecycleSink: any RuntimeLifecycleEventSink = NoopRuntimeLifecycleEventSink(),
        leaseChangeSink: any SessionLeaseChangeSink = NoopSessionLeaseChangeSink(),
        ownership: any DeviceOwnershipRegistry = UnsharedDeviceOwnershipRegistry(),
        restoreLedger: any DeviceRestoreLedger = InMemoryDeviceRestoreLedger()
    ) throws {
        guard !daemonBootID.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Daemon boot ID must not be empty."
            )
        }

        var byNamespace: [DeviceNamespace: any SessionAdapter] = [:]
        for adapter in adapters {
            guard byNamespace[adapter.namespace] == nil else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Only one active Session adapter is allowed per device namespace.",
                    details: [.init(key: "namespace", value: adapter.namespace.rawValue)]
                )
            }
            byNamespace[adapter.namespace] = adapter
        }

        self.daemonBootID = daemonBootID
        self.adapters = byNamespace
        self.discovery = DeviceDiscovery(providers: adapters)
        self.policy = policy
        self.clock = clock
        self.idGenerator = idGenerator
        self.lifecycleSink = lifecycleSink
        let deviceControl = DeviceControlCoordinator(clock: clock, idGenerator: idGenerator)
        self.deviceControl = deviceControl
        self.leaseChangeSink = DeviceControlLeaseReleaseSink(
            downstream: leaseChangeSink,
            deviceControl: deviceControl
        )
        self.ownership = ownership
        self.restoreLedger = restoreLedger
    }

    /// Current single-agent exclusive control holder for `deviceID`, or `nil` when free.
    public func deviceControlHolder(for deviceID: DeviceID) async -> DeviceControlHolder? {
        await deviceControl.holder(for: deviceID)
    }

    /// All devices currently held by a single agent.
    public func allDeviceControlHolders() async -> [DeviceID: DeviceControlHolder] {
        await deviceControl.allHolders()
    }

    /// Immediately clears any active agent control reservation on `deviceID` (human Take Over or
    /// explicit control release). Returns the previous holder, or `nil` when already free.
    @discardableResult
    public func releaseDeviceControl(for deviceID: DeviceID) async -> DeviceControlHolder? {
        await deviceControl.releaseControl(for: deviceID)
    }

    /// Emits the set of devices whose exclusive agent control holder changed.
    public func deviceControlChanges() async -> AsyncStream<Set<DeviceID>> {
        await deviceControl.changes()
    }

    /// The other Trail on this Mac that owns `deviceID`, when one does.
    public func foreignHolder(of deviceID: DeviceID) -> DeviceHolder? {
        ownership.foreignHolder(of: deviceID)
    }

    /// A signal each time another Trail may have taken or let go of a device (`foreignHolder(of:)`
    /// answers who holds it now).
    public func holderChanges() -> AsyncStream<Void> {
        ownership.holderChanges()
    }

    /// The devices this daemon owns, now and after every change (`DeviceOwnershipRegistry`).
    public func ownedDevices() -> AsyncStream<Set<DeviceID>> {
        ownership.ownedDevices()
    }

    /// Lets go of the devices this daemon keeps without a Session that `snapshot` reports stopped,
    /// once a fresh read confirms it (a snapshot read while the device was booting must not take a
    /// boot's ownership away). The power watch does it for platforms with a cheap power read; this
    /// covers the others (Android) from the daemon's device observation. A device in a Trail start
    /// or restart is left alone. Devices whose state could not be read stay owned and are reported.
    @discardableResult
    public func releaseOwnershipOfStoppedDevices(
        in snapshot: DeviceDiscoverySnapshot
    ) async -> OwnershipStopReport {
        let stopped = Set(snapshot.devices.filter { $0.observedState == .stopped }.map(\.deviceID))
        guard !stopped.isEmpty else { return OwnershipStopReport() }
        let slots = admission.withLock { state in
            state.slots.filter { stopped.contains($0.key) && !state.deviceTransitions.contains($0.key) }
        }
        var report = OwnershipStopReport()
        for (deviceID, slot) in slots {
            guard await slot.holdsOwnershipWhileVacant, let adapter = adapters[deviceID.namespace] else { continue }
            let confirmed: DeviceObservedState
            if let power = await adapter.livePowerState(of: deviceID) {
                confirmed = power
            } else {
                do {
                    confirmed = try await adapter.resolveDevice(deviceID).observedState
                } catch {
                    report.unconfirmed.append(.init(deviceID: deviceID, error: error))
                    continue
                }
            }
            guard confirmed == .stopped,
                  admission.withLock({ !$0.deviceTransitions.contains(deviceID) })
            else { continue }
            await slot.releaseOwnershipOfStoppedDevice()
            report.released.append(deviceID)
        }
        return report
    }

    /// Takes `deviceID` over from the other Trail on this Mac that owns it, at the user's request:
    /// that Trail ends its Session and lets go, and the device stays for this daemon's next
    /// Session. Returns the previous holder, `nil` when nobody else owned it.
    public func takeOverDevice(deviceID: DeviceID) async throws -> DeviceHolder? {
        try await ownership.requestRelease(
            deviceID,
            timeoutNanoseconds: policy.retirementDeadlineNanoseconds + 10_000_000_000
        )
    }

    /// Lets the other Trails on this Mac take a device over: when one asks, the device's Session
    /// here ends with `device_in_use`, so its clients say who has it instead of reconnecting, and the
    /// device goes once no generation runs on it. The watch asks again on every tick until it does.
    public func startOwnershipWatch() {
        let ownership = ownership
        ownership.watchReleaseRequests { [weak self] deviceID, requester in
            guard let self else { return }
            let slot = self.admission.withLock { $0.slots[deviceID] }
            // The other Trail takes the device: this daemon's request goes first, or the keeper
            // would reopen the Session the moment it ends. Nothing reconnects after Take Over.
            await self.usageKeeperIfCreated()?.withdraw(deviceID, awaitTeardown: false)
            await slot?.setUsageRequested(false)
            guard let slot, await slot.holdsOwnership else {
                // The registry asks only about devices it still holds: with no slot holding it, a
                // boot claim is on its way to the slot (`keep`), which surrenders on the next tick.
                ownership.reportReleasePhase(deviceID, .retiring)
                return
            }
            let phase = await slot.surrender(reason: requester.inUseError(
                deviceID: deviceID,
                message: "Another Trail on this Mac took this device over."
            ))
            if let phase { ownership.reportReleasePhase(deviceID, phase) }
        }
    }

    public func discoverDevices() async -> DeviceDiscoverySnapshot {
        let snapshot = await discovery.discover()
        // What Trail could not put back on a device stays visible (`restore_pending`).
        let pending = admission.withLock { Array($0.slots.values) }
            .flatMap { $0.restorePendingDiagnostics }
        guard !pending.isEmpty else { return snapshot }
        return DeviceDiscoverySnapshot(
            devices: snapshot.devices,
            diagnostics: snapshot.diagnostics + pending,
            notConfigured: snapshot.notConfigured,
            configurationRequired: snapshot.configurationRequired
        )
    }

    /// Starts the device. The Trail that starts a device owns it from boot, before any Session, so
    /// another Trail cannot take it in between, and a stopped device another Trail still held is
    /// taken over; a device already started is not taken by starting it.
    /// `coldBoot` skips the saved boot snapshot of a virtual device that keeps one (Android Emulator).
    public func startDevice(deviceID: DeviceID, coldBoot: Bool = false) async throws -> DeviceStartResult {
        try await deviceLifecycle.start(deviceID: deviceID) {
            let adapter = try self.beginDeviceTransition(deviceID: deviceID, removeSlot: false).0
            defer { self.endDeviceTransition(deviceID: deviceID) }
            let claim = await self.claimForBoot(deviceID, adapter: adapter)
            do {
                let result = try await adapter.startDevice(deviceID, coldBoot: coldBoot)
                if let claim {
                    if result.alreadyStarted {
                        claim.release()
                    } else {
                        await self.keep(claim, for: deviceID)
                    }
                }
                return result
            } catch {
                claim?.release()
                throw error
            }
        }
    }

    /// How long a boot waits for another Trail to let go of the stopped device it is starting.
    private static let bootTakeOverTimeoutNanoseconds: UInt64 = 10_000_000_000

    /// The device for a boot this daemon makes: whoever starts a device owns it. A stopped device another Trail still holds (kept ownership, a quarantine) is
    /// asked for first, the way Take Over asks; a started device is never taken by starting it.
    /// Ownership never stops a boot: a claim that cannot be taken leaves the device to its first
    /// Session, which reports `device_in_use` where the user acts on it; the registry logs why.
    private func claimForBoot(_ deviceID: DeviceID, adapter: any SessionAdapter) async -> (any DeviceOwnership)? {
        if let slot = admission.withLock({ $0.slots[deviceID] }), await slot.holdsOwnership {
            return nil
        }
        if ownership.foreignHolder(of: deviceID) != nil {
            guard await Self.isStopped(deviceID, adapter: adapter) else { return nil }
            do {
                _ = try await ownership.requestRelease(
                    deviceID,
                    timeoutNanoseconds: Self.bootTakeOverTimeoutNanoseconds
                )
            } catch {
                // The registry logged the request and why it failed (`requestRelease`).
                return nil
            }
        }
        switch Result(catching: { try ownership.acquire(deviceID) }) {
        case let .success(claim):
            return claim
        case .failure:
            // Another Trail took it between the check and the claim, or the shared folder
            // failed: the boot goes on unowned (see above); the next open surfaces the cause.
            return nil
        }
    }

    /// Whether the device is stopped now, by a fresh read; `false` when it cannot be read.
    private static func isStopped(_ deviceID: DeviceID, adapter: any SessionAdapter) async -> Bool {
        if let power = await adapter.livePowerState(of: deviceID) {
            return power == .stopped
        }
        do {
            return try await adapter.resolveDevice(deviceID).observedState == .stopped
        } catch {
            return false
        }
    }

    /// Hands a boot's claim to the device's slot, creating it during the device transition.
    private func keep(_ claim: any DeviceOwnership, for deviceID: DeviceID) async {
        let slot = admission.withLock { state -> SessionSlot? in
            if let existing = state.slots[deviceID] { return existing }
            guard state.phase == .accepting, let adapter = adapters[deviceID.namespace] else { return nil }
            let slot = makeSlot(deviceID: deviceID, adapter: adapter)
            state.slots[deviceID] = slot
            return slot
        }
        guard let slot else {
            claim.release()
            return
        }
        await slot.adoptOwnership(claim)
    }

    public func stopDevice(deviceID: DeviceID) async throws -> DeviceStopResult {
        try await deviceLifecycle.stop(deviceID: deviceID) {
            // A stopped device is not in use: the request goes, or the retired slot would keep the
            // ownership for a use nobody holds.
            await self.usageKeeperIfCreated()?.withdraw(deviceID)
            await self.admission.withLock { $0.slots[deviceID] }?.setUsageRequested(false)
            let (adapter, slot) = try self.beginDeviceTransition(
                deviceID: deviceID,
                removeSlot: true
            )
            defer { self.endDeviceTransition(deviceID: deviceID) }
            try await Self.retire(slot, deviceID: deviceID, transition: .stop)
            await self.deviceControl.deviceStopped(deviceID: deviceID)
            return try await adapter.stopDevice(deviceID)
        }
    }

    /// Deletes a virtual device: stops it first when it is on (the Session slot is fenced and
    /// retired exactly like `stopDevice`), then the adapter removes it from the host. Refused when
    /// another Trail holds the device. Serializes with start/stop/restart of the same device.
    public func deleteDevice(deviceID: DeviceID) async throws -> DeviceDeleteResult {
        guard deviceID.namespace.environment != .physical else {
            throw TrailError(
                code: .invalidArgument,
                message: "Only a virtual device can be deleted.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        if let holder = ownership.foreignHolder(of: deviceID) {
            throw holder.inUseError(
                deviceID: deviceID,
                message: "Another Trail on this Mac is using this device. Ask it to let go (take over the device), then delete it."
            )
        }
        return try await deviceLifecycle.delete(deviceID: deviceID) {
            await self.usageKeeperIfCreated()?.withdraw(deviceID)
            await self.admission.withLock { $0.slots[deviceID] }?.setUsageRequested(false)
            let (adapter, slot) = try self.beginDeviceTransition(
                deviceID: deviceID,
                removeSlot: true
            )
            defer { self.endDeviceTransition(deviceID: deviceID) }
            try await Self.retire(slot, deviceID: deviceID, transition: .delete)
            await self.deviceControl.deviceStopped(deviceID: deviceID)
            let stopped = try await adapter.stopDevice(deviceID)
            let deleted = try await adapter.deleteDevice(deviceID)
            return DeviceDeleteResult(
                deviceID: deleted.deviceID,
                wasRunning: !stopped.alreadyStopped || deleted.wasRunning
            )
        }
    }

    /// Whether `restartDevice` would keep the device's Session (a ready Session whose platform
    /// restarts inside it), so a caller keeps what rides that Session (the screen stream).
    public func restartKeepsSession(deviceID: DeviceID) async -> Bool {
        guard let slot = admission.withLock({ $0.slots[deviceID] }) else { return false }
        return await slot.canRestartInSession()
    }

    /// Restarts the device. A ready Session whose platform restarts inside it
    /// (`DeviceRestartInSessionConnection`) keeps its generation and leases through the reboot, so
    /// the mirror shows the boot. Otherwise the device restarts the way `stopDevice` stops it: the
    /// Session slot is fenced and retired first, then the adapter restarts the device. It
    /// serializes with start/stop of the same device; new Sessions wait out the transition.
    public func restartDevice(deviceID: DeviceID) async throws -> DeviceRestartResult {
        try await deviceLifecycle.restart(deviceID: deviceID) {
            // A use request outlives the reboot: the keeper sees its Session end, shows
            // Reconnecting and reopens once the device is started again.
            let adapter = try self.beginDeviceTransition(deviceID: deviceID, removeSlot: false).0
            defer { self.endDeviceTransition(deviceID: deviceID) }
            let current = self.admission.withLock { $0.slots[deviceID] }
            if let current, let restarted = try await current.restartInSession() {
                // The Session and its leases ride through the reboot, so the agent keeps the device.
                return restarted
            }
            let slot = self.admission.withLock { state -> SessionSlot? in
                guard let slot = state.slots[deviceID] else { return nil }
                state.slots[deviceID] = nil
                return slot
            }
            try await Self.retire(slot, deviceID: deviceID, transition: .restart)
            await self.deviceControl.deviceStopped(deviceID: deviceID)
            // The retired slot let the device go; the boot that follows is this daemon's.
            let claim = await self.claimForBoot(deviceID, adapter: adapter)
            do {
                let result = try await adapter.restartDevice(deviceID)
                if let claim { await self.keep(claim, for: deviceID) }
                return result
            } catch {
                claim?.release()
                throw error
            }
        }
    }

    private enum DeviceTransition: String {
        case stop
        case restart
        case delete

        var sessionEndMessage: String {
            switch self {
            case .stop: "The device is transitioning to a stopped state."
            case .restart: "The device is restarting."
            case .delete: "The device is being deleted."
            }
        }
    }

    /// Retires the slot removed by a device transition and proves its resources are gone before
    /// the adapter changes the device's power state.
    private static func retire(
        _ slot: SessionSlot?,
        deviceID: DeviceID,
        transition: DeviceTransition
    ) async throws {
        guard let slot else { return }
        let failures = await slot.shutdown(
            error: TrailError(
                code: .deviceChanged,
                message: transition.sessionEndMessage,
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            ),
            terminalReason: .deviceTransition
        )
        guard failures.isEmpty else {
            throw TrailError(
                code: .runnerUnavailable,
                message: "The Session could not prove resource absence before device \(transition.rawValue).",
                retryable: true,
                details: Self.deviceStopFailureDetails(
                    deviceID: deviceID,
                    failures: failures
                ),
                causes: failures.map(\.code)
            )
        }
    }

    /// The device's portrait shell from host metadata, without a Session (`DeviceShellFrameProvider`).
    /// `nil` when the adapter has no shell for the device.
    public func resolveShellFrame(deviceID: DeviceID) async throws -> PlatformDeviceFrame? {
        guard let adapter = adapters[deviceID.namespace] else {
            throw TrailError(
                code: .deviceNotFound,
                message: "No adapter serves the requested device namespace.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard let provider = adapter as? any DeviceShellFrameProvider else { return nil }
        return try await provider.resolveShellFrame(deviceID)
    }

    /// Every hardware profile whose shell art Trail downloaded, across the adapters that download
    /// it (`DeviceShellArtProviding`), sorted and unique.
    public func downloadedShellArt() async -> [String] {
        var profiles = Set<String>()
        for provider in adapters.values.compactMap({ $0 as? any DeviceShellArtProviding }) {
            profiles.formUnion(await provider.downloadedShellArt())
        }
        return profiles.sorted()
    }

    /// Yields after any adapter's shell art download lands.
    public func shellArtChanges() -> AsyncStream<Void> {
        let providers = adapters.values.compactMap { $0 as? any DeviceShellArtProviding }
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // No adapter downloads art: nothing will ever land, and an ended signal would be reopened
        // over and over by its observer. The stream stays open until its consumer drops it.
        guard !providers.isEmpty else {
            // Held by the stream until termination, so it never finishes on its own.
            continuation.onTermination = { @Sendable _ in _ = continuation }
            return stream
        }
        let task = Task {
            await withTaskGroup(of: Void.self) { group in
                for provider in providers {
                    group.addTask {
                        for await _ in provider.shellArtChanges() { continuation.yield() }
                    }
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { @Sendable _ in task.cancel() }
        return stream
    }

    /// Why the device has, or lacks, its shell (`DeviceShellFrameRepairing`). Read-only.
    public func diagnoseShellFrame(deviceID: DeviceID) async throws -> DeviceShellFrameDiagnosis {
        try await shellFrameRepairer(for: deviceID).diagnoseShellFrame(deviceID)
    }

    /// Rewrites the device's host configuration so it has its shell, only when `confirmed`;
    /// unconfirmed, it returns the plan without writing.
    public func repairShellFrame(
        deviceID: DeviceID,
        confirmed: Bool
    ) async throws -> DeviceShellFrameRepairResult {
        try await shellFrameRepairer(for: deviceID).repairShellFrame(deviceID, confirmed: confirmed)
    }

    private func shellFrameRepairer(for deviceID: DeviceID) throws -> any DeviceShellFrameRepairing {
        guard let adapter = adapters[deviceID.namespace] else {
            throw TrailError(
                code: .deviceNotFound,
                message: "No adapter serves the requested device namespace.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard let repairer = adapter as? any DeviceShellFrameRepairing else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This platform's device shell is not diagnosed or repaired by Trail.",
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "capability", value: "deviceShellFrameRepair"),
                ]
            )
        }
        return repairer
    }

    /// Explicitly shows a device in the platform's simulator application. Never called
    /// implicitly.
    public func presentDevice(deviceID: DeviceID) async throws -> DevicePresentationReceipt {
        guard let adapter = adapters[deviceID.namespace] else {
            throw TrailError(
                code: .deviceNotFound,
                message: "No adapter serves the requested device namespace.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard let presenter = adapter as? any DevicePresentationProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This device cannot be shown in a simulator application.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return try await presenter.presentDevice(deviceID)
    }

    // MARK: - Use on demand

    /// Asks this daemon to use a physical device and keep using it (`DeviceUsageKeeper`): takes the
    /// device's ownership, opens its Session and holds it with a lease of the daemon's own until
    /// `releaseDevice`, reopening it when it ends while the request stands. Returns once the use
    /// is `inUse` or `failed`; the request outlives a failure and a deadline. Throws `device_in_use`
    /// when another Trail holds the device (the request is dropped), `device_not_ready` at the
    /// deadline (the request stays and keeps trying).
    public func useDevice(deviceID: DeviceID, deadline: Duration) async throws -> DeviceUsage {
        guard deviceID.namespace.environment == .physical else {
            throw TrailError(
                code: .invalidArgument,
                message: "Only a physical device is used on demand; a virtual device is turned on and off.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        if let holder = ownership.foreignHolder(of: deviceID) {
            throw holder.inUseError(deviceID: deviceID)
        }
        let target = try slot(for: deviceID)
        await target.setUsageRequested(true)
        let keeper = usageKeeper()
        // Subscribed before the request: a change between the request and the first read is kept.
        let changes = usageHub.stream()
        await keeper.request(deviceID)

        let deadlineAt = monotonicDeadline(after: deadline, from: clock.now())
        let settled = await withRuntimeDeadline(until: deadlineAt, clock: clock) {
            if let outcome = await keeper.outcome(of: deviceID) { return outcome }
            for await _ in changes {
                if let outcome = await keeper.outcome(of: deviceID) { return outcome }
            }
            return DeviceUsageKeeper.Outcome.withdrawn
        }
        switch settled {
        case .timedOut:
            throw TrailError(
                code: .deviceNotReady,
                message: "Trail is still opening the device; it keeps trying.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "reason", value: "use_pending"),
                ]
            )
        case let .completed(.rejected(error)):
            throw error
        case .completed(.withdrawn):
            throw Self.useStoppedError(deviceID: deviceID)
        case .completed(.inUse), .completed(.failed):
            return await deviceUsage()[deviceID] ?? .free
        }
    }

    /// Ends the use of a device: the request goes, the keeper's lease closes and every other lease
    /// on the Session ends with `device_not_ready` (`reason=use_stopped`); nothing reopens it.
    /// Returns whether a request stood.
    @discardableResult
    public func releaseDevice(deviceID: DeviceID) async -> Bool {
        // Only a use request is released: a device nobody asked to use (a virtual device, a phone
        // a client drives with directed commands) keeps its Session and its clients.
        guard deviceID.namespace.environment == .physical else { return false }
        let keeper = usageKeeperIfCreated()
        let hadRequest = await keeper?.entry(of: deviceID) != nil
        guard hadRequest else { return false }
        await keeper?.withdraw(deviceID)
        if let target = admission.withLock({ $0.slots[deviceID] }) {
            // A vacant slot has no Session to end; invalidating it would only record a failure.
            if await target.usageFacts().phase != .vacant {
                await target.invalidate(reason: Self.useStoppedError(deviceID: deviceID))
            }
            await target.setUsageRequested(false)
        }
        return hadRequest
    }

    /// The use axis of every device with a Session slot or a use request. A device in neither is
    /// free (`DeviceUsage.free`). Reads memory only: it never opens or wakes anything.
    public func deviceUsage() async -> [DeviceID: DeviceUsage] {
        let slots = admission.withLock { $0.slots }
        let entries = await usageKeeperIfCreated()?.entries() ?? [:]
        var result: [DeviceID: DeviceUsage] = [:]
        for (deviceID, slot) in slots {
            result[deviceID] = Self.usage(of: deviceID, facts: await slot.usageFacts(), entry: entries[deviceID])
        }
        for (deviceID, entry) in entries where result[deviceID] == nil {
            result[deviceID] = Self.usage(of: deviceID, facts: .vacant, entry: entry)
        }
        return result
    }

    /// A signal each time a use request or its state changed (`deviceUsage()` answers what it is
    /// now). Ends when the Runtime shuts down.
    public func usageChanges() -> AsyncStream<Void> {
        usageHub.stream()
    }

    /// A signal each time a directed command or a use request opened the Session of a physical
    /// device: what a passive reader was refused (`reason=not_in_use`) may answer now. A Session a
    /// passive reader itself brought back is not signaled, so a reading that fails never causes
    /// the next one. Ends when the Runtime shuts down.
    public func sessionOpenings() -> AsyncStream<Void> {
        sessionOpeningHub.stream()
    }

    /// Tells the keeper a device may be reachable again (the device catalog or a holder changed),
    /// so a reconnecting device tries at once instead of at its next interval.
    public func noteDeviceAvailability() {
        deviceAvailability.notify()
    }

    private static func usage(
        of deviceID: DeviceID,
        facts: SessionUsageFacts,
        entry: DeviceUsageKeeper.Entry?
    ) -> DeviceUsage {
        if let entry {
            return DeviceUsage(
                state: entry.state,
                requested: true,
                activeOperations: facts.finiteOperations,
                failureCode: entry.failureCode,
                failureReason: entry.failureReason
            )
        }
        // A virtual device is in use while a client holds a long lease; a physical one only on request.
        let inUse = deviceID.namespace.environment != .physical && facts.hasClientLease
        return DeviceUsage(
            state: inUse ? .inUse : .free,
            requested: false,
            activeOperations: facts.finiteOperations
        )
    }

    private static func useStoppedError(deviceID: DeviceID) -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: "The device was stopped in Trail.",
            retryable: true,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "reason", value: "use_stopped"),
            ]
        )
    }

    private func usageKeeperIfCreated() -> DeviceUsageKeeper? {
        usageKeeperBox.withLock { $0 }
    }

    private func usageKeeper() -> DeviceUsageKeeper {
        usageKeeperBox.withLock { box in
            if let keeper = box { return keeper }
            let daemonBootID = daemonBootID
            let idGenerator = idGenerator
            let adapters = adapters
            let generationHub = generationHub
            let keeper = DeviceUsageKeeper(
                host: DeviceUsageKeeper.Host(
                    openSession: { [weak self] deviceID, owner in
                        guard let self else {
                            throw TrailError(
                                code: .daemonUnavailable,
                                message: "The Runtime is closed.",
                                retryable: true
                            )
                        }
                        // A slot made after a retirement (restart, cable out) starts without the
                        // request; the keeper's open marks it, so its vacancy keeps the ownership.
                        // Only while this keeper task stands: a withdrawal cancels it first.
                        try Task.checkCancellation()
                        try await self.slot(for: deviceID).requestUsageForKeeper()
                        return try await self.openSession(deviceID: deviceID, owner: owner)
                    },
                    generations: { deviceID in generationHub.stream(deviceID: deviceID) },
                    livePower: { deviceID in await adapters[deviceID.namespace]?.livePowerState(of: deviceID) },
                    expectsTransientReconnect: { deviceID in
                        await adapters[deviceID.namespace]?.expectsTransientReconnect(of: deviceID) ?? false
                    },
                    makeOwner: {
                        try SessionOwnerRequest(
                            clientKind: .daemon,
                            clientInstanceID: "daemon-\(daemonBootID)",
                            operation: Self.useOperation,
                            correlationID: idGenerator.makeID(prefix: "correlation")
                        )
                    },
                    requestEnded: { [weak self] deviceID in
                        let target = self?.admission.withLock { $0.slots[deviceID] }
                        await target?.setUsageRequested(false)
                    }
                ),
                clock: clock,
                reconnectIntervalNanoseconds: policy.usageReconnectIntervalNanoseconds,
                reconnectCeilingNanoseconds: policy.usageReconnectCeilingNanoseconds,
                stableSessionNanoseconds: policy.usageStableSessionNanoseconds,
                giveUpNanoseconds: policy.usageGiveUpNanoseconds,
                signal: deviceAvailability,
                changes: usageHub
            )
            box = keeper
            return keeper
        }
    }

    /// Opens a lease. When the adapter proves the started device needs a restart
    /// (`DeviceRecovery`), the device is restarted once and the open is retried once.
    ///
    /// On a physical device nobody asked to use, an owner that only reads used devices
    /// (`SessionClientKind.opensOnlyUsedDevices`) gets a lease on the Session already open, or
    /// `device_not_ready` (`reason=not_in_use`): nothing opens on its account.
    public func openSession(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> SessionHandle {
        do {
            return try await openSessionOnce(deviceID: deviceID, owner: owner)
        } catch where DeviceRecovery.requiresRestart(error) {
            _ = try await startDevice(deviceID: deviceID)
            return try await openSessionOnce(deviceID: deviceID, owner: owner)
        }
    }

    /// `openSession` for whoever opens a physical device on purpose (a directed command, the use
    /// request): when it created the Session, tells `sessionOpenings()`.
    private func openSessionAnnouncing(
        slot: SessionSlot,
        owner: SessionOwnerRequest
    ) async throws -> LeaseGrant {
        let wasReady = await slot.usageFacts().phase == .ready
        let grant = try await slot.open(owner: owner)
        if !wasReady { sessionOpeningHub.notify() }
        return grant
    }

    private func openSessionOnce(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> SessionHandle {
        let slot = try slot(for: deviceID)
        let reservation = try await deviceControl.beginOpening(deviceID: deviceID, owner: owner)
        let grant: LeaseGrant
        do {
            let announces = deviceID.namespace.environment == .physical
                && (!owner.clientKind.opensOnlyUsedDevices
                    || (owner.clientKind == .daemon && owner.operation == Self.useOperation))
            grant = announces
                ? try await openSessionAnnouncing(slot: slot, owner: owner)
                : try await slot.open(owner: owner)
        } catch {
            if let reservation {
                await deviceControl.cancelOpening(deviceID: deviceID, reservation: reservation)
            }
            throw error
        }
        // A lease the caller never receives is a failed open: it gives control back without
        // starting or renewing the agent's grace. Control forgets the lease before the slot
        // releases it, so the release the sink reports later matches no lease and ends nothing.
        if let reservation {
            do {
                try Task.checkCancellation()
            } catch {
                await deviceControl.cancelOpening(deviceID: deviceID, reservation: reservation)
                await slot.release(lease: grant.identity)
                throw error
            }
            await deviceControl.bindLease(
                deviceID: deviceID,
                reservation: reservation,
                leaseID: grant.identity.leaseID
            )
        }
        do {
            try Task.checkCancellation()
        } catch {
            if reservation != nil {
                await deviceControl.abandonLease(deviceID: deviceID, leaseID: grant.identity.leaseID)
            }
            await slot.release(lease: grant.identity)
            throw error
        }
        let deviceControl = self.deviceControl
        let leaseID = grant.identity.leaseID
        let onClose: (@Sendable () async -> Void)? = reservation == nil ? nil : { @Sendable in
            await deviceControl.leaseReleased(deviceID: deviceID, leaseID: leaseID)
        }
        return SessionHandle(slot: slot, grant: grant, onClose: onClose)
    }

    /// Runs one finite operation on the device's Session, opening it when needed.
    ///
    /// A `.read` that fails because the Session's Runner was lost under it (killed, uninstalled or
    /// replaced from outside), and whose failure retired the generation, runs once more on the
    /// next generation, which installs and starts the Runner again: a read never changed the
    /// device, so repeating it is safe. A `.change` is never repeated: it may have reached the
    /// device, and its caller hears the failure (`action_outcome_unknown` when the outcome is
    /// unknown); the next operation opens the next generation.
    public func withSession<Result: Sendable>(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        kind: SessionOperationKind = .change,
        operation: @Sendable (DeviceSessionAccess) async throws -> Result
    ) async throws -> Result {
        do {
            return try await runFiniteOperation(deviceID: deviceID, owner: owner, operation: operation)
        } catch let failure as FiniteOperationFailure {
            guard kind == .read,
                  failure.generationEnded,
                  let trailError = failure.error as? TrailError,
                  SessionSlot.newGenerationMayRecover(trailError),
                  !Task.isCancelled
            else { throw failure.error }
            RuntimeLog.session.notice("Read runs again after its Runner was lost", [
                "device": .public(deviceID),
                "error.code": .public(trailError.code),
            ])
            do {
                return try await runFiniteOperation(deviceID: deviceID, owner: owner, operation: operation)
            } catch let again as FiniteOperationFailure {
                throw again.error
            }
        }
    }

    /// One finite operation on one lease. An error from the operation comes back as
    /// `FiniteOperationFailure`, saying whether it ended the generation; an error opening the
    /// Session comes back as is.
    private func runFiniteOperation<Result: Sendable>(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        operation: @Sendable (DeviceSessionAccess) async throws -> Result
    ) async throws -> Result {
        let handle = try await openSession(deviceID: deviceID, owner: owner)
        // One finite operation: a route move to a better transport waits for it instead of cutting it.
        await handle.markFiniteOperation()
        do {
            let result = try await operation(handle.access)
            await handle.close()
            return result
        } catch {
            let generationEnded = await handle.generationEnded()
            await handle.close()
            throw FiniteOperationFailure(error: error, generationEnded: generationEnded)
        }
    }

    public func sessionSnapshots() async -> [SessionSnapshot] {
        let slots = admission.withLock { Array($0.slots.values) }
        return await withTaskGroup(of: SessionSnapshot?.self) { group in
            for slot in slots {
                group.addTask { await slot.snapshot() }
            }
            var snapshots: [SessionSnapshot] = []
            for await snapshot in group {
                if let snapshot {
                    snapshots.append(snapshot)
                }
            }
            return snapshots.sorted { lhs, rhs in
                if lhs.deviceID != rhs.deviceID {
                    return lhs.deviceID < rhs.deviceID
                }
                return lhs.generation < rhs.generation
            }
        }
    }

    /// The screen reader of every device with a ready Session, read through each platform's cheap
    /// observation. Devices without a Session, without a reader or whose read failed are
    /// absent: the list never wakes a device to ask.
    public func screenReaderStates() async -> [DeviceID: ScreenReaderState] {
        let slots = admission.withLock { $0.slots }
        return await withTaskGroup(of: (DeviceID, ScreenReaderState?).self) { group in
            for (deviceID, slot) in slots {
                group.addTask { (deviceID, await slot.observedScreenReaderState()) }
            }
            var states: [DeviceID: ScreenReaderState] = [:]
            for await (deviceID, state) in group {
                if let state { states[deviceID] = state }
            }
            return states
        }
    }

    public func invalidateSession(deviceID: DeviceID, reason: TrailError) async {
        let slot = admission.withLock { $0.slots[deviceID] }
        await slot?.invalidate(reason: reason)
    }

    /// Ends the Session of every device that stopped outside Trail (Device Hub, `simctl`), so
    /// nothing it owns — a Runner host above all — boots the device again. Returns those devices.
    @discardableResult
    public func retireSessionsOfStoppedDevices() async -> [DeviceID] {
        let slots = admission.withLock { state in
            state.deviceTransitions.isEmpty
                ? Array(state.slots)
                : state.slots.filter { !state.deviceTransitions.contains($0.key) }
        }
        var retired: [DeviceID] = []
        for (deviceID, slot) in slots {
            // A device this daemon keeps without a Session (ownership outlives it) goes with the device.
            if await slot.holdsOwnershipWhileVacant {
                if let adapter = adapters[deviceID.namespace],
                   let power = await adapter.livePowerState(of: deviceID),
                   power != .started
                {
                    await slot.releaseOwnershipOfStoppedDevice()
                }
                continue
            }
            guard let snapshot = await slot.snapshot(),
                  snapshot.state == .ready || snapshot.state == .creating,
                  let adapter = adapters[deviceID.namespace],
                  let power = await adapter.livePowerState(of: deviceID)
            else { continue }
            if power == .started {
                // Always cable priority: a Session never changes route by itself, so one opened
                // over Wi-Fi is retired when the cable of the same boot is usable; the next lease
                // opens on USB. The slot waits for a running action instead of cutting it.
                if snapshot.state == .ready, await adapter.livePreferredRouteAvailable(of: deviceID) {
                    RuntimeLog.session.notice("Session moves to the preferred route", [
                        "device": .public(deviceID),
                    ])
                    await slot.retireForPreferredRoute(reason: TrailError(
                        code: .deviceChanged,
                        message: "The device's USB cable is connected; Trail moves its Session to the cable.",
                        retryable: true,
                        details: [
                            .init(key: "deviceId", value: deviceID.rawValue),
                            .init(key: "reason", value: "preferred_route"),
                        ]
                    ))
                }
                continue
            }
            // A physical device is never stopped: unavailable is its generation's transport gone,
            // or the device still connected but no longer usable.
            //
            // The first mirror of an iPhone/iPad that only mirrors over the cable (CMIO) makes it
            // switch USB configuration and drop off the bus for a moment. While the adapter expects
            // that, the drop is not the device going away: the Session stays and its own streams end
            // the Session if the device is really gone (`handleStreamFailure`); the long watch
            // interval re-checks once the window closes.
            if deviceID.namespace.environment == .physical,
               power == .unavailable,
               await adapter.expectsTransientReconnect(of: deviceID)
            {
                RuntimeLog.session.debug("Power watch keeps the Session through an expected USB reconfiguration", [
                    "device": .public(deviceID),
                ])
                continue
            }
            let reason = deviceID.namespace.environment == .physical && power == .unavailable
                ? TrailError.physicalDeviceUnavailable(
                    deviceID: deviceID,
                    diagnostic: await adapter.liveUnavailability(of: deviceID)
                )
                : TrailError(
                    code: .deviceNotReady,
                    message: "The device stopped outside Trail.",
                    retryable: true,
                    details: [
                        .init(key: "deviceId", value: deviceID.rawValue),
                        .init(key: "observedState", value: power.rawValue),
                    ]
                )
            await slot.invalidate(reason: reason)
            await deviceControl.deviceStopped(deviceID: deviceID)
            retired.append(deviceID)
        }
        return retired
    }

    /// Starts the power watch: `retireSessionsOfStoppedDevices()` on every element of `changes`
    /// (the device catalog changed: the caller yields a signal) and, as a safety net for a change
    /// no signal reported, on the policy's long interval, until shutdown. Idempotent.
    public func startPowerWatch(changes: AsyncStream<Void> = AsyncStream { $0.finish() }) {
        admission.withLock { state in
            guard state.powerWatch == nil, state.phase == .accepting else { return }
            let interval = policy.devicePowerWatchIntervalNanoseconds
            state.powerWatch = Task { [weak self] in
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { [weak self] in
                        for await _ in changes {
                            guard let self else { return }
                            await self.retireSessionsOfStoppedDevices()
                        }
                    }
                    group.addTask { [weak self] in
                        while !Task.isCancelled {
                            do {
                                try await Task.sleep(nanoseconds: interval)
                            } catch {
                                return
                            }
                            guard let self else { return }
                            await self.retireSessionsOfStoppedDevices()
                        }
                    }
                    await group.waitForAll()
                }
            }
        }
    }

    /// The Session generations of `deviceID` for a passive companion: the live generation, if
    /// any, as `.ready` on subscribe, then `.ready` for each new generation and `.ending` before the
    /// teardown of each. Subscribing creates nothing and keeps nothing alive: no Session is opened
    /// or extended, idle retirement ignores the companion, and a failure through its access never
    /// retires the generation. The stream ends when the Runtime shuts down.
    public func sessionGenerations(deviceID: DeviceID) -> AsyncStream<SessionGenerationEvent> {
        generationHub.stream(deviceID: deviceID)
    }

    public func retireIdleSessions() async {
        let slots = admission.withLock { Array($0.slots.values) }
        let now = clock.now()
        await withDiscardingTaskGroup { group in
            for slot in slots {
                group.addTask { await slot.retireIfIdle(at: now) }
            }
        }
    }

    public func shutdown() async -> RuntimeShutdownReport {
        let task = admission.withLock { state -> Task<RuntimeShutdownReport, Never> in
            if let existing = state.shutdownTask {
                return existing
            }

            state.phase = .draining
            ownership.stopWatching()
            state.powerWatch?.cancel()
            state.powerWatch = nil
            let slots = Array(state.slots.values)
            let adapters = Array(self.adapters.values)
            let keeper = self.usageKeeperIfCreated()
            let task = Task<RuntimeShutdownReport, Never> {
                // The keeper's leases close first; admission is draining, so nothing reopens them.
                await keeper?.stopAll()
                return await Self.performShutdown(
                    slots: slots,
                    adapters: adapters,
                    policy: self.policy,
                    clock: self.clock
                )
            }
            state.shutdownTask = task
            return task
        }

        let report = await task.value
        await deviceControl.stop()
        generationHub.finish()
        usageHub.finish()
        sessionOpeningHub.finish()
        admission.withLock { state in
            state.phase = .closed
        }
        return report
    }

    /// The same target used by the operation, for crash attribution before it takes its lease.
    package func selectedApplicationID(deviceID: DeviceID, owner: SessionOwnerRequest) async -> String? {
        let slot = admission.withLock { $0.slots[deviceID] }
        return await slot?.selectedApplicationID(for: owner)
    }

    func slot(for deviceID: DeviceID) throws -> SessionSlot {
        try admission.withLock { state in
            guard state.phase == .accepting else {
                throw TrailError(
                    code: .daemonUnavailable,
                    message: "The Runtime is draining or closed.",
                    retryable: true
                )
            }
            guard !state.deviceTransitions.contains(deviceID) else {
                throw TrailError(
                    code: .deviceNotReady,
                    message: "The device is transitioning and cannot admit a new Session.",
                    retryable: true,
                    details: [.init(key: "deviceId", value: deviceID.rawValue)]
                )
            }
            if let existing = state.slots[deviceID] {
                return existing
            }
            guard let adapter = adapters[deviceID.namespace] else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "No Session adapter is available for this device namespace.",
                    details: [.init(key: "namespace", value: deviceID.namespace.rawValue)]
                )
            }

            let slot = makeSlot(deviceID: deviceID, adapter: adapter)
            state.slots[deviceID] = slot
            return slot
        }
    }

    private func makeSlot(deviceID: DeviceID, adapter: any SessionAdapter) -> SessionSlot {
        let hub = usageHub
        return SessionSlot(
            deviceID: deviceID,
            daemonBootID: daemonBootID,
            adapter: adapter,
            policy: policy,
            clock: clock,
            idGenerator: idGenerator,
            lifecycleSink: lifecycleSink,
            leaseChangeSink: leaseChangeSink,
            ownershipRegistry: ownership,
            restoreLedger: restoreLedger,
            generationHub: generationHub,
            usageChanged: { hub.notify() }
        )
    }

    private func beginDeviceTransition(
        deviceID: DeviceID,
        removeSlot: Bool
    ) throws -> (any SessionAdapter, SessionSlot?) {
        try admission.withLock { state in
            guard state.phase == .accepting else {
                throw TrailError(
                    code: .daemonUnavailable,
                    message: "The Runtime is draining or closed.",
                    retryable: true
                )
            }
            guard !state.deviceTransitions.contains(deviceID) else {
                throw TrailError(
                    code: .deviceNotReady,
                    message: "The device already has a lifecycle transition in progress.",
                    retryable: true,
                    details: [.init(key: "deviceId", value: deviceID.rawValue)]
                )
            }
            guard let adapter = adapters[deviceID.namespace] else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "No Session adapter is available for this device namespace.",
                    details: [.init(key: "namespace", value: deviceID.namespace.rawValue)]
                )
            }
            state.deviceTransitions.insert(deviceID)
            let slot = removeSlot ? state.slots.removeValue(forKey: deviceID) : nil
            return (adapter, slot)
        }
    }

    private func endDeviceTransition(deviceID: DeviceID) {
        admission.withLock { state in
            state.deviceTransitions.remove(deviceID)
        }
    }

    private static func deviceStopFailureDetails(
        deviceID: DeviceID,
        failures: [CleanupFailure]
    ) -> [TrailErrorDetail] {
        var details = [TrailErrorDetail(key: "deviceId", value: deviceID.rawValue)]
        for failure in failures.prefix(8) {
            details.append(.init(key: "cleanupResource", value: failure.resource))
            details.append(.init(key: "cleanupCode", value: failure.code.rawValue))
        }
        return details
    }

    private static func performShutdown(
        slots: [SessionSlot],
        adapters: [any SessionAdapter],
        policy: RuntimePolicy,
        clock: any RuntimeClock
    ) async -> RuntimeShutdownReport {
        // Before any teardown, while every connection still answers.
        await withTaskGroup(of: Void.self) { group in
            for slot in slots {
                group.addTask { await slot.prepareForRuntimeShutdown() }
            }
        }
        var failures = await withTaskGroup(of: [CleanupFailure].self) { group in
            for slot in slots {
                group.addTask { await slot.shutdown() }
            }
            var collected: [CleanupFailure] = []
            for await result in group {
                collected.append(contentsOf: result)
            }
            return collected
        }

        let adapterFailures = await withTaskGroup(of: [CleanupFailure].self) { group in
            for adapter in adapters {
                group.addTask {
                    let deadline = runtimeDeadline(
                        after: policy.shutdownSlotTeardownNanoseconds,
                        clock: clock
                    )
                    switch await withRuntimeDeadline(
                        until: deadline,
                        clock: clock,
                        operation: { await adapter.shutdownAdapter() }
                    ) {
                    case let .completed(failures):
                        return failures
                    case .timedOut:
                        return [
                            CleanupFailure(
                                resource: "adapter:\(adapter.namespace.rawValue)",
                                code: .timeout,
                                message: "Adapter shutdown exceeded its deadline."
                            ),
                        ]
                    }
                }
            }
            var collected: [CleanupFailure] = []
            for await result in group {
                collected.append(contentsOf: result)
            }
            return collected
        }
        failures.append(contentsOf: adapterFailures)
        failures.sort {
            ($0.resource, $0.code.rawValue, $0.message)
                < ($1.resource, $1.code.rawValue, $1.message)
        }
        return RuntimeShutdownReport(cleanupFailures: failures)
    }
}

/// What `releaseOwnershipOfStoppedDevices` did: devices let go, and devices whose stop could not be
/// confirmed (kept; the caller logs why).
public struct OwnershipStopReport: Sendable {
    public struct Unconfirmed: Sendable {
        public let deviceID: DeviceID
        public let error: any Error
    }

    public var released: [DeviceID] = []
    public var unconfirmed: [Unconfirmed] = []

    public init() {}
}

/// The error of a finite operation, with whether it retired the generation it ran on.
private struct FiniteOperationFailure: Error {
    let error: any Error
    let generationEnded: Bool
}
