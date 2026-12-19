import Foundation
import Synchronization
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

/// Watching the screen of a Session this daemon has, for another Trail: changes nothing on it.
@Suite("Watch screen stream")
struct WatchScreenStreamTests {
    @Test("Watching waits for a Session, opens none, and holds no lease on the one it shows")
    func waitsAndHoldsNoLease() async throws {
        let fixture = try Fixture.make()
        let deviceID = fixture.device.deviceID
        let watching = Task { try await fixture.runtime.watchScreenStream(deviceID: deviceID) }

        let handle = try await fixture.runtime.openSession(deviceID: deviceID, owner: try Self.owner("holder"))
        try await closingOnExit({ await handle.close() }) {
            let stream = try await watching.value
            try await closingOnExit({ await stream.close() }) {
                #expect(stream.deviceID == deviceID)
                #expect(stream.sessionID == handle.access.sessionID)
                #expect(stream.generation == handle.access.generation)
                #expect(await fixture.adapter.createCount() == 1)
                let snapshot = try #require(await fixture.runtime.sessionSnapshots().first)
                #expect(snapshot.refcount == 1)
                #expect(snapshot.owners.map(\.clientInstanceID) == ["watch-holder"])

                // No touches on a watch-only stream.
                var touches = stream.touches.makeAsyncIterator()
                #expect(await touches.next() == nil)

                await stream.close()
                #expect(fixture.subscription.cancelCount == 1)
                let after = try #require(await fixture.runtime.sessionSnapshots().first)
                #expect(after.state == .ready)
                #expect(after.refcount == 1)
            }
        }
        await Self.shutdown(fixture)
    }

    @Test("Idle retirement ignores the watcher and ends its stream")
    func idleRetirementEndsTheWatch() async throws {
        let fixture = try Fixture.make()
        let deviceID = fixture.device.deviceID
        let handle = try await fixture.runtime.openSession(deviceID: deviceID, owner: try Self.owner("idle"))
        let stream = try await fixture.runtime.watchScreenStream(deviceID: deviceID)
        try await closingOnExit({ await stream.close() }) {
            await handle.close()
            fixture.clock.advance(by: 10)
            await fixture.runtime.retireIdleSessions()

            let next = try await stream.next()
            #expect(next == nil)
            #expect(fixture.subscription.cancelCount == 1)
            #expect(await fixture.adapter.createCount() == 1)
        }
        await Self.shutdown(fixture)
    }

    @Test("A failure of the watched stream never retires the Session")
    func failureNeverRetires() async throws {
        let fixture = try Fixture.make()
        let deviceID = fixture.device.deviceID
        let handle = try await fixture.runtime.openSession(deviceID: deviceID, owner: try Self.owner("fail"))
        try await closingOnExit({ await handle.close() }) {
            let stream = try await fixture.runtime.watchScreenStream(deviceID: deviceID)
            try await closingOnExit({ await stream.close() }) {
                let terminal = ScreenStreamTerminal.producerFailure(
                    TrailError(code: .hostTransportUnavailable, message: "Injected producer failure.")
                )
                fixture.subscription.fail(terminal)
                await #expect(throws: ScreenStreamTerminal.self) { _ = try await stream.next() }

                _ = try await handle.access.ping()
                let snapshot = try #require(await fixture.runtime.sessionSnapshots().first)
                #expect(snapshot.state == .ready)
                #expect(snapshot.generation == handle.access.generation)
                #expect(await fixture.adapter.createCount() == 1)
            }
        }
        await Self.shutdown(fixture)
    }

    @Test("Cancelling the wait ends it and creates nothing")
    func cancelledWaitCreatesNothing() async throws {
        let fixture = try Fixture.make()
        let watching = Task { try await fixture.runtime.watchScreenStream(deviceID: fixture.device.deviceID) }
        watching.cancel()
        await #expect(throws: (any Error).self) { _ = try await watching.value }
        #expect(await fixture.adapter.createCount() == 0)
        #expect(fixture.subscription.cancelCount == 0)
        await Self.shutdown(fixture)
    }

    // MARK: - Fixture

    private struct Fixture {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let clock: FakeRuntimeClock
        let subscription: WatchedTestSubscription
        let runtime: RuntimeCoordinator

        static func make() throws -> Fixture {
            let device = try DeviceDescriptor(
                deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "watch-device"),
                platform: .iOS,
                environment: .simulator,
                name: "Watch Device",
                runtime: "Fake",
                observedState: .started,
                bootIdentity: "boot-watch",
                observedMonotonicNanoseconds: 1
            )
            let geometry = try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
                pixelSize: ScreenPixelSize(width: 200, height: 400),
                scale: 2,
                devicePhysicalOrientation: .portrait
            )
            let screenshot = try PlatformScreenshot(
                png: Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82,
                           0, 0, 0, 200, 0, 0, 1, 144]),
                geometry: geometry,
                sha256: String(repeating: "a", count: 64)
            )
            let subscription = WatchedTestSubscription()
            let adapter = FakeSessionAdapter(
                devices: [device],
                outputFixture: FakeOutputFixture(
                    screen: geometry,
                    screenshot: screenshot,
                    perceptionByApplicationID: [:],
                    screenStreamSubscription: subscription
                )
            )
            let clock = FakeRuntimeClock()
            let runtime = try RuntimeCoordinator(
                daemonBootID: "daemon-watch",
                adapters: [adapter],
                policy: RuntimePolicy(idleRetentionNanoseconds: 10),
                clock: clock,
                idGenerator: FakeIDGenerator()
            )
            return Fixture(device: device, adapter: adapter, clock: clock, subscription: subscription, runtime: runtime)
        }
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "watch-\(suffix)",
            operation: "watch.test",
            correlationID: "watch-\(suffix)"
        )
    }

    private static func shutdown(_ fixture: Fixture) async {
        let report = await fixture.runtime.shutdown()
        #expect(report.cleanupFailures.isEmpty)
        #expect((await fixture.adapter.resourceLedger()).isEmpty)
    }
}

/// A platform subscription that delivers nothing until it is cancelled or failed.
private final class WatchedTestSubscription: PlatformScreenStreamSubscription, Sendable {
    private typealias Waiter = CheckedContinuation<Result<ScreenStreamEvent?, ScreenStreamTerminal>, Never>

    private struct State {
        var cancelled = false
        var cancelCount = 0
        var terminal: ScreenStreamTerminal?
        var waiters: [Waiter] = []
    }

    private let state = Mutex(State())

    var cancelCount: Int { state.withLock { $0.cancelCount } }

    func next() async throws(ScreenStreamTerminal) -> ScreenStreamEvent? {
        let result: Result<ScreenStreamEvent?, ScreenStreamTerminal> = await withCheckedContinuation { continuation in
            let immediate = state.withLock { state -> Result<ScreenStreamEvent?, ScreenStreamTerminal>? in
                if let terminal = state.terminal { return .failure(terminal) }
                guard !state.cancelled else { return .success(nil) }
                state.waiters.append(continuation)
                return nil
            }
            if let immediate { continuation.resume(returning: immediate) }
        }
        return try result.get()
    }

    func requestKeyframe() {}

    func cancel() {
        let waiters = state.withLock { state -> [Waiter] in
            guard !state.cancelled else { return [] }
            state.cancelled = true
            state.cancelCount += 1
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(returning: .success(nil)) }
    }

    func fail(_ terminal: ScreenStreamTerminal) {
        let waiters = state.withLock { state -> [Waiter] in
            guard !state.cancelled, state.terminal == nil else { return [] }
            state.terminal = terminal
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(returning: .failure(terminal)) }
    }
}
