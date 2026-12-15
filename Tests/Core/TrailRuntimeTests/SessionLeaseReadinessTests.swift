import Synchronization
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("Session lease readiness", .timeLimit(.minutes(1)))
struct SessionLeaseReadinessTests {
    @Test("Publication and reacquire use the lease fence, never the functional ping")
    func leasesNeverPing() async throws {
        let fixture = try makeFixture()
        do {
            for suffix in ["first", "second"] {
                let handle = try await fixture.runtime.openSession(
                    deviceID: fixture.device.deviceID,
                    owner: try owner(suffix)
                )
                try await closingOnExit({ await handle.close() }) {
                    _ = try await handle.access.confirmLeaseReadiness()
                    await handle.close()
                }
            }

            #expect(fixture.probe.functionalPings == 0)
            // Publication, one reacquire and two explicit lease pings.
            #expect(fixture.probe.leaseFences == 4)

            _ = try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try owner("functional")
            ) { access in
                try await access.ping()
            }
            #expect(fixture.probe.functionalPings == 1)

            let report = await fixture.runtime.shutdown()
            #expect(report.cleanupFailures.isEmpty)
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    @Test("A failed lease fence retires the generation")
    func failedFenceRetires() async throws {
        let fixture = try makeFixture()
        do {
            let handle = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: try owner("fence")
            )
            try await closingOnExit({ await handle.close() }) {
                fixture.probe.failLeaseFence()
                await #expect(throws: TrailError.self) {
                    _ = try await handle.access.confirmLeaseReadiness()
                }
                await handle.close()
            }
            #expect(fixture.probe.functionalPings == 0)
            _ = await fixture.runtime.shutdown()
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    @Test("A caller cancelled during the lease fence leaves the generation alive")
    func cancelledFenceSparesSession() async throws {
        let fixture = try makeFixture()
        do {
            let handle = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: try owner("cancel")
            )
            try await closingOnExit({ await handle.close() }) {
                fixture.probe.slowLeaseFence(true)
                let access = handle.access
                let attempt = Task { try await access.confirmLeaseReadiness() }
                // Cancelled inside the fence, never before it began.
                while fixture.probe.slowFencesEntered == 0 {
                    try await Task.sleep(for: .milliseconds(1))
                }
                attempt.cancel()
                _ = await attempt.result
                fixture.probe.slowLeaseFence(false)
                // A retired generation answers stale; a live one passes its fence.
                _ = try await handle.access.confirmLeaseReadiness()
                await handle.close()
            }
            _ = await fixture.runtime.shutdown()
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    private struct Fixture {
        let runtime: RuntimeCoordinator
        let device: DeviceDescriptor
        let probe: LeaseReadinessProbe
    }

    private func makeFixture() throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "lease-readiness"),
            platform: .iOS,
            environment: .simulator,
            name: "Lease Readiness Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-lease-readiness",
            observedMonotonicNanoseconds: 1
        )
        let probe = LeaseReadinessProbe()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-lease-readiness",
            adapters: [LeaseReadinessAdapter(device: device, probe: probe)]
        )
        return Fixture(runtime: runtime, device: device, probe: probe)
    }

    private func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "lease-readiness-\(suffix)",
            operation: "lease.readiness",
            correlationID: "correlation-\(suffix)"
        )
    }
}

private final class LeaseReadinessProbe: Sendable {
    private struct Counts {
        var functionalPings = 0
        var leaseFences = 0
        var failLeaseFence = false
        var slowLeaseFence = false
        var slowFencesEntered = 0
    }

    private let counts = Mutex(Counts())

    var functionalPings: Int { counts.withLock { $0.functionalPings } }
    var leaseFences: Int { counts.withLock { $0.leaseFences } }

    func failLeaseFence() {
        counts.withLock { $0.failLeaseFence = true }
    }

    func slowLeaseFence(_ slow: Bool) {
        counts.withLock { $0.slowLeaseFence = slow }
    }

    var slowFencesEntered: Int { counts.withLock { $0.slowFencesEntered } }

    /// Whether this fence is slow; a slow one is counted as entered.
    func enterLeaseFence() -> Bool {
        counts.withLock { counts in
            if counts.slowLeaseFence { counts.slowFencesEntered += 1 }
            return counts.slowLeaseFence
        }
    }

    func recordPing() {
        counts.withLock { $0.functionalPings += 1 }
    }

    func recordLeaseFence() throws {
        let fails = counts.withLock { counts in
            counts.leaseFences += 1
            return counts.failLeaseFence
        }
        if fails {
            throw TrailError(code: .deviceNotReady, message: "Lease fence failed.", retryable: true)
        }
    }
}

/// Models an adapter whose Runner starts on demand: only `ping()` would start it.
private struct LeaseReadinessConnection: DeviceSessionConnection {
    let probe: LeaseReadinessProbe

    func ping() async throws {
        probe.recordPing()
    }

    func confirmLeaseReadiness() async throws {
        if probe.enterLeaseFence() { try await Task.sleep(for: .seconds(30)) }
        try probe.recordLeaseFence()
    }

    func shutdown() async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }
}

private struct LeaseReadinessAdapter: SessionAdapter {
    let adapterID = "lease-readiness-adapter"
    let namespace = DeviceNamespace.iOSSimulator
    let device: DeviceDescriptor
    let probe: LeaseReadinessProbe

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Unexpected lease readiness device.")
        }
        return device
    }

    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        _ = (device, token, policy)
        return LeaseReadinessConnection(probe: probe)
    }

    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        _ = deviceID
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}
