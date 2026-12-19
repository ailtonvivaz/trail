import Synchronization
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("Session application context")
struct ApplicationContextTests {
    @Test("Bootstrap pulls once, push stays hot, and reads do not pull")
    func pushHotPath() async throws {
        let clock = FakeRuntimeClock(now: 10)
        let connection = try TestApplicationContextConnection(
            initial: observation(app: "app.first", generation: 1, sequence: 1, at: 10)
        )
        let context = SessionApplicationContext(
            connection: connection,
            clock: clock,
            heartbeatIntervalNanoseconds: 1_000,
            degradedIntervalNanoseconds: 100
        )

        try await context.start()
        #expect(await connection.pullCount == 1)
        #expect(try await context.currentApplication().identifier == "app.first")

        let initial = try await context.currentApplication()
        await connection.emit(
            try observation(app: "app.first", generation: 1, sequence: 2, at: 15)
        )
        await waitForIgnoredObservation(context, count: 1)
        try await context.requireUnchanged(
            expectedApplicationID: initial.identifier,
            sinceSequence: initial.sequence
        )

        await connection.emit(
            try observation(app: "app.second", generation: 1, sequence: 3, at: 20)
        )
        await waitForObservation(
            context,
            applicationID: "app.second",
            sequence: 3
        )
        #expect(try await context.currentApplication().identifier == "app.second")
        let fenced = try await context.currentApplication()
        await connection.emit(
            try observation(app: "app.third", generation: 1, sequence: 4, at: 30)
        )
        await waitForObservation(
            context,
            applicationID: "app.third",
            sequence: 4
        )
        do {
            try await context.requireUnchanged(
                expectedApplicationID: fenced.identifier,
                sinceSequence: fenced.sequence
            )
            Issue.record("A context switch must fail the dispatch fence.")
        } catch let error as TrailError {
            #expect(error.code == .applicationContextChanged)
        }
        for _ in 0 ..< 5 {
            _ = try await context.currentApplication()
        }

        let snapshot = await context.snapshot()
        #expect(snapshot.health == .healthy)
        #expect(snapshot.metrics.pullCount == 1)
        #expect(snapshot.metrics.eventCount == 2)
        #expect(snapshot.metrics.ignoredObservationCount == 1)
        #expect(await connection.pullCount == 1)
        await context.stop()
        #expect((await context.snapshot()).health == .stopped)
    }

    @Test("The selected app dying behind an unchanged surface is applied; other processes are not (T15)")
    func selectedRunStateChange() async throws {
        let clock = FakeRuntimeClock(now: 10)
        func home(_ sequence: UInt64, running: Set<String>) throws -> ApplicationContextObservation {
            try ApplicationContextObservation(
                surface: .home,
                runState: ApplicationRunState(running: running, complete: true),
                generation: 1,
                sequence: sequence,
                observedAtMonotonicNanoseconds: 10 + sequence
            )
        }
        let connection = try TestApplicationContextConnection(
            initial: home(1, running: ["app.selected", "system.a"])
        )
        let context = SessionApplicationContext(
            connection: connection,
            clock: clock,
            heartbeatIntervalNanoseconds: 1_000_000_000,
            degradedIntervalNanoseconds: 100
        )
        try await context.start()
        _ = try await context.select(.identifier("app.selected"))
        #expect(await context.snapshot().applicationPresence?.presence == .background)

        // A system process coming and going changes nothing for the selection.
        await connection.emit(try home(2, running: ["app.selected", "system.b"]))
        await waitForIgnoredObservation(context, count: 1)

        await connection.emit(try home(3, running: ["system.b"]))
        for _ in 0 ..< 256 {
            if await context.snapshot().applicationPresence?.presence == .notRunning { break }
            await Task.yield()
        }
        #expect(await context.snapshot().applicationPresence?.presence == .notRunning)
        await context.stop()
    }

