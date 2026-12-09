import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

/// Passive access by generation, no lease.
@Suite("Passive Session access")
struct PassiveSessionAccessTests {
    @Test("Subscribing creates no Session; .ready on open; snapshot for a late subscriber")
    func readyOnOpen() async throws {
        let fixture = try await Fixture.make()
        let deviceID = fixture.device.deviceID

        var early = fixture.runtime.sessionGenerations(deviceID: deviceID).makeAsyncIterator()
        #expect(await fixture.adapter.createCount() == 0)

        let handle = try await fixture.runtime.openSession(deviceID: deviceID, owner: try Self.owner("open"))
        try await closingOnExit({ await handle.close() }) {
            let event = await early.next()
            guard case let .ready(access)? = event else {
                Issue.record("Expected .ready, got \(String(describing: event))")
                return
            }
            #expect(access.generation == handle.access.generation)
            #expect(access.sessionID == handle.access.sessionID)
            #expect(access.deviceID == deviceID)

            // A subscriber that arrives later gets the live generation first.
            var late = fixture.runtime.sessionGenerations(deviceID: deviceID).makeAsyncIterator()
            guard case let .ready(snapshot)? = await late.next() else {
                Issue.record("Expected the live generation on subscribe")
                return
            }
            #expect(snapshot.sessionID == handle.access.sessionID)
            #expect(await fixture.adapter.createCount() == 1)
            await handle.close()
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("Retirement emits .ending and fences the access with session_stale")
    func endingFencesAccess() async throws {
        let fixture = try await Fixture.make()
        let deviceID = fixture.device.deviceID
        var events = fixture.runtime.sessionGenerations(deviceID: deviceID).makeAsyncIterator()

        let handle = try await fixture.runtime.openSession(deviceID: deviceID, owner: try Self.owner("end"))
        guard case let .ready(access)? = await events.next() else {
            Issue.record("Expected .ready")
            _ = await fixture.runtime.shutdown()
            return
        }
        // Reads through the generation work while it lives.
        let value = try await access.withPlatformConnection(as: (any DeviceSessionConnection).self) { _ in 7 }
        #expect(value == 7)

        await handle.close()
        fixture.clock.advance(by: 10)
        await fixture.runtime.retireIdleSessions()

        guard case let .ending(sessionID, generation)? = await events.next() else {
            Issue.record("Expected .ending")
            _ = await fixture.runtime.shutdown()
            return
        }
        #expect(sessionID == access.sessionID)
        #expect(generation == access.generation)

        let error = await Self.captureTrailError {
            try await access.withPlatformConnection(as: (any DeviceSessionConnection).self) { _ in 0 }
        }
        #expect(error.code == .sessionStale)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A passive access does not keep the Session from retiring when idle")
    func idleRetirementIgnoresPassiveAccess() async throws {
        let fixture = try await Fixture.make()
        let deviceID = fixture.device.deviceID
        var events = fixture.runtime.sessionGenerations(deviceID: deviceID).makeAsyncIterator()

        let handle = try await fixture.runtime.openSession(deviceID: deviceID, owner: try Self.owner("idle"))
        guard case let .ready(access)? = await events.next() else {
            Issue.record("Expected .ready")
            _ = await fixture.runtime.shutdown()
            return
        }
        await handle.close()
        // A passive read right before the sweep must not count as activity.
        _ = try await access.withPlatformConnection(as: (any DeviceSessionConnection).self) { _ in () }
        fixture.clock.advance(by: 10)
        await fixture.runtime.retireIdleSessions()

        guard case .ending? = await events.next() else {
            Issue.record("Expected .ending after the idle retirement")
            _ = await fixture.runtime.shutdown()
            return
        }
        // Retirement tears the connection down in the background (same wait as SessionEngineTests).
        var remaining = await fixture.adapter.activeSessionCount()
        for _ in 0 ..< 1_000 where remaining > 0 {
            await Task.yield()
            remaining = await fixture.adapter.activeSessionCount()
        }
        #expect(remaining == 0)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A failure through the passive access never retires the generation")
    func failureNeverRetires() async throws {
        let fixture = try await Fixture.make()
        let deviceID = fixture.device.deviceID
        var events = fixture.runtime.sessionGenerations(deviceID: deviceID).makeAsyncIterator()

        let handle = try await fixture.runtime.openSession(deviceID: deviceID, owner: try Self.owner("fail"))
        try await closingOnExit({ await handle.close() }) {
            guard case let .ready(access)? = await events.next() else {
                Issue.record("Expected .ready")
                return
            }
            // Codes that retire a generation when a lease holder hits them, unmarked.
            for code in [TrailErrorCode.timeout, .runnerUnavailable, .deviceNotReady] {
                let error = await Self.captureTrailError {
                    try await access.withPlatformConnection(as: (any DeviceSessionConnection).self) { _ -> Int in
                        throw TrailError(code: code, message: "Injected passive failure.")
                    }
                }
                #expect(error.code == code)
            }

            // Same generation, still ready, still usable by its owner.
            _ = try await handle.access.ping()
            let snapshot = await fixture.runtime.sessionSnapshots().first { $0.deviceID == deviceID }
            #expect(snapshot?.state == .ready)
            #expect(snapshot?.generation == handle.access.generation)
            #expect(snapshot?.passiveCompanions == 1)
            #expect(await fixture.adapter.createCount() == 1)
            await handle.close()
        }
        _ = await fixture.runtime.shutdown()
    }

    // MARK: - Support

    private struct Fixture {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let clock: FakeRuntimeClock
        let runtime: RuntimeCoordinator

        static func make() async throws -> Fixture {
            let device = try DeviceDescriptor(
                deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "passive-access"),
                platform: .iOS,
                environment: .simulator,
                name: "Device passive-access",
                runtime: "Fake",
                observedState: .started,
                bootIdentity: "boot-passive-access",
                observedMonotonicNanoseconds: 1
            )
            let adapter = FakeSessionAdapter(devices: [device])
            let clock = FakeRuntimeClock()
            let runtime = try RuntimeCoordinator(
                daemonBootID: "daemon-passive-access",
                adapters: [adapter],
                policy: RuntimePolicy(idleRetentionNanoseconds: 10),
                clock: clock,
                idGenerator: FakeIDGenerator()
            )
            return Fixture(device: device, adapter: adapter, clock: clock, runtime: runtime)
        }
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "passive-\(suffix)",
            operation: "passive.test",
            correlationID: "correlation-\(suffix)"
        )
    }

    private static func captureTrailError<Result: Sendable>(
        _ body: @Sendable () async throws -> Result
    ) async -> TrailError {
        do {
            _ = try await body()
            Issue.record("Expected a TrailError")
            return TrailError(code: .internal, message: "No error thrown.")
        } catch let error as TrailError {
            return error
        } catch {
            Issue.record("Unexpected error \(error)")
            return TrailError(code: .internal, message: "Unexpected error.")
        }
    }
}
