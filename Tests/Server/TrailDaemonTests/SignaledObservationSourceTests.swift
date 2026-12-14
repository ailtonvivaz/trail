import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailDaemon

@Suite("Signaled observation source", .timeLimit(.minutes(1)))
struct SignaledObservationSourceTests {
    /// Long enough to never fire inside a test.
    private static let never: Duration = .seconds(3_600)

    @Test("reads once at start, re-reads on a signal and emits only changed values")
    func readsOnSignal() async throws {
        let clock = FakeRuntimeClock()
        let device = FakeDeviceState()
        let (signals, signal) = AsyncStream<Void>.makeStream()
        let source = SignaledObservationSource(
            name: "test",
            safetyInterval: Self.never,
            debounce: .zero,
            clock: clock,
            signals: { signals },
            read: { device.read() }
        )
        var values = source.values().makeAsyncIterator()
        #expect(try await values.next() == 0)

        device.set(1)
        signal.yield()
        #expect(try await values.next() == 1)
        #expect(device.reads == 2)

        // A signal with nothing changed reads but emits nothing: the next value is the change.
        signal.yield()
        await device.waitForReads(3)
        device.set(2)
        signal.yield()
        #expect(try await values.next() == 2)
        #expect(device.reads == 4)
    }

    @Test("signals during the debounce are one read")
    func coalescesDuringDebounce() async throws {
        let clock = FakeRuntimeClock()
        let device = FakeDeviceState()
        let feeder = SignalFeeder()
        let source = SignaledObservationSource(
            name: "test",
            safetyInterval: Self.never,
            debounce: .milliseconds(200),
            clock: clock,
            signals: { feeder.stream() },
            read: { device.read() }
        )
        var values = source.values().makeAsyncIterator()
        _ = try await values.next()

        feeder.send()
        await clock.waitForSleep(untilMonotonicNanoseconds: 200_000_000)
        // Four more signals are pulled and coalesced while the debounce is open.
        for _ in 0 ..< 4 { feeder.send() }
        await feeder.waitUntilProcessed(5)
        clock.advance(to: 200_000_000)
        await device.waitForReads(2)

        // The marker: one more signal is the next read. Five coalesced signals made one read, so
        // it is the third; had they queued more, those reads would already be in the count.
        feeder.send()
        await clock.advance(toSleepUntil: 400_000_000)
        await device.waitForReads(3)
        #expect(device.reads == 3)
    }

    @Test("signals during a read are one read after it")
    func coalescesDuringRead() async throws {
        let clock = FakeRuntimeClock()
        let device = FakeDeviceState()
        let gate = TestGate()
        let feeder = SignalFeeder()
        let source = SignaledObservationSource(
            name: "test",
            safetyInterval: Self.never,
            debounce: .zero,
            clock: clock,
            signals: { feeder.stream() },
            read: {
                let value = device.read()
                if value == 0, device.reads == 2 { await gate.wait() }
                return value
            }
        )
        var values = source.values().makeAsyncIterator()
        _ = try await values.next()

        feeder.send()
        await device.waitForReads(2)
        // Wait until the forwarder has actually pulled all five signals while read 2 is held open.
        for _ in 0 ..< 5 { feeder.send() }
        await feeder.waitUntilProcessed(6)
        gate.open()

        await device.waitForReads(3)
        // The marker: one more signal is the next read; the five before it made exactly one.
        feeder.send()
        await device.waitForReads(4)
        #expect(device.reads == 4)
    }

    @Test("the safety interval re-reads without any signal")
    func safetyInterval() async throws {
        let clock = FakeRuntimeClock()
        let device = FakeDeviceState()
        let (signals, signal) = AsyncStream<Void>.makeStream()
        let source = SignaledObservationSource(
            name: "test",
            safetyInterval: .milliseconds(20),
            debounce: .zero,
            clock: clock,
            signals: { signals },
            read: { device.read() }
        )
        var values = source.values().makeAsyncIterator()
        #expect(try await values.next() == 0)
        device.set(7)
        await clock.advance(toSleepUntil: 20_000_000)
        #expect(try await values.next() == 7)
        withExtendedLifetime(signal) {}
    }

