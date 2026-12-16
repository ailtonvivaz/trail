import Foundation
import Synchronization
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("Application context teardown")
struct ApplicationContextTeardownTests {
    @Test("Application selection retargets the session-owned context before returning")
    func selectionRetargetsContext() async throws {
        let fixture = try makeFixture(idleRetentionNanoseconds: 100)
        do {
            let result = try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try owner("selection")
            ) { access in
                let receipt = try await access.selectApplication("app.vivaz.target")
                let context = try await access.applicationContextSnapshot()
                return (receipt, context)
            }

            #expect(result.0.selectedApplicationID == "app.vivaz.target")
            #expect(result.1.selectedApplicationID == "app.vivaz.target")
            #expect(result.1.applicationPresence?.presence == .foreground)
            #expect(result.1.applicationPresence?.targetApplicationID == "app.vivaz.target")

            let report = await fixture.runtime.shutdown()
            #expect(report.cleanupFailures.isEmpty)
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    @Test("Invalidating a Session while its application context starts answers each waiter once")
    func invalidationDuringContextStart() async throws {
        let fixture = try makeFixture(idleRetentionNanoseconds: 100)
        await fixture.connection.holdReconcile()
        let opening = Task {
            try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: try owner("creating")
            )
        }
        await fixture.connection.waitForHeldReconcile()

        await fixture.runtime.invalidateSession(
            deviceID: fixture.device.deviceID,
            reason: TrailError(code: .deviceNotReady, message: "The device stopped outside Trail.")
        )
        await fixture.connection.releaseReconcile()

        do {
            let handle = try await opening.value
            await handle.close()
            Issue.record("An invalidated creation must not publish a Session")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotReady)
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("Runtime shutdown drains application-context tasks before connection teardown")
    func shutdownDrainsContext() async throws {
        let fixture = try makeFixture(idleRetentionNanoseconds: 100)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try owner("shutdown")
        )
        try await closingOnExit({ await handle.close() }) {
            let snapshots = try await handle.access.observeApplicationContext()
            var snapshotIterator = snapshots.makeAsyncIterator()
            let bootstrap = try #require(await snapshotIterator.next())
            #expect(bootstrap.surface == .application("app.vivaz.target"))
            await fixture.connection.waitForObserver()
            await fixture.clock.waitForPendingSleeps(1)
            await handle.close()

            let report = await fixture.runtime.shutdown()

            #expect(report.cleanupFailures.isEmpty)
            #expect(await fixture.connection.shutdownCount == 1)
            #expect(await fixture.connection.shutdownObservedDrainedContext)
            #expect(fixture.connection.streamTerminationCount == 1)
            #expect(fixture.clock.pendingSleeps == 0)
            #expect((try #require(await snapshotIterator.next())).health == .stopped)
            #expect(await snapshotIterator.next() == nil)
        }
    }

