import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailDaemon

@Suite("Screen reader observation topics", .timeLimit(.minutes(1)))
struct ScreenReaderObservationTopicTests {
    @Test("The three topics are device topics")
    func registered() throws {
        let (application, _) = try Self.makeApplication()
        let registry = ObservationTopicRegistry.standard(application: application)
        let expected: [(String, ObservationTopicClass)] = [
            ("screenReader", .state),
            ("screenReaderCursor", .state),
            ("screenReaderSpeech", .flow),
        ]
        for (name, topicClass) in expected {
            let descriptor = try #require(registry.descriptor(named: name))
            #expect(descriptor.topicClass == topicClass)
            #expect(descriptor.scope == .device)
        }
    }

    @Test("A switch through the daemon signals that device, even when it fails")
    func switchSignals() async throws {
        let (application, deviceID) = try Self.makeApplication()
        let own = application.screenReaderChanges(deviceID: deviceID)
        // The fake device has no screen reader provider: the switch fails, the signal still fires
        // (a refused switch may have moved the reader) and the re-read drops an unchanged reading.
        _ = try? await application.screenReaderState(deviceID: deviceID, enabled: true, owner: try Self.owner())
        var iterator = own.makeAsyncIterator()
        #expect(await iterator.next() != nil)
    }

    @Test("A plain state read does not signal")
    func readDoesNotSignal() async throws {
        let (application, deviceID) = try Self.makeApplication()
        let other = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: UUID().uuidString)
        let own = application.screenReaderChanges(deviceID: deviceID)
        _ = try? await application.screenReaderState(deviceID: deviceID, enabled: nil, owner: try Self.owner())
        // A command on another device is the only signal that may come; this device's read is not one.
        _ = try? await application.screenReaderCommand(deviceID: other, command: .next, moveTo: nil, owner: try Self.owner())
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let first = Task {
            var iterator = own.makeAsyncIterator()
            startedContinuation.yield()
            startedContinuation.finish()
            return await iterator.next()
        }
        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        // The own signal is yielded synchronously inside the calls above: anything they raised is
        // already buffered, so once `first` is running a short window lets it take any buffered item.
        try await Task.sleep(for: .milliseconds(20))
        first.cancel()
        #expect(await first.value == nil)
    }

    @Test("A command through the daemon signals that device")
    func commandSignals() async throws {
        let (application, deviceID) = try Self.makeApplication()
        let own = application.screenReaderChanges(deviceID: deviceID)
        _ = try? await application.screenReaderCommand(deviceID: deviceID, command: .next, moveTo: nil, owner: try Self.owner())
        var iterator = own.makeAsyncIterator()
        #expect(await iterator.next() != nil)
    }

    @Test("The follower delivers only what is said after the listener came, in batches")
    func followerDeliversNewSpeech() async throws {
        let journal = try FakeSpeechJournal(kept: ["before"])
        let follower = DaemonScreenReaderSpeechFollower(debounce: .zero, signals: { _ in journal.changes() }) { _, mark in
            journal.read(since: mark)
        }
        let deviceID = try Self.deviceID()
        let stream = await follower.utterances(deviceID: deviceID)
        var iterator = stream.makeAsyncIterator()
        // The first read only finds "now"; wait for it before speaking.
        try await journal.waitForReads(1)
        journal.say("one", "two")
        let batch = await iterator.next()
        #expect(batch?.map(\.text) == ["one", "two"])
        journal.say("three")
        #expect(await iterator.next()?.map(\.text) == ["three"])
    }

    @Test("Listeners of one device share one journal reader, stopped by the last to leave")
    func followerSharesOneReader() async throws {
        let journal = try FakeSpeechJournal(kept: [])
        let follower = DaemonScreenReaderSpeechFollower(debounce: .zero, signals: { _ in journal.changes() }) { _, mark in
            journal.read(since: mark)
        }
        let deviceID = try Self.deviceID()
        let second = await follower.utterances(deviceID: deviceID)
        var secondIterator = second.makeAsyncIterator()
        do {
            let first = await follower.utterances(deviceID: deviceID)
            #expect(await follower.followedDevices == [deviceID])
            try await journal.waitForReads(1)
            journal.say("shared")
            var firstIterator = first.makeAsyncIterator()
            #expect(await firstIterator.next()?.map(\.text) == ["shared"])
            #expect(await secondIterator.next()?.map(\.text) == ["shared"])
        }
        // `first` dropped at scope exit; the second listener still keeps the reader alive and fed.
        journal.say("after-first-left")
        #expect(await secondIterator.next()?.map(\.text) == ["after-first-left"])
        #expect(await follower.followedDevices == [deviceID])

        let secondConsumer = Task { for await _ in second {} }
        secondConsumer.cancel()
        try await Self.waitUntil { await follower.followedDevices.isEmpty }
    }

    @Test("A journal that starts over is followed from its new marks")
    func followerSurvivesJournalRestart() async throws {
        let journal = try FakeSpeechJournal(kept: ["a", "b", "c"])
        let follower = DaemonScreenReaderSpeechFollower(debounce: .zero, signals: { _ in journal.changes() }) { _, mark in
            journal.read(since: mark)
        }
        let stream = await follower.utterances(deviceID: try Self.deviceID())
        var iterator = stream.makeAsyncIterator()
        try await journal.waitForReads(1)
        journal.restart()
        try await journal.waitForReads(2)
        journal.say("after restart")
        #expect(await iterator.next()?.map(\.text) == ["after restart"])
    }

    @Test("Phrases the restarted journal already holds when the restart is seen are delivered")
    func followerDeliversPhrasesSaidAtRestart() async throws {
        let device = try Self.deviceID()
        let reads = Mutex(0)
        // No signal at all: the safety read finds the restart.
        let follower = DaemonScreenReaderSpeechFollower(
            safetyInterval: .milliseconds(5),
            signals: { _ in AsyncStream { _ in } }
        ) { _, _ in
            let count = reads.withLock { value -> Int in
                value += 1
                return value
            }
            func result(_ texts: [String], next: UInt64) -> ScreenReaderSpeechResult {
                ScreenReaderSpeechResult(
                    deviceID: device,
                    sessionID: "session",
                    generation: 1,
                    utterances: texts.enumerated().map { index, text in
                        ScreenReaderUtterance(text: text, timestamp: Date(), mark: ScreenReaderSpeechMark(UInt64(index) + 1))
                    },
                    next: ScreenReaderSpeechMark(next)
                )
            }
            // First read finds "now" at mark 10; the next one comes from a journal that started over
            // and already holds two phrases; later reads find nothing new.
            switch count {
            case 1: return result([], next: 10)
            case 2: return result(["said at restart", "and another"], next: 2)
            default: return result([], next: 2)
            }
        }
        let stream = await follower.utterances(deviceID: device)
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next()?.map(\.text) == ["said at restart", "and another"])
    }

    @Test("A restarted journal read past its end is read again from its beginning")
    func followerReadsRestartedJournalFromItsBeginning() async throws {
        let journal = try FakeSpeechJournal(kept: ["a", "b", "c"])
        let follower = DaemonScreenReaderSpeechFollower(debounce: .zero, signals: { _ in journal.changes() }) { _, mark in
            journal.read(since: mark)
        }
        let stream = await follower.utterances(deviceID: try Self.deviceID())
        var iterator = stream.makeAsyncIterator()
        try await journal.waitForReads(1)
        // One signal for both: the read that finds the restart asks for what is past mark 3.
        journal.restart(saying: "after restart")
        #expect(await iterator.next()?.map(\.text) == ["after restart"])
    }

    @Test("An unknown parameter refuses the screenReaderSpeech subscription")
    func speechRefusesUnknownParameter() async throws {
        let follower = DaemonScreenReaderSpeechFollower(signals: { _ in AsyncStream { _ in } }) { _, _ in
            throw TrailError(code: .internal, message: "unused")
        }
        let descriptor = ObservationTopicRegistry.screenReaderSpeech(follower: follower)
        await #expect(throws: TrailError.self) {
            _ = try await descriptor.makeFeed(
                ObservationKey(topic: "screenReaderSpeech", deviceID: try Self.deviceID(), parameters: ["extra": "1"]),
                ObservationClientIdentity(kind: "test", instanceID: "speech")
            )
        }
    }

    @Test("A failing read is read again on the next signal without losing the listener")
    func followerRecoversFromFailingReads() async throws {
        let journal = try FakeSpeechJournal(kept: [])
        journal.failNext(3)
        let follower = DaemonScreenReaderSpeechFollower(debounce: .zero, signals: { _ in journal.changes() }) { _, mark in
            try journal.readOrFail(since: mark)
        }
        let stream = await follower.utterances(deviceID: try Self.deviceID())
        var iterator = stream.makeAsyncIterator()
        try await journal.waitForReads(1)
        for count in 2 ... 4 {
            journal.ping()
            try await journal.waitForReads(count)
        }
        journal.say("back")
        #expect(await iterator.next()?.map(\.text) == ["back"])
    }

    @Test("Speech is read on the platform's signal, not on a timer")
    func followerReadsOnlyOnSignal() async throws {
        let journal = try FakeSpeechJournal(kept: [])
        let follower = DaemonScreenReaderSpeechFollower(
            safetyInterval: .seconds(60),
            debounce: .zero,
            signals: { _ in journal.changes() }
        ) { _, mark in
            journal.read(since: mark)
        }
        let stream = await follower.utterances(deviceID: try Self.deviceID())
        try await journal.waitForReads(1)
        try await Task.sleep(for: .milliseconds(100))
        #expect(journal.reads == 1)
        var iterator = stream.makeAsyncIterator()
        journal.say("now")
        #expect(await iterator.next()?.map(\.text) == ["now"])
        #expect(journal.reads == 2)
    }

    // MARK: - Support

    private static func owner() throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .unknown,
            clientInstanceID: "screen-reader-topic-test",
            operation: "tools.screenReader.test",
            correlationID: "screen-reader-topic-test"
        )
    }

    private static func deviceID() throws -> DeviceID {
        try DeviceID(namespace: .iOSSimulator, nativeIdentifier: UUID().uuidString)
    }

    private static func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
        for _ in 0 ..< 2_000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("The condition never held.")
    }

    private static func makeApplication() throws -> (application: DaemonApplication, deviceID: DeviceID) {
        let deviceID = try deviceID()
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Screen reader iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: UUID().uuidString,
            observedMonotonicNanoseconds: 1
        )
        let clock = FakeRuntimeClock(now: 1_000)
        let service = try DaemonRuntimeService(
            daemonBootID: UUID().uuidString,
            adapters: [FakeSessionAdapter(devices: [device])],
            clock: clock,
            idGenerator: FakeIDGenerator()
        )
        return (DaemonApplication(runtimeService: service, screenStreamClock: clock), deviceID)
    }
}

