import Foundation
import Synchronization

/// Keeps the Session of every physical device the user asked to use (`RuntimeCoordinator.useDevice`).
///
/// The request is the daemon's, in memory only: a CLI that used a device and exited, or a Desktop
/// that closed, leaves the device in use. For each requested device one task holds a lease of the
/// daemon's own (`SessionClientKind.daemon`, operation `device.use`, never counted as a client),
/// so the Session outlives its clients, and brings the Session back when it ends while the request
/// stands (cable pulled, network dropped, the device rebooted). Without a request nothing here
/// opens anything.
actor DeviceUsageKeeper {
    /// What the keeper needs from the Runtime, as closures so the keeper stays a plain actor.
    struct Host: Sendable {
        /// Opens the keeper's lease (`RuntimeCoordinator.openSession`).
        let openSession: @Sendable (DeviceID, SessionOwnerRequest) async throws -> SessionHandle
        /// The Session generations of a device (`SessionGenerationHub.stream`).
        let generations: @Sendable (DeviceID) -> AsyncStream<SessionGenerationEvent>
        /// The device's power read from memory (`SessionAdapter.livePowerState`).
        let livePower: @Sendable (DeviceID) async -> DeviceObservedState?
        /// Whether a Session drop right now is an expected, brief transport switch (e.g. iOS 26
        /// CMIO USB reconfiguration) that should reopen quietly without flashing `.reconnecting`.
        let expectsTransientReconnect: @Sendable (DeviceID) async -> Bool
        /// A fresh owner for the keeper's lease.
        let makeOwner: @Sendable () throws -> SessionOwnerRequest
        /// The request is gone for good (another Trail holds the device): the slot's side of it.
        let requestEnded: @Sendable (DeviceID) async -> Void

        init(
            openSession: @escaping @Sendable (DeviceID, SessionOwnerRequest) async throws -> SessionHandle,
            generations: @escaping @Sendable (DeviceID) -> AsyncStream<SessionGenerationEvent>,
            livePower: @escaping @Sendable (DeviceID) async -> DeviceObservedState?,
            expectsTransientReconnect: @escaping @Sendable (DeviceID) async -> Bool = { _ in false },
            makeOwner: @escaping @Sendable () throws -> SessionOwnerRequest,
            requestEnded: @escaping @Sendable (DeviceID) async -> Void
        ) {
            self.openSession = openSession
            self.generations = generations
            self.livePower = livePower
            self.expectsTransientReconnect = expectsTransientReconnect
            self.makeOwner = makeOwner
            self.requestEnded = requestEnded
        }
    }

    /// Where a request stands for whoever waits for it to settle.
    enum Outcome: Sendable, Equatable {
        case inUse
        case failed(TrailErrorCode)
        /// Another Trail holds the device: the request was dropped.
        case rejected(TrailError)
        /// The request ended (`Stop`) before it settled.
        case withdrawn
    }

    struct Entry: Sendable, Equatable {
        var state: DeviceUsageState
        var failureCode: TrailErrorCode?
        /// The `reason` detail of the error that settled the request as failed, when it named one.
        var failureReason: String? = nil
    }

    private struct Record {
        var entry: Entry
        let epoch: UInt64
        var task: Task<Void, Never>?
    }

    private let host: Host
    private let clock: any RuntimeClock
    private let reconnectIntervalNanoseconds: UInt64
    private let reconnectCeilingNanoseconds: UInt64
    private let stableSessionNanoseconds: UInt64
    private let giveUpNanoseconds: UInt64
    private let random: @Sendable () -> Double
    private let signal: DeviceAvailabilitySignal
    private let changes: UsageChangeHub
    private var records: [DeviceID: Record] = [:]
    private var rejections: [DeviceID: TrailError] = [:]
    private var nextEpoch: UInt64 = 0
    private var stopped = false

    init(
        host: Host,
        clock: any RuntimeClock,
        reconnectIntervalNanoseconds: UInt64,
        reconnectCeilingNanoseconds: UInt64 = 60_000_000_000,
        stableSessionNanoseconds: UInt64 = 30_000_000_000,
        giveUpNanoseconds: UInt64 = 600_000_000_000,
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
        signal: DeviceAvailabilitySignal,
        changes: UsageChangeHub
    ) {
        self.host = host
        self.clock = clock
        self.reconnectIntervalNanoseconds = reconnectIntervalNanoseconds
        self.reconnectCeilingNanoseconds = reconnectCeilingNanoseconds
        self.stableSessionNanoseconds = stableSessionNanoseconds
        self.giveUpNanoseconds = giveUpNanoseconds
        self.random = random
        self.signal = signal
        self.changes = changes
    }

    /// The requests the keeper holds now.
    func entries() -> [DeviceID: Entry] {
        records.mapValues(\.entry)
    }

    func entry(of deviceID: DeviceID) -> Entry? {
        records[deviceID]?.entry
    }

    /// Records a use request and starts keeping the device's Session. A running request is left
    /// alone; a failed one starts again (the user tried again).
    func request(_ deviceID: DeviceID) {
        guard !stopped else { return }
        if let existing = records[deviceID], existing.entry.state != .failed { return }
        rejections[deviceID] = nil
        nextEpoch &+= 1
        let epoch = nextEpoch
        records[deviceID]?.task?.cancel()
        records[deviceID] = Record(entry: Entry(state: .opening, failureCode: nil), epoch: epoch, task: nil)
        records[deviceID]?.task = Task { [weak self] in
            await self?.keep(deviceID, epoch: epoch)
        }
        RuntimeLog.session.notice("Device use requested", ["device": .public(deviceID)])
        changes.notify()
    }

    /// Ends the request: the keeper's lease closes and nothing reopens. With `awaitTeardown` the
    /// call returns once the lease is closed.
    func withdraw(_ deviceID: DeviceID, awaitTeardown: Bool = true) async {
        guard let record = records.removeValue(forKey: deviceID) else { return }
        record.task?.cancel()
        RuntimeLog.session.notice("Device use ended", ["device": .public(deviceID)])
        changes.notify()
        if awaitTeardown { await record.task?.value }
    }

    /// Ends every request, refuses new ones and waits for the leases to close (shutdown).
    func stopAll() async {
        stopped = true
        let all = records
        records = [:]
        for record in all.values { record.task?.cancel() }
        if !all.isEmpty { changes.notify() }
        for record in all.values { await record.task?.value }
    }

    /// Where the request of `deviceID` settled, `nil` while it is still opening or reconnecting.
    func outcome(of deviceID: DeviceID) -> Outcome? {
        guard let record = records[deviceID] else {
            return rejections[deviceID].map(Outcome.rejected) ?? .withdrawn
        }
        switch record.entry.state {
        case .inUse: return .inUse
        case .failed: return .failed(record.entry.failureCode ?? .internal)
        case .free, .opening, .reconnecting: return nil
        }
    }

    // MARK: - One device

    /// How long a quiet transient reconnect keeps showing `.inUse` before surfacing `.reconnecting`.
    private static let transientReconnectGraceNanoseconds: UInt64 = 6_000_000_000
    /// Short pause between immediate open retries while a USB reconfiguration settles.
    private static let transientRetryPauseNanoseconds: UInt64 = 250_000_000
    /// Share of each reconnection delay drawn at random and cut off it, so devices that dropped
    /// together do not retry together.
    private static let reconnectJitter = 0.2

    private func keep(_ deviceID: DeviceID, epoch: UInt64) async {
        var hadSession = false
        var mustWait = false
        var lastTryFailed = false
        // The device read not started since the Session was lost (cable out, reboot): its return
        // is what makes the next try an opening rather than a reconnection.
        var wasAway = false
        // Quietly reopening an expected brief USB mode switch: keep `.inUse` until this deadline.
        var quietReconnectDeadline: UInt64?
        // Tries that fail, or Sessions that do not last, wait for a growing delay (5 s doubling to
        // the ceiling, with jitter) instead of hammering a tunnel that keeps dropping. Only a
        // Session that stayed open `stableSessionNanoseconds` starts the delay over.
        var backoff = RetryBackoff(
            initialNanoseconds: reconnectIntervalNanoseconds,
            ceilingNanoseconds: reconnectCeilingNanoseconds,
            jitter: Self.reconnectJitter
        )
        // Until when the next try waits. While set, a signal ends the wait only for a device that
        // came back from being away; `nil` with `mustWait` is the wait of a device that is away.
        var backoffDeadline: UInt64?
        // When the run of tries without a stable Session began. Time the device is away does not
        // count: being away is not a failure.
        var triesStartedAt: UInt64?
        // When the device was last read away during a run of tries: that stretch is added back to
        // `triesStartedAt` when it returns, so time away pauses the give-up clock without resetting it
        // (a tunnel that drops in a loop also reads away for a moment each time, bug B25).
        var awaySince: UInt64?
        // The earliest next try after a failure or a short Session. Unlike `backoffDeadline` it
        // survives the device reading away: a device that drops and returns in a loop still waits
        // its delay, while one away for longer than the delay tries as soon as it is back.
        var notBefore: UInt64?
        var lastFailureCode: TrailErrorCode = .hostTransportUnavailable
        // The signal counter as of the last look at the device: a signal after it is never lost,
        // even one that lands between publishing a state and waiting for it.
        var seen = signal.current
        while !Task.isCancelled, isCurrent(deviceID, epoch) {
            if let deadline = quietReconnectDeadline, clock.now() >= deadline {
                quietReconnectDeadline = nil
                set(deviceID, epoch, .reconnecting)
            }
            if mustWait {
                if let deadline = quietReconnectDeadline {
                    let remaining = deadline > clock.now() ? deadline - clock.now() : 0
                    await waitForAvailability(
                        since: seen,
                        timeoutNanoseconds: min(Self.transientRetryPauseNanoseconds, max(remaining, 1))
                    )
                } else if let deadline = backoffDeadline {
                    // A signal with the device still there (or unreadable) is no reason to try
                    // sooner: the wait ends at the deadline unless the device is read as away, which
                    // the checks below turn into the wait for its return.
                    while clock.now() < deadline {
                        await waitForAvailability(since: seen, timeoutNanoseconds: deadline - clock.now())
                        guard !Task.isCancelled, isCurrent(deviceID, epoch) else { return }
                        if clock.now() >= deadline { break }
                        seen = signal.current
                        if let power = await host.livePower(deviceID), power != .started { break }
                    }
                    backoffDeadline = nil
                } else {
                    await waitForAvailability(since: seen)
                }
                guard !Task.isCancelled, isCurrent(deviceID, epoch) else { return }
            }
            seen = signal.current
            let power = hadSession || mustWait ? await host.livePower(deviceID) : nil
            if hadSession || mustWait, let power, power != .started {
                // Only a device that reads started is worth a try (an adapter with no cheap read
                // answers `nil` and is tried on every interval). Not there: wait for the host to
                // say it came back.
                if quietReconnectDeadline == nil {
                    set(deviceID, epoch, hadSession ? .reconnecting : .opening)
                }
                wasAway = true
                mustWait = true
                backoffDeadline = nil
                if triesStartedAt != nil, awaySince == nil { awaySince = clock.now() }
                continue
            }
            if let away = awaySince {
                awaySince = nil
                let awayFor = clock.now() &- away
                if let start = triesStartedAt { triesStartedAt = start &+ awayFor }
                if awayFor >= reconnectCeilingNanoseconds {
                    // Away for longer than the longest delay: a new stretch, not the same loop.
                    backoff.reset()
                    notBefore = nil
                }
            }
            if let earliest = notBefore {
                // Back from away (or woken) before the delay of the last failure ran out: wait the rest.
                while clock.now() < earliest {
                    await waitForAvailability(since: signal.current, timeoutNanoseconds: earliest - clock.now())
                    guard !Task.isCancelled, isCurrent(deviceID, epoch) else { return }
                }
                notBefore = nil
                seen = signal.current
            }
            // The device came back after being away (it reads started again): the first try shows
            // as opening, as the first open does. A Session lost with the device still there, a try
            // that failed, or an adapter that cannot tell keep it reconnecting until one succeeds.
            if quietReconnectDeadline == nil {
                let opensNow = !hadSession || (power == .started && wasAway && !lastTryFailed)
                set(deviceID, epoch, opensNow ? .opening : .reconnecting)
            }
            if triesStartedAt == nil { triesStartedAt = clock.now() }
            let generations = host.generations(deviceID)
            let handle: SessionHandle
            do {
                handle = try await host.openSession(deviceID, try host.makeOwner())
            } catch {
                guard !Task.isCancelled, isCurrent(deviceID, epoch) else { return }
                if await handleOpenFailure(error, deviceID, epoch) { return }
                lastFailureCode = (error as? TrailError)?.code ?? .hostTransportUnavailable
                lastTryFailed = true
                mustWait = true
                if giveUpIfExhausted(deviceID, epoch, since: triesStartedAt, code: lastFailureCode) { return }
                backoffDeadline = runtimeDeadline(after: backoff.next(random: random()), clock: clock)
                notBefore = backoffDeadline
                continue
            }
            guard !Task.isCancelled, isCurrent(deviceID, epoch) else {
                await handle.close()
                return
            }
            hadSession = true
            lastTryFailed = false
            wasAway = false
            quietReconnectDeadline = nil
            set(deviceID, epoch, .inUse)
            let openedAt = clock.now()
            await waitForEnd(of: handle, in: generations)
            await handle.close()
            guard !Task.isCancelled, isCurrent(deviceID, epoch) else { return }
            let expectedBrief = await host.expectsTransientReconnect(deviceID)
            if expectedBrief {
                RuntimeLog.debug(
                    category: "device-use",
                    "Device use reopening quietly after expected USB reconfiguration device=\(deviceID, privacy: .public)"
                )
                quietReconnectDeadline = runtimeDeadline(after: Self.transientReconnectGraceNanoseconds, clock: clock)
                mustWait = false
            } else {
                RuntimeLog.session.notice("Device use lost its Session", ["device": .public(deviceID)])
                set(deviceID, epoch, .reconnecting)
                // A Session that stayed open long enough was a good one (a route move to the cable,
                // a transient drop): the backoff starts over and it reopens now. One that ended
                // sooner (a loop) waits the next backoff delay.
                if clock.now() &- openedAt >= stableSessionNanoseconds {
                    backoff.reset()
                    triesStartedAt = nil
                    awaySince = nil
                    backoffDeadline = nil
                    notBefore = nil
                    mustWait = false
                } else {
                    lastFailureCode = .hostTransportUnavailable
                    if giveUpIfExhausted(deviceID, epoch, since: triesStartedAt, code: lastFailureCode) { return }
                    backoffDeadline = runtimeDeadline(after: backoff.next(random: random()), clock: clock)
                    notBefore = backoffDeadline
                    mustWait = true
                }
            }
        }
    }

    /// Settles the request as failed once the device has been present for `giveUpNanoseconds`
    /// without holding a stable Session. Returns whether the task is done.
    private func giveUpIfExhausted(
        _ deviceID: DeviceID,
        _ epoch: UInt64,
        since start: UInt64?,
        code: TrailErrorCode
    ) -> Bool {
        guard let start, clock.now() &- start >= giveUpNanoseconds else { return false }
        if records[deviceID]?.epoch == epoch {
            records[deviceID]?.entry = Entry(state: .failed, failureCode: code)
            records[deviceID]?.task = nil
            RuntimeLog.session.notice("Device use gave up", [
                "device": .public(deviceID),
                "code": .public(code),
            ])
            changes.notify()
        }
        return true
    }

    /// Returns whether the task is done (the request ended or settled as failed).
    private func handleOpenFailure(_ error: any Error, _ deviceID: DeviceID, _ epoch: UInt64) async -> Bool {
        RuntimeLog.debug(
            category: "device-use",
            "open_failed device=\(deviceID, privacy: .public) error=\(error: error)"
        )
        guard let trailError = error as? TrailError else {
            // An error that is not Trail's says nothing the user can act on; retrying is the
            // only honest answer, and the debug line above carries it.
            return false
        }
        if trailError.code == .deviceInUse {
            // Another Trail holds the device: the request cannot stand (and must not reopen).
            if records[deviceID]?.epoch == epoch {
                records[deviceID] = nil
                rejections[deviceID] = trailError
            }
            await host.requestEnded(deviceID)
            RuntimeLog.session.notice("Device use dropped, another Trail holds the device", [
                "device": .public(deviceID),
            ])
            changes.notify()
            return true
        }
        if trailError.retryable { return false }
        if records[deviceID]?.epoch == epoch {
            records[deviceID]?.entry = Entry(
                state: .failed,
                failureCode: trailError.code,
                failureReason: trailError.details.first { $0.key == "reason" }?.value
            )
            records[deviceID]?.task = nil
            RuntimeLog.session.notice("Device use failed", [
                "device": .public(deviceID),
                "code": .public(trailError.code),
            ])
            changes.notify()
        }
        return true
    }

    private func waitForEnd(of handle: SessionHandle, in generations: AsyncStream<SessionGenerationEvent>) async {
        let sessionID = handle.access.sessionID
        let generation = handle.access.generation
        for await event in generations {
            if case let .ending(endingID, endingGeneration) = event,
               endingID == sessionID, endingGeneration == generation
            {
                return
            }
        }
    }

    private func waitForAvailability(since seen: UInt64, timeoutNanoseconds: UInt64? = nil) async {
        let signal = signal
        let clock = clock
        let interval = timeoutNanoseconds ?? reconnectIntervalNanoseconds
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                do {
                    try await clock.sleep(untilMonotonicNanoseconds: runtimeDeadline(after: interval, clock: clock))
                } catch is CancellationError {
                    // The signal won, or the request ended.
                    return
                } catch {
                    RuntimeLog.debug(category: "device-use", "reconnect_sleep_failed error=\(error: error)")
                    return
                }
            }
            group.addTask { await signal.wait(since: seen) }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private func isCurrent(_ deviceID: DeviceID, _ epoch: UInt64) -> Bool {
        records[deviceID]?.epoch == epoch
    }

    private func set(_ deviceID: DeviceID, _ epoch: UInt64, _ state: DeviceUsageState) {
        guard records[deviceID]?.epoch == epoch, records[deviceID]?.entry.state != state else { return }
        records[deviceID]?.entry = Entry(state: state, failureCode: nil)
        RuntimeLog.session.notice("Device use state changed", [
            "device": .public(deviceID),
            "state": .public(Self.logText(state)),
        ])
        changes.notify()
    }

    private static func logText(_ state: DeviceUsageState) -> StaticString {
        switch state {
        case .free: "free"
        case .opening: "opening"
        case .inUse: "inUse"
        case .reconnecting: "reconnecting"
        case .failed: "failed"
        }
    }
}

