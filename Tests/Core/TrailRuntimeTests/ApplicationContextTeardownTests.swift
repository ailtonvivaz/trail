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

    private func makeFixture(idleRetentionNanoseconds: UInt64) throws -> Fixture {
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
        let connection = TeardownApplicationContextConnection(initial: initial)
        let adapter = TeardownApplicationContextAdapter(device: device, connection: connection)
        let clock = FakeRuntimeClock()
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

private actor TeardownApplicationContextConnection: ApplicationContextConnection, ApplicationConnection {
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

    init(initial: ApplicationContextObservation) {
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
        _ = (applicationID, options)
        throw TrailError(code: .capabilityUnavailable, message: "Launch is unavailable in this fixture.")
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
