import Foundation
import Synchronization
import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Observation hub", .timeLimit(.minutes(1)))
struct ObservationHubTests {
    // MARK: state

    @Test("two subscribers share one source: makeFeed runs once")
    func sharedSource() async throws {
        let hub = ObservationHub(daemonBootID: "boot", linger: .seconds(60))
        let feed = ControlledFeed()
        let starts = Counter()
        let key = ObservationKey(topic: "devices")

        async let first = hub.subscribe(key: key, topicClass: .state, resume: nil) {
            starts.increment()
            return feed
        }
        async let second = hub.subscribe(key: key, topicClass: .state, resume: nil) {
            starts.increment()
            return feed
        }
        await feed.send(Self.body(1))
        let subscriptions = try await [first, second]

        #expect(starts.value == 1)
        let opened = try #require(Self.value(subscriptions[0].opening))
        #expect(opened.epoch == "boot.1")
        #expect(opened.body == Self.body(1))
        for subscription in subscriptions {
            #expect(subscription.opening == .value(epoch: "boot.1", revision: opened.revision, body: Self.body(1)))
        }
        #expect(await hub.inventory().map(\.subscribers) == [2])
        await hub.shutdown()
    }

    @Test("equal bytes do not bump the revision nor wake anyone")
    func equalBytesAreNoChange() async throws {
        let hub = ObservationHub(daemonBootID: "boot", linger: .seconds(60))
        let feed = ControlledFeed()
        let key = ObservationKey(topic: "devices")
        async let opened = hub.subscribe(key: key, topicClass: .state, resume: nil) { feed }
        await feed.send(Self.body(1))
        let subscription = try await opened
        let openedRevision = try #require(Self.value(subscription.opening)).revision
        let messages = Inbox(subscription)

        await feed.send(Self.body(1))
        await feed.send(Self.body(2))

        let next = try #require(await messages.next())
        guard case .state(let revision, _, let body) = next else {
            Issue.record("expected a state message, got \(next)")
            return
        }
        // Equal bytes drew no revision: the change is the very next one.
        #expect(revision == openedRevision + 1)
        #expect(body == Self.body(2))
        await hub.shutdown()
    }

    @Test("resume at the current epoch and revision opens unchanged; another epoch opens with the value")
    func stateResume() async throws {
        let hub = ObservationHub(daemonBootID: "boot", linger: .seconds(60))
        let feed = ControlledFeed()
        let key = ObservationKey(topic: "sessions")
        async let opened = hub.subscribe(key: key, topicClass: .state, resume: nil) { feed }
        await feed.send(Self.body(7))
        let revision = try #require(Self.value(try await opened.opening)).revision

        let unchanged = try await hub.subscribe(
            key: key,
            topicClass: .state,
            resume: ObservationResume(epoch: "boot.1", position: revision)
        ) { feed }
        #expect(unchanged.opening == .unchanged(epoch: "boot.1", revision: revision))

        let otherEpoch = try await hub.subscribe(
            key: key,
            topicClass: .state,
            resume: ObservationResume(epoch: "older-boot.1", position: revision)
        ) { feed }
        #expect(otherEpoch.opening == .value(epoch: "boot.1", revision: revision, body: Self.body(7)))
        await hub.shutdown()
    }

    // MARK: linger

    @Test("the last subscriber leaving stops the source after the linger")
    func lingerExpires() async throws {
        let hub = ObservationHub(daemonBootID: "boot", linger: .milliseconds(10))
        let feed = ControlledFeed()
        let starts = Counter()
        let key = ObservationKey(topic: "devices")
        async let opened = hub.subscribe(key: key, topicClass: .state, resume: nil) {
            starts.increment()
            return feed
        }
        await feed.send(Self.body(1))
        let subscription = try await opened
        let firstRevision = try #require(Self.value(subscription.opening)).revision

        await subscription.close()
        await subscription.close()
        await feed.stopped.wait()

        #expect(await hub.inventory().isEmpty)

        // A new subscriber starts a new source, under a new epoch.
        let restarted = ControlledFeed()
        async let reopened = hub.subscribe(key: key, topicClass: .state, resume: nil) {
            starts.increment()
            return restarted
        }
        await restarted.send(Self.body(1))
        let reopenedValue = try #require(Self.value(try await reopened.opening))
        #expect(reopenedValue.epoch == "boot.2")
        #expect(reopenedValue.body == Self.body(1))
        // The new source never reuses a revision of the old one, even for equal bytes.
        #expect(reopenedValue.revision > firstRevision)
        #expect(starts.value == 2)
        await hub.shutdown()
    }