    @Test("while a signal stream is gone, the safety interval still re-reads")
    func degradesToSafetyInterval() async throws {
        let endedClock = FakeRuntimeClock()
        let ended = FakeDeviceState()
        let endedSource = SignaledObservationSource(
            name: "test",
            safetyInterval: .milliseconds(20),
            debounce: .zero,
            signalRetry: SignaledObservationRetry(initial: Self.never, maximum: Self.never),
            clock: endedClock,
            signals: { AsyncStream<Void> { $0.finish() } },
            read: { ended.read() }
        )
        var endedValues = endedSource.values().makeAsyncIterator()
        #expect(try await endedValues.next() == 0)
        ended.set(1)
        await endedClock.advance(toSleepUntil: 20_000_000)
        #expect(try await endedValues.next() == 1)

        let failedClock = FakeRuntimeClock()
        let failed = FakeDeviceState()
        let failedSource = SignaledObservationSource(
            name: "test",
            safetyInterval: .milliseconds(20),
            debounce: .zero,
            signalRetry: SignaledObservationRetry(initial: Self.never, maximum: Self.never),
            clock: failedClock,
            signals: { throw TrailError(code: .capabilityUnavailable, message: "No signal here.") },
            read: { failed.read() }
        )
        var failedValues = failedSource.values().makeAsyncIterator()
        #expect(try await failedValues.next() == 0)
        failed.set(1)
        await failedClock.advance(toSleepUntil: 20_000_000)
        #expect(try await failedValues.next() == 1)
    }

    @Test("a signal stream that ends or cannot open is opened again and its signals read")
    func reopensSignalSource() async throws {
        let clock = FakeRuntimeClock()
        let device = FakeDeviceState()
        let (live, signal) = AsyncStream<Void>.makeStream()
        let opens = OpenCounter()
        let source = SignaledObservationSource(
            name: "test",
            safetyInterval: Self.never,
            debounce: .zero,
            signalRetry: SignaledObservationRetry(initial: .milliseconds(5), maximum: .milliseconds(20)),
            clock: clock,
            signals: {
                switch opens.increment() {
                case 1: return AsyncStream<Void> { $0.finish() }
                case 2: throw TrailError(code: .deviceNotReady, message: "The Session retired.")
                default: return live
                }
            },
            read: { device.read() }
        )
        var values = source.values().makeAsyncIterator()
        #expect(try await values.next() == 0)
        // Opened before the first read, then again after it ended (5 ms) and after it failed (+10 ms).
        #expect(opens.count >= 1)
        await clock.advance(toSleepUntil: 5_000_000)
        await opens.waitFor(2)
        await clock.advance(toSleepUntil: 15_000_000)
        await opens.waitFor(3)
        // The reopened source wakes one read for what changed while it was gone.
        await device.waitForReads(2)

        let reads = device.reads
        device.set(4)
        signal.yield()
        #expect(try await values.next() == 4)
        #expect(device.reads > reads)
        // A live source is not opened again even as time advances well past the retry backoff.
        clock.advance(by: 1_000_000_000)
        #expect(opens.count == 3)
    }

    @Test("the signal source is open before the first read")
    func opensSignalsBeforeFirstRead() async throws {
        let clock = FakeRuntimeClock()
        let order = Mutex<[String]>([])
        let (signals, signal) = AsyncStream<Void>.makeStream()
        let source = SignaledObservationSource(
            name: "test",
            safetyInterval: Self.never,
            debounce: .zero,
            clock: clock,
            signals: {
                order.withLock { $0.append("signals") }
                return signals
            },
            read: { () -> Int in
                order.withLock { $0.append("read") }
                return 0
            }
        )
        var values = source.values().makeAsyncIterator()
        #expect(try await values.next() == 0)
        #expect(order.withLock { $0 } == ["signals", "read"])
        withExtendedLifetime(signal) {}
    }

    @Test("cancelling the consumer stops the reads and the signal source")
    func cancellationStopsEverything() async throws {
        let clock = FakeRuntimeClock()
        let device = FakeDeviceState()
        let terminated = TestGate()
        let (signals, signal) = AsyncStream<Void>.makeStream()
        signal.onTermination = { _ in terminated.open() }
        let source = SignaledObservationSource(
            name: "test",
            safetyInterval: .milliseconds(10),
            debounce: .zero,
            clock: clock,
            signals: { signals },
            read: { device.read() }
        )
        let consumer = Task {
            for try await _ in source.values() {}
        }
        await device.waitForReads(1)
        await clock.advance(toSleepUntil: 10_000_000)
        await device.waitForReads(2)
        consumer.cancel()
        await terminated.wait()

        // No further safety timers fire once the consumer has stopped.
        let reads = device.reads
        clock.advance(by: 1_000_000_000)
        #expect(device.reads == reads)
    }

