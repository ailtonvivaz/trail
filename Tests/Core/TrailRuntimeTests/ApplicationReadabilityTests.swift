import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

/// B8: a screen read of an app that draws no screen (background, not running) is refused with
/// its presence; an obscured or unknown app reads as before.
@Suite("Application readability for a screen read")
struct ApplicationReadabilityTests {
    private let app = "com.trail.sample"

    @Test("An app the platform reports running behind Home is refused as background, after one fresh pull")
    func backgroundIsRefused() async throws {
        let connection = try ReadabilityContextConnection(pulls: [
            home(running: [app], complete: false, sequence: 1),
            home(running: [app], complete: false, sequence: 2),
        ])
        let context = try await started(connection)

        let presence = try #require(await context.presenceForReading(app))
        #expect(presence.presence == .background)
        #expect(await connection.pullCount == 2)

        let error = try #require(
            SessionSlot.unreadableApplicationError(applicationID: app, presence: presence)
        )
        #expect(error.code == .applicationNotForeground)
        #expect(error.details.contains(.init(key: "presence", value: "background")))
        #expect(error.details.contains(.init(key: "applicationId", value: app)))
        await context.stop()
    }

    @Test("A refused read names the app in front, and none when Home or unknown is showing")
    func refusalNamesTheForegroundApplication() throws {
        func error(_ surface: ApplicationSurface) throws -> TrailError {
            let presence = ApplicationPresenceSnapshot(
                targetApplicationID: app,
                targetApplicationInstanceID: nil,
                presence: .background,
                observedSurface: surface,
                origin: .observed,
                hint: nil,
                revision: ApplicationContextRevision(generation: 1, sequence: 1),
                observedAtMonotonicNanoseconds: 0,
                relaunched: false
            )
            return try #require(SessionSlot.unreadableApplicationError(applicationID: app, presence: presence))
        }
        #expect(try error(.application("com.other.app")).details
            .contains(.init(key: "foregroundApplicationId", value: "com.other.app")))
        for surface in [ApplicationSurface.home, .unknown, .systemUI(owner: "x"), .application(app)] {
            #expect(try !error(surface).details.contains { $0.key == "foregroundApplicationId" })
        }
    }

    @Test("An app absent from a complete run list is refused as not running")
    func notRunningIsRefused() async throws {
        let connection = try ReadabilityContextConnection(pulls: [
            home(running: [], complete: true, sequence: 1),
        ])
        let context = try await started(connection)

        let presence = try #require(await context.presenceForReading(app))
        #expect(presence.presence == .notRunning)
        let error = try #require(
            SessionSlot.unreadableApplicationError(applicationID: app, presence: presence)
        )
        #expect(error.code == .applicationNotRunning)
        #expect(error.details.contains(.init(key: "presence", value: "not-running")))
        await context.stop()
    }

    @Test("A push that still trails a launch is corrected by the fresh pull, and the read goes ahead")
    func stalePushIsConfirmedBeforeRefusing() async throws {
        let connection = try ReadabilityContextConnection(pulls: [
            home(running: [app], complete: false, sequence: 1),
            ApplicationContextObservation(
                surface: .application(app),
                generation: 1,
                sequence: 2,
                observedAtMonotonicNanoseconds: 0
            ),
        ])
        let context = try await started(connection)

        let presence = try #require(await context.presenceForReading(app))
        #expect(presence.presence == .foreground)
        #expect(SessionSlot.unreadableApplicationError(applicationID: app, presence: presence) == nil)
        await context.stop()
    }

    @Test("An app under a system dialog reads: the dialog is what the agent must see")
    func obscuredReads() async throws {
        let connection = try ReadabilityContextConnection(pulls: [
            ApplicationContextObservation(
                surface: .systemUI(owner: nil),
                evidence: .obscured(applicationID: app, instanceID: nil),
                generation: 1,
                sequence: 1,
                observedAtMonotonicNanoseconds: 0
            ),
        ])
        let context = try await started(connection)

        let presence = try #require(await context.presenceForReading(app))
        #expect(presence.presence == .obscured)
        #expect(SessionSlot.unreadableApplicationError(applicationID: app, presence: presence) == nil)
        #expect(await connection.pullCount == 1, "A readable presence never pulls again.")
        await context.stop()
    }

    @Test("Without evidence about the app the read goes ahead: missing evidence never refuses")
    func unknownReads() async throws {
        let connection = try ReadabilityContextConnection(pulls: [
            ApplicationContextObservation(
                surface: .application("com.other.app"),
                generation: 1,
                sequence: 1,
                observedAtMonotonicNanoseconds: 0
            ),
        ])
        let context = try await started(connection)

        let presence = try #require(await context.presenceForReading(app))
        #expect(presence.presence == .unknown)
        #expect(SessionSlot.unreadableApplicationError(applicationID: app, presence: presence) == nil)
        await context.stop()
    }

    @Test("A read right after a launch that outlasted its confirmation waits for the app instead of refusing", .timeLimit(.minutes(1)))
    func readWaitsForAppStillComingUpAfterLaunch() async throws {
        let clock = FakeRuntimeClock(now: 0)
        let connection = try ReadabilityContextConnection(pulls: [
            home(running: [app], complete: false, sequence: 1),
            home(running: [app], complete: false, sequence: 2),
            home(running: [app], complete: false, sequence: 3),
            ApplicationContextObservation(
                surface: .application(app),
                generation: 1,
                sequence: 4,
                observedAtMonotonicNanoseconds: 0
            ),
        ])
        let context = try await started(connection, clock: clock)
        _ = try await context.select(.identifier(app))

        // The launch's confirmation gives up while the app is still coming up.
        let confirmation = Task {
            try await context.awaitForeground(app, timeoutNanoseconds: 100, pollNanoseconds: 100)
        }
        await clock.advance(toSleepUntil: 100)
        #expect(try await confirmation.value == false)

        let read = Task { await context.presenceForReading(app) }
        await clock.advance(toSleepUntil: 100 + 100_000_000)
        let presence = try #require(await read.value)
        #expect(presence.presence == .foreground)
        #expect(SessionSlot.unreadableApplicationError(applicationID: app, presence: presence) == nil)
        await context.stop()
    }

    @Test("Once the launch grace is over, a read of an app still behind refuses at once", .timeLimit(.minutes(1)))
    func readRefusesAfterLaunchGrace() async throws {
        let clock = FakeRuntimeClock(now: 0)
        let connection = try ReadabilityContextConnection(pulls: [
            home(running: [app], complete: false, sequence: 1),
        ])
        let context = try await started(connection, clock: clock)
        _ = try await context.select(.identifier(app))
        let confirmation = Task {
            try await context.awaitForeground(app, timeoutNanoseconds: 100, pollNanoseconds: 100)
        }
        await clock.advance(toSleepUntil: 100)
        #expect(try await confirmation.value == false)
        clock.advance(by: SessionApplicationContext.pendingForegroundGraceNanoseconds)

        // Nothing advances the clock any more: a read that waited would never return.
        let presence = try #require(await context.presenceForReading(app))
        #expect(presence.presence == .background)
        await context.stop()
    }

    @Test("Ending the app drops its pending launch: the read refuses without waiting", .timeLimit(.minutes(1)))
    func clearedSelectionDropsPendingLaunch() async throws {
        let clock = FakeRuntimeClock(now: 0)
        let connection = try ReadabilityContextConnection(pulls: [
            home(running: [app], complete: false, sequence: 1),
        ])
        let context = try await started(connection, clock: clock)
        _ = try await context.select(.identifier(app))
        let confirmation = Task {
            try await context.awaitForeground(app, timeoutNanoseconds: 100, pollNanoseconds: 100)
        }
        await clock.advance(toSleepUntil: 100)
        #expect(try await confirmation.value == false)
        await context.clearSelection(ifMatching: app)

        // Nothing advances the clock: a read that waited would never return.
        let presence = try #require(await context.presenceForReading(app))
        #expect(presence.presence == .background)
        await context.stop()
    }

    @Test("Only background and not running refuse a read")
    func readablePresences() {
        #expect(ApplicationPresence.allReadable == [.foreground, .visible, .obscured, .unknown])
    }

    private func started(
        _ connection: ReadabilityContextConnection,
        clock: FakeRuntimeClock = FakeRuntimeClock(now: 0)
    ) async throws -> SessionApplicationContext {
        let context = SessionApplicationContext(
            connection: connection,
            clock: clock,
            heartbeatIntervalNanoseconds: 1_000_000_000,
            degradedIntervalNanoseconds: 1_000_000_000
        )
        try await context.start()
        return context
    }

    private func home(
        running: Set<String>,
        complete: Bool,
        sequence: UInt64
    ) throws -> ApplicationContextObservation {
        try ApplicationContextObservation(
            surface: .home,
            runState: ApplicationRunState(running: running, complete: complete),
            generation: 1,
            sequence: sequence,
            observedAtMonotonicNanoseconds: 0
        )
    }
}

private extension ApplicationPresence {
    static let all: [ApplicationPresence] = [.foreground, .visible, .obscured, .background, .notRunning, .unknown]
    static var allReadable: [ApplicationPresence] { all.filter(\.drawsReadableScreen) }
}

/// Answers pulls in order and repeats the last one; never pushes.
private actor ReadabilityContextConnection: ApplicationContextConnection {
    private let stream: ApplicationContextObservationStream
    private let continuation: ApplicationContextObservationStream.Continuation
    private let pulls: [ApplicationContextObservation]
    private var pullsRead = 0

    init(pulls: [ApplicationContextObservation]) throws {
        precondition(!pulls.isEmpty)
        let pair = ApplicationContextObservationStream.makeStream()
        stream = pair.stream
        continuation = pair.continuation
        self.pulls = pulls
    }

    var pullCount: Int { pullsRead }

    func ping() async throws {}

    func shutdown() async -> SessionTeardownReport {
        continuation.finish()
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func observeApplicationContext() async throws -> ApplicationContextObservationStream {
        stream
    }

    func reconcileApplicationContext() async throws -> ApplicationContextObservation {
        let value = pulls[min(pullsRead, pulls.count - 1)]
        pullsRead += 1
        return value
    }
}
