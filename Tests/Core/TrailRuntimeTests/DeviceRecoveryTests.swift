import Synchronization
import Testing
@testable import TrailRuntime

@Suite("Device recovery")
struct DeviceRecoveryTests {
    @Test("A Session open that demands a restart restarts the device once and reopens")
    func restartThenReopen() async throws {
        let fixture = try makeFixture(restartDemands: 1)
        do {
            let handle = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: try owner("heal")
            )
            await handle.close()

            #expect(fixture.recorder.starts == 1)
            #expect(fixture.recorder.creations == 2)
            _ = await fixture.runtime.shutdown()
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    @Test("A second restart demand surfaces instead of looping")
    func secondDemandSurfaces() async throws {
        let fixture = try makeFixture(restartDemands: 2)
        do {
            await #expect {
                _ = try await fixture.runtime.openSession(
                    deviceID: fixture.device.deviceID,
                    owner: try owner("loop")
                )
            } throws: { error in
                DeviceRecovery.requiresRestart(error)
            }

            #expect(fixture.recorder.starts == 1)
            #expect(fixture.recorder.creations == 2)
            _ = await fixture.runtime.shutdown()
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    @Test("Other Session failures never restart the device")
    func otherFailuresDoNotRestart() async throws {
        let plain = TrailError(code: .deviceNotReady, message: "Not ready.", retryable: true)
        #expect(!DeviceRecovery.requiresRestart(plain))

        let device = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "plain")
        let demand = DeviceRecovery.restartRequired(
            message: "Restart.",
            deviceID: device,
            cause: "display_unavailable"
        )
        #expect(DeviceRecovery.requiresRestart(demand))
        #expect(demand.retryable)
    }

    private struct Fixture {
        let runtime: RuntimeCoordinator
        let device: DeviceDescriptor
        let recorder: RecoveryRecorder
    }

    private func makeFixture(restartDemands: Int) throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "device-recovery"),
            platform: .iOS,
            environment: .simulator,
            name: "Device Recovery",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-device-recovery",
            observedMonotonicNanoseconds: 1
        )
        let recorder = RecoveryRecorder(restartDemands: restartDemands)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-device-recovery",
            adapters: [RecoveryAdapter(device: device, recorder: recorder)]
        )
        return Fixture(runtime: runtime, device: device, recorder: recorder)
    }

    private func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "device-recovery-\(suffix)",
            operation: "device.recovery",
            correlationID: "correlation-\(suffix)"
        )
    }
}

private final class RecoveryRecorder: Sendable {
    private struct Counts {
        var restartDemands: Int
        var starts = 0
        var creations = 0
    }

    private let counts: Mutex<Counts>

    init(restartDemands: Int) {
        counts = Mutex(Counts(restartDemands: restartDemands))
    }

    var starts: Int { counts.withLock { $0.starts } }
    var creations: Int { counts.withLock { $0.creations } }

    func recordStart() {
        counts.withLock { $0.starts += 1 }
    }

    /// True while the adapter must still reject the Session with a restart demand.
    func recordCreation() -> Bool {
        counts.withLock { counts in
            counts.creations += 1
            guard counts.restartDemands > 0 else { return false }
            counts.restartDemands -= 1
            return true
        }
    }
}

private struct RecoveryAdapter: SessionAdapter {
    let adapterID = "device-recovery-adapter"
    let namespace = DeviceNamespace.iOSSimulator
    let device: DeviceDescriptor
    let recorder: RecoveryRecorder

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Unexpected recovery device.")
        }
        return device
    }

    func startDevice(_ deviceID: DeviceID) async throws -> DeviceStartResult {
        recorder.recordStart()
        return DeviceStartResult(device: try await resolveDevice(deviceID), alreadyStarted: false)
    }

    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        _ = (token, policy)
        if recorder.recordCreation() {
            throw SessionSetupFailure(
                error: DeviceRecovery.restartRequired(
                    message: "The device booted without its display.",
                    deviceID: device.deviceID,
                    cause: "display_unavailable"
                ),
                resourceAbsenceProven: true
            )
        }
        return RecoveryConnection()
    }

    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        _ = deviceID
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

private struct RecoveryConnection: DeviceSessionConnection {
    func ping() async throws {}

    func confirmLeaseReadiness() async throws {}

    func shutdown() async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }
}