    @Test("a recovery signal reads again only while the last reading needs it")
    func recoveryReadsOnlyWhileUnavailable() async throws {
        let clock = FakeRuntimeClock()
        let device = FakeDeviceState()
        device.set(-1)
        let recoveries = SignalFeeder()
        let source = SignaledObservationSource(
            name: "test",
            safetyInterval: Self.never,
            debounce: .zero,
            clock: clock,
            signals: { AsyncStream<Void> { _ in } },
            recoveries: { recoveries.stream() },
            needsRecovery: { $0 < 0 },
            read: { device.read() }
        )
        var values = source.values().makeAsyncIterator()
        #expect(try await values.next() == -1)

        device.set(5)
        recoveries.send()
        #expect(try await values.next() == 5)
        #expect(device.reads == 2)

        // Available now: a recovery signal is processed and ignored (not a reason to read).
        recoveries.send()
        await recoveries.waitUntilProcessed(2)
        clock.advance(by: 1_000_000_000)
        #expect(device.reads == 2)
    }

    @Test("a device that comes back opens a failed signal source without waiting for the backoff")
    func recoveryReopensSignals() async throws {
        let clock = FakeRuntimeClock()
        let device = FakeDeviceState()
        device.set(-1)
        let opens = OpenCounter()
        let (recoveries, recovered) = AsyncStream<Void>.makeStream()
        let source = SignaledObservationSource(
            name: "test",
            safetyInterval: Self.never,
            debounce: .zero,
            signalRetry: SignaledObservationRetry(initial: Self.never, maximum: Self.never),
            clock: clock,
            signals: {
                if opens.increment() == 1 {
                    throw TrailError(code: .deviceNotReady, message: "The device is off.")
                }
                return AsyncStream<Void> { _ in }
            },
            recoveries: { recoveries },
            needsRecovery: { $0 < 0 },
            read: { device.read() }
        )
        var values = source.values().makeAsyncIterator()
        #expect(try await values.next() == -1)
        #expect(opens.count == 1)

        device.set(3)
        recovered.yield()
        #expect(try await values.next() == 3)
        await opens.waitFor(2)
    }

    @Test("a device that came back before the retry wait began still ends that wait at once")
    func recoveryBeforeRetryWaitBegins() async throws {
        // The relay that reopens the signal source may start its wait late (a busy machine): the
        // device going away and coming back meanwhile must still cut the backoff.
        let recovery = SignaledObservationRecovery()
        let mark = recovery.retryMark()
        recovery.record(needsRecovery: true)
        recovery.record(needsRecovery: false)
        try await recovery.waitForRetry(after: Self.never, since: mark) { try await Task.sleep(for: $0) }
    }

    @Test("with no signal source open, the unsignaled interval reads; once open, only signals do")
    func unsignaledIntervalWhileSignalDown() async throws {
        let clock = FakeRuntimeClock()
        let device = FakeDeviceState()
        let opens = OpenCounter()
        let (signals, _) = AsyncStream<Void>.makeStream()
        let source = SignaledObservationSource(
            name: "test",
            safetyInterval: Self.never,
            unsignaledInterval: .milliseconds(5),
            debounce: .zero,
            signalRetry: SignaledObservationRetry(initial: .milliseconds(18), maximum: .milliseconds(18)),
            clock: clock,
            signals: {
                if opens.increment() == 1 {
                    throw TrailError(code: .deviceNotReady, message: "The device is locked.")
                }
                return signals
            },
            read: { device.read() }
        )
        let consumer = Task { for try await _ in source.values() {} }
        defer { consumer.cancel() }
        // The retry and the first read timer start in separate tasks. Both must be armed
        // at time zero or advancing the clock shifts the retry past 18 ms.
        await clock.waitForSleep(untilMonotonicNanoseconds: 18_000_000)
        for tick in 1...3 {
            // A timer is armed after each read. Clock waits also respect test cancellation.
            await clock.waitForSleep(untilMonotonicNanoseconds: UInt64(tick) * 5_000_000)
            try Task.checkCancellation()
            #expect(device.reads == tick)
            clock.advance(by: 5_000_000)
        }
        await clock.waitForSleep(untilMonotonicNanoseconds: 20_000_000)
        try Task.checkCancellation()
        #expect(device.reads == 4)
        #expect(opens.count == 1)

        // At 18 ms the retry opens the signal source and triggers one catch-up read (read 5), then
        // re-arms the 1-hour safety timer instead of the 5 ms unsignaled cadence.
        clock.advance(to: 18_000_000)
        await clock.waitForSleep(untilMonotonicNanoseconds: 18_000_000 + 3_600_000_000_000)
        try Task.checkCancellation()
        #expect(opens.count == 2)
        #expect(device.reads == 5)

        // Advancing 100 unsignaled intervals triggers no further reads.
        clock.advance(by: 500_000_000)
        #expect(device.reads == 5)
    }