    @Test("a subscriber arriving inside the linger reuses the running source")
    func lingerReuse() async throws {
        let hub = ObservationHub(daemonBootID: "boot", linger: .seconds(60))
        let feed = ControlledFeed()
        let starts = Counter()
        let key = ObservationKey(topic: "devices")
        async let opened = hub.subscribe(key: key, topicClass: .state, resume: nil) {
            starts.increment()
            return feed
        }
        await feed.send(Self.body(1))
        let firstRevision = try #require(Self.value(try await opened.opening)).revision
        try await opened.close()

        let lingering = await hub.inventory()
        #expect(lingering.map(\.subscribers) == [0])

        let again = try await hub.subscribe(key: key, topicClass: .state, resume: nil) {
            starts.increment()
            return feed
        }
        #expect(again.opening == .value(epoch: "boot.1", revision: firstRevision, body: Self.body(1)))
        #expect(starts.value == 1)
        #expect(await hub.inventory().map(\.subscribers) == [1])
        await hub.shutdown()
    }

    @Test("revisions are hub-wide: strictly increasing across keys and above an earlier daemon run's")
    func revisionsAreMonotonicAcrossSourcesAndRuns() async throws {
        let earlier = ObservationHub(daemonBootID: "earlier", linger: .seconds(60))
        let earlierFeed = ControlledFeed()
        async let earlierOpened = earlier.subscribe(
            key: ObservationKey(topic: "devices"),
            topicClass: .state,
            resume: nil
        ) { earlierFeed }
        await earlierFeed.send(Self.body(1))
        let earlierSubscription = try await earlierOpened
        let earlierMessages = Inbox(earlierSubscription)
        await earlierFeed.send(Self.body(2))
        guard case .state(let earlierLast, _, _) = try #require(await earlierMessages.next()) else {
            Issue.record("expected a state message")
            return
        }
        await earlier.shutdown()
        // The next run's seed comes from the wall clock, in microseconds.
        // The earlier run handed out a few revisions above its seed: let the clock move past them
        // (a handful of microseconds), no timer needed.
        let seedMoved = Date().timeIntervalSince1970 + 0.0001
        while Date().timeIntervalSince1970 < seedMoved {}

        let hub = ObservationHub(daemonBootID: "boot", linger: .seconds(60))
        let devices = ControlledFeed()
        let sessions = ControlledFeed()
        async let devicesOpened = hub.subscribe(
            key: ObservationKey(topic: "devices"),
            topicClass: .state,
            resume: nil
        ) { devices }
        await devices.send(Self.body(1))
        let devicesRevision = try #require(Self.value(try await devicesOpened.opening)).revision
        async let sessionsOpened = hub.subscribe(
            key: ObservationKey(topic: "sessions"),
            topicClass: .state,
            resume: nil
        ) { sessions }
        await sessions.send(Self.body(1))
        let sessionsRevision = try #require(Self.value(try await sessionsOpened.opening)).revision

