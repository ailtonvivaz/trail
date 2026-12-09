import Synchronization
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

struct RuntimeLifecycleEventTests {
    @Test("Session, lease, and claim lifecycle emits structured monotonic context")
    func structuredLifecycle() async throws {
        let fixture = try await Fixture.make(now: 100)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("primary")
        )

        try await closingOnExit({ await handle.close() }) {
            try await handle.withClaim(.runnerMaintenance) { _ in () }
            fixture.clock.advance(by: 50)
            await handle.close()
        }
        _ = await fixture.runtime.shutdown()

        let events = fixture.sink.snapshot()
        #expect(events.allSatisfy { $0.daemonBootID == "daemon-test" })
        #expect(events.allSatisfy { $0.deviceID == fixture.device.deviceID })
        #expect(zip(events, events.dropFirst()).allSatisfy { pair in
            pair.0.timestampMonotonicNanoseconds <= pair.1.timestampMonotonicNanoseconds
        })

        let creating = try #require(events.first {
            $0.transition == .session(from: .vacant, to: .creating)
        })
        #expect(creating.correlationID == "correlation-primary")
        #expect(creating.owner?.clientKind == .test)
        #expect(creating.sessionID != nil)
        #expect(creating.generation == 1)

        let ready = try #require(events.first {
            $0.transition == .session(from: .creating, to: .ready)
        })
        #expect(ready.terminal?.reason == .setupCompleted)
        #expect(ready.durationNanoseconds == 0)

        let acquired = try #require(events.first { $0.transition == .leaseAcquired })
        #expect(acquired.correlationID == "correlation-primary")
        #expect(acquired.owner?.ownerID != nil)
        #expect(acquired.leaseID != nil)
        #expect(acquired.terminal?.reason == .leaseAcquired)

        let claimAcquired = try #require(events.first { $0.transition == .claimAcquired })
        let claimReleased = try #require(events.first { $0.transition == .claimReleased })
        #expect(claimAcquired.claim?.kind == .runnerMaintenance)
        #expect(claimReleased.claim == claimAcquired.claim)
        #expect(claimReleased.owner == claimAcquired.owner)
        #expect(claimReleased.leaseID == claimAcquired.leaseID)

        let released = try #require(events.first {
            $0.transition == .leaseReleased && $0.terminal?.reason == .leaseReleased
        })
        #expect(released.durationNanoseconds == 50)
        #expect(released.correlationID == "correlation-primary")

        #expect(events.filter {
            $0.transition == .session(from: .retiring, to: .closed)
        }.count == 1)
    }

    @Test("A clean setup failure records codes only and returns the slot to vacant")
    func setupFailureIsStructured() async throws {
        let fixture = try await Fixture.make(now: 500)
        await fixture.adapter.setFault(
            FakeStageFault(
                error: TrailError(
                    code: .runnerBuildFailed,
                    message: "secret-message-must-not-enter-event",
                    details: [.init(key: "token", value: "secret-token")],
                    causes: [.timeout]
                )
            ),
            at: .create
        )

        do {
            _ = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("failure")
            )
            Issue.record("The injected setup failure should escape")
        } catch let error as TrailError {
            #expect(error.code == .runnerBuildFailed)
        }

        let failed = try #require(fixture.sink.snapshot().first {
            $0.transition == .session(from: .creating, to: .vacant)
        })
        #expect(failed.correlationID == "correlation-failure")
        #expect(failed.terminal == RuntimeLifecycleTerminal(
            reason: .setupFailed,
            errorCode: .runnerBuildFailed,
            causeCodes: [.timeout],
            resourceAbsenceProven: true
        ))
        _ = await fixture.runtime.shutdown()
    }

    @Test("Uncertain cleanup, recovery, and a stale release remain correlated to their generation")
    func quarantineRecoveryAndStaleRelease() async throws {
        let fixture = try await Fixture.make(now: 1_000)
        let old = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("old")
        )
        var replacementGeneration: UInt64?
        try await closingOnExit({ await old.close() }) {
            await fixture.adapter.setTeardownAbsenceProven(false)
            fixture.clock.advance(by: 25)
            await fixture.runtime.invalidateSession(
                deviceID: fixture.device.deviceID,
                reason: TrailError(code: .runnerUnavailable, message: "runner failed")
            )
            await fixture.adapter.setRecoveryAbsenceProven(true)

            let replacement = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("new")
            )
            replacementGeneration = replacement.access.generation
            await old.close()
            await replacement.close()
        }
        _ = await fixture.runtime.shutdown()

        let events = fixture.sink.snapshot()
        let quarantined = try #require(events.first {
            $0.transition == .session(from: .retiring, to: .quarantined)
        })
        #expect(quarantined.terminal?.reason == .cleanupUncertain)
        #expect(quarantined.terminal?.resourceAbsenceProven == false)

        let recoveryStarted = try #require(events.first {
            $0.transition == .quarantineRecoveryStarted
        })
        let recoveryFinished = try #require(events.first {
            $0.transition == .quarantineRecoveryFinished
        })
        #expect(recoveryStarted.correlationID == "correlation-new")
        #expect(recoveryFinished.correlationID == "correlation-new")
        #expect(recoveryFinished.terminal?.reason == .recoveryProven)
        #expect(recoveryFinished.terminal?.resourceAbsenceProven == true)

        let stale = try #require(events.first { $0.transition == .leaseReleaseStale })
        #expect(stale.correlationID == "correlation-old")
        #expect(stale.generation == old.access.generation)
        #expect(stale.terminal?.errorCode == .sessionStale)
        #expect(try #require(replacementGeneration) > old.access.generation)
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "client-\(suffix)",
            operation: "test.operation",
            correlationID: "correlation-\(suffix)"
        )
    }

    private static func device() throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "instrumented"),
            platform: .iOS,
            environment: .simulator,
            name: "iPhone",
            runtime: "iOS",
            observedState: .started,
            bootIdentity: "boot-instrumented",
            observedMonotonicNanoseconds: 1
        )
    }

    private struct Fixture {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let clock: FakeRuntimeClock
        let sink: RecordingRuntimeLifecycleEventSink
        let runtime: RuntimeCoordinator

        static func make(now: UInt64) async throws -> Fixture {
            let device = try RuntimeLifecycleEventTests.device()
            let adapter = FakeSessionAdapter(devices: [device])
            let clock = FakeRuntimeClock(now: now)
            let sink = RecordingRuntimeLifecycleEventSink()
            let runtime = try RuntimeCoordinator(
                daemonBootID: "daemon-test",
                adapters: [adapter],
                clock: clock,
                idGenerator: FakeIDGenerator(),
                lifecycleSink: sink
            )
            return Fixture(
                device: device,
                adapter: adapter,
                clock: clock,
                sink: sink,
                runtime: runtime
            )
        }
    }
}

private final class RecordingRuntimeLifecycleEventSink: RuntimeLifecycleEventSink, Sendable {
    private let events = Mutex<[RuntimeLifecycleEvent]>([])

    func record(_ event: RuntimeLifecycleEvent) {
        events.withLock { $0.append(event) }
    }

    func snapshot() -> [RuntimeLifecycleEvent] {
        events.withLock { $0 }
    }
}
