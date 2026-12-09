import Foundation
import Synchronization
import Testing
@testable import TrailRuntime
import TrailRuntimeTestSupport

@Suite("Device ownership: kept until the device stops or another Trail asks", .timeLimit(.minutes(1)))
struct DeviceOwnershipTests {
    @Test("Ownership outlives an idle Session: a CLI lane keeps its device between commands")
    func outlivesIdleSession() async throws {
        let fixture = try await Fixture.make()
        try await fixture.openAndIdleOut()

        #expect(await fixture.adapter.activeSessionCount() == 0)
        #expect(fixture.registry.owns(fixture.deviceID))
        _ = await fixture.runtime.shutdown()
        #expect(!fixture.registry.owns(fixture.deviceID))
    }

    @Test("An open that never reached a Session (a stopped device, a setup error) keeps nothing")
    func failedOpenKeepsNothing() async throws {
        let fixture = try await Fixture.make()
        await fixture.adapter.setFault(
            FakeStageFault(error: TrailError(code: .deviceNotReady, message: "The device is stopped.")),
            at: .create
        )

        await #expect(throws: TrailError.self) {
            _ = try await fixture.runtime.openSession(deviceID: fixture.deviceID, owner: try Fixture.owner("failed"))
        }
        try await fixture.waitForState(nil)