        #expect(devicesRevision > earlierLast)
        #expect(sessionsRevision > devicesRevision)
        await hub.shutdown()
    }

    // MARK: flow

    @Test("flow offsets start at 1 and a fresh subscriber starts at the tip")
    func flowOffsets() async throws {
        let hub = ObservationHub(daemonBootID: "boot", linger: .seconds(60))
        let feed = ControlledFeed()
        let key = ObservationKey(topic: "crashes")
        let subscription = try await hub.subscribe(key: key, topicClass: .flow, resume: nil) { feed }
        #expect(subscription.opening == .position(epoch: "boot.1", offset: 0, replay: [], resync: false))
        let messages = Inbox(subscription)

        await feed.send(Self.body(1))
        await feed.send(Self.body(2))

        #expect(await messages.next() == .event(ObservationFlowEvent(offset: 1, body: Self.body(1))))
        #expect(await messages.next() == .event(ObservationFlowEvent(offset: 2, body: Self.body(2))))

        let late = try await hub.subscribe(key: key, topicClass: .flow, resume: nil) { feed }
        #expect(late.opening == .position(epoch: "boot.1", offset: 2, replay: [], resync: false))
        await hub.shutdown()
    }

    @Test("resume inside the ring replays the missed events; outside it, or in another epoch, resyncs")
    func flowReplayAndResync() async throws {
        let hub = ObservationHub(daemonBootID: "boot", linger: .seconds(60), flowRingCapacity: 4)
        let feed = ControlledFeed()
        let key = ObservationKey(topic: "crashes")
        let first = try await hub.subscribe(key: key, topicClass: .flow, resume: nil) { feed }
        for index in 1...6 {
            await feed.send(Self.body(index))
        }
        await first.close()

        // The ring holds offsets 3...6.
        let covered = try await hub.subscribe(
            key: key,
            topicClass: .flow,
            resume: ObservationResume(epoch: "boot.1", position: 3)
        ) { feed }
        #expect(covered.opening == .position(
            epoch: "boot.1",
            offset: 3,
            replay: (4...6).map { ObservationFlowEvent(offset: UInt64($0), body: Self.body($0)) },
            resync: false
        ))

        let oldestKept = try await hub.subscribe(
            key: key,
            topicClass: .flow,
            resume: ObservationResume(epoch: "boot.1", position: 2)
        ) { feed }
        #expect(oldestKept.opening == .position(
            epoch: "boot.1",
            offset: 2,
            replay: (3...6).map { ObservationFlowEvent(offset: UInt64($0), body: Self.body($0)) },
            resync: false
        ))

        let gap = try await hub.subscribe(
            key: key,
            topicClass: .flow,
            resume: ObservationResume(epoch: "boot.1", position: 1)
        ) { feed }
        #expect(gap.opening == .position(epoch: "boot.1", offset: 6, replay: [], resync: true))

        let otherEpoch = try await hub.subscribe(
            key: key,
            topicClass: .flow,
            resume: ObservationResume(epoch: "older-boot.1", position: 5)
        ) { feed }
        #expect(otherEpoch.opening == .position(epoch: "boot.1", offset: 6, replay: [], resync: true))
        await hub.shutdown()
    }

    @Test("a slow flow subscriber gets the drop count before its next event")
    func slowSubscriberDrops() async throws {
        let hub = ObservationHub(daemonBootID: "boot", linger: .seconds(60), flowSubscriberCapacity: 2)
        let feed = ControlledFeed()
        let key = ObservationKey(topic: "crashes")
        let slow = try await hub.subscribe(key: key, topicClass: .flow, resume: nil) { feed }
        let messages = Inbox(slow)

        for index in 1...5 {
            await feed.send(Self.body(index))
        }
        #expect(await messages.next() == .event(ObservationFlowEvent(offset: 1, body: Self.body(1))))
        #expect(await messages.next() == .event(ObservationFlowEvent(offset: 2, body: Self.body(2))))

        await feed.send(Self.body(6))
        #expect(await messages.next() == .dropped(count: 3))
        #expect(await messages.next() == .event(ObservationFlowEvent(offset: 6, body: Self.body(6))))
        await hub.shutdown()
    }

    // MARK: ending

    @Test("a feed that throws ends every subscriber with the error and leaves the hub")
    func feedFailure() async throws {
        let hub = ObservationHub(daemonBootID: "boot", linger: .seconds(60))
        let feed = ControlledFeed()
        let key = ObservationKey(topic: "devices")
        async let first = hub.subscribe(key: key, topicClass: .state, resume: nil) { feed }
        async let second = hub.subscribe(key: key, topicClass: .state, resume: nil) { feed }
        await feed.send(Self.body(1))
        let subscriptions = try await [first, second]
        let failure = TrailError(code: .capabilityUnavailable, message: "gone")

        feed.fail(with: failure)

        for subscription in subscriptions {
            let messages = Inbox(subscription)
            #expect(await messages.next() == .ended(reason: .error, error: failure))
            #expect(await messages.next() == nil)
        }
        #expect(await hub.inventory().isEmpty)
        await hub.shutdown()
    }

    @Test("shutdown ends every subscriber with a retryable daemonUnavailable error, not a clean end")
    func shutdownIsRetryable() async throws {
        let hub = ObservationHub(daemonBootID: "boot", linger: .seconds(60))
        let stateFeed = ControlledFeed()
        let flowFeed = ControlledFeed()
        async let opened = hub.subscribe(key: ObservationKey(topic: "devices"), topicClass: .state, resume: nil) {
            stateFeed
        }
        await stateFeed.send(Self.body(1))
        let state = try await opened
        let flow = try await hub.subscribe(key: ObservationKey(topic: "crashes"), topicClass: .flow, resume: nil) {
            flowFeed
        }

        await hub.shutdown()

        for subscription in [state, flow] {
            let messages = Inbox(subscription)
            guard case .ended(let reason, let error) = try #require(await messages.next()) else {
                Issue.record("expected the subscription to end")
                continue
            }
            #expect(reason == .error)
            #expect(error?.code == .daemonUnavailable)
            #expect(error?.retryable == true)
            #expect(await messages.next() == nil)
        }
        #expect(await hub.inventory().isEmpty)
    }

    @Test("a state feed that fails before its first value fails the subscribe")
    func failureBeforeFirstValue() async throws {
        let hub = ObservationHub(daemonBootID: "boot", linger: .seconds(60))
        let failure = TrailError(code: .deviceNotReady, message: "not booted")
        await #expect(throws: failure) {
            _ = try await hub.subscribe(
                key: ObservationKey(topic: "devices"),
                topicClass: .state,
                resume: nil
            ) { throw failure }
        }
        #expect(await hub.inventory().isEmpty)
        await hub.shutdown()
    }

    // MARK: Helpers

    private static func body(_ value: Int) -> Data {
        Data(#"{"value":\#(value)}"#.utf8)
    }

    /// The parts of a state opening that carries the value; nil for any other opening.
    private static func value(_ opening: ObservationOpening) -> (epoch: String, revision: UInt64, body: Data)? {
        guard case let .value(epoch, revision, body) = opening else { return nil }
        return (epoch, revision, body)
    }
}