    @Test("Idle retirement drains application-context tasks before connection teardown")
    func retirementDrainsContext() async throws {
        let fixture = try makeFixture(idleRetentionNanoseconds: 1)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try owner("retirement")
        )
        try await closingOnExit({ await handle.close() }) {
            await fixture.connection.waitForObserver()
            await fixture.clock.waitForPendingSleeps(1)
            await handle.close()
            fixture.clock.advance(by: 1)

            await fixture.runtime.retireIdleSessions()
            await fixture.connection.waitForShutdown()
            await waitForNoSessions(fixture.runtime)

            #expect(await fixture.connection.shutdownCount == 1)
            #expect(await fixture.connection.shutdownObservedDrainedContext)
            #expect(fixture.connection.streamTerminationCount == 1)
            #expect(fixture.clock.pendingSleeps == 0)
            #expect(await fixture.runtime.sessionSnapshots() == [])

            let report = await fixture.runtime.shutdown()
            #expect(report.cleanupFailures.isEmpty)
        }
    }

    @Test("Selections survive recreation for their own client only")
    func clientSelection() async throws {
        let fixture = try makeFixture(idleRetentionNanoseconds: 100)
        let device = fixture.device.deviceID
        let first = try SessionOwnerRequest(clientKind: .cli, clientInstanceID: "one", operation: "select", correlationID: "a")
        let second = try SessionOwnerRequest(clientKind: .mcp, clientInstanceID: "two", operation: "context", correlationID: "b")
        do {
            try await fixture.runtime.withSession(deviceID: device, owner: first) { access in
                _ = try await access.selectApplication("app.vivaz.target")
            }
            _ = await fixture.runtime.releaseDeviceControl(for: device)
            try await fixture.runtime.withSession(deviceID: device, owner: second) { access in
                #expect(try await access.applicationContextSnapshot().selectedApplicationID == nil)
                #expect(try await access.listApplications().selectedApplicationID == nil)
                _ = try await access.selectApplication("com.example.other")
            }
            _ = await fixture.runtime.releaseDeviceControl(for: device)
            await fixture.runtime.invalidateSession(deviceID: device, reason: TrailError(code: .deviceChanged, message: "Reconnect"))
            try await fixture.runtime.withSession(deviceID: device, owner: first) { access in
                let context = try await access.applicationContextSnapshot()
                let apps = try await access.listApplications()
                #expect(context.selectedApplicationID == "app.vivaz.target")
                #expect(apps.selectedApplicationID == context.selectedApplicationID)
            }
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("Launch once, then read, tap, fill, scroll and wait without naming the app", .timeLimit(.minutes(1)))
    func shortPath() async throws {
        try await withAgent { access, connection in
            let app = "app.vivaz.target"
            _ = try await access.launchApplication(app)
            let snapshot = try await access.capturePerceptionSnapshot()
            #expect(snapshot.applicationID == app)
            let query = try ElementQuery(value: "Search")
            let tap = try InputActionRequest(
                actionID: UUID().uuidString.lowercased(), action: .element(.tap(application: .foreground, query: query)),
                scrollIntoView: true
            )
            _ = try await access.performInput(tap)
            _ = try await access.performInput(InputActionRequest(
                actionID: UUID().uuidString.lowercased(),
                action: .element(.fill(application: .foreground, query: query, text: "Ada"))
            ))
            let scroll = try await access.scroll(ScrollRequest(until: ElementWaitCondition(query: query, until: .appears)))
            #expect(scroll.outcome.swipes == 0)
            let result = try await access.waitForSynchronization(SynchronizationWaitRequest(
                policy: InputCompletionPolicy(mode: .element), element: ElementWaitCondition(query: query, until: .appears)
            ))
            #expect(result.terminal == .satisfied)
            do {
                _ = try await access.performInput(InputActionRequest(
                    actionID: UUID().uuidString.lowercased(),
                    action: .element(.tap(application: .foreground, query: query)),
                    completion: InputCompletionPolicy(mode: .change, applicationID: "com.example.other")
                ))
                Issue.record("Dispatched despite a conflicting app in the completion policy")
            } catch let error as TrailError {
                #expect(error.code == .applicationNotForeground)
            }
            #expect(await connection.dispatches == [app, app])
        }
    }

    @Test("Another app has focus. A read follows it and an implicit action or absence check refuses it")
    func changedFocus() async throws {
        try await withAgent { access, connection in
            _ = try await access.selectApplication("com.example.other")
            let snapshot = try await access.capturePerceptionSnapshot()
            #expect(snapshot.applicationID == "app.vivaz.target")
            let query = try ElementQuery(value: "Missing")
            for scroll in [false, true] {
                do {
                    _ = try await access.performInput(InputActionRequest(
                        actionID: UUID().uuidString.lowercased(), action: .element(.tap(application: .foreground, query: query)),
                        scrollIntoView: scroll
                    ))
                    Issue.record("Dispatched into another app")
                } catch let error as TrailError {
                    #expect(error.code == .applicationNotForeground)
                }
            }
            do {
                _ = try await access.waitForSynchronization(SynchronizationWaitRequest(
                    policy: InputCompletionPolicy(mode: .element), element: ElementWaitCondition(query: query, until: .disappears)
                ))
                Issue.record("Accepted absence in another app")
            } catch let error as TrailError {
                #expect(error.code == .applicationNotForeground)
            }
            #expect(await connection.dispatches == [])
            _ = try await access.performInput(InputActionRequest(
                actionID: UUID().uuidString.lowercased(),
                action: .element(.tap(application: .identifier(snapshot.applicationID), query: ElementQuery(value: "Search")))
            ))
            let context = try await access.applicationContextSnapshot()
            #expect(context.selectedApplicationID == "com.example.other")
            #expect(await connection.dispatches == [snapshot.applicationID])
        }
    }

    @Test("A change during a read cannot prove absence", .timeLimit(.minutes(1)))
    func lostFocusDuringWait() async throws {
        try await withAgent { access, connection in
            let updates = try await access.observeApplicationContext()
            await connection.reads.close()
            let wait = Task {
                try await access.waitForSynchronization(SynchronizationWaitRequest(
                    policy: InputCompletionPolicy(mode: .element),
                    element: ElementWaitCondition(query: ElementQuery(value: "Missing"), until: .disappears)
                ))
            }
            await connection.reads.waitForArrivals(1)
            await connection.emit(try ApplicationContextObservation(
                surface: .systemUI(owner: "com.example.system"),
                generation: 1, sequence: 2, observedAtMonotonicNanoseconds: 2
            ))
            for await update in updates where update.sequence == 2 { break }
            await connection.reads.open()
            let result = try await wait.value
            #expect(result.terminal != .satisfied)
            #expect(result.failureCode == .applicationContextChanged)
            let overlay = try await access.capturePerceptionSnapshot()
            #expect(overlay.applicationID == "com.example.system")
            await #expect(throws: TrailError.self) {
                _ = try await access.performInput(InputActionRequest(
                    actionID: UUID().uuidString.lowercased(),
                    action: .element(.tap(application: .foreground, query: ElementQuery(value: "Search")))
                ))
            }
            #expect(await connection.dispatches == [])
        }
    }

    @Test("Focus changes after grounding starts and before a tap", .timeLimit(.minutes(1)))
    func changedDuringScrollIntoView() async throws {
        try await withAgent { access, connection in
            let updates = try await access.observeApplicationContext()
            await connection.reads.close()
            let action = Task {
                try await access.performInput(InputActionRequest(
                    actionID: UUID().uuidString.lowercased(),
                    action: .element(.tap(application: .foreground, query: ElementQuery(value: "Search"))),
                    scrollIntoView: true
                ))
            }
            await connection.reads.waitForArrivals(1)
            await connection.emit(try ApplicationContextObservation(
                surface: .application("com.example.other"),
                generation: 1, sequence: 2, observedAtMonotonicNanoseconds: 2
            ))
            for await update in updates where update.sequence == 2 { break }
            await connection.reads.open()
            await #expect(throws: TrailError.self) { try await action.value }
            #expect(await connection.dispatches == [])
        }
    }

    @Test("Fill cannot retry after focus leaves and returns to the same field", .timeLimit(.minutes(1)))
    func changedBeforeRefill() async throws {
        let clock = FakeRuntimeClock()
        try await withAgent(clock: clock) { access, connection in
            let updates = try await access.observeApplicationContext()
            await connection.dropNextWrite()
            let action = Task {
                try await access.performInput(InputActionRequest(
                    actionID: UUID().uuidString.lowercased(),
                    action: .element(.fill(application: .foreground, query: ElementQuery(value: "Search"), text: "Ada"))
                ))
            }
            // The first write reached the field and its read-back mismatched.
            await clock.waitForSleep(untilMonotonicNanoseconds: SessionSlot.fillVerificationIntervalNanoseconds)
            await connection.emit(try ApplicationContextObservation(
                surface: .application("com.example.other"),
                generation: 1, sequence: 2, observedAtMonotonicNanoseconds: 2
            ))
            for await update in updates where update.sequence == 2 { break }
            await connection.emit(try ApplicationContextObservation(
                surface: .application("app.vivaz.target"),
                generation: 1, sequence: 3, observedAtMonotonicNanoseconds: 3
            ))
            for await update in updates where update.sequence == 3 { break }
            clock.advance(by: SessionSlot.fillVerificationStableNanoseconds)
            do {
                _ = try await action.value
                Issue.record("Repeated the write after a change in focus")
            } catch let error as TrailError {
                #expect(error.code == .applicationContextChanged)
            }
            #expect(await connection.dispatches == ["app.vivaz.target"])
        }
    }

    @Test("A visible app in a split screen may lack focus", .timeLimit(.minutes(1)))
    func splitScreen() async throws {
        try await withAgent { access, connection in
            _ = try await access.selectApplication("app.vivaz.target")
            let updates = try await access.observeApplicationContext()
            await connection.emit(try ApplicationContextObservation(
                surface: .application("com.example.other"),
                visibleApplicationIDs: ["com.example.other", "app.vivaz.target"],
                generation: 1, sequence: 2, observedAtMonotonicNanoseconds: 2
            ))
            for await update in updates where update.sequence == 2 { break }
            let snapshot = try await access.capturePerceptionSnapshot()
            #expect(snapshot.applicationID == "com.example.other")
            await #expect(throws: TrailError.self) {
                _ = try await access.scroll(ScrollRequest(until: ElementWaitCondition(
                    query: ElementQuery(value: "Search"), until: .appears
                )))
            }
            #expect(await connection.dispatches == [])
        }
    }

    @Test("A launch returns once a read answers for the app, not while the Home screen still does", .timeLimit(.minutes(1)))
    func launchWaitsForReadableScreen() async throws {
        let clock = FakeRuntimeClock()
        try await withAgent(clock: clock, perceptionScope: .foregroundSurface) { access, connection in
            await connection.failNextReads(with: [Self.homeScreenRead, Self.homeScreenRead])
            let launch = Task { try await access.launchApplication("app.vivaz.target") }
            await clock.advance(toSleepUntil: LaunchReadiness.readPollNanoseconds)
            await clock.advance(toSleepUntil: 2 * LaunchReadiness.readPollNanoseconds)
            let selected = try await launch.value.selectedApplicationID
            #expect(selected == "app.vivaz.target")
            #expect(await connection.reads.arrivals == 3)
        }
    }

    @Test("A launched app that ends before it can be read stops the wait, and the next read says it", .timeLimit(.minutes(1)))
    func launchedApplicationEnds() async throws {
        let clock = FakeRuntimeClock()
        try await withAgent(clock: clock, perceptionScope: .foregroundSurface) { access, connection in
            let updates = try await access.observeApplicationContext()
            await connection.failNextReads(with: [Self.homeScreenRead])
            await connection.reads.close()
            let launch = Task { try await access.launchApplication("app.vivaz.target") }
            await connection.reads.waitForArrivals(1)
            await connection.emit(try ApplicationContextObservation(
                surface: .home,
                runState: ApplicationRunState(running: [], ended: ["app.vivaz.target"], complete: true),
                generation: 1, sequence: 2, observedAtMonotonicNanoseconds: 2
            ))
            for await update in updates where update.sequence == 2 { break }
            await connection.reads.open()
            // The context is asked again for 1.5 s, in case it trails the relaunch.
            for tick in 1 ... 15 { await clock.advance(toSleepUntil: UInt64(tick) * 100_000_000) }
            _ = try await launch.value
            #expect(await connection.reads.arrivals == 1)
            do {
                _ = try await access.capturePerceptionSnapshot(PerceptionRequest(applicationID: "app.vivaz.target"))
                Issue.record("Read an app that ended")
            } catch let error as TrailError {
                #expect(error.code == .applicationNotRunning)
            }
        }
    }

    @Test("A read failure waiting does not cure leaves the launch done", .timeLimit(.minutes(1)))
    func launchIgnoresPermanentReadFailure() async throws {
        try await withAgent(perceptionScope: .foregroundSurface) { access, connection in
            await connection.failNextReads(with: [TrailError(code: .capabilityUnavailable, message: "No reader.")])
            let selected = try await access.launchApplication("app.vivaz.target").selectedApplicationID
            #expect(selected == "app.vivaz.target")
            #expect(await connection.reads.arrivals == 1)
        }
    }

    @Test("A platform that reads the app's own tree pays no read in a launch")
    func launchWithoutReadOnApplicationScope() async throws {
        try await withAgent { access, connection in
            _ = try await access.launchApplication("app.vivaz.target")
            #expect(await connection.reads.arrivals == 0)
        }
    }

    @Test("An element reference cannot cross a native generation")
    func staleReference() async throws {
        try await withAgent { access, connection in
            let snapshot = try await access.capturePerceptionSnapshot()
            let reference = ObservationReference(
                snapshotID: snapshot.snapshotID, deviceID: access.deviceID, applicationID: snapshot.applicationID,
                sessionID: access.sessionID, generation: access.generation + 1, mutationSequence: 0, semanticFingerprint: "old"
            )
            let query = try ElementQuery(stableID: "old", elementReference: "e1", referenceScreen: reference)
            do {
                _ = try await access.performInput(InputActionRequest(
                    actionID: UUID().uuidString.lowercased(), action: .element(.tap(application: .foreground, query: query))
                ))
                Issue.record("Accepted an old generation")
            } catch let error as TrailError {
                #expect(error.code == .targetNotFound)
            }
            let condition = try ElementWaitCondition(query: query, until: .disappears)
            await #expect(throws: TrailError.self) {
                _ = try await access.waitForSynchronization(SynchronizationWaitRequest(
                    policy: InputCompletionPolicy(mode: .element), element: condition
                ))
            }
            await #expect(throws: TrailError.self) {
                _ = try await access.scroll(ScrollRequest(within: query))
            }
            #expect(await connection.dispatches == [])
        }
    }

    /// What a read of the frontmost tree answers while SpringBoard still owns it.
    private static let homeScreenRead = TrailError(
        code: .applicationNotForeground,
        message: "The Home screen is in front of the requested application.",
        retryable: true
    )

    private func withAgent(
        clock: FakeRuntimeClock = FakeRuntimeClock(),
        perceptionScope: PerceptionScope = .application,
        _ operation: @Sendable (DeviceSessionAccess, TeardownApplicationContextConnection) async throws -> Void
    ) async throws {
        let fixture = try makeFixture(
            idleRetentionNanoseconds: 100, clock: clock, perceptionScope: perceptionScope
        )
        do {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: SessionOwnerRequest(clientKind: .cli, clientInstanceID: "task", operation: "input", correlationID: "c")
            ) { access in
                try await operation(access, fixture.connection)
            }
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
        _ = await fixture.runtime.shutdown()
    }

    private func waitForNoSessions(
        _ runtime: RuntimeCoordinator,
        maxAttempts: Int = 256
    ) async {
        for _ in 0 ..< maxAttempts {
            if await runtime.sessionSnapshots().isEmpty { return }
            await Task.yield()
        }
        #expect(await runtime.sessionSnapshots().isEmpty)
    }

    private struct Fixture: Sendable {
        let device: DeviceDescriptor
        let connection: TeardownApplicationContextConnection
        let clock: FakeRuntimeClock
        let runtime: RuntimeCoordinator
    }

    private func makeFixture(
        idleRetentionNanoseconds: UInt64,
        clock: FakeRuntimeClock = FakeRuntimeClock(),
        perceptionScope: PerceptionScope = .application
    ) throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "context-teardown"),
            platform: .iOS,
            environment: .simulator,
            name: "Context Teardown Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-context-teardown",
            observedMonotonicNanoseconds: 1
        )
        let initial = try ApplicationContextObservation(
            surface: .application("app.vivaz.target"),
            generation: 1,
            sequence: 1,
            observedAtMonotonicNanoseconds: 1
        )
        let connection = TeardownApplicationContextConnection(initial: initial, perceptionScope: perceptionScope)
        let adapter = TeardownApplicationContextAdapter(device: device, connection: connection)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-context-teardown",
            adapters: [adapter],
            policy: RuntimePolicy(
                idleRetentionNanoseconds: idleRetentionNanoseconds,
                applicationContextHeartbeatNanoseconds: 100,
                applicationContextDegradedPollNanoseconds: 20
            ),
            clock: clock
        )
        return Fixture(device: device, connection: connection, clock: clock, runtime: runtime)
    }

    private func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "context-teardown-\(suffix)",
            operation: "application-context.teardown",
            correlationID: "correlation-\(suffix)"
        )
    }
}