    @Test("Heartbeat reconciles and reordered observations are ignored")
    func heartbeatAndOrdering() async throws {
        let clock = FakeRuntimeClock(now: 0)
        let connection = try TestApplicationContextConnection(
            initial: observation(app: "app.first", generation: 2, sequence: 5, at: 0)
        )
        await connection.enqueuePull(
            try observation(app: "app.heartbeat", generation: 2, sequence: 6, at: 100)
        )
        let context = SessionApplicationContext(
            connection: connection,
            clock: clock,
            heartbeatIntervalNanoseconds: 100,
            degradedIntervalNanoseconds: 20
        )

        try await context.start()
        await connection.emit(
            try observation(app: "app.stale", generation: 1, sequence: 99, at: 1)
        )
        await waitForIgnoredObservation(context, count: 1)
        #expect(try await context.currentApplication().identifier == "app.first")
        #expect((await context.snapshot()).metrics.ignoredObservationCount == 1)

        await clock.waitForPendingSleeps(1)
        clock.advance(by: 100)
        await waitForObservation(
            context,
            applicationID: "app.heartbeat",
            sequence: 6
        )
        #expect(try await context.currentApplication().identifier == "app.heartbeat")
        #expect((await context.snapshot()).metrics.pullCount == 2)
        await context.stop()
    }

    @Test("Element input grounds on the package drawing a system surface, never selecting it")
    func inputApplicationUsesSystemSurfaceOwner() async throws {
        let clock = FakeRuntimeClock(now: 0)
        let dialog = try ApplicationContextObservation(
            surface: .systemUI(owner: "com.google.android.permissioncontroller"),
            generation: 1,
            sequence: 3,
            observedAtMonotonicNanoseconds: 0
        )
        let connection = try TestApplicationContextConnection(initial: dialog)
        let context = SessionApplicationContext(connection: connection, clock: clock)
        try await context.start()

        let target = try await context.inputApplication()
        #expect(target.identifier == "com.google.android.permissioncontroller")
        #expect(target.sequence == 3)
        #expect(target.isSystemSurface)
        try await context.requireUnchanged(
            expectedApplicationID: "com.google.android.permissioncontroller",
            sinceSequence: 3
        )
        await #expect(throws: TrailError.self) { try await context.currentApplication() }
        await context.stop()
    }

    @Test("When a tapped system dialog leaves, completion reads the same agent's app")
    func systemDialogReturnsToSelection() async throws {
        let (context, connection, completion) = try await dialogCompletion()
        await connection.enqueuePull(try observation(app: "app.fixture", generation: 1, sequence: 2, at: 1))
        let app = try ElementWaitFixture.snapshot([.button(label: "Done")])
        let read: @Sendable (PerceptionRequest) async throws -> PerceptionSnapshot = { request in
            if request.applicationID == "com.example.system" {
                throw TrailError(code: .applicationNotForeground, message: "Dialog closed.", retryable: true)
            }
            #expect(request.applicationID == app.applicationID)
            return app
        }

        let first = try await completion.capture(read)
        #expect(first == app)
        let second = try await completion.capture { request in
            #expect(request.applicationID == app.applicationID)
            return app
        }
        #expect(second == app)
        #expect(await context.snapshot().selectedApplicationID == "com.example.other")
        await context.stop()
    }

