import Foundation
import TrailLogging
import Synchronization
import TrailRuntime

extension ObservationTopicRegistry {
    /// A per-device state topic read again when the platform signals a change: a single loop per
    /// (topic, device, parameters), alive only while somebody subscribes. It reads once at start,
    /// then after each signal (`debounce` later, so a burst is one read) and every
    /// `safetyInterval` without one, as a net for a change the platform does not signal.
    ///
    /// Same payload and failure behaviour as `polledDeviceTopic`: `read` is the finite read the
    /// REST route does, a failure is an `unavailable` reading and the loop goes on, and only a
    /// changed reading is emitted. A signal source that cannot open, ends or fails is opened again
    /// with a backoff (`signalRetry`), the safety interval covering the gap.
    ///
    /// `recoveries` says the device may have become reachable (another Trail let go of it, the host
    /// reported a boot or an adb transport). It reads again only while the last reading is
    /// `unavailable`, so a device held elsewhere or still booting comes back on the event instead
    /// of on the retry backoff or the safety interval.
    ///
    /// `unsignaledInterval` (when shorter than the safety interval) is the cadence while no signal
    /// source is open: a state that must stay current even when the platform cannot signal it
    /// (an Android device whose lock keeps the Runner, the signal's source, down).
    ///
    /// `pollException` names the last-resort poll this topic's timer is (see
    /// `ObservationPollExceptions`): the start log says so, so a timer read is never silent.
    ///
    /// A nil `safetyInterval` means no safety read: the state cannot change while the device runs
    /// (a reading that is a constant of the platform), so only the first read, signals and
    /// recoveries read it.
    static func signaledDeviceTopic<Value: Codable & Hashable & Sendable>(
        name: String,
        safetyInterval: Duration?,
        unsignaledInterval: Duration? = nil,
        debounce: Duration = .milliseconds(150),
        minimumReadSpacing: Duration = .zero,
        signalRetry: SignaledObservationRetry = .init(),
        pollException: ObservationPollExceptions.Entry? = nil,
        signals: @escaping @Sendable (DeviceID, ObservationKey) async throws -> AsyncStream<Void>,
        recoveries: @escaping @Sendable () -> AsyncStream<Void>,
        read: @escaping @Sendable (DeviceID, ObservationKey) async throws -> Value
    ) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: name,
            topicClass: .state,
            scope: .device,
        ) { key, _ in
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The \(name) topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            return StateObservationFeed<ObservationReading<Value>>(values: {
                SignaledObservationSource(
                    name: name,
                    safetyInterval: safetyInterval,
                    unsignaledInterval: unsignaledInterval,
                    debounce: debounce,
                    minimumReadSpacing: minimumReadSpacing,
                    signalRetry: signalRetry,
                    pollException: pollException.flatMap {
                        $0.platforms.contains(deviceID.namespace.platform) ? $0 : nil
                    },
                    signals: { try await signals(deviceID, key) },
                    recoveries: recoveries,
                    needsRecovery: { reading in
                        if case .unavailable = reading { return true }
                        return false
                    },
                    read: {
                        do {
                            return ObservationReading.available(
                                try await Self.readPastMutations { try await read(deviceID, key) }
                            )
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            let failure = observationPublicError(error)
                            return .unavailable(
                                DaemonWireMapper.errorModel(failure, correlationID: "observation")
                            )
                        }
                    }
                ).values()
            })
        }
    }
}

extension ObservationTopicRegistry {
    /// A read that met one of the device's own mutations in flight (`observation_stale`: an input
    /// the screen is still answering) is not a reading to publish: the same read again a moment
    /// later is. Only after `attempts` stale reads does the staleness go out, as an unavailable
    /// reading.
    static func readPastMutations<Value>(
        attempts: Int = 20,
        pause: Duration = .milliseconds(100),
        _ read: () async throws -> Value
    ) async throws -> Value {
        var attempt = 1
        while true {
            do {
                return try await read()
            } catch let error as TrailError where error.code == .observationStale && attempt < attempts {
                attempt += 1
                try await Task.sleep(for: pause)
            }
        }
    }
}