/// A speech journal: marks grow by one per phrase; reading since a mark returns what came after.
private final class FakeSpeechJournal: Sendable {
    private struct State {
        var phrases: [(mark: UInt64, text: String)] = []
        var nextMark: UInt64 = 1
        var reads = 0
        var failures = 0
        var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

        mutating func takeSatisfiedWaiters() -> [CheckedContinuation<Void, Never>] {
            var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
            var resumed: [CheckedContinuation<Void, Never>] = []
            for waiter in waiters {
                if reads >= waiter.target {
                    resumed.append(waiter.continuation)
                } else {
                    remaining.append(waiter)
                }
            }
            waiters = remaining
            return resumed
        }
    }

    private struct ReadFailure: Error {}

    private let state: Mutex<State>
    private let deviceID: DeviceID
    private let signal = ChangeSignal<Int>()

    /// The platform's "the journal grew": after every `say`, `restart` and `ping`.
    func changes() -> AsyncStream<Void> { signal.changes() }

    /// A signal with nothing new in the journal.
    func ping() { signal.notifyAll() }

    init(kept: [String]) throws {
        deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "journal")
        var initial = State()
        for text in kept {
            initial.phrases.append((initial.nextMark, text))
            initial.nextMark += 1
        }
        state = Mutex(initial)
    }

    var reads: Int { state.withLock { $0.reads } }

    func say(_ texts: String...) {
        state.withLock { state in
            for text in texts {
                state.phrases.append((state.nextMark, text))
                state.nextMark += 1
            }
        }
        signal.notifyAll()
    }

    /// The helper or Runner restarted: an empty journal whose marks start again from 1.
    func restart(saying texts: String...) {
        state.withLock { state in
            state = State(reads: state.reads, waiters: state.waiters)
            for text in texts {
                state.phrases.append((state.nextMark, text))
                state.nextMark += 1
            }
        }
        signal.notifyAll()
    }

    func failNext(_ count: Int) {
        state.withLock { $0.failures = count }
    }

    func readOrFail(since mark: ScreenReaderSpeechMark?) throws -> ScreenReaderSpeechResult {
        let (fail, ready) = state.withLock { state -> (Bool, [CheckedContinuation<Void, Never>]) in
            guard state.failures > 0 else { return (false, []) }
            state.failures -= 1
            state.reads += 1
            return (true, state.takeSatisfiedWaiters())
        }
        for continuation in ready { continuation.resume() }
        if fail { throw ReadFailure() }
        return read(since: mark)
    }

    func read(since mark: ScreenReaderSpeechMark?) -> ScreenReaderSpeechResult {
        let (result, ready) = state.withLock { state -> (ScreenReaderSpeechResult, [CheckedContinuation<Void, Never>]) in
            state.reads += 1
            let after = state.phrases.filter { phrase in mark.map { phrase.mark > $0.value } ?? true }
            let next = after.last?.mark ?? mark?.value ?? (state.nextMark - 1)
            let result = ScreenReaderSpeechResult(
                deviceID: deviceID,
                sessionID: "session",
                generation: 1,
                utterances: after.map {
                    ScreenReaderUtterance(text: $0.text, timestamp: Date(), mark: ScreenReaderSpeechMark($0.mark))
                },
                next: ScreenReaderSpeechMark(min(next, state.nextMark - 1))
            )
            return (result, state.takeSatisfiedWaiters())
        }
        for continuation in ready { continuation.resume() }
        return result
    }

    func waitForReads(_ count: Int) async throws {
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
