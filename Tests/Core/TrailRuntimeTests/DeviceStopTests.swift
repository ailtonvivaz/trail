import Testing
@testable import TrailRuntime
import TrailRuntimeTestSupport

@Suite("Device stop lifecycle")
struct DeviceStopTests {
    @Test("Stop waits for an in-flight start of the same device")
    func stopSerializesBehindStart() async throws {
        let started = try Self.startedDevice(nativeID: "serialized-lifecycle")
        let stopped = try DeviceDescriptor(
            deviceID: started.deviceID,
            platform: started.platform,
            environment: started.environment,
            name: started.name,
            runtime: started.runtime,
            observedState: .stopped,
            observedMonotonicNanoseconds: 2
        )
        let coordinator = DeviceLifecycleCoordinator()
        let startBarrier = FakeStageBarrier(open: false)
        let journal = DeviceLifecycleJournal()

        let start = Task {
            try await coordinator.start(deviceID: started.deviceID) {
                await journal.record("start")
                await startBarrier.arriveAndWait()
                return DeviceStartResult(device: started, alreadyStarted: false)
            }
        }
        await startBarrier.waitForArrivals(1)
        let stop = Task {
            try await coordinator.stop(deviceID: started.deviceID) {
                await journal.record("stop")
                return DeviceStopResult(device: stopped, alreadyStopped: false)
            }
        }
        await Task.yield()
        #expect(await journal.values() == ["start"])

        await startBarrier.open()
        _ = try await start.value
        _ = try await stop.value
        #expect(await journal.values() == ["start", "stop"])
    }

    @Test("Concurrent stops coalesce into one provider transition")
    func concurrentStopsCoalesce() async throws {
        let device = try Self.startedDevice(nativeID: "coalesced-stop")
        let adapter = FakeSessionAdapter(devices: [device])
        let barrier = await adapter.barrier(for: .stop)
        await barrier.close()
        let runtime = try RuntimeCoordinator(daemonBootID: "boot-stop", adapters: [adapter])

        let first = Task { try await runtime.stopDevice(deviceID: device.deviceID) }
        await barrier.waitForArrivals(1)
        let second = Task { try await runtime.stopDevice(deviceID: device.deviceID) }
        await Task.yield()
        await barrier.open()

        let results = try await [first.value, second.value]
        #expect(results[0] == results[1])
        #expect(!results[0].alreadyStopped)
        #expect(results[0].device.observedState == .stopped)
        #expect(await adapter.recordedEvents().filter { $0.stage == .stop }.count == 1)
    }

    @Test("Stop fences admission and tears down the Session before the provider")
    func fencesAdmissionBeforeProvider() async throws {
        let device = try Self.startedDevice(nativeID: "fenced-stop")
        let adapter = FakeSessionAdapter(devices: [device])
        let runtime = try RuntimeCoordinator(daemonBootID: "boot-fence", adapters: [adapter])
        let owner = try Self.owner(operation: "hold")
        let handle = try await runtime.openSession(deviceID: device.deviceID, owner: owner)

        try await closingOnExit({ await handle.close() }) {
            let stop = Task { try await runtime.stopDevice(deviceID: device.deviceID) }
            var observedFence = false
            for _ in 0..<100 where !observedFence {
                do {
                    let late = try await runtime.openSession(
                        deviceID: device.deviceID,
                        owner: Self.owner(operation: "late")
                    )
                    await late.close()
                    await Task.yield()
                } catch let error as TrailError {
                    observedFence = error.code == .deviceNotReady
                }
            }
            #expect(observedFence)

            await handle.close()
            let result = try await stop.value
            #expect(result.device.observedState == .stopped)
            #expect(await adapter.resourceLedger().isEmpty)

            let events = await adapter.recordedEvents()
            let teardown = try #require(events.first { $0.stage == .shutdownComplete })
            let providerStop = try #require(events.first { $0.stage == .stop })
            #expect(teardown.sequence < providerStop.sequence)
            #expect(await runtime.sessionSnapshots().isEmpty)
        }
    }

    @Test("Stop reports the resource that could not prove absence")
    func reportsCleanupFailureDetails() async throws {
        let device = try Self.startedDevice(nativeID: "diagnosed-stop")
        let adapter = FakeSessionAdapter(devices: [device])
        let runtime = try RuntimeCoordinator(daemonBootID: "boot-diagnosis", adapters: [adapter])
        let handle = try await runtime.openSession(
            deviceID: device.deviceID,
            owner: Self.owner(operation: "diagnosed-hold")
        )
        await handle.close()
        await adapter.setFault(
            FakeStageFault(
                error: TrailError(code: .timeout, message: "Scoped cleanup timed out."),
                resourceAbsenceProven: false
            ),
            at: .shutdown
        )

        do {
            _ = try await runtime.stopDevice(deviceID: device.deviceID)
            Issue.record("Expected stop to reject an inconclusive Session cleanup.")
        } catch let error as TrailError {
            #expect(error.code == .runnerUnavailable)
            #expect(error.retryable)
            #expect(error.causes == [.timeout])
            #expect(error.details.first == .init(key: "deviceId", value: device.deviceID.rawValue))
            #expect(error.details.contains { detail in
                detail.key == "cleanupResource" && !detail.value.isEmpty
            })
            #expect(error.details.contains(.init(key: "cleanupCode", value: "timeout")))
        }
    }

    private static func startedDevice(nativeID: String) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID),
            platform: .iOS,
            environment: .simulator,
            name: nativeID,
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: "boot-\(nativeID)",
            sessionReadiness: .ready,
            observedMonotonicNanoseconds: 1
        )
    }

    private static func owner(operation: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "device-stop-tests",
            operation: operation,
            correlationID: "corr-\(operation)"
        )
    }
}

private actor DeviceLifecycleJournal {
    private var entries: [String] = []

    func record(_ value: String) { entries.append(value) }
    func values() -> [String] { entries }
}