/// How a signal source that ended, or could not open, is opened again: after `initial`, doubling
/// up to `maximum` while it keeps failing, back to `initial` once a signal arrives. A device that
/// restarts, or a Session that retires, ends the signal; the topic must not fall back to the
/// safety interval for the rest of its subscription.
struct SignaledObservationRetry: Sendable {
    var initial: Duration = .seconds(1)
    var maximum: Duration = .seconds(30)

    func next(after delay: Duration) -> Duration {
        min(delay * 2, maximum)
    }
}

/// The read-on-signal loop behind `signaledDeviceTopic`.
///
/// Coalescing: a signal raises one pending flag; only the signal that raises it queues a wake-up.
/// The flag is lowered right before each read, so any number of signals during the debounce, or
/// during a read, is one read after it. The safety timer restarts after every read, so a signal
/// read pushes the next net read back instead of adding one.
///
/// The signal source opens before the first read, so a change right after that read is not lost.
/// A source that ends or cannot open is opened again (`SignaledObservationRetry`); once it is
/// open again, one read catches what changed while it was gone.
struct SignaledObservationSource<Value: Sendable & Equatable>: Sendable {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    private static var logger: TrailLogger { TrailLogger(.daemon, "observations") }

    private let name: String
    private let safetyInterval: Duration?
    private let unsignaledInterval: Duration?
    private let debounce: Duration
    /// The least time from one read's start to the next signal-driven read's: a source that
    /// signals every frame (an animation) is read at this pace, never faster.
    private let minimumReadSpacing: Duration
    private let signalRetry: SignaledObservationRetry
    private let pollException: ObservationPollExceptions.Entry?
    private let clock: any RuntimeClock
    private let sleep: Sleep
    private let signals: @Sendable () async throws -> AsyncStream<Void>
    private let recoveries: @Sendable () -> AsyncStream<Void>
    private let needsRecovery: @Sendable (Value) -> Bool
    private let read: @Sendable () async throws -> Value

    init(
        name: String,
        safetyInterval: Duration?,
        unsignaledInterval: Duration? = nil,
        debounce: Duration,
        minimumReadSpacing: Duration = .zero,
        signalRetry: SignaledObservationRetry = .init(),
        pollException: ObservationPollExceptions.Entry? = nil,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        sleep: Sleep? = nil,
        signals: @escaping @Sendable () async throws -> AsyncStream<Void>,
        recoveries: @escaping @Sendable () -> AsyncStream<Void> = { AsyncStream { $0.finish() } },
        needsRecovery: @escaping @Sendable (Value) -> Bool = { _ in false },
        read: @escaping @Sendable () async throws -> Value
    ) {
        self.name = name
        self.safetyInterval = safetyInterval
        self.unsignaledInterval = unsignaledInterval
        self.debounce = debounce
        self.minimumReadSpacing = minimumReadSpacing
        self.signalRetry = signalRetry
        self.pollException = pollException
        self.clock = clock
        self.sleep = sleep ?? { try await clock.sleep(for: $0) }
        self.signals = signals
        self.recoveries = recoveries
        self.needsRecovery = needsRecovery
        self.read = read
    }

