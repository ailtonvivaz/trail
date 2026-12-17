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

    @Test("A fence that finds the Runner gone opens the next generation inside the same open")
    func runnerLossReopensOnce() async throws {
        let fixture = try makeFixture()
        do {
            let first = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: try owner("before-loss")
            )
            let firstGeneration = first.access.generation
            await first.close()

            fixture.probe.failLeaseFences(with: Self.runnerLost, count: 1)
            let second = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: try owner("after-loss")
            )
            let secondGeneration = second.access.generation
            await second.close()

            #expect(secondGeneration == firstGeneration + 1)
            #expect(fixture.probe.createdSessions == 2)
            _ = await fixture.runtime.shutdown()
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    @Test("A Runner still lost on the next generation is reported after one reopen")
    func runnerLossReopensOnlyOnce() async throws {
        let fixture = try makeFixture()
        do {
            let first = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: try owner("before-loss")
            )
            await first.close()

            fixture.probe.failLeaseFences(with: Self.runnerLost, count: .max)
            var code: TrailErrorCode?
            do {
                let handle = try await fixture.runtime.openSession(
                    deviceID: fixture.device.deviceID,
                    owner: try owner("still-lost")
                )
                await handle.close()
            } catch let error as TrailError {
                code = error.code
            }

            #expect(code == .runnerUnavailable)
            #expect(fixture.probe.createdSessions == 2)
            _ = await fixture.runtime.shutdown()
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    @Test("A fence that fails for another cause retires without opening again", arguments: [
        TrailError(code: .deviceNotReady, message: "Lease fence failed.", retryable: true),
        TrailError(code: .timeout, message: "Lease fence timed out.", retryable: true),
        TrailError(
            code: .runnerUnavailable,
            message: "The device was disconnected.",
            retryable: true,
            details: [.init(key: "reason", value: PhysicalDeviceDiagnostic.deviceDisconnected.rawValue)]
        ),
    ])
    func otherFenceFailureIsNotReopened(failure: TrailError) async throws {
        let fixture = try makeFixture()
        do {
            let first = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: try owner("before-failure")
            )
            await first.close()

            fixture.probe.failLeaseFences(with: failure, count: 1)
            await #expect(throws: failure) {
                let handle = try await fixture.runtime.openSession(
                    deviceID: fixture.device.deviceID,
                    owner: try owner("failure")
                )
                await handle.close()
            }

            #expect(fixture.probe.createdSessions == 1)
            _ = await fixture.runtime.shutdown()
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    @Test("A read whose Runner was lost under it runs once more on the next generation")
    func lostRunnerReadRunsAgain() async throws {
        let fixture = try makeFixture()
        do {
            let attempts = Mutex(0)
            let generation = try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try owner("read"),
                kind: .read
            ) { access in
                if attempts.withLock({ $0 += 1; return $0 }) == 1 {
                    try await Self.loseRunner(of: fixture)
                }
                return access.generation
            }

            #expect(generation == 2)
            #expect(attempts.withLock { $0 } == 2)
            #expect(fixture.probe.createdSessions == 2)
            _ = await fixture.runtime.shutdown()
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    @Test("A read that loses the Runner again on the next generation reports the second failure")
    func lostRunnerReadRunsOnlyTwice() async throws {
        let fixture = try makeFixture()
        do {
            let attempts = Mutex(0)
            await #expect(throws: Self.runnerLost) {
                try await fixture.runtime.withSession(
                    deviceID: fixture.device.deviceID,
                    owner: try owner("read"),
                    kind: .read
                ) { _ in
                    attempts.withLock { $0 += 1 }
                    try await Self.loseRunner(of: fixture)
                }
            }

            #expect(attempts.withLock { $0 } == 2)
            _ = await fixture.runtime.shutdown()
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    @Test("A change whose Runner was lost is not repeated, and the next operation opens a new generation")
    func lostRunnerChangeIsNotRepeated() async throws {
        let fixture = try makeFixture()
        do {
            let attempts = Mutex(0)
            await #expect(throws: Self.runnerLost) {
                try await fixture.runtime.withSession(
                    deviceID: fixture.device.deviceID,
                    owner: try owner("change")
                ) { _ in
                    attempts.withLock { $0 += 1 }
                    try await Self.loseRunner(of: fixture)
                }
            }
            let next = try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try owner("after-change")
            ) { access in access.generation }

            #expect(attempts.withLock { $0 } == 1)
            #expect(next == 2)
            _ = await fixture.runtime.shutdown()
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    @Test("A read whose failure left the generation alive is not repeated")
    func readFailureOnLiveGenerationIsNotRepeated() async throws {
        let fixture = try makeFixture()
        do {
            let attempts = Mutex(0)
            await #expect(throws: Self.runnerLost) {
                try await fixture.runtime.withSession(
                    deviceID: fixture.device.deviceID,
                    owner: try owner("read"),
                    kind: .read
                ) { _ in
                    attempts.withLock { $0 += 1 }
                    throw Self.runnerLost
                }
            }

            #expect(attempts.withLock { $0 } == 1)
            #expect(fixture.probe.createdSessions == 1)
            _ = await fixture.runtime.shutdown()
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    @Test("A device disconnected under its Session is announced to the adapter once, before the next generation")
    func disconnectedDeviceIsAnnouncedOnce() async throws {
        let fixture = try makeFixture()
        do {
            let first = try await fixture.runtime.openSession(deviceID: fixture.device.deviceID, owner: try owner("first"))
            await first.close()
            await fixture.runtime.invalidateSession(
                deviceID: fixture.device.deviceID,
                reason: .deviceDisconnected(deviceID: fixture.device.deviceID)
            )
            let second = try await fixture.runtime.openSession(deviceID: fixture.device.deviceID, owner: try owner("second"))
            await second.close()
            let afterReturn = fixture.probe.returnedDevices
            await fixture.runtime.invalidateSession(deviceID: fixture.device.deviceID, reason: Self.runnerLost)
            let third = try await fixture.runtime.openSession(deviceID: fixture.device.deviceID, owner: try owner("third"))
            await third.close()

            #expect(afterReturn == [fixture.device.deviceID])
            #expect(fixture.probe.returnedDevices == [fixture.device.deviceID])
            #expect(fixture.probe.createdSessions == 3)
            _ = await fixture.runtime.shutdown()
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    @Test("A device surrendered to another Trail and taken back is announced to the adapter once")
    func surrenderedDeviceIsAnnouncedOnce() async throws {
        let registry = RecordingOwnershipRegistry()
        let fixture = try makeFixture(ownership: registry)
        do {
            let first = try await fixture.runtime.openSession(deviceID: fixture.device.deviceID, owner: try owner("first"))
            await first.close()
            let ownershipChanges = registry.ownedDevices()
            await registry.ask(fixture.device.deviceID)
            for await owned in ownershipChanges where !owned.contains(fixture.device.deviceID) {
                break
            }
            registry.withdraw(fixture.device.deviceID)

            let second = try await fixture.runtime.openSession(deviceID: fixture.device.deviceID, owner: try owner("second"))
            await second.close()

            #expect(fixture.probe.returnedDevices == [fixture.device.deviceID])
            #expect(fixture.probe.createdSessions == 2)
            _ = await fixture.runtime.shutdown()
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    /// What a Runner connection does when its Runner dies mid-read: the generation retires and
    /// the read fails with the Runner's error.
    private static func loseRunner(of fixture: Fixture) async throws -> Never {
        await fixture.runtime.invalidateSession(deviceID: fixture.device.deviceID, reason: runnerLost)
        throw runnerLost
    }

    private static let runnerLost = TrailError(
        code: .runnerUnavailable,
        message: "The Android Runner TCP connection closed unexpectedly.",
        retryable: true
    )

    private struct Fixture {
        let runtime: RuntimeCoordinator
        let device: DeviceDescriptor
        let probe: LeaseReadinessProbe
    }

    private func makeFixture(
        ownership: any DeviceOwnershipRegistry = UnsharedDeviceOwnershipRegistry()
    ) throws -> Fixture {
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
            adapters: [LeaseReadinessAdapter(device: device, probe: probe)],
            ownership: ownership
        )
        runtime.startOwnershipWatch()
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
        var fenceFailure: TrailError?
        var fenceFailuresLeft = 0
        var createdSessions = 0
        var returnedDevices: [DeviceID] = []
        var slowLeaseFence = false
        var slowFencesEntered = 0
    }

    private let counts = Mutex(Counts())

    var functionalPings: Int { counts.withLock { $0.functionalPings } }
    var leaseFences: Int { counts.withLock { $0.leaseFences } }

    func failLeaseFence() {
        counts.withLock { $0.failLeaseFence = true }
    }

    /// The next `count` lease fences throw `failure`.
    func failLeaseFences(with failure: TrailError, count: Int) {
        counts.withLock {
            $0.fenceFailure = failure
            $0.fenceFailuresLeft = count
        }
    }

    var createdSessions: Int { counts.withLock { $0.createdSessions } }

    var returnedDevices: [DeviceID] { counts.withLock { $0.returnedDevices } }

    func recordReturned(_ deviceID: DeviceID) {
        counts.withLock { $0.returnedDevices.append(deviceID) }
    }

    func recordSessionCreated() {
        counts.withLock { $0.createdSessions += 1 }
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
        let (fails, failure) = counts.withLock { counts -> (Bool, TrailError?) in
            counts.leaseFences += 1
            guard counts.fenceFailuresLeft > 0, let failure = counts.fenceFailure else {
                return (counts.failLeaseFence, nil)
            }
            counts.fenceFailuresLeft -= 1
            return (true, failure)
        }
        if let failure { throw failure }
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
        probe.recordSessionCreated()
        return LeaseReadinessConnection(probe: probe)
    }

    func deviceReturned(_ deviceID: DeviceID) async {
        probe.recordReturned(deviceID)
    }

    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        _ = deviceID
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}