        #expect(!fixture.registry.owns(fixture.deviceID))
        _ = await fixture.runtime.shutdown()
    }

    @Test("A device that stops outside Trail takes the ownership kept without a Session with it")
    func stoppedDeviceLetsGo() async throws {
        let fixture = try await Fixture.make()
        try await fixture.openAndIdleOut()

        await fixture.adapter.setLivePowerState(.stopped, of: fixture.deviceID)
        await fixture.runtime.retireSessionsOfStoppedDevices()

        #expect(!fixture.registry.owns(fixture.deviceID))
        _ = await fixture.runtime.shutdown()
    }

    @Test("A platform without a power read lets go when the device observation reports it stopped")
    func observedStopLetsGo() async throws {
        let fixture = try await Fixture.make()
        try await fixture.openAndIdleOut()

        await fixture.runtime.releaseOwnershipOfStoppedDevices(in: try fixture.snapshot(.started))
        #expect(fixture.registry.owns(fixture.deviceID))
        // A snapshot read before a boot finished: the device is up now, so it stays owned.
        await fixture.runtime.releaseOwnershipOfStoppedDevices(in: try fixture.snapshot(.stopped))
        #expect(fixture.registry.owns(fixture.deviceID))
        // The device really stopped.
        await fixture.adapter.setDevices([try Fixture.makeDevice(state: .stopped)])
        await fixture.runtime.releaseOwnershipOfStoppedDevices(in: try fixture.snapshot(.stopped))
        #expect(!fixture.registry.owns(fixture.deviceID))
        _ = await fixture.runtime.shutdown()
    }

    @Test("Asked by another Trail, a device kept without a Session goes at once")
    func vacantSurrender() async throws {
        let fixture = try await Fixture.make()
        try await fixture.openAndIdleOut()

        await fixture.registry.ask(fixture.deviceID)

        #expect(!fixture.registry.owns(fixture.deviceID))
        #expect(fixture.registry.reportedPhases().isEmpty)
        _ = await fixture.runtime.shutdown()
    }

    @Test("Asked by another Trail, a ready Session retires and the device goes once it ended")
    func readySurrender() async throws {
        let fixture = try await Fixture.make()
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.deviceID,
            owner: try Fixture.owner("ready")
        )
        await handle.close()

        await fixture.registry.ask(fixture.deviceID)

        #expect(fixture.registry.reportedPhases() == [.retiring])
        try await Fixture.eventually { !fixture.registry.owns(fixture.deviceID) }
        #expect(await fixture.adapter.activeSessionCount() == 0)
        _ = await fixture.runtime.shutdown()
    }

    @Test("Asked by another Trail, a quarantined slot recovers and lets go even when recovery proves nothing")
    func quarantinedSurrender() async throws {
        let fixture = try await Fixture.make()
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.deviceID,
            owner: try Fixture.owner("quarantine")
        )
        await handle.close()
        await fixture.adapter.setTeardownAbsenceProven(false)
        await fixture.adapter.setRecoveryAbsenceProven(false)
        await fixture.runtime.invalidateSession(
            deviceID: fixture.deviceID,
            reason: TrailError(code: .runnerUnavailable, message: "injected")
        )
        try await fixture.waitForState(.quarantined)
        #expect(fixture.registry.owns(fixture.deviceID))

        await fixture.registry.ask(fixture.deviceID)

        #expect(fixture.registry.reportedPhases() == [.recovering])
        try await Fixture.eventually { !fixture.registry.owns(fixture.deviceID) }
        _ = await fixture.runtime.shutdown()
    }

    @Test("A request withdrawn while the Session ends leaves the device kept here")
    func withdrawnRequestKeeps() async throws {
        let fixture = try await Fixture.make()
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.deviceID,
            owner: try Fixture.owner("withdrawn")
        )
        await handle.close()
        let teardown = await fixture.adapter.barrier(for: .shutdown)
        await teardown.close()

        await fixture.registry.ask(fixture.deviceID)
        await teardown.waitForArrivals(1)
        fixture.registry.withdraw(fixture.deviceID)
        await teardown.open()
        try await fixture.waitForState(nil)

        #expect(fixture.registry.owns(fixture.deviceID))
        _ = await fixture.runtime.shutdown()
    }

    @Test("The Trail that starts a device owns it from boot; starting a started device takes nothing")
    func starterOwns() async throws {
        let stopped = try Fixture.makeDevice(state: .stopped)
        let fixture = try await Fixture.make(device: stopped)

        _ = try await fixture.runtime.startDevice(deviceID: fixture.deviceID)
        #expect(fixture.registry.owns(fixture.deviceID))
        _ = await fixture.runtime.shutdown()

        let started = try await Fixture.make()
        _ = try await started.runtime.startDevice(deviceID: started.deviceID)
        #expect(!started.registry.owns(started.deviceID))
        _ = await started.runtime.shutdown()
    }

    @Test("Starting a stopped device another Trail still holds takes it over: whoever starts it owns it")
    func starterTakesOverStoppedDevice() async throws {
        let stopped = try Fixture.makeDevice(state: .stopped)
        let fixture = try await Fixture.make(device: stopped)
        fixture.registry.setForeignHolder(of: fixture.deviceID)

        _ = try await fixture.runtime.startDevice(deviceID: fixture.deviceID)

        #expect(fixture.registry.releaseRequests() == [fixture.deviceID])
        #expect(fixture.registry.owns(fixture.deviceID))
        _ = await fixture.runtime.shutdown()
    }

    @Test("Starting a started device another Trail drives takes nothing and asks nothing")
    func starterLeavesStartedForeignDevice() async throws {
        let fixture = try await Fixture.make()
        fixture.registry.setForeignHolder(of: fixture.deviceID)

        _ = try await fixture.runtime.startDevice(deviceID: fixture.deviceID)

        #expect(fixture.registry.releaseRequests().isEmpty)
        #expect(!fixture.registry.owns(fixture.deviceID))
        _ = await fixture.runtime.shutdown()
    }

    @Test("Stopping a device through Trail lets it go")
    func stopLetsGo() async throws {
        let fixture = try await Fixture.make()
        try await fixture.openAndIdleOut()

        _ = try await fixture.runtime.stopDevice(deviceID: fixture.deviceID)

        #expect(!fixture.registry.owns(fixture.deviceID))
        _ = await fixture.runtime.shutdown()
    }

    private struct Fixture {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let clock: FakeRuntimeClock
        let registry: RecordingOwnershipRegistry
        let runtime: RuntimeCoordinator

        var deviceID: DeviceID { device.deviceID }

        static func make(device: DeviceDescriptor? = nil) async throws -> Fixture {
            let device = try device ?? makeDevice(state: .started)
            let adapter = FakeSessionAdapter(devices: [device])
            let clock = FakeRuntimeClock()
            let registry = RecordingOwnershipRegistry()
            let runtime = try RuntimeCoordinator(
                daemonBootID: "daemon-ownership",
                adapters: [adapter],
                policy: RuntimePolicy(idleRetentionNanoseconds: 10),
                clock: clock,
                idGenerator: FakeIDGenerator(),
                ownership: registry
            )
            runtime.startOwnershipWatch()
            return Fixture(device: device, adapter: adapter, clock: clock, registry: registry, runtime: runtime)
        }

        static func makeDevice(state: DeviceObservedState) throws -> DeviceDescriptor {
            try DeviceDescriptor(
                deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "owned-device"),
                platform: .iOS,
                environment: .simulator,
                name: "owned-device",
                runtime: "iOS Test",
                observedState: state,
                bootIdentity: state == .started ? "boot-owned-device" : nil,
                observedMonotonicNanoseconds: 1
            )
        }

        static func owner(_ operation: String) throws -> SessionOwnerRequest {
            try SessionOwnerRequest(
                clientKind: .cli,
                clientInstanceID: "ownership-tests",
                operation: operation,
                correlationID: "correlation-\(operation)"
            )
        }

        /// One Session opened and closed, then retired for idleness: the slot is vacant.
        func openAndIdleOut() async throws {
            let handle = try await runtime.openSession(deviceID: deviceID, owner: try Self.owner("idle"))
            await handle.close()
            #expect(registry.owns(deviceID))
            clock.advance(by: 10)
            await runtime.retireIdleSessions()
            try await waitForState(nil)
        }

        func snapshot(_ state: DeviceObservedState) throws -> DeviceDiscoverySnapshot {
            DeviceDiscoverySnapshot(
                devices: [try Self.makeDevice(state: state)],
                diagnostics: [],
                notConfigured: [],
                configurationRequired: false
            )
        }

        /// Waits until the device's Session is in `state` (`nil`: no Session, the slot is vacant).
        func waitForState(_ state: SessionLifecycleState?) async throws {
            try await Self.eventually {
                let current = await runtime.sessionSnapshots().first { $0.deviceID == deviceID }?.state
                return current == state
            }
        }

        static func eventually(_ condition: @Sendable () async -> Bool) async throws {
            // A safety bound against a hang, not a budget: it returns as soon as the condition holds.
        for _ in 0..<4_000 {
                if await condition() { return }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            Issue.record("Condition never held")
        }
    }
}