private final class TeardownTerminationProbe: Sendable {
    private let count = Mutex(0)

    var value: Int { count.withLock { $0 } }

    func record() {
        count.withLock { $0 += 1 }
    }
}

private actor TeardownApplicationContextConnection: ApplicationContextConnection, ApplicationConnection, PerceptionOutputConnection, InputConnection {
    private let initial: ApplicationContextObservation
    private let stream: ApplicationContextObservationStream
    private let continuation: ApplicationContextObservationStream.Continuation
    private let terminationProbe: TeardownTerminationProbe
    private var observerRequests = 0
    private var observerWaiters: [CheckedContinuation<Void, Never>] = []
    private var shutdowns = 0
    private var shutdownSawDrainedContext = false
    private var shutdownWaiters: [CheckedContinuation<Void, Never>] = []
    private var holdsReconcile = false
    private var reconcileArrivals: [CheckedContinuation<Void, Never>] = []
    private var heldReconciles: [CheckedContinuation<Void, Never>] = []
    private var reconcileArrived = false

    nonisolated let perceptionScope: PerceptionScope
    private var readFailures: [TrailError] = []

    init(initial: ApplicationContextObservation, perceptionScope: PerceptionScope) {
        self.perceptionScope = perceptionScope
        let pair = ApplicationContextObservationStream.makeStream()
        let terminationProbe = TeardownTerminationProbe()
        self.initial = initial
        stream = pair.stream
        continuation = pair.continuation
        self.terminationProbe = terminationProbe
        continuation.onTermination = { _ in terminationProbe.record() }
    }

    nonisolated var streamTerminationCount: Int { terminationProbe.value }
    var shutdownCount: Int { shutdowns }
    var shutdownObservedDrainedContext: Bool { shutdownSawDrainedContext }

    func ping() async throws {}

    func shutdown() async -> SessionTeardownReport {
        shutdowns += 1
        shutdownSawDrainedContext = terminationProbe.value == 1
        continuation.finish()
        let waiters = shutdownWaiters
        shutdownWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func observeApplicationContext() async throws -> ApplicationContextObservationStream {
        observerRequests += 1
        let waiters = observerWaiters
        observerWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        return stream
    }

    func reconcileApplicationContext() async throws -> ApplicationContextObservation {
        if holdsReconcile {
            reconcileArrived = true
            let arrivals = reconcileArrivals
            reconcileArrivals.removeAll()
            for arrival in arrivals { arrival.resume() }
            await withCheckedContinuation { heldReconciles.append($0) }
        }
        return initial
    }

    /// Holds the next bootstrap reconcile, the suspension inside Session creation.
    func holdReconcile() {
        holdsReconcile = true
    }

    func waitForHeldReconcile() async {
        guard !reconcileArrived else { return }
        await withCheckedContinuation { reconcileArrivals.append($0) }
    }

    func releaseReconcile() {
        holdsReconcile = false
        let held = heldReconciles
        heldReconciles.removeAll()
        for continuation in held { continuation.resume() }
    }

    func listInstalledApplications() async throws -> [InstalledApplication] {
        [
            try InstalledApplication(applicationID: "com.example.other", name: "Other", isSystem: false),
            try InstalledApplication(
                applicationID: "app.vivaz.target",
                name: "Target",
                isSystem: false
            ),
        ]
    }

    func applicationIcon(_ applicationID: String) async throws -> ApplicationIcon {
        try ApplicationIcon(applicationID: applicationID, unavailable: .providerUnavailable)
    }

    func installApplication(at bundleURL: URL) async throws -> String? {
        _ = bundleURL
        throw TrailError(code: .capabilityUnavailable, message: "Install is unavailable in this fixture.")
    }

    func uninstallApplication(_ applicationID: String) async throws {
        _ = applicationID
        throw TrailError(code: .capabilityUnavailable, message: "Uninstall is unavailable in this fixture.")
    }

    func launchApplication(
        _ applicationID: String,
        options: ApplicationLaunchOptions
    ) async throws {
        guard initial.surface == .application(applicationID) else {
            throw TrailError(code: .applicationNotInstalled, message: "Unknown app.")
        }
    }

    private(set) var dispatches: [String] = []
    nonisolated let elementGrounding = ElementGrounding.runtime
    private var value: String?
    private var dropsWrite = false

    func dropNextWrite() { dropsWrite = true }

    func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult {
        guard case let .element(action) = request.action else {
            throw TrailError(code: .inputUnsupported, message: "Unexpected physical action.")
        }
        dispatches.append(action.applicationID)
        if case let .fill(_, _, text) = action {
            if !dropsWrite { value = text }
            dropsWrite = false
        }
        return PlatformActionResult(
            resolution: InputResolution(method: .nativeElement, target: action.target),
            resolutionNanoseconds: 0, dispatchNanoseconds: 0
        )
    }

    nonisolated let reads = FakeStageBarrier()

    func failNextReads(with failures: [TrailError]) { readFailures = failures }

    func emit(_ observation: ApplicationContextObservation) {
        continuation.yield(observation)
    }

    func capturePerception(_ request: PerceptionRequest) async throws -> PlatformPerceptionObservation {
        await reads.arriveAndWait()
        if !readFailures.isEmpty { throw readFailures.removeFirst() }
        let frame = try ScreenRect(x: 0, y: 0, width: 320, height: 600)
        return try PlatformPerceptionObservation(
            applicationID: request.applicationID,
            geometry: ScreenGeometry(viewportInScreenPoints: frame, scale: 2),
            nodes: [
                PlatformPerceptionNode(index: 0, parentIndex: nil, role: .application, platformRole: "App",
                                       frameInScreenPoints: frame, enabled: true),
                PlatformPerceptionNode(index: 1, parentIndex: 0, role: .textField, platformRole: "TextField",
                                       accessibilityIdentifier: "search", label: "Search", value: value,
                                       frameInScreenPoints: ScreenRect(x: 20, y: 80, width: 140, height: 50), enabled: true, focused: true),
            ]
        )
    }

    func activateApplication(_ applicationID: String) async throws {
        _ = applicationID
        throw TrailError(code: .capabilityUnavailable, message: "Activate is unavailable in this fixture.")
    }

    func terminateApplication(_ applicationID: String) async throws {
        _ = applicationID
        throw TrailError(code: .capabilityUnavailable, message: "Terminate is unavailable in this fixture.")
    }

    func resetApplication(_ applicationID: String) async throws {
        _ = applicationID
        throw TrailError(code: .capabilityUnavailable, message: "Reset is unavailable in this fixture.")
    }

    func openApplicationURL(_ url: URL) async throws {
        _ = url
        throw TrailError(code: .capabilityUnavailable, message: "Open URL is unavailable in this fixture.")
    }

    func waitForObserver() async {
        guard observerRequests == 0 else { return }
        await withCheckedContinuation { observerWaiters.append($0) }
    }

    func waitForShutdown() async {
        guard shutdowns == 0 else { return }
        await withCheckedContinuation { shutdownWaiters.append($0) }
    }
}

private struct TeardownApplicationContextAdapter: SessionAdapter {
    let adapterID = "context-teardown-adapter"
    let namespace = DeviceNamespace.iOSSimulator
    let device: DeviceDescriptor
    let connection: TeardownApplicationContextConnection

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Unexpected teardown test device.")
        }
        return device
    }

    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        _ = policy
        guard device.deviceID == self.device.deviceID, token.deviceID == device.deviceID else {
            throw TrailError(code: .deviceChanged, message: "Unexpected teardown generation.")
        }
        return connection
    }

    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        _ = deviceID
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

extension TeardownApplicationContextConnection {
    func applicationDetails(_ applicationID: String, includeDataSize: Bool) async throws -> ApplicationDetails {
        throw TrailError(code: .capabilityUnavailable, message: "Not used by this test.")
    }

    func clearApplicationData(_ applicationID: String) async throws {
        throw TrailError(code: .capabilityUnavailable, message: "Not used by this test.")
    }

    func exportApplication(_ applicationID: String, to directory: URL) async throws -> [URL] {
        throw TrailError(code: .capabilityUnavailable, message: "Not used by this test.")
    }
}