    @Test("A different foreground or generation cannot complete the dialog tap", arguments: [
        ("com.example.other", UInt64(1)),
        ("app.fixture", UInt64(2)),
    ])
    func unexpectedDialogDestination(app: String, generation: UInt64) async throws {
        let (context, connection, completion) = try await dialogCompletion()
        await connection.enqueuePull(try observation(app: app, generation: generation, sequence: 2, at: 1))
        let gone = TrailError(code: .applicationNotForeground, message: "Dialog closed.", retryable: true)
        let failure = await #expect(throws: TrailError.self) {
            try await completion.capture { request in
                #expect(request.applicationID == "com.example.system")
                throw gone
            }
        }
        #expect(failure?.code == .applicationContextChanged)
        #expect(failure?.retryable == false)
        await context.stop()
    }

    @Test("A second system surface cannot stand in for the returning app")
    func anotherDialogCoversSelection() async throws {
        let (context, connection, completion) = try await dialogCompletion()
        await connection.enqueuePull(try observation(app: "app.fixture", generation: 1, sequence: 2, at: 1))
        let covered = try ElementWaitFixture.snapshot([.button(label: "Done")], systemOwner: "com.example.next")
        let failure = await #expect(throws: TrailError.self) {
            try await completion.capture { request in
                if request.applicationID == "com.example.system" {
                    throw TrailError(code: .applicationNotForeground, message: "Dialog closed.", retryable: true)
                }
                return covered
            }
        }
        #expect(failure?.code == .applicationContextChanged)
        await context.stop()
    }

    @Test("A crash while reading the system surface is never a dismissal")
    func dialogCrash() async throws {
        let (context, connection, completion) = try await dialogCompletion()
        await connection.enqueuePull(try observation(app: "app.fixture", generation: 1, sequence: 2, at: 1))
        let crash = TrailError(code: .applicationCrashed, message: "App crashed.")
        await #expect(throws: crash) {
            try await completion.capture { request in
                #expect(request.applicationID == "com.example.system")
                throw crash
            }
        }
        await context.stop()
    }

    private func dialogCompletion() async throws -> (
        SessionApplicationContext, TestApplicationContextConnection, SystemSurfaceCompletion
    ) {
        let owner = "com.example.system"
        let dialog = try ApplicationContextObservation(
            surface: .systemUI(owner: owner), generation: 1, sequence: 1, observedAtMonotonicNanoseconds: 0
        )
        let connection = try TestApplicationContextConnection(initial: dialog)
        let context = SessionApplicationContext(connection: connection, clock: FakeRuntimeClock(now: 0))
        try await context.start()
        let agent = ApplicationSelectionKey.agent(.cli, "client")
        _ = try await context.select(.identifier("com.example.other"))
        _ = try await context.select(.identifier("app.fixture"), for: agent)
        let snapshot = await context.snapshot(for: agent)
        let focus = try snapshot.focus(requested: owner, reading: false, context: context)
        let action = InputAction.element(.tap(application: .identifier(owner), query: try ElementQuery(value: "Deny")))
        let completion = try #require(SystemSurfaceCompletion(focus: focus, action: action, selection: agent))
        return (context, connection, completion)
    }

    @Test("Awaiting an app in front pulls until it is observed")
    func awaitForegroundPullsUntilObserved() async throws {
        let clock = FakeRuntimeClock(now: 0)
        let connection = try TestApplicationContextConnection(
            initial: observation(app: "app.home", generation: 2, sequence: 5, at: 0)
        )
        await connection.enqueuePull(
            try observation(app: "app.home", generation: 2, sequence: 5, at: 100)
        )
        await connection.enqueuePull(
            try observation(app: "app.launched", generation: 2, sequence: 6, at: 200)
        )
        let context = SessionApplicationContext(
            connection: connection,
            clock: clock,
            heartbeatIntervalNanoseconds: 1_000_000,
            degradedIntervalNanoseconds: 1_000_000
        )
        try await context.start()
        await clock.waitForPendingSleeps(1)

        let wait = Task {
            try await context.awaitForeground("app.launched", timeoutNanoseconds: 1_000, pollNanoseconds: 100)
        }
        for _ in 0..<2 {
            await clock.waitForPendingSleeps(2)
            clock.advance(by: 100)
        }
        #expect(try await wait.value)
        #expect(try await context.currentApplication().identifier == "app.launched")
        await context.stop()
    }

    @Test("Awaiting an app that stays hidden returns false at the deadline")
    func awaitForegroundTimesOut() async throws {
        let clock = FakeRuntimeClock(now: 0)
        let connection = try TestApplicationContextConnection(
            initial: observation(app: "app.home", generation: 2, sequence: 5, at: 0)
        )
        let context = SessionApplicationContext(
            connection: connection,
            clock: clock,
            heartbeatIntervalNanoseconds: 1_000_000,
            degradedIntervalNanoseconds: 1_000_000
        )
        try await context.start()
        await clock.waitForPendingSleeps(1)

        let wait = Task {
            try await context.awaitForeground("app.launched", timeoutNanoseconds: 250, pollNanoseconds: 100)
        }
        for _ in 0..<3 {
            await clock.waitForPendingSleeps(2)
            clock.advance(by: 100)
        }
        #expect(try await wait.value == false)
        await context.stop()
    }

    @Test("A first read that fails starts degraded and recovers on the degraded interval")
    func failedBootstrapStartsDegraded() async throws {
        let clock = FakeRuntimeClock(now: 0)
        let connection = try TestApplicationContextConnection(
            initial: observation(app: "app.first", generation: 1, sequence: 1, at: 0)
        )
        await connection.failNextPulls(1)
        let context = SessionApplicationContext(
            connection: connection,
            clock: clock,
            heartbeatIntervalNanoseconds: 1_000,
            degradedIntervalNanoseconds: 20
        )

        try await context.start()
        let degraded = await context.snapshot()
        #expect(degraded.surface == .unknown)
        #expect(degraded.health == .pullOnly)
        #expect(degraded.lastFailureCode == .timeout)

        await clock.waitForPendingSleeps(1)
        clock.advance(by: 20)
        await waitForObservation(context, applicationID: "app.first", sequence: 1)
        #expect(try await context.currentApplication().identifier == "app.first")
        await context.stop()
    }

    @Test("A degraded context re-reads on a doubling delay up to its ceiling, and a success starts it over")
    func degradedReadsBackOff() async throws {
        let clock = FakeRuntimeClock(now: 0)
        let connection = try TestApplicationContextConnection(
            initial: observation(app: "app.first", generation: 1, sequence: 1, at: 0)
        )
        // The bootstrap read and four more fail; the sixth succeeds.
        await connection.failNextPulls(5)
        let context = SessionApplicationContext(
            connection: connection,
            clock: clock,
            heartbeatIntervalNanoseconds: 1_000,
            degradedIntervalNanoseconds: 20,
            degradedCeilingNanoseconds: 100
        )
        try await context.start()

        // Reads at 20, 60 (+40), 140 (+80), 240 (+100, capped), then the one that succeeds at 340.
        var now: UInt64 = 0
        for delay: UInt64 in [20, 40, 80, 100, 100] {
            await clock.advance(toSleepUntil: now + delay)
            now += delay
        }
        await waitForObservation(context, applicationID: "app.first", sequence: 1)
        #expect((await context.snapshot()).health == .healthy)
        #expect((await context.snapshot()).metrics.pullCount == 6)

        // Healthy again: the heartbeat interval. A failure after it starts at the first delay.
        await connection.failNextPulls(1)
        await clock.advance(toSleepUntil: now + 1_000)
        now += 1_000
        await clock.waitForSleep(untilMonotonicNanoseconds: now + 20)
        #expect((await context.snapshot()).health == .pullOnly)
        await context.stop()
    }

    @Test("Stop is awaitable, idempotent, and leaves no observer or heartbeat work")
    func stopDrainsAllTasks() async throws {
        let clock = FakeRuntimeClock(now: 0)
        let connection = try TestApplicationContextConnection(
            initial: observation(app: "app.first", generation: 1, sequence: 1, at: 0)
        )
        let context = SessionApplicationContext(
            connection: connection,
            clock: clock,
            heartbeatIntervalNanoseconds: 100,
            degradedIntervalNanoseconds: 20
        )

        try await context.start()
        await waitForObserver(connection)
        await clock.waitForPendingSleeps(1)

        await withDiscardingTaskGroup { group in
            for _ in 0 ..< 8 {
                group.addTask { await context.stop() }
            }
        }

        #expect((await context.snapshot()).health == .stopped)
        #expect(await connection.streamTerminationCount == 1)
        #expect(clock.pendingSleeps == 0)

        await context.stop()
        #expect(await connection.streamTerminationCount == 1)
        #expect(clock.pendingSleeps == 0)
    }

    @Test("Snapshot observation bootstraps immediately and publishes push updates")
    func snapshotObservationBootstrapAndUpdates() async throws {
        let clock = FakeRuntimeClock(now: 0)
        let connection = try TestApplicationContextConnection(
            initial: observation(app: "app.first", generation: 1, sequence: 1, at: 0)
        )
        let context = SessionApplicationContext(connection: connection, clock: clock)
        try await context.start()

        let stream = await context.observeSnapshots()
        var iterator = stream.makeAsyncIterator()
        let bootstrap = try #require(await iterator.next())
        #expect(bootstrap.surface == .application("app.first"))
        #expect(bootstrap.sequence == 1)
        #expect(bootstrap.health == .healthy)

        await connection.emit(
            try observation(app: "app.second", generation: 1, sequence: 2, at: 10)
        )
        let update = try #require(await iterator.next())
        #expect(update.surface == .application("app.second"))
        #expect(update.sequence == 2)
        #expect(update.metrics.eventCount == 1)

        await context.stop()
    }

    @Test("Slow snapshot observers retain only the latest unread update")
    func snapshotObservationIsLatestOnly() async throws {
        let clock = FakeRuntimeClock(now: 0)
        let connection = try TestApplicationContextConnection(
            initial: observation(app: "app.first", generation: 1, sequence: 1, at: 0)
        )
        let context = SessionApplicationContext(connection: connection, clock: clock)
        try await context.start()

        let stream = await context.observeSnapshots()
        var iterator = stream.makeAsyncIterator()
        _ = try #require(await iterator.next())

        await connection.emit(
            try observation(app: "app.second", generation: 1, sequence: 2, at: 10)
        )
        await connection.emit(
            try observation(app: "app.third", generation: 1, sequence: 3, at: 20)
        )
        await connection.emit(
            try observation(app: "app.latest", generation: 1, sequence: 4, at: 30)
        )
        await waitForObservation(context, applicationID: "app.latest", sequence: 4)

        let latest = try #require(await iterator.next())
        #expect(latest.surface == .application("app.latest"))
        #expect(latest.sequence == 4)
        #expect(latest.metrics.eventCount == 3)

        await context.stop()
    }

    @Test("Stopping context publishes a terminal snapshot and closes observers")
    func snapshotObservationClosesOnStop() async throws {
        let clock = FakeRuntimeClock(now: 0)
        let connection = try TestApplicationContextConnection(
            initial: observation(app: "app.first", generation: 1, sequence: 1, at: 0)
        )
        let context = SessionApplicationContext(connection: connection, clock: clock)
        try await context.start()

        let stream = await context.observeSnapshots()
        var iterator = stream.makeAsyncIterator()
        _ = try #require(await iterator.next())

        await context.stop()

        let terminal = try #require(await iterator.next())
        #expect(terminal.health == .stopped)
        #expect(await iterator.next() == nil)
        #expect(await context.snapshotSubscriberCount == 0)
    }

    @Test("Cancelling snapshot consumption removes its subscriber synchronously")
    func snapshotObservationCancellationRemovesSubscriber() async throws {
        let clock = FakeRuntimeClock(now: 0)
        let connection = try TestApplicationContextConnection(
            initial: observation(app: "app.first", generation: 1, sequence: 1, at: 0)
        )
        let context = SessionApplicationContext(connection: connection, clock: clock)
        try await context.start()

        let stream = await context.observeSnapshots()
        #expect(await context.snapshotSubscriberCount == 1)
        let consumer = Task {
            for await _ in stream {}
        }
        consumer.cancel()
        await consumer.value

        #expect(await context.snapshotSubscriberCount == 0)
        await context.stop()
    }

    @Test("A stale cached app is overturned by a fresh read: confirmForeground answers true")
    func confirmForegroundOverturnsStaleCache() async throws {
        let clock = FakeRuntimeClock(now: 10)
        let connection = try TestApplicationContextConnection(
            initial: observation(app: "app.other", generation: 1, sequence: 1, at: 10)
        )
        let context = SessionApplicationContext(
            connection: connection,
            clock: clock,
            heartbeatIntervalNanoseconds: 1_000_000_000_000,
            degradedIntervalNanoseconds: 1_000_000_000_000
        )
        try await context.start()
        #expect(try await context.currentApplication().identifier == "app.other")
        await connection.enqueuePull(
            try observation(app: "app.target", generation: 1, sequence: 2, at: 20)
        )

        let confirmation = Task { await context.confirmForeground("app.target", timeoutNanoseconds: 200_000_000) }
        await clock.advance(toSleepUntil: 10 + 100_000_000)

        #expect(await confirmation.value)
        #expect(try await context.currentApplication().identifier == "app.target")
        await context.stop()
    }

    @Test("Another app in front for the whole window: confirmForeground answers false and leaves no pending launch", .timeLimit(.minutes(1)))
    func confirmForegroundTimesOutWithoutPending() async throws {
        let clock = FakeRuntimeClock(now: 10)
        func otherInFront(_ sequence: UInt64) throws -> ApplicationContextObservation {
            try ApplicationContextObservation(
                surface: .application("app.other"),
                runState: ApplicationRunState(running: ["app.other", "app.target"], complete: true),
                generation: 1,
                sequence: sequence,
                observedAtMonotonicNanoseconds: 10 + sequence
            )
        }
        let connection = try TestApplicationContextConnection(initial: otherInFront(1))
        let context = SessionApplicationContext(
            connection: connection,
            clock: clock,
            heartbeatIntervalNanoseconds: 1_000_000_000_000,
            degradedIntervalNanoseconds: 1_000_000_000_000
        )
        try await context.start()
        _ = try await context.select(.identifier("app.target"))
        await connection.enqueuePull(try otherInFront(2))

        let confirmation = Task { await context.confirmForeground("app.target", timeoutNanoseconds: 200_000_000) }
        await clock.advance(toSleepUntil: 10 + 100_000_000)
        await clock.advance(toSleepUntil: 10 + 200_000_000)

        #expect(await confirmation.value == false)
        // A leftover pending launch would make this read wait on the (manual) clock for the grace
        // period; with none it pulls once and answers at once.
        let presence = await context.presenceForReading("app.target")
        #expect(presence?.presence.drawsReadableScreen == false)
        await context.stop()
    }

    private func observation(
        app: String,
        generation: UInt64,
        sequence: UInt64,
        at: UInt64
    ) throws -> ApplicationContextObservation {
        try ApplicationContextObservation(
            surface: .application(app),
            generation: generation,
            sequence: sequence,
            observedAtMonotonicNanoseconds: at
        )
    }

    private func waitForObservation(
        _ context: SessionApplicationContext,
        applicationID: String,
        sequence: UInt64,
        maxAttempts: Int = 256
    ) async {
        for _ in 0 ..< maxAttempts {
            let snapshot = await context.snapshot()
            if snapshot.surface == .application(applicationID),
               snapshot.sequence == sequence
            {
                return
            }
            await Task.yield()
        }

        let snapshot = await context.snapshot()
        #expect(snapshot.surface == .application(applicationID))
        #expect(snapshot.sequence == sequence)
    }

    private func waitForIgnoredObservation(
        _ context: SessionApplicationContext,
        count: UInt64,
        maxAttempts: Int = 256
    ) async {
        for _ in 0 ..< maxAttempts {
            if (await context.snapshot()).metrics.ignoredObservationCount >= count {
                return
            }
            await Task.yield()
        }

        #expect((await context.snapshot()).metrics.ignoredObservationCount >= count)
    }

    private func waitForObserver(
        _ connection: TestApplicationContextConnection,
        maxAttempts: Int = 256
    ) async {
        for _ in 0 ..< maxAttempts {
            if await connection.observerRequestCount > 0 { return }
            await Task.yield()
        }
        #expect(await connection.observerRequestCount == 1)
    }
}

