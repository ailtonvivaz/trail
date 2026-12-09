import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

/// What a physical adapter inherits from the Runtime contract, without any adapter code of its own.
@Suite("Physical device runtime contract")
struct PhysicalDeviceRuntimeTests {
    @Test("A physical adapter cannot start or stop the user's device")
    func lifecycleDefaults() async throws {
        let adapter = MinimalPhysicalAdapter(device: try Self.device(state: .started))

        let started = try await adapter.startDevice(adapter.device.deviceID)
        #expect(started.alreadyStarted)

        do {
            _ = try await adapter.stopDevice(adapter.device.deviceID)
            Issue.record("A physical device must never be stopped by Trail.")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
        }
    }

    @Test("A device that is not ready cannot be started either")
    func notReadyIsNotStartable() async throws {
        let adapter = MinimalPhysicalAdapter(device: try Self.device(
            state: .unavailable,
            diagnostic: PhysicalDeviceDiagnostic.developerModeDisabled.diagnostic()
        ))

        do {
            _ = try await adapter.startDevice(adapter.device.deviceID)
            Issue.record("Trail cannot make a physical device ready.")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
        }
    }

    @Test("Simulator and physical adapters route side by side by namespace")
    func routesByNamespace() async throws {
        let physical = try Self.device(state: .started)
        let simulator = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "sim"),
            platform: .iOS,
            environment: .simulator,
            name: "iPhone 17 Pro",
            runtime: "iOS 27.2",
            observedState: .started,
            bootIdentity: "boot-sim",
            observedMonotonicNanoseconds: 1
        )
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-physical",
            adapters: [
                FakeSessionAdapter(adapterID: "fake-ios-simulator", namespace: .iOSSimulator, devices: [simulator]),
                FakeSessionAdapter(adapterID: "fake-ios-device", namespace: .iOSDevice, devices: [physical]),
            ],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        let owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "physical-runtime-tests",
            operation: "physical.route",
            correlationID: "route"
        )

        let snapshot = await runtime.discoverDevices()
        #expect(snapshot.devices.map(\.deviceID) == [simulator.deviceID, physical.deviceID])
        #expect(snapshot.devices.last?.physicalConnection?.hardwareModel == "iPhone18,1")

        let sessionDevice = try await runtime.withSession(
            deviceID: physical.deviceID,
            owner: owner
        ) { access in
            access.deviceID
        }
        #expect(sessionDevice == physical.deviceID)
    }

    @Test("A physical device that drops off its transport loses its Session; the next acquire is a new generation")
    func transportLossRetiresSessionAndReopens() async throws {
        let device = try Self.device(state: .started)
        let adapter = FakeSessionAdapter(adapterID: "fake-ios-device", namespace: .iOSDevice, devices: [device])
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-physical-power",
            adapters: [adapter],
            policy: RuntimePolicy(devicePowerWatchIntervalNanoseconds: 3_600_000_000_000),
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        let (changes, signal) = AsyncStream<Void>.makeStream()
        runtime.startPowerWatch(changes: changes)
        let owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "physical-power",
            operation: "physical.power",
            correlationID: "power"
        )
        await adapter.setLivePowerState(.started, of: device.deviceID)
        let handle = try await runtime.openSession(deviceID: device.deviceID, owner: owner)
        let firstGeneration = handle.access.generation

        try await closingOnExit({ await handle.close() }) {
            // The transport the generation rides on is gone: the presence monitor's change signal
            // makes the power watch end the Session.
            await adapter.setLivePowerState(.unavailable, of: device.deviceID)
            signal.yield()
            var fenced = false
            for _ in 0 ..< 1_000_000 where !fenced {
                do {
                    _ = try await handle.access.ping()
                    await Task.yield()
                } catch let error as TrailError {
                    fenced = error.code == .sessionStale
                }
            }
            #expect(fenced)
        }

        // The device is back; reopening is the Runtime's job, on the next lease.
        await adapter.setLivePowerState(.started, of: device.deviceID)
        let next = try await runtime.openSession(deviceID: device.deviceID, owner: owner)
        try await closingOnExit({ await next.close() }) {
            #expect(next.access.generation == firstGeneration + 1)
        }
        signal.finish()
        _ = await runtime.shutdown()
    }

    @Test("A Session that lost its device's transport reports device_disconnected, even when its teardown cannot reach the device")
    func transportLossQuarantineSaysDisconnected() async throws {
        let device = try Self.device(state: .started)
        let adapter = FakeSessionAdapter(adapterID: "fake-ios-device", namespace: .iOSDevice, devices: [device])
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-physical-disconnect",
            adapters: [adapter],
            policy: RuntimePolicy(devicePowerWatchIntervalNanoseconds: 3_600_000_000_000),
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        let (changes, signal) = AsyncStream<Void>.makeStream()
        runtime.startPowerWatch(changes: changes)
        let owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "physical-disconnect",
            operation: "physical.disconnect",
            correlationID: "disconnect"
        )
        await adapter.setLivePowerState(.started, of: device.deviceID)
        let handle = try await runtime.openSession(deviceID: device.deviceID, owner: owner)

        // The guest side is out of reach: teardown and recovery cannot prove it gone.
        await adapter.setTeardownAbsenceProven(false)
        await adapter.setRecoveryAbsenceProven(false)
        await adapter.setLivePowerState(.unavailable, of: device.deviceID)
        signal.yield()
        var fenced = false
        for _ in 0 ..< 1_000_000 where !fenced {
            do {
                _ = try await handle.access.ping()
                await Task.yield()
            } catch let error as TrailError {
                fenced = error.code == .sessionStale
            }
        }
        #expect(fenced)
        await handle.close()

        var reported: TrailError?
        for _ in 0 ..< 1_000 where reported == nil {
            do {
                let next = try await runtime.openSession(deviceID: device.deviceID, owner: owner)
                await next.close()
                await Task.yield()
            } catch let error as TrailError where error.code != .sessionStale {
                reported = error
            }
        }
        #expect(reported?.isDeviceDisconnection == true)
        #expect(reported?.code == .deviceNotReady)

        // The device is back but what the generation left still cannot be proven gone:
        // "reconnect it" no longer helps, the recovery's own failure is said.
        await adapter.setLivePowerState(.started, of: device.deviceID)
        var afterReturn: TrailError?
        for _ in 0 ..< 1_000 where afterReturn == nil {
            do {
                let next = try await runtime.openSession(deviceID: device.deviceID, owner: owner)
                await next.close()
                await Task.yield()
            } catch let error as TrailError where error.code != .sessionStale && !error.isDeviceDisconnection {
                afterReturn = error
            } catch {
                await Task.yield()
            }
        }
        #expect(afterReturn?.code == .runnerUnavailable)
        signal.finish()
        _ = await runtime.shutdown()
    }

    @Test("A ping that meets the disconnect before the power watch retires with device_disconnected too")
    func pingFirstDisconnectSaysDisconnected() async throws {
        let device = try Self.device(state: .started)
        let adapter = FakeSessionAdapter(adapterID: "fake-ios-device", namespace: .iOSDevice, devices: [device])
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-physical-ping-disconnect",
            adapters: [adapter],
            policy: RuntimePolicy(devicePowerWatchIntervalNanoseconds: 3_600_000_000_000),
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        let owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "physical-ping-disconnect",
            operation: "physical.disconnect",
            correlationID: "ping-disconnect"
        )
        await adapter.setLivePowerState(.started, of: device.deviceID)
        let handle = try await runtime.openSession(deviceID: device.deviceID, owner: owner)

        await adapter.setTeardownAbsenceProven(false)
        await adapter.setRecoveryAbsenceProven(false)
        await adapter.setLivePowerState(.unavailable, of: device.deviceID)
        await adapter.setFault(FakeStageFault(error: .deviceDisconnected(deviceID: device.deviceID)), at: .ping)
        await #expect(throws: TrailError.self) { try await handle.access.ping() }
        await handle.close()

        var reported: TrailError?
        for _ in 0 ..< 1_000 where reported == nil {
            do {
                let next = try await runtime.openSession(deviceID: device.deviceID, owner: owner)
                await next.close()
                await Task.yield()
            } catch let error as TrailError where error.code != .sessionStale {
                reported = error
            }
        }
        #expect(reported?.isDeviceDisconnection == true)
        _ = await runtime.shutdown()
    }

    private static func device(
        state: DeviceObservedState,
        diagnostic: SafeDiagnostic? = nil
    ) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008150-0001"),
            platform: .iOS,
            environment: .physical,
            name: "iPhone",
            runtime: "iOS 27.2",
            observedState: state,
            bootIdentity: state == .started ? "boot-physical" : nil,
            diagnostic: diagnostic,
            physicalConnection: PhysicalDeviceConnection(
                transports: [.usb],
                activeTransport: .usb,
                hardwareModel: "iPhone18,1"
            ),
            observedMonotonicNanoseconds: 1
        )
    }
}

/// Implements only what the protocol requires, so the test exercises the contract's defaults.
private struct MinimalPhysicalAdapter: SessionAdapter {
    let device: DeviceDescriptor
    var adapterID: String { "minimal-ios-device" }
    var namespace: DeviceNamespace { .iOSDevice }

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Unknown device.")
        }
        return device
    }

    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        throw TrailError(code: .capabilityUnavailable, message: "Not part of this test.")
    }

    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}