/// Records what the Runtime does with device ownership, with no other Trail but the one a test plays.
final class RecordingOwnershipRegistry: DeviceOwnershipRegistry, @unchecked Sendable {
    private struct State {
        var foreign: Set<DeviceID> = []
        var phases: [DeviceReleasePhase] = []
        var requests: [DeviceID] = []
        var release: (@Sendable (DeviceID, DeviceHolder) async -> Void)?
    }

    private let owned = OwnedDeviceSet()
    private let state = Mutex(State())
    private let other = DeviceHolder(
        processID: 4242,
        dataHome: "/homes/other",
        executable: nil,
        buildIdentity: nil,
        sinceMilliseconds: 0
    )

    func owns(_ deviceID: DeviceID) -> Bool {
        owned.current.contains(deviceID)
    }

    func reportedPhases() -> [DeviceReleasePhase] {
        state.withLock { $0.phases }
    }

    func setForeignHolder(of deviceID: DeviceID) {
        state.withLock { _ = $0.foreign.insert(deviceID) }
    }

    /// Another Trail asks for the device, once; like a release request, it reserves the device for
    /// that Trail until `withdraw`.
    func ask(_ deviceID: DeviceID) async {
        let release = state.withLock { state in
            state.foreign.insert(deviceID)
            return state.release
        }
        await release?(deviceID, other)
    }

    /// The asking Trail gave up (its wait ended, or the request expired).
    func withdraw(_ deviceID: DeviceID) {
        state.withLock { _ = $0.foreign.remove(deviceID) }
    }

    func acquire(_ deviceID: DeviceID) throws -> any DeviceOwnership {
        if state.withLock({ $0.foreign.contains(deviceID) }) {
            throw other.inUseError(deviceID: deviceID)
        }
        owned.insert(deviceID)
        return RecordedOwnership { [owned] in owned.remove(deviceID) }
    }

    func ownedDevices() -> AsyncStream<Set<DeviceID>> {
        owned.observe()
    }

    func foreignHolder(of deviceID: DeviceID) -> DeviceHolder? {
        state.withLock { $0.foreign.contains(deviceID) } ? other : nil
    }

    /// The other Trail lets go at once when asked.
    func requestRelease(_ deviceID: DeviceID, timeoutNanoseconds _: UInt64) async throws -> DeviceHolder? {
        state.withLock { state in
            state.requests.append(deviceID)
            return state.foreign.remove(deviceID) == nil ? nil : other
        }
    }

    func releaseRequests() -> [DeviceID] {
        state.withLock { $0.requests }
    }

    func watchReleaseRequests(_ release: @escaping @Sendable (DeviceID, DeviceHolder) async -> Void) {
        state.withLock { $0.release = release }
    }

    func reportReleasePhase(_: DeviceID, _ phase: DeviceReleasePhase) {
        state.withLock { $0.phases.append(phase) }
    }

    func stopWatching() {
        state.withLock { $0.release = nil }
    }
}

private final class RecordedOwnership: DeviceOwnership, @unchecked Sendable {
    private let onRelease: Mutex<(@Sendable () -> Void)?>

    init(onRelease: @escaping @Sendable () -> Void) {
        self.onRelease = Mutex(onRelease)
    }

    func release() {
        let action = onRelease.withLock { value -> (@Sendable () -> Void)? in
            defer { value = nil }
            return value
        }
        action?()
    }
}