    @Test("a source that signals every frame is read no faster than the minimum spacing")
    func spacesSignalReads() async throws {
        let clock = FakeRuntimeClock()
        let device = FakeDeviceState()
        let feeder = SignalFeeder()
        let source = SignaledObservationSource(
            name: "test",
            safetyInterval: Self.never,
            debounce: .milliseconds(1),
            minimumReadSpacing: .milliseconds(50),
            clock: clock,
            signals: { feeder.stream() },
            read: { device.read() }
        )
        let consumer = Task { for try await _ in source.values() {} }
        defer { consumer.cancel() }
        await device.waitForReads(1)

        // A burst of signals right after read 1 waits for the 1 ms debounce, then sleeps until the
        // 50 ms spacing floor from read 1's start.
        feeder.send()
        await clock.advance(toSleepUntil: 1_000_000)
        await clock.waitForSleep(untilMonotonicNanoseconds: 50_000_000)
        for _ in 0 ..< 8 { feeder.send() }
        await feeder.waitUntilProcessed(9)
        clock.advance(to: 49_000_000)
        #expect(device.reads == 1)

        clock.advance(to: 50_000_000)
        await device.waitForReads(2)

        // A signal immediately after read 2 cannot trigger read 3 until 100 ms.
        feeder.send()
        await clock.advance(toSleepUntil: 51_000_000)
        await clock.waitForSleep(untilMonotonicNanoseconds: 100_000_000)
        #expect(device.reads == 2)

        clock.advance(to: 100_000_000)
        await device.waitForReads(3)
        #expect(device.reads == 3)
    }

    @Test("a read that meets a mutation in flight is read again, not published")
    func staleReadIsRetried() async throws {
        let calls = Mutex(0)
        let value = try await ObservationTopicRegistry.readPastMutations(pause: .zero) { () -> Int in
            let call = calls.withLock { count -> Int in
                count += 1
                return count
            }
            if call < 3 { throw TrailError(code: .observationStale, message: "A mutation is in flight.") }
            return 7
        }
        #expect(value == 7)
        #expect(calls.withLock { $0 } == 3)
        await #expect(throws: TrailError.self) {
            try await ObservationTopicRegistry.readPastMutations(attempts: 2, pause: .zero) { () -> Int in
                throw TrailError(code: .observationStale, message: "A mutation is in flight.")
            }
        }
    }

    @Test("a failed read is an unavailable reading; a key without a device is refused")
    func descriptorReadings() async throws {
        let descriptor = ObservationTopicRegistry.signaledDeviceTopic(
            name: "probe",
            safetyInterval: Self.never,
            signals: { _, _ in AsyncStream<Void> { $0.finish() } },
            recoveries: { AsyncStream<Void> { $0.finish() } },
            read: { _, _ -> String in
                throw TrailError(code: .deviceNotReady, message: "The device is off.")
            }
        )
        let client = ObservationClientIdentity(kind: "test", instanceID: "signaled")
        await #expect(throws: TrailError.self) {
            _ = try await descriptor.makeFeed(ObservationKey(topic: "probe"), client)
        }

        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: UUID().uuidString)
        let feed = try await descriptor.makeFeed(ObservationKey(topic: "probe", deviceID: deviceID), client)
        let (bodies, bodyContinuation) = AsyncStream<Data>.makeStream()
        let running = Task {
            try await feed.run { body in bodyContinuation.yield(body) }
        }
        defer {
            running.cancel()
            bodyContinuation.finish()
        }
        var iterator = bodies.makeAsyncIterator()
        let first = try #require(await iterator.next())
        let object = try #require(try JSONSerialization.jsonObject(with: first) as? [String: Any])
        #expect(object["state"] as? String == "unavailable")
        #expect(object["error"] is [String: Any])
    }
}

