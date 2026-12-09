import TrailRuntime
import TrailRuntimeTestSupport

@main
struct TrailRuntimeBenchmarks {
    static func main() async throws {
        let cycleCount = 1_000
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "stress")
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Stress Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-stress",
            observedMonotonicNanoseconds: 1
        )
        let clock = FakeRuntimeClock()
        let adapter = FakeSessionAdapter(devices: [device])
        let runtime = try RuntimeCoordinator(
            daemonBootID: "benchmark",
            adapters: [adapter],
            clock: clock,
            idGenerator: FakeIDGenerator()
        )

        for index in 0..<cycleCount {
            let owner = try SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "stress-\(index)",
                operation: "stress.lifecycle",
                correlationID: "stress-\(index)"
            )
            let handle = try await runtime.openSession(deviceID: deviceID, owner: owner)
            guard handle.access.generation == UInt64(index + 1) else {
                throw TrailError(
                    code: .internal,
                    message: "The stress harness did not create a fresh Session generation."
                )
            }
            _ = try await handle.access.ping()
            await handle.close()
            await runtime.invalidateSession(
                deviceID: deviceID,
                reason: TrailError(
                    code: .deviceChanged,
                    message: "The deterministic stress cycle invalidated the Session."
                )
            )
        }

        let report = await runtime.shutdown()
        let snapshots = await runtime.sessionSnapshots()
        let ownerCount = snapshots.reduce(0) { $0 + $1.owners.count }
        let ledger = await adapter.resourceLedger()
        let activeSetupResources = await adapter.activeSetupResourceCount()
        let events = await adapter.recordedEvents()
        let createCount = events.filter { $0.stage == .create }.count
        let shutdownCount = events.filter { $0.stage == .shutdown }.count
        guard snapshots.isEmpty,
              ownerCount == 0,
              ledger.isEmpty,
              activeSetupResources == 0,
              clock.pendingSleeps == 0,
              report.cleanupFailures.isEmpty,
              createCount == cycleCount,
              shutdownCount == cycleCount
        else {
            throw TrailError(
                code: .internal,
                message: "The stress harness detected residual resources."
            )
        }
        print(
            "cycles=\(cycleCount) creates=\(createCount) releases=\(cycleCount) "
                + "invalidations=\(cycleCount) activeConnections=\(ledger.activeConnections) "
                + "pendingContinuations=\(ledger.pendingBarrierContinuations) "
                + "pendingObservers=\(ledger.pendingBarrierObservers) "
                + "ownedTasks=\(ledger.ownedTasks) ownedTimers=\(ledger.ownedTimers) "
                + "ownedChildProcesses=\(ledger.ownedChildProcesses) "
                + "ownedFileDescriptors=\(ledger.ownedFileDescriptors) snapshots=0 owners=0 "
                + "setupResources=0 pendingSleeps=0 cleanupFailures=0"
        )
    }
}
