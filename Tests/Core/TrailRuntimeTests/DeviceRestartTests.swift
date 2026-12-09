import Testing
@testable import TrailRuntime
import TrailRuntimeTestSupport

@Suite("Device restart lifecycle")
struct DeviceRestartTests {
    @Test("Restart fences admission and tears down the Session before the provider")
    func fencesSessionBeforeProvider() async throws {
        let device = try Self.startedDevice(nativeID: "fenced-restart")
        let adapter = FakeSessionAdapter(devices: [device])
        let runtime = try RuntimeCoordinator(daemonBootID: "boot-restart", adapters: [adapter])
        let handle = try await runtime.openSession(
            deviceID: device.deviceID,
            owner: Self.owner(operation: "hold")
        )

        try await closingOnExit({ await handle.close() }) {
            let restart = Task { try await runtime.restartDevice(deviceID: device.deviceID) }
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
            let result = try await restart.value
            #expect(!result.wasStopped)
            #expect(result.device.observedState == .started)
            #expect(await adapter.resourceLedger().isEmpty)

            let events = await adapter.recordedEvents()
            let teardown = try #require(events.first { $0.stage == .shutdownComplete })
            let providerStop = try #require(events.first { $0.stage == .stop })
            let providerStart = try #require(events.first { $0.stage == .start })
            #expect(teardown.sequence < providerStop.sequence)
            #expect(providerStop.sequence < providerStart.sequence)
            #expect(await runtime.sessionSnapshots().isEmpty)
        }
    }

    @Test("A Session that restarts inside itself keeps its generation and leases through the reboot")
    func restartInsideSessionKeepsGeneration() async throws {
        let device = try Self.startedDevice(nativeID: "warm-restart")
        let adapter = FakeSessionAdapter(devices: [device])
        await adapter.setRestartsInSession(true)
        let runtime = try RuntimeCoordinator(daemonBootID: "boot-warm", adapters: [adapter])
        let handle = try await runtime.openSession(
            deviceID: device.deviceID,
            owner: Self.owner(operation: "stream-hold")
        )
        try await closingOnExit({ await handle.close() }) {
            let before = try #require(await runtime.sessionSnapshots().first)
            #expect(await runtime.restartKeepsSession(deviceID: device.deviceID))

            let result = try await runtime.restartDevice(deviceID: device.deviceID)

            #expect(!result.wasStopped)
            #expect(result.device.bootIdentity == "rebooted-1-warm-restart")
            #expect(await adapter.inSessionRestarts() == [before.sessionID])
            let after = try #require(await runtime.sessionSnapshots().first)
            #expect(after.sessionID == before.sessionID)
            #expect(after.generation == before.generation)
            #expect(after.refcount == before.refcount)
            let stages = await adapter.recordedEvents().map(\.stage)
            #expect(!stages.contains(.stop) && !stages.contains(.start) && !stages.contains(.shutdownComplete))
            _ = try await handle.access.ping()
            await handle.close()
        }
    }

    @Test("Without a ready Session the restart is cold even on a platform that restarts in place")
    func restartWithoutSessionIsCold() async throws {
        let device = try Self.startedDevice(nativeID: "cold-restart")
        let adapter = FakeSessionAdapter(devices: [device])
        await adapter.setRestartsInSession(true)
        let runtime = try RuntimeCoordinator(daemonBootID: "boot-cold", adapters: [adapter])
        #expect(!(await runtime.restartKeepsSession(deviceID: device.deviceID)))

        _ = try await runtime.restartDevice(deviceID: device.deviceID)

        #expect(await adapter.inSessionRestarts().isEmpty)
        let stages = await adapter.recordedEvents().map(\.stage).filter { $0 == .stop || $0 == .start }
        #expect(stages == [.stop, .start])
    }

    @Test("The default restart stops then starts and reports the new boot")
    func defaultRestartStopsThenStarts() async throws {
        let device = try Self.startedDevice(nativeID: "default-restart")
        let adapter = FakeSessionAdapter(devices: [device])
        let runtime = try RuntimeCoordinator(daemonBootID: "boot-default", adapters: [adapter])

        let result = try await runtime.restartDevice(deviceID: device.deviceID)

        #expect(!result.wasStopped)
        #expect(result.device.bootIdentity == "started-default-restart")
        #expect(result.device.bootIdentity != device.bootIdentity)
        let stages = await adapter.recordedEvents().map(\.stage).filter {
            $0 == .stop || $0 == .start
        }
        #expect(stages == [.stop, .start])
    }

    @Test("Restarting a stopped device only starts it")
    func stoppedDeviceIsStarted() async throws {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "stopped-restart"),
            platform: .iOS,
            environment: .simulator,
            name: "stopped-restart",
            runtime: "iOS Test",
            observedState: .stopped,
            observedMonotonicNanoseconds: 1
        )
        let adapter = FakeSessionAdapter(devices: [device])
        let runtime = try RuntimeCoordinator(daemonBootID: "boot-stopped", adapters: [adapter])

        let result = try await runtime.restartDevice(deviceID: device.deviceID)

        #expect(result.wasStopped)
        #expect(result.device.observedState == .started)
    }

    @Test("Restart reports the resource that could not prove absence and never reaches the provider")
    func cleanupFailureBlocksProvider() async throws {
        let device = try Self.startedDevice(nativeID: "diagnosed-restart")
        let adapter = FakeSessionAdapter(devices: [device])
        let runtime = try RuntimeCoordinator(daemonBootID: "boot-diag", adapters: [adapter])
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
            _ = try await runtime.restartDevice(deviceID: device.deviceID)
            Issue.record("Expected restart to reject an inconclusive Session cleanup.")
        } catch let error as TrailError {
            #expect(error.code == .runnerUnavailable)
            #expect(error.causes == [.timeout])
        }
        #expect(await adapter.recordedEvents().allSatisfy { $0.stage != .stop && $0.stage != .start })
    }

    @Test("Restart waits for an in-flight stop of the same device")
    func restartSerializesBehindStop() async throws {
        let started = try Self.startedDevice(nativeID: "serialized-restart")
        let coordinator = DeviceLifecycleCoordinator()
        let stopBarrier = FakeStageBarrier(open: false)
        let journal = RestartJournal()

        let stop = Task {
            try await coordinator.stop(deviceID: started.deviceID) {
                await journal.record("stop")
                await stopBarrier.arriveAndWait()
                return DeviceStopResult(device: started, alreadyStopped: false)
            }
        }
        await stopBarrier.waitForArrivals(1)
        let restart = Task {
            try await coordinator.restart(deviceID: started.deviceID) {
                await journal.record("restart")
                return DeviceRestartResult(device: started, wasStopped: true)
            }
        }
        await Task.yield()
        #expect(await journal.values() == ["stop"])

        await stopBarrier.open()
        _ = try await stop.value
        _ = try await restart.value
        #expect(await journal.values() == ["stop", "restart"])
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
            clientInstanceID: "device-restart-tests",
            operation: operation,
            correlationID: "corr-\(operation)"
        )
    }
}

private actor RestartJournal {
    private var entries: [String] = []

    func record(_ value: String) { entries.append(value) }
    func values() -> [String] { entries }
}
