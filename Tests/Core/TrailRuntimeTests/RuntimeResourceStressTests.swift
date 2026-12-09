import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("Runtime resource stress")
struct RuntimeResourceStressTests {
    @Test("one thousand create, acquire, release, and invalidate cycles leave no owned resources")
    func deterministicLifecycleCycles() async throws {
        let cycleCount = 1_000
        let device = try Self.device()
        let adapter = FakeSessionAdapter(devices: [device])
        let clock = FakeRuntimeClock()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "resource-stress",
            adapters: [adapter],
            clock: clock,
            idGenerator: FakeIDGenerator()
        )

        for index in 0..<cycleCount {
            let handle = try await runtime.openSession(
                deviceID: device.deviceID,
                owner: try Self.owner(index)
            )
            try await closingOnExit({ await handle.close() }) {
                #expect(handle.access.generation == UInt64(index + 1))
                _ = try await handle.access.ping()

                let acquiredSnapshots = await runtime.sessionSnapshots()
                #expect(acquiredSnapshots.count == 1)
                #expect(acquiredSnapshots.first?.refcount == 1)
                #expect(acquiredSnapshots.first?.owners.count == 1)

                await handle.close()
            }
            let releasedSnapshots = await runtime.sessionSnapshots()
            #expect(releasedSnapshots.count == 1)
            #expect(releasedSnapshots.first?.refcount == 0)
            #expect(releasedSnapshots.first?.owners.isEmpty == true)

            await runtime.invalidateSession(
                deviceID: device.deviceID,
                reason: TrailError(
                    code: .deviceChanged,
                    message: "The deterministic stress cycle invalidated the Session."
                )
            )
        }

        let shutdownReport = await runtime.shutdown()
        let finalSnapshots = await runtime.sessionSnapshots()
        let finalOwnerCount = finalSnapshots.reduce(0) { $0 + $1.owners.count }
        let ledger = await adapter.resourceLedger()
        let events = await adapter.recordedEvents()

        #expect(events.filter { $0.stage == .resolve }.count == cycleCount)
        #expect(events.filter { $0.stage == .create }.count == cycleCount)
        #expect(events.filter { $0.stage == .ping }.count == cycleCount * 2)
        #expect(events.filter { $0.stage == .shutdown }.count == cycleCount)
        #expect(events.filter { $0.stage == .recover }.isEmpty)
        #expect(events.filter { $0.stage == .adapterShutdown }.count == 1)
        #expect(finalSnapshots.isEmpty)
        #expect(finalOwnerCount == 0)
        #expect(shutdownReport.cleanupFailures.isEmpty)
        #expect(ledger.activeConnections == 0)
        #expect(await adapter.activeSetupResourceCount() == 0)
        #expect(ledger.pendingBarrierContinuations == 0)
        #expect(ledger.pendingBarrierObservers == 0)
        #expect(clock.pendingSleeps == 0)
        #expect(ledger.ownedTasks == 0)
        #expect(ledger.ownedTimers == 0)
        #expect(ledger.ownedChildProcesses == 0)
        #expect(ledger.ownedFileDescriptors == 0)
        #expect(ledger.isEmpty)
    }

    private static func device() throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "resource-stress"),
            platform: .iOS,
            environment: .simulator,
            name: "Resource Stress Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-resource-stress",
            observedMonotonicNanoseconds: 1
        )
    }

    private static func owner(_ index: Int) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "resource-stress-\(index)",
            operation: "stress.lifecycle",
            correlationID: "resource-stress-\(index)"
        )
    }
}
