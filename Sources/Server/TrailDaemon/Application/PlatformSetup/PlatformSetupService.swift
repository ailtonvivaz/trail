import Foundation
import TrailRuntime
import TrailTools

/// Platform setup for the daemon: one place that detects what each platform lacks, runs the
/// plan as a daemon-owned job, watches it, and tells observers when anything changed.
///
/// - Providers (one per platform) detect and run steps; nothing here knows what a platform is.
/// - A job belongs to the daemon, not to the caller: it survives the request that started it and
///   ends only by finishing, failing, a cancel, or `cancelAllForShutdown()`.
/// - One watchdog serves every platform (stall, network, timeouts); `bytesPerSecond` appears
///   only after a steady window.
/// - A terminal outcome stays in the snapshot until the next `start` or until detection says
///   `ready`. The last job of each platform is persisted; one found running after a restart
///   becomes `interrupted`.
actor PlatformSetupService {
    enum CancelReason: Sendable, Hashable {
        case user
        case timeout
        case network
        case shutdown
    }

    private struct Live {
        var jobID: String
        /// What the job was asked to set up (the identity of its request).
        var request: PlatformSetupRunInput?
        var task: Task<Void, Never>?
        var watchdog: Task<Void, Never>?
        var network: Task<Void, Never>?
        var cancelReason: CancelReason?
        var lastBytes: Int64?
        var lastByteAt: Date
        var networkDownSince: Date?
        var stalledSince: Date?
        var rateStart: (at: Date, bytes: Int64)?
    }

    private static let logger = TrailLogger(.daemon, "platform-setup")

    /// One step of the plan a job runs: the kind the job exposes plus the component handed to the
    /// provider.
    private struct PlannedStep: Sendable {
        var kind: PlatformSetupStepKind
        var component: String?
    }

    private let providers: [DevicePlatform: any PlatformSetupProvider]
    private let store: PlatformSetupJobStore
    private let clock: any PlatformSetupClock
    private let network: any PlatformSetupNetworkMonitoring
    private let diskSpace: @Sendable () -> HostDiskSpace?
    private let timings: PlatformSetupTimings
    private let idGenerator: @Sendable () -> String
    private let signal = ChangeSignal<Int>()
    /// Detection, phase and outcome changes only (never progress), for the host readiness re-probe.
    private let structuralSignal = ChangeSignal<Int>()

    private var loaded = false
    private var shuttingDown = false
    private var entries: [DevicePlatform: PlatformSetupEntry] = [:]
    private var jobs: [DevicePlatform: PlatformSetupJobState] = [:]
    private var live: [DevicePlatform: Live] = [:]
    private var networkUp = true
    private var lastNotifyAt: Date?
    private var trailingNotifyScheduled = false
    private var providerObservers: [Task<Void, Never>] = []

    init(
        providers: [any PlatformSetupProvider],
        store: PlatformSetupJobStore,
        clock: any PlatformSetupClock = SystemPlatformSetupClock(),
        network: any PlatformSetupNetworkMonitoring = NWPathPlatformSetupNetworkMonitor(),
        diskSpace: @escaping @Sendable () -> HostDiskSpace? = { PlatformSetupDiskSpace.read() },
        timings: PlatformSetupTimings = .standard,
        idGenerator: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() }
    ) {
        self.providers = Dictionary(uniqueKeysWithValues: providers.map { ($0.platform, $0) })
        self.store = store
        self.clock = clock
        self.network = network
        self.diskSpace = diskSpace
        self.timings = timings
        self.idGenerator = idGenerator
    }

    // MARK: - Observation

    /// Wakes the `platformSetup` topic: phase and outcome changes at once, progress at most
    /// every `PlatformSetupTimings.progressInterval`. The observer re-reads `snapshot()`.
    nonisolated func changes() -> AsyncStream<Void> {
        signal.changes()
    }

    /// Wakes on detection, phase and outcome changes, never on progress updates: what the host
    /// readiness re-probe listens to (a multi-GB download must not re-probe four times a second).
    nonisolated func structuralChanges() -> AsyncStream<Void> {
        structuralSignal.changes()
    }

    /// What every platform needs and every job's state. Detects once, on first use; later
    /// detections come from `detect()` and the providers' change signals.
    func snapshot() async -> PlatformSetupSnapshot {
        await ensureLoaded()
        if entries.count < providers.count { await detectAll() }
        return currentSnapshot()
    }

    /// Detects again now (detection is never remembered).
    @discardableResult
    func detect() async -> PlatformSetupSnapshot {
        await ensureLoaded()
        await detectAll()
        return currentSnapshot()
    }

    /// Re-detects when a provider signals a change (a simulator created outside Trail).
    func startObservingProviders() {
        guard providerObservers.isEmpty else { return }
        for (platform, provider) in providers {
            providerObservers.append(Task { [weak self] in
                for await _ in provider.changes() {
                    await self?.providerChanged(platform)
                }
            })
        }
    }

    func stopObservingProviders() {
        for observer in providerObservers { observer.cancel() }
        providerObservers.removeAll()
    }

    // MARK: - Start, cancel, wait

    /// Starts the platform's plan, or answers the job already running (idempotent).
    ///
    /// Refuses, running nothing, when the plan is blocked (`capability_unavailable`, detail
    /// `reason`), the disk is short (`capability_unavailable`, detail `reason` =
    /// `insufficient_disk_space` with `needBytes`/`freeBytes`), or `confirm` is false
    /// (`confirmation_required` with the plan in the details). A device in use blocks like the
    /// toolchain (`device_in_use`, detail `deviceId`). Checks run in this order: live job,
    /// toolchain/disk/device block, licenses (`license_required`, detail `licenses` =
    /// comma-separated ids not accepted yet and not in `acceptedLicenses`), confirmation.
    ///
    /// A `model`, `systemVersion` or `deviceName` asks for one more device (an add-device
    /// intent): the provider plans that combination even when the platform is ready, and the
    /// platform's own entry stays as detected.
    @discardableResult
    func start(
        platform: DevicePlatform,
        confirm: Bool,
        build: String? = nil,
        model: String? = nil,
        acceptedLicenses: [String] = [],
        systemVersion: String? = nil,
        deviceName: String? = nil,
        components: [String] = []
    ) async throws -> PlatformSetupJobState {
        await ensureLoaded()
        guard !shuttingDown else {
            throw TrailError(
                code: .daemonUnavailable,
                message: "Trail is shutting down; platform setup cannot start."
            )
        }
        guard let provider = providers[platform] else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "There is no setup for this platform.",
                details: [.init(key: "platform", value: platform.rawValue)]
            )
        }
        try Self.validate(components: components, build: build, model: model, systemVersion: systemVersion,
                          deviceName: deviceName, platform: platform, provider: provider)
        let requested = PlatformSetupRunInput(
            build: build,
            deviceTypeID: model,
            deviceName: deviceName,
            systemVersion: systemVersion,
            components: components
        )
        if let job = runningJob(platform) { return try join(job, requested: requested, platform: platform) }

        let isDefault = build == nil && model == nil && systemVersion == nil && deviceName == nil && components.isEmpty
        let entry = isDefault ? await provider.detect() : await provider.detect(requested: requested)
        // Only the default plan is what the platform shows; a requested build is this job's alone.
        if isDefault { applyDetection(entry) }
        // Another start may have won while detection ran.
        if let job = runningJob(platform) { return try join(job, requested: requested, platform: platform) }

        try Self.refuseUnsupportedModel(model, entry: entry, platform: platform)
        let plan = entry.plan
        guard !plan.isEmpty else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "There is nothing to set up for this platform.",
                details: [
                    .init(key: "platform", value: platform.rawValue),
                    .init(key: "status", value: entry.status.rawValue),
                    .init(key: "reason", value: entry.reason?.rawValue ?? "none"),
                ]
            )
        }
        try await refuseIfBlocked(plan, platform: platform, provider: provider)
        try refuseIfLicensesPending(entry.licenses, accepted: acceptedLicenses, platform: platform)
        guard confirm else { throw Self.confirmationRefusal(plan, platform: platform, device: entry.device?.name) }

        let now = clock.now()
        let job = PlatformSetupJobState(
            id: idGenerator(),
            platform: platform,
            steps: plan.map(\.kind),
            phase: .preparing,
            consecutiveFailures: jobs[platform]?.consecutiveFailures ?? 0,
            startedAt: now,
            updatedAt: now
        )
        jobs[platform] = job
        live[platform] = Live(jobID: job.id, request: requested, lastByteAt: now)
        let input = PlatformSetupRunInput(
            build: build,
            deviceTypeID: model,
            deviceName: deviceName,
            acceptedLicenses: acceptedLicenses,
            systemVersion: systemVersion,
            components: components
        )
        let jobID = job.id
        // The job's `steps` stays a list of kinds; the components ride beside it, in plan order.
        let steps = plan.map { PlannedStep(kind: $0.kind, component: $0.component) }
        let networkMonitor = network

        live[platform]?.task = Task { [weak self] in
            await self?.execute(platform: platform, jobID: jobID, provider: provider, steps: steps, input: input)
        }
        live[platform]?.watchdog = Task { [weak self] in
            await self?.watchdogLoop(platform: platform, jobID: jobID)
        }
        live[platform]?.network = Task { [weak self] in
            for await reachable in networkMonitor.reachability() {
                await self?.networkChanged(reachable: reachable)
            }
        }
        Self.logger.info(
            "Platform setup started",
            [
                "platform": .public(platform),
                "stepCount": .public(steps.count),
            ]
        )
        notifyNow()
        await persist()
        return jobs[platform] ?? job
    }

    /// `components` asks for a narrower plan than the platform's: only what the provider lists as
    /// supported, and never together with an add-device request.
    private static func validate(
        components: [String],
        build: String?,
        model: String?,
        systemVersion: String?,
        deviceName: String?,
        platform: DevicePlatform,
        provider: any PlatformSetupProvider
    ) throws {
        guard !components.isEmpty else { return }
        let supported = provider.supportedComponents
        let unsupported = components.filter { !supported.contains($0) }
        if !unsupported.isEmpty {
            let hint = supported.isEmpty
                ? "\(platform.rawValue) has no components to set up alone; start it without components."
                : "Supported for \(platform.rawValue): \(supported.joined(separator: ", ")); or start without components."
            throw TrailError(
                code: .invalidArgument,
                message: "Unsupported component: \(unsupported.joined(separator: ", ")). \(hint)",
                details: [
                    .init(key: "platform", value: platform.rawValue),
                    .init(key: "components", value: unsupported.joined(separator: ",")),
                ]
            )
        }
        if build != nil || model != nil || systemVersion != nil || deviceName != nil {
            throw TrailError(
                code: .invalidArgument,
                message: "components cannot be combined with build, model, systemVersion or name. Start them separately.",
                details: [.init(key: "platform", value: platform.rawValue)]
            )
        }
    }

    /// A model the planned system does not run: the catalog's `modelIds` for that system say so.
    /// Nothing is refused when the catalog does not list the system or lists no models for it.
    private static func refuseUnsupportedModel(
        _ model: String?,
        entry: PlatformSetupEntry,
        platform: DevicePlatform
    ) throws {
        guard let model, let build = entry.system?.build,
              let system = entry.catalog?.systems.first(where: { $0.build == build }),
              let supported = system.modelIDs, !supported.contains(model)
        else { return }
        throw TrailError(
            code: .invalidArgument,
            message: "\(system.version) does not run the model \(model). Pick one from the catalog's modelIds for that system.",
            details: [
                .init(key: "platform", value: platform.rawValue),
                .init(key: "model", value: model),
                .init(key: "system", value: system.version),
                .init(key: "supportedModels", value: supported.joined(separator: ",")),
            ]
        )
    }

    /// The text of a license the platform lists; the provider answers `target_not_found` for an
    /// id it does not know (and the default does so for platforms without licenses).
    func licenseText(platform: DevicePlatform, id: String) async throws -> String {
        guard let provider = providers[platform] else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "There is no setup for this platform.",
                details: [.init(key: "platform", value: platform.rawValue)]
            )
        }
        return try await provider.licenseText(id: id)
    }

    /// Cancels the live job and answers once it ended (`cancelled`, unless it failed first).
    /// Nil when no job runs.
    @discardableResult
    func cancel(platform: DevicePlatform) async -> PlatformSetupJobState? {
        guard let task = requestCancel(platform: platform, reason: .user) else { return nil }
        await task.value
        return jobs[platform]
    }

    /// Waits for the platform's live job, if any, and answers its state.
    func wait(platform: DevicePlatform) async -> PlatformSetupJobState? {
        if let task = live[platform]?.task { await task.value }
        return jobs[platform]
    }

    /// Quit Trail Completely: cancels every live job and records `interrupted`.
    func cancelAllForShutdown() async {
        await ensureLoaded()
        shuttingDown = true
        let tasks = Array(live.keys).compactMap { requestCancel(platform: $0, reason: .shutdown) }
        for task in tasks { await task.value }
        stopObservingProviders()
    }

    // MARK: - Watchdog

    /// One look at a downloading job against the clock and the network. The loop calls it every
    /// tick; tests call it after moving their clock.
    func evaluateWatchdog(platform: DevicePlatform) async {
        guard var job = jobs[platform], job.outcome == nil,
              var state = live[platform], state.cancelReason == nil,
              [.downloading, .stalled, .waitingNetwork].contains(job.phase)
        else { return }
        let now = clock.now()
        let before = job.phase
        var abort: CancelReason?

        if !networkUp {
            let since = state.networkDownSince ?? now
            state.networkDownSince = since
            state.stalledSince = nil
            state.rateStart = nil
            job.phase = .waitingNetwork
            job.bytesPerSecond = nil
            if now.timeIntervalSince(since) >= timings.networkTimeout { abort = .network }
        } else {
            if state.networkDownSince != nil {
                // Back online: bytes get a fresh stall window.
                state.networkDownSince = nil
                state.lastByteAt = now
            }
            if now.timeIntervalSince(state.lastByteAt) >= timings.stallAfter {
                let since = state.stalledSince ?? now
                state.stalledSince = since
                state.rateStart = nil
                job.phase = .stalled
                job.bytesPerSecond = nil
                if now.timeIntervalSince(since) >= timings.stallTimeout { abort = .timeout }
            } else if job.phase != .downloading {
                state.stalledSince = nil
                job.phase = .downloading
            }
        }

        live[platform] = state
        if job.phase != before {
            job.updatedAt = now
            jobs[platform] = job
            Self.logger.debug(
                "Platform setup phase changed by the watchdog",
                ["platform": .public(platform), "from": .public(before), "to": .public(job.phase)]
            )
            notifyNow()
            await persist()
        }
        if let abort { _ = requestCancel(platform: platform, reason: abort) }
    }

    /// The network monitor's answer, applied to every live job at once.
    func networkChanged(reachable: Bool) async {
        networkUp = reachable
        for platform in Array(live.keys) { await evaluateWatchdog(platform: platform) }
    }

    private func watchdogLoop(platform: DevicePlatform, jobID: String) async {
        while !Task.isCancelled {
            guard await clock.sleep(seconds: timings.watchdogTick) else { return }
            guard live[platform]?.jobID == jobID else { return }
            await evaluateWatchdog(platform: platform)
        }
    }

    // MARK: - Running a job

    private func execute(
        platform: DevicePlatform,
        jobID: String,
        provider: any PlatformSetupProvider,
        steps: [PlannedStep],
        input: PlatformSetupRunInput
    ) async {
        // Progress is applied in the order the provider reports it, and before the outcome.
        let (updates, continuation) = AsyncStream<PlatformSetupProgress>.makeStream(bufferingPolicy: .unbounded)
        let consumer = Task { [weak self] in
            for await update in updates {
                await self?.apply(update, platform: platform, jobID: jobID)
            }
        }
        var outcome: PlatformSetupOutcome = .succeeded
        do {
            for (index, step) in steps.enumerated() {
                try Task.checkCancellation()
                await enter(step: step.kind, index: index, platform: platform, jobID: jobID)
                var stepInput = input
                stepInput.component = step.component
                try await provider.run(step.kind, input: stepInput, progress: { _ = continuation.yield($0) })
            }
        } catch {
            outcome = self.outcome(for: error, platform: platform)
        }
        continuation.finish()
        await consumer.value
        await provider.runEnded()
        // Only the person's Cancel throws the partial away; a quit or restart may resume it.
        if outcome == .cancelled, live[platform]?.cancelReason == .user {
            await provider.discardPartialWork()
        }
        await finish(platform: platform, jobID: jobID, outcome: outcome)
        if outcome != .interrupted {
            let entry = await provider.detect()
            applyDetection(entry)
            notifyNow()
            await persist()
        }
    }

    private func enter(
        step: PlatformSetupStepKind,
        index: Int,
        platform: DevicePlatform,
        jobID: String
    ) async {
        guard live[platform]?.jobID == jobID, live[platform]?.cancelReason == nil,
              var job = jobs[platform], job.outcome == nil
        else { return }
        switch step {
        case .download: job.phase = .preparing
        case .install: job.phase = .installing
        case .createDevice: job.phase = .creating
        }
        job.stepIndex = index
        job.bytesResumedFrom = nil
        job.bytesPerSecond = nil
        job.updatedAt = clock.now()
        jobs[platform] = job
        live[platform]?.rateStart = nil
        notifyNow()
        await persist()
    }

    private func apply(_ update: PlatformSetupProgress, platform: DevicePlatform, jobID: String) async {
        guard live[platform]?.jobID == jobID, live[platform]?.cancelReason == nil,
              var job = jobs[platform], job.outcome == nil, var state = live[platform]
        else { return }
        let now = clock.now()
        let before = job.phase

        if let resumed = update.resumedFromBytes {
            // The provider resumed a partial file: the job can be resumed after a cancel or failure.
            job.bytesResumedFrom = resumed
            job.resumable = true
        }

        switch update.phase {
        case .downloading:
            if let done = update.bytesDone {
                let increased = state.lastBytes.map { done > $0 } ?? true
                if let total = update.bytesTotal { job.bytesTotal = total }
                if increased {
                    state.lastBytes = done
                    state.lastByteAt = now
                    state.stalledSince = nil
                    state.networkDownSince = nil
                    job.bytesDone = done
                    job.phase = .downloading
                    if let start = state.rateStart {
                        let elapsed = now.timeIntervalSince(start.at)
                        if elapsed >= timings.rateWindow, done > start.bytes {
                            job.bytesPerSecond = Double(done - start.bytes) / elapsed
                            if elapsed >= timings.rateWindow * 3 { state.rateStart = (now, done) }
                        }
                    } else {
                        state.rateStart = (now, done)
                    }
                }
            } else if job.phase == .preparing {
                job.phase = .downloading
                state.lastByteAt = now
            }
        case .preparing, .installing, .creating, .cancelling:
            job.phase = update.phase
            job.bytesPerSecond = nil
            state.rateStart = nil
        case .waitingNetwork, .stalled:
            job.phase = update.phase
            job.bytesPerSecond = nil
            state.rateStart = nil
        }

        job.updatedAt = now
        jobs[platform] = job
        live[platform] = state
        if job.phase != before {
            notifyNow()
            await persist()
        } else {
            notifyProgress()
        }
    }

    private func finish(platform: DevicePlatform, jobID: String, outcome: PlatformSetupOutcome) async {
        guard live[platform]?.jobID == jobID, var job = jobs[platform] else { return }
        let state = live[platform]
        state?.watchdog?.cancel()
        state?.network?.cancel()
        live[platform] = nil

        job.outcome = outcome
        job.bytesPerSecond = nil
        job.updatedAt = clock.now()
        switch outcome {
        case .failed: job.consecutiveFailures += 1
        case .succeeded: job.consecutiveFailures = 0
        case .cancelled, .interrupted: break
        }
        jobs[platform] = job
        Self.logger.info(
            "Platform setup ended",
            ["platform": .public(platform), "failures": .public(job.consecutiveFailures)]
        )
        notifyNow()
        await persist()
    }

    private func outcome(for error: any Error, platform: DevicePlatform) -> PlatformSetupOutcome {
        switch live[platform]?.cancelReason {
        case .user: return .cancelled
        case .timeout: return .failed(.timeout)
        case .network: return .failed(.network)
        case .shutdown: return .interrupted
        case nil: break
        }
        if let failure = error as? PlatformSetupRunError {
            Self.logger.debug(
                "Platform setup step failed",
                [
                    "platform": .public(platform),
                    "class": .public(failure.failureClass),
                    "detail": .private(failure.detail),
                ]
            )
            return .failed(failure.failureClass)
        }
        if error is CancellationError { return .cancelled }
        if let trail = error as? TrailError {
            Self.logger.debug(
                "Platform setup step failed with a Trail error",
                ["platform": .public(platform), "reason": .error(trail)]
            )
            switch trail.code {
            case .cancelled: return .cancelled
            case .timeout: return .failed(.timeout)
            default: return .failed(.unknown)
            }
        }
        Self.logger.debug(
            "Platform setup step failed with an unexpected error",
            ["platform": .public(platform), "reason": .error(error)]
        )
        return .failed(.unknown)
    }

    /// Marks the live job as being cancelled for `reason` and cancels its task; the task's own
    /// ending records the outcome. Nil when no job runs.
    private func requestCancel(platform: DevicePlatform, reason: CancelReason) -> Task<Void, Never>? {
        guard var state = live[platform], let task = state.task else { return nil }
        if state.cancelReason == nil { state.cancelReason = reason }
        live[platform] = state
        if var job = jobs[platform], job.outcome == nil, job.phase != .cancelling {
            job.phase = .cancelling
            job.bytesPerSecond = nil
            job.updatedAt = clock.now()
            jobs[platform] = job
            notifyNow()
        }
        task.cancel()
        return task
    }

    // MARK: - Detection and snapshot

    private func detectAll() async {
        for platform in providers.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let provider = providers[platform] else { continue }
            applyDetection(await provider.detect())
        }
        notifyNow()
        await persist()
    }

    private func providerChanged(_ platform: DevicePlatform) async {
        guard let provider = providers[platform] else { return }
        applyDetection(await provider.detect())
        notifyNow()
        await persist()
    }

    /// A finished job stays until the next start or until the platform is `ready`.
    private func applyDetection(_ entry: PlatformSetupEntry) {
        entries[entry.platform] = entry
        if entry.status == .ready, live[entry.platform] == nil, jobs[entry.platform]?.outcome != nil {
            jobs[entry.platform] = nil
        }
    }

    private func currentSnapshot() -> PlatformSetupSnapshot {
        let platforms = DevicePlatform.allCases.filter { providers[$0] != nil }.map { platform -> PlatformSetupEntry in
            var entry = entries[platform] ?? PlatformSetupEntry(platform: platform, status: .checking)
            entry.job = jobs[platform]
            return entry
        }
        return PlatformSetupSnapshot(
            platforms: platforms,
            disk: diskSpace() ?? HostDiskSpace(freeBytes: 0, volume: "/")
        )
    }

    private func runningJob(_ platform: DevicePlatform) -> PlatformSetupJobState? {
        guard live[platform] != nil else { return nil }
        return jobs[platform]
    }

    // MARK: - Refusals

    /// A start while a job runs joins it only when it asks for the same thing; another request
    /// is refused, running nothing, so a different model or build is never silently dropped.
    private func join(
        _ job: PlatformSetupJobState,
        requested: PlatformSetupRunInput,
        platform: DevicePlatform
    ) throws -> PlatformSetupJobState {
        guard let running = live[platform]?.request,
              running.build != requested.build
                || running.deviceTypeID != requested.deviceTypeID
                || running.deviceName != requested.deviceName
                || running.systemVersion != requested.systemVersion
                || running.components != requested.components
        else { return job }
        Self.logger.debug(
            "Platform setup start refused: another request is running",
            ["platform": .public(platform)]
        )
        throw TrailError(
            code: .capabilityUnavailable,
            message: "A setup is already running for \(platform.rawValue).",
            details: [
                .init(key: "platform", value: platform.rawValue),
                .init(key: "reason", value: "setup_already_running"),
            ]
        )
    }

    private func refuseIfBlocked(
        _ plan: [PlatformSetupStep],
        platform: DevicePlatform,
        provider: any PlatformSetupProvider
    ) async throws {
        for step in plan {
            if case let .toolchain(reason)? = step.blockedBy {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "The platform's tools are not ready for setup.",
                    details: [
                        .init(key: "platform", value: platform.rawValue),
                        .init(key: "reason", value: reason.rawValue),
                    ]
                )
            }
            if case let .deviceInUse(deviceID)? = step.blockedBy {
                throw TrailError(
                    code: .deviceInUse,
                    message: "The device this setup would change is in use.",
                    details: [
                        .init(key: "platform", value: platform.rawValue),
                        .init(key: "deviceId", value: deviceID),
                    ]
                )
            }
        }
        // The provider's own volume (the Android SDK may be elsewhere); `/` only without one.
        let providerFree = await provider.freeDiskBytes()
        let free = providerFree ?? diskSpace()?.freeBytes
        for step in plan {
            var short: (need: Int64, free: Int64)?
            if case let .insufficientDisk(need, planned)? = step.blockedBy {
                // The plan's own numbers: detection ran a moment ago and the refusal must match the block.
                short = (need, planned)
            } else if let need = step.peakDiskBytes, let free, free < need {
                short = (need, free)
            }
            if let short {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "There is not enough free disk space for this setup.",
                    details: [
                        .init(key: "platform", value: platform.rawValue),
                        .init(key: "reason", value: "insufficient_disk_space"),
                        .init(key: "needBytes", value: String(short.need)),
                        .init(key: "freeBytes", value: String(short.free)),
                    ]
                )
            }
        }
    }

    private func refuseIfLicensesPending(
        _ licenses: [PlatformSetupLicense],
        accepted: [String],
        platform: DevicePlatform
    ) throws {
        let acceptedNow = Set(accepted)
        let pending = licenses.filter { !$0.accepted && !acceptedNow.contains($0.id) }.map(\.id)
        guard !pending.isEmpty else { return }
        throw TrailError(
            code: .licenseRequired,
            message: "This setup needs its licenses accepted first.",
            details: [
                .init(key: "platform", value: platform.rawValue),
                .init(key: "licenses", value: pending.joined(separator: ",")),
            ]
        )
    }

    /// English for the CLI and the agent: "Setting up iOS downloads 8.3 GB and needs 12 GB free
    /// while installing." (decimal units, as Finder and Xcode show sizes).
    static func confirmationSummary(
        _ plan: [PlatformSetupStep],
        platform: DevicePlatform,
        device: String? = nil
    ) -> String {
        let name = platform == .iOS ? "iOS" : platform == .android ? "Android" : platform.rawValue
        let download = plan.compactMap(\.downloadBytes).reduce(0, +)
        let peak = plan.compactMap(\.peakDiskBytes).max()
        guard download > 0 else {
            if plan.map(\.kind) == [.createDevice], let device {
                return "Setting up \(name) creates a \(platform == .iOS ? "simulator" : "virtual device"): \(device)."
            }
            return "Setting up \(name) changes system files on this Mac."
        }
        var text = "Setting up \(name) downloads \(sizeText(download))"
        if let peak { text += " and needs \(sizeText(peak)) free while installing" }
        return text + "."
    }

    static func sizeText(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1e9
        if gb >= 10 { return "\(Int(gb.rounded())) GB" }
        if gb >= 1 { return String(format: "%.1f GB", gb) }
        return "\(Int((Double(bytes) / 1e6).rounded())) MB"
    }

    private static func confirmationRefusal(
        _ plan: [PlatformSetupStep],
        platform: DevicePlatform,
        device: String?
    ) -> TrailError {
        var details: [TrailErrorDetail] = [
            .init(key: "effect", value: "platform.setup"),
            // Asked on every start: there is no Session to hold the answer.
            .init(key: "scope", value: ConfirmationScope.everyCall.rawValue),
            .init(key: "platform", value: platform.rawValue),
            .init(key: "summary", value: Self.confirmationSummary(plan, platform: platform, device: device)),
            .init(key: "steps", value: plan.map(\.kind.rawValue).joined(separator: ",")),
        ]
        let totalDownload = plan.compactMap(\.downloadBytes).reduce(0, +)
        if totalDownload > 0 {
            let bytes = totalDownload
            details.append(.init(key: "downloadBytes", value: String(bytes)))
        }
        if let bytes = plan.compactMap(\.peakDiskBytes).max() {
            details.append(.init(key: "peakDiskBytes", value: String(bytes)))
        }
        return TrailError(
            code: .confirmationRequired,
            message: "Setting up this platform needs your confirmation.",
            details: details
        )
    }

    // MARK: - Persistence and change signals

    private func ensureLoaded() async {
        guard !loaded else { return }
        let stored = await store.load()
        // Another caller may have loaded while this one waited; its jobs may already have moved on.
        guard !loaded else { return }
        loaded = true
        for job in stored { jobs[job.platform] = job }
    }

    private func persist() async {
        do {
            try await store.save(DevicePlatform.allCases.compactMap { jobs[$0] })
        } catch {
            Self.logger.warning("Platform setup jobs could not be saved", ["reason": .error(error)])
        }
    }

    private func notifyNow(structural: Bool = true) {
        lastNotifyAt = clock.now()
        signal.notifyAll()
        if structural { structuralSignal.notifyAll() }
    }

    /// Progress-only changes: at most one wake-up per interval, the last change always reaching
    /// observers through a trailing wake-up.
    private func notifyProgress() {
        let now = clock.now()
        guard let last = lastNotifyAt, now.timeIntervalSince(last) < timings.progressInterval else {
            notifyNow(structural: false)
            return
        }
        guard !trailingNotifyScheduled else { return }
        trailingNotifyScheduled = true
        let delay = timings.progressInterval - now.timeIntervalSince(last)
        let clock = self.clock
        Task { [weak self] in
            guard await clock.sleep(seconds: delay) else { return }
            await self?.fireTrailingNotify()
        }
    }

    private func fireTrailingNotify() {
        trailingNotifyScheduled = false
        notifyNow(structural: false)
    }
}