    /// First element is the current value; later elements only when the value changed. The loop,
    /// its timer and the signal source stop when the consumer is cancelled or drops the stream.
    func values() -> AsyncThrowingStream<Value, any Error> {
        let (stream, continuation) = AsyncThrowingStream<Value, any Error>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let source = self
        let task = Task {
            do {
                try await source.run(continuation)
                continuation.finish()
            } catch is CancellationError {
                continuation.finish()
            } catch {
                Self.logger.debug(
                    "Signaled observation ended with an error",
                    ["topic": .private(source.name), "error.type": .type(of: error)]
                )
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    private enum Wake: Sendable {
        case signal
        case safety(round: UInt64)
    }

    private func run(_ output: AsyncThrowingStream<Value, any Error>.Continuation) async throws {
        let (wakes, wake) = AsyncStream<Wake>.makeStream()
        let pending = SignaledObservationLatch()
        Self.logger.debug(
            "Signaled observation started",
            ["topic": .private(name), "safetyInterval": Self.describe(safetyInterval), "debounce": .public(debounce)]
        )
        if let pollException {
            Self.logger.debug(
                "Observation reads on a timer: a last-resort poll, the platform has no event for it",
                [
                    "topic": .private(name),
                    "pollException": .public(pollException.code),
                    "interval": .public(pollException.interval),
                ]
            )
        }
        // Subscribed before the first read: a change between that read and the subscription would
        // otherwise wait for the safety interval.
        let recovery = SignaledObservationRecovery()
        let openedMark = recovery.retryMark()
        let opened = await openSignals()
        recovery.setSignalOpen(opened != nil)
        let forwarder = startForwarding(opened, since: openedMark, to: wake, pending: pending, recovery: recovery)
        let recoveryRelay = startRecoveryRelay(to: wake, pending: pending, recovery: recovery)
        var timer: Task<Void, Never>?
        defer {
            forwarder.cancel()
            recoveryRelay.cancel()
            timer?.cancel()
            wake.finish()
        }

        var lastReadAt = clock.now()
        pending.lower()
        var last = try await read()
        recovery.record(needsRecovery: needsRecovery(last))
        output.yield(last)
        var round: UInt64 = 0
        timer = startTimer(round: round, wake: wake, signalOpen: recovery.isSignalOpen)

        for await reason in wakes {
            switch reason {
            case .signal:
                try await sleep(debounce)
                let earliest = monotonicDeadline(after: minimumReadSpacing, from: lastReadAt)
                let current = clock.now()
                if current < earliest {
                    try await sleep(.nanoseconds(Int64(clamping: earliest - current)))
                }
            case let .safety(wokenRound):
                // A timer of a round that already read (a signal came first): nothing to do.
                guard wokenRound == round else { continue }
            }
            try Task.checkCancellation()
            timer?.cancel()
            pending.lower()
            lastReadAt = clock.now()
            let value = try await read()
            recovery.record(needsRecovery: needsRecovery(value))
            if value != last {
                last = value
                output.yield(value)
            }
            round &+= 1
            timer = startTimer(round: round, wake: wake, signalOpen: recovery.isSignalOpen)
        }
        try Task.checkCancellation()
    }

    /// Opens the platform's signal source; nil (logged at debug) when it cannot, which leaves the
    /// safety timer until the next attempt. A cancellation is the loop's own end and is not logged.
    private func openSignals() async -> AsyncStream<Void>? {
        do {
            return try await signals()
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return nil }
            Self.logger.debug(
                "Observation change signal unavailable; re-reading on the safety interval until it opens again",
                [
                    "topic": .private(name),
                    "safetyInterval": Self.describe(safetyInterval),
                    "error.type": .type(of: error),
                    "error": .type(of: error),
                ]
            )
            return nil
        }
    }

    /// Relays the platform's signals as wake-ups, starting with `opened` (nil: it could not open;
    /// `openedMark` is the recovery mark taken before that attempt). A source that ends, or cannot
    /// open, is opened again after the retry delay, or as soon as the device has come back since
    /// the source was found closed; a reopened source queues one wake-up for what changed while
    /// none was open.
    private func startForwarding(
        _ opened: AsyncStream<Void>?,
        since openedMark: UInt64,
        to wake: AsyncStream<Wake>.Continuation,
        pending: SignaledObservationLatch,
        recovery: SignaledObservationRecovery
    ) -> Task<Void, Never> {
        let source = self
        return Task {
            var changes = opened
            var mark = openedMark
            var delay = source.signalRetry.initial
            while !Task.isCancelled {
                if let current = changes {
                    for await _ in current {
                        delay = source.signalRetry.initial
                        if pending.raise() { wake.yield(.signal) }
                    }
                    guard !Task.isCancelled else { return }
                    mark = recovery.retryMark()
                    recovery.setSignalOpen(false)
                    // Re-arms the timer at the unsignaled cadence now, not after the safety interval.
                    if source.unsignaledInterval != nil, pending.raise() { wake.yield(.signal) }
                    Self.logger.debug(
                        "Observation change signal ended; opening it again",
                        ["topic": .private(source.name), "retryIn": .public(delay), "safetyInterval": Self.describe(source.safetyInterval)]
                    )
                }
                do {
                    // A device that came back (`recovery`) opens the source now, not after the backoff.
                    try await recovery.waitForRetry(after: delay, since: mark, sleep: source.sleep)
                } catch {
                    // Cancelled with the loop (its expected end), or a sleep that failed: either way
                    // nothing is left to retry with.
                    if !Task.isCancelled {
                        Self.logger.debug(
                            "Observation change signal retry stopped; re-reading on the safety interval only",
                            ["topic": .private(source.name), "error": .type(of: error)]
                        )
                    }
                    return
                }
                delay = source.signalRetry.next(after: delay)
                mark = recovery.retryMark()
                changes = await source.openSignals()
                guard !Task.isCancelled else { return }
                recovery.setSignalOpen(changes != nil)
                if changes != nil {
                    Self.logger.debug("Observation change signal open again", ["topic": .private(source.name)])
                    if pending.raise() { wake.yield(.signal) }
                }
            }
        }
    }

    /// Relays `recoveries` as wake-ups while the last reading needs one (see `needsRecovery`).
    private func startRecoveryRelay(
        to wake: AsyncStream<Wake>.Continuation,
        pending: SignaledObservationLatch,
        recovery: SignaledObservationRecovery
    ) -> Task<Void, Never> {
        let recoveries = recoveries
        return Task {
            for await _ in recoveries() {
                guard recovery.isRecovering else { continue }
                if pending.raise() { wake.yield(.signal) }
            }
        }
    }

    private static func describe(_ interval: Duration?) -> TrailLogValue {
        interval.map { .public($0) } ?? .public("none")
    }

    private func startTimer(
        round: UInt64,
        wake: AsyncStream<Wake>.Continuation,
        signalOpen: Bool
    ) -> Task<Void, Never> {
        let sleep = sleep
        let candidates = signalOpen ? [safetyInterval] : [safetyInterval, unsignaledInterval]
        // No safety read and no unsignaled cadence: only signals and recoveries wake the loop.
        guard let interval = candidates.compactMap({ $0 }).min() else { return Task {} }
        let name = name
        return Task {
            do {
                try await sleep(interval)
            } catch is CancellationError {
                // Re-armed after a read or stopped with the loop: the expected end of a timer.
                return
            } catch {
                Self.logger.debug(
                    "Observation safety timer failed; waiting for signals only until the next read",
                    ["topic": .private(name), "error": .type(of: error)]
                )
                return
            }
            wake.yield(.safety(round: round))
        }
    }
}

/// "A signal arrived since the last read began", shared by the signal relay and the loop.
final class SignaledObservationLatch: Sendable {
    private let raised = Mutex(false)

    /// Raises the flag; true when it was down (this signal is the one that queues a wake-up).
    func raise() -> Bool {
        raised.withLock { raised in
            defer { raised = true }
            return !raised
        }
    }

    func lower() {
        raised.withLock { $0 = false }
    }
}

/// Whether the last reading of a signaled observation is waiting for its device to come back, and
/// the kick that reopens the signal source when it does.
final class SignaledObservationRecovery: Sendable {
    private let recovering = Mutex(false)
    private let signalOpen = Mutex(false)
    private let returned = DirectoryChangeSignal()

    /// Whether the platform's signal source is open now (the timer's cadence depends on it).
    var isSignalOpen: Bool {
        signalOpen.withLock { $0 }
    }

    func setSignalOpen(_ open: Bool) {
        signalOpen.withLock { $0 = open }
    }

    var isRecovering: Bool {
        recovering.withLock { $0 }
    }

    /// Keeps whether the newest reading needs recovery; a reading that no longer does (the device
    /// is back) kicks a signal source waiting to be opened again.
    func record(needsRecovery: Bool) {
        let cameBack = recovering.withLock { state -> Bool in
            defer { state = needsRecovery }
            return state && !needsRecovery
        }
        if cameBack { returned.signal() }
    }

    /// Marks the moment a signal source was found closed (or is about to be opened): a device that
    /// comes back after it ends the retry wait at once, even when the wait starts later.
    func retryMark() -> UInt64 {
        returned.generation()
    }

    /// Waits out the retry delay, or less when the device has come back since `mark`.
    func waitForRetry(
        after delay: Duration,
        since mark: UInt64,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) async throws {
        let seen = mark
        let returned = returned
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await sleep(delay) }
            group.addTask {
                _ = await returned.wait(after: seen, timeoutNanoseconds: 3_600_000_000_000)  // ends with the delay, which is shorter
                try Task.checkCancellation()
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }
}