/// A feed the test drives: `send` returns once the hub has taken the value.
private final class ControlledFeed: ObservationFeed, Sendable {
    private enum Command: Sendable {
        case emit(Data, CheckedContinuation<Void, Never>)
        case fail(TrailError)
    }

    let stopped = Signal()
    private let commands: AsyncStream<Command>
    private let input: AsyncStream<Command>.Continuation

    init() {
        let (commands, input) = AsyncStream<Command>.makeStream()
        self.commands = commands
        self.input = input
    }

    func send(_ body: Data) async {
        await withCheckedContinuation { continuation in
            input.yield(.emit(body, continuation))
        }
    }

    func fail(with error: TrailError) {
        input.yield(.fail(error))
    }

    func run(emit: @escaping @Sendable (Data) async -> Void) async throws {
        defer { stopped.fire() }
        for await command in commands {
            switch command {
            case .emit(let body, let delivered):
                await emit(body)
                delivered.resume()
            case .fail(let error):
                throw error
            }
        }
    }
}

/// Reads one subscription's messages in order.
private final class Inbox {
    private var iterator: AsyncStream<ObservationMessage>.Iterator

    init(_ subscription: ObservationSubscription) {
        iterator = subscription.messages.makeAsyncIterator()
    }

    func next() async -> ObservationMessage? {
        await iterator.next()
    }
}

private final class Counter: Sendable {
    private let count = Mutex(0)

    func increment() {
        count.withLock { $0 += 1 }
    }

    var value: Int {
        count.withLock { $0 }
    }
}

/// A one-shot event a test can wait for.
private final class Signal: Sendable {
    private struct State: Sendable {
        var fired = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func fire() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.fired = true
            let waiters = state.waiters
            state.waiters.removeAll()
            return waiters
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let fired = state.withLock { state -> Bool in
                if state.fired { return true }
                state.waiters.append(continuation)
                return false
            }
            if fired {
                continuation.resume()
            }
        }
    }
}