private actor TestApplicationContextConnection: ApplicationContextConnection {
    private let stream: ApplicationContextObservationStream
    private let continuation: ApplicationContextObservationStream.Continuation
    private let terminationProbe: ApplicationContextTerminationProbe
    private var pulls: [ApplicationContextObservation]
    private var observerRequests = 0
    private var failingPulls = 0

    init(initial: ApplicationContextObservation) throws {
        let pair = ApplicationContextObservationStream.makeStream()
        let terminationProbe = ApplicationContextTerminationProbe()
        stream = pair.stream
        continuation = pair.continuation
        self.terminationProbe = terminationProbe
        pulls = [initial]
        continuation.onTermination = { _ in
            terminationProbe.recordTermination()
        }
    }

    var pullCount: Int { max(0, pullsRead) }
    var observerRequestCount: Int { observerRequests }
    var streamTerminationCount: Int { terminationProbe.terminationCount }
    private var pullsRead = 0

    func ping() async throws {}

    func shutdown() async -> SessionTeardownReport {
        continuation.finish()
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func observeApplicationContext() async throws -> ApplicationContextObservationStream {
        observerRequests += 1
        return stream
    }

    func reconcileApplicationContext() async throws -> ApplicationContextObservation {
        if failingPulls > 0 {
            failingPulls -= 1
            throw TrailError(code: .timeout, message: "The guest log read exceeded its deadline.")
        }
        let index = min(pullsRead, pulls.count - 1)
        let value = pulls[index]
        pullsRead += 1
        return value
    }

    func failNextPulls(_ count: Int) {
        failingPulls = count
    }

    func enqueuePull(_ value: ApplicationContextObservation) {
        pulls.append(value)
    }

    func emit(_ value: ApplicationContextObservation) {
        continuation.yield(value)
    }
}

private final class ApplicationContextTerminationProbe: Sendable {
    private let count = Mutex(0)

    var terminationCount: Int { count.withLock { $0 } }

    func recordTermination() {
        count.withLock { $0 += 1 }
    }
}