/// A counter the host bumps when a device may have come back (the catalog or a holder changed),
/// so a reconnecting device tries at once instead of at its next interval.
final class DeviceAvailabilitySignal: Sendable {
    private struct State {
        var generation: UInt64 = 0
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    }

    private let state = Mutex(State())

    var current: UInt64 {
        state.withLock { $0.generation }
    }

    func notify() {
        let waiting = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.generation &+= 1
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for continuation in waiting { continuation.resume() }
    }

    /// Returns once `notify` ran after `seen` was read, or the calling task is cancelled.
    func wait(since seen: UInt64) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = state.withLock { state -> Bool in
                    if state.generation != seen || Task.isCancelled { return true }
                    state.waiters[id] = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            let continuation = state.withLock { $0.waiters.removeValue(forKey: id) }
            continuation?.resume()
        }
    }
}

/// Fans one payload-free change out to every subscriber (`RuntimeCoordinator.usageChanges`,
/// `RuntimeCoordinator.sessionOpenings`).
final class UsageChangeHub: Sendable {
    private let observers = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])

    func stream() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        observers.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.observers.withLock { _ = $0.removeValue(forKey: id) }
        }
        return stream
    }

    func notify() {
        let all = observers.withLock { Array($0.values) }
        for observer in all { observer.yield() }
    }

    func finish() {
        let all = observers.withLock { state -> [AsyncStream<Void>.Continuation] in
            defer { state = [:] }
            return Array(state.values)
        }
        for observer in all { observer.finish() }
    }
}
