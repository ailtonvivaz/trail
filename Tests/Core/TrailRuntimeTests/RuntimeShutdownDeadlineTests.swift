import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

struct RuntimeShutdownDeadlineTests {
    @Test("Shutdown bounds owner drain and a connection that ignores cancellation")
    func ownerAndConnectionDeadlines() async throws {
        let clock = FakeRuntimeClock()
        let device = try Self.device(nativeID: "owner-timeout")
        let adapter = FakeSessionAdapter(devices: [device])
        let connectionShutdown = await adapter.barrier(for: .shutdown)
        await connectionShutdown.close()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon",
            adapters: [adapter],
            policy: RuntimePolicy(
                retirementDeadlineNanoseconds: 20,
                shutdownOwnerDrainNanoseconds: 10,
                shutdownSlotTeardownNanoseconds: 50
            ),
            clock: clock,
            idGenerator: FakeIDGenerator()
        )
        let handle = try await runtime.openSession(
            deviceID: device.deviceID,
            owner: try Self.owner("held")
        )

        try await closingOnExit({ await handle.close() }) {
            let shutdown = Task { await runtime.shutdown() }
            await clock.waitForPendingSleeps(1)
            clock.advance(by: 10)

            await connectionShutdown.waitForArrivals(1)
            await clock.waitForPendingSleeps(1)
            clock.advance(by: 20)

            let report = await shutdown.value
            #expect(
                report.cleanupFailures.map(\.message) == [
                    "Session owners did not drain before shutdown.",
                    "Session teardown exceeded its retirement deadline.",
                ]
            )
            #expect(report.cleanupFailures.allSatisfy { $0.code == .timeout })

            await handle.close()
        }
        await connectionShutdown.open()
    }

    @Test("Shutdown bounds quarantine recovery at the slot teardown deadline")
    func slotTeardownDeadline() async throws {
        let clock = FakeRuntimeClock()
        let device = try Self.device(nativeID: "slot-timeout")
        let adapter = FakeSessionAdapter(devices: [device])
        await adapter.setTeardownAbsenceProven(false)
        let connectionShutdown = await adapter.barrier(for: .shutdown)
        await connectionShutdown.close()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon",
            adapters: [adapter],
            policy: RuntimePolicy(
                retirementDeadlineNanoseconds: 100,
                shutdownOwnerDrainNanoseconds: 10,
                shutdownSlotTeardownNanoseconds: 30
            ),
            clock: clock,
            idGenerator: FakeIDGenerator()
        )
        let handle = try await runtime.openSession(
            deviceID: device.deviceID,
            owner: try Self.owner("released")
        )
        await handle.close()

        await runtime.invalidateSession(
            deviceID: device.deviceID,
            reason: TrailError(code: .runnerUnavailable, message: "injected")
        )
        await connectionShutdown.waitForArrivals(1)
        await connectionShutdown.open()
        try await Self.waitForState(.quarantined, runtime: runtime)

        let recovery = await adapter.barrier(for: .recover)
        await recovery.close()
        let shutdown = Task { await runtime.shutdown() }
        await recovery.waitForArrivals(1)
        await clock.waitForPendingSleeps(1)
        clock.advance(by: 30)

        let report = await shutdown.value
        #expect(
            report.cleanupFailures == [
                CleanupFailure(
                    resource: device.deviceID.rawValue,
                    code: .timeout,
                    message: "Session slot teardown exceeded its shutdown deadline."
                ),
            ]
        )
        await recovery.open()
    }

    @Test("Shutdown bounds an adapter that ignores cancellation")
    func adapterDeadline() async throws {
        let clock = FakeRuntimeClock()
        let adapter = FakeSessionAdapter()
        let adapterShutdown = await adapter.barrier(for: .adapterShutdown)
        await adapterShutdown.close()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon",
            adapters: [adapter],
            policy: RuntimePolicy(shutdownSlotTeardownNanoseconds: 40),
            clock: clock,
            idGenerator: FakeIDGenerator()
        )

        let shutdown = Task { await runtime.shutdown() }
        await adapterShutdown.waitForArrivals(1)
        await clock.waitForPendingSleeps(1)
        clock.advance(by: 40)

        let report = await shutdown.value
        #expect(
            report.cleanupFailures == [
                CleanupFailure(
                    resource: "adapter:ios-simulator",
                    code: .timeout,
                    message: "Adapter shutdown exceeded its deadline."
                ),
            ]
        )
        await adapterShutdown.open()
    }

    private static func waitForState(
        _ expected: SessionLifecycleState,
        runtime: RuntimeCoordinator
    ) async throws {
        for _ in 0..<100 {
            if await runtime.sessionSnapshots().first?.state == expected {
                return
            }
            await Task.yield()
        }
        Issue.record("Session did not reach \(expected.rawValue).")
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "test-\(suffix)",
            operation: "shutdown.test",
            correlationID: "correlation-\(suffix)"
        )
    }

    private static func device(nativeID: String) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID),
            platform: .iOS,
            environment: .simulator,
            name: nativeID,
            runtime: "iOS",
            observedState: .started,
            bootIdentity: "boot-\(nativeID)",
            observedMonotonicNanoseconds: 1
        )
    }
}