/// The device a read looks at, and how many reads it took.
private final class FakeDeviceState: Sendable {
    private struct State {
        var value = 0
        var reads = 0
        var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state = Mutex(State())

    func set(_ value: Int) {
        state.withLock { $0.value = value }
    }

    func read() -> Int {
        let (value, ready) = state.withLock { state -> (Int, [CheckedContinuation<Void, Never>]) in
            state.reads += 1
            var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
            var resumed: [CheckedContinuation<Void, Never>] = []
            for waiter in state.waiters {
                if state.reads >= waiter.target {
                    resumed.append(waiter.continuation)
                } else {
                    remaining.append(waiter)
                }
            }
            state.waiters = remaining
            return (state.value, resumed)
        }
        for continuation in ready { continuation.resume() }
        return value
    }

    var reads: Int {
        state.withLock { $0.reads }
    }

    func waitForReads(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Bool in
                if state.reads >= count { return true }
                state.waiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }
}

/// Counts signal-open attempts and wakes waiters without polling.
private final class OpenCounter: Sendable {
    private struct State {
        var count = 0
        var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state = Mutex(State())

    var count: Int { state.withLock { $0.count } }

    func increment() -> Int {
        let (count, ready) = state.withLock { state -> (Int, [CheckedContinuation<Void, Never>]) in
            state.count += 1
            var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
            var resumed: [CheckedContinuation<Void, Never>] = []
            for waiter in state.waiters {
                if state.count >= waiter.target {
                    resumed.append(waiter.continuation)
                } else {
                    remaining.append(waiter)
                }
            }
            state.waiters = remaining
            return (state.count, resumed)
        }
        for continuation in ready { continuation.resume() }
        return count
    }

    func waitFor(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Bool in
                if state.count >= count { return true }
                state.waiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }
}

/// Pull-based signal stream: `waitUntilProcessed(n)` resumes only once the consumer's `for await`
/// loop has completed its body for `n` signals and pulled again.
private final class SignalFeeder: Sendable {
    private struct State {
        var queued = 0
        var inFlight = false
        var processed = 0
        var finished = false
        var pullContinuation: CheckedContinuation<Void?, Never>?
        var processedWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state = Mutex(State())

    func stream() -> AsyncStream<Void> {
        AsyncStream<Void> {
            await self.pullNext()
        }
    }

    func send() {
        let continuation = state.withLock { state -> CheckedContinuation<Void?, Never>? in
            guard !state.finished else { return nil }
            if let waiting = state.pullContinuation {
                state.pullContinuation = nil
                state.inFlight = true
                return waiting
            }
            state.queued += 1
            return nil
        }
        continuation?.resume(returning: ())
    }

    func waitUntilProcessed(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Bool in
                if state.processed >= count { return true }
                state.processedWaiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    private func pullNext() async -> Void? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let action = state.withLock { state -> (immediate: Void??, processedReady: [CheckedContinuation<Void, Never>]) in
                    var ready: [CheckedContinuation<Void, Never>] = []
                    if state.inFlight {
                        state.inFlight = false
                        state.processed += 1
                        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
                        for waiter in state.processedWaiters {
                            if state.processed >= waiter.target {
                                ready.append(waiter.continuation)
                            } else {
                                remaining.append(waiter)
                            }
                        }
                        state.processedWaiters = remaining
                    }
                    if state.finished || Task.isCancelled {
                        return (.some(nil), ready)
                    }
                    if state.queued > 0 {
                        state.queued -= 1
                        state.inFlight = true
                        return (.some(()), ready)
                    }
                    state.pullContinuation = continuation
                    return (.none, ready)
                }
                for waiter in action.processedReady { waiter.resume() }
                if let value = action.immediate {
                    continuation.resume(returning: value)
                }
            }
        } onCancel: {
            let waiting = state.withLock { state -> CheckedContinuation<Void?, Never>? in
                state.finished = true
                let existing = state.pullContinuation
                state.pullContinuation = nil
                return existing
            }
            waiting?.resume(returning: nil)
        }
    }
}

/// Opens once; every waiter (before or after) passes.
private final class TestGate: Sendable {
    private struct State {
        var open = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func open() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.open = true
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let passes = state.withLock { state -> Bool in
                if state.open { return true }
                state.waiters.append(continuation)
                return false
            }
            if passes { continuation.resume() }
        }
    }
}
