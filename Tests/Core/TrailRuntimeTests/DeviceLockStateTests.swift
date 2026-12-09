import Synchronization
import Testing
@testable import TrailRuntime

@Suite("Device lock state")
struct DeviceLockStateTests {
    @Test("A Session reports its device's lock as the connection knows it, without retiring")
    func lockStateIsReadFromTheConnection() async throws {
        let lock = LockStateBox(.locked)
        let device = try Self.device()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-lock",
            adapters: [LockStateAdapter(device: device, lock: lock, reportsLock: true)]
        )
        let states = try await runtime.withSession(
            deviceID: device.deviceID,
            owner: try Self.owner("read")
        ) { access in
            let locked = try await access.deviceLockState()
            lock.set(.unlocked)
            let unlocked = try await access.deviceLockState()
            // The Session answered its ping throughout: a locked device is not a failed one.
            _ = try await access.ping()
            return [locked, unlocked]
        }
        #expect(states == [.locked, .unlocked])
        _ = await runtime.shutdown()
    }

    @Test("A platform without a lock reports none")
    func noLockIsNil() async throws {
        let device = try Self.device()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-no-lock",
            adapters: [LockStateAdapter(device: device, lock: LockStateBox(.locked), reportsLock: false)]
        )
        let state = try await runtime.withSession(
            deviceID: device.deviceID,
            owner: try Self.owner("none")
        ) { access in
            try await access.deviceLockState()
        }
        #expect(state == nil)
        _ = await runtime.shutdown()
    }

    @Test("A Session exposes its connection's lock change signal")
    func lockChangeSignalIsExposed() async throws {
        let device = try Self.device()
        let (changes, signal) = AsyncStream<Void>.makeStream()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-lock-signal",
            adapters: [LockStateAdapter(device: device, lock: LockStateBox(.locked), reportsLock: true, signal: changes)]
        )
        let received = try await runtime.withSession(
            deviceID: device.deviceID,
            owner: try Self.owner("signal")
        ) { access in
            let stream = try await access.observeDeviceLockChanges()
            signal.yield()
            var iterator = stream.makeAsyncIterator()
            return await iterator.next() != nil
        }
        #expect(received)
        _ = await runtime.shutdown()
    }

    @Test("A connection without a lock change signal refuses it as capability_unavailable")
    func lockChangeSignalIsRefusedWithoutSupport() async throws {
        let device = try Self.device()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-lock-no-signal",
            // It reports a lock but cannot signal its changes.
            adapters: [LockStateAdapter(device: device, lock: LockStateBox(.locked), reportsLock: true)]
        )
        await #expect {
            try await runtime.withSession(deviceID: device.deviceID, owner: try Self.owner("refused")) { access in
                _ = try await access.observeDeviceLockChanges()
            }
        } throws: { error in
            (error as? TrailError)?.code == .capabilityUnavailable
        }
        _ = await runtime.shutdown()
    }

    @Test("The locked error tells an agent what to do and stays retryable")
    func lockedErrorIsActionable() {
        let error = TrailError.deviceLocked(capability: "perception")
        #expect(error.code == .deviceNotReady)
        #expect(error.retryable)
        #expect(error.details.contains(.init(key: "reason", value: "device_locked")))
        #expect(error.message.contains("unlock"))
    }

    private static func device() throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .androidEmulator, nativeIdentifier: "lock-state"),
            platform: .android,
            environment: .emulator,
            name: "Lock State Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-lock-state",
            observedMonotonicNanoseconds: 1
        )
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "lock-state-\(suffix)",
            operation: "lock.state",
            correlationID: "correlation-\(suffix)"
        )
    }
}

private final class LockStateBox: Sendable {
    private let state: Mutex<DeviceLockState>
    init(_ state: DeviceLockState) { self.state = Mutex(state) }
    var value: DeviceLockState { state.withLock { $0 } }
    func set(_ value: DeviceLockState) { state.withLock { $0 = value } }
}

private struct LockingConnection: DeviceLockConnection {
    let lock: LockStateBox
    func ping() async throws {}
    func deviceLockState() async -> DeviceLockState { lock.value }
    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
}

private struct SignalingLockConnection: DeviceLockChangeObserving {
    let lock: LockStateBox
    let changes: AsyncStream<Void>
    func ping() async throws {}
    func deviceLockState() async -> DeviceLockState { lock.value }
    func deviceLockChanges() async throws -> AsyncStream<Void> { changes }
    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
}

private struct PlainConnection: DeviceSessionConnection {
    func ping() async throws {}
    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
}

private struct LockStateAdapter: SessionAdapter {
    let adapterID = "lock-state-adapter"
    let namespace = DeviceNamespace.androidEmulator
    let device: DeviceDescriptor
    let lock: LockStateBox
    let reportsLock: Bool
    /// When set, the connection also signals lock changes on this stream.
    var signal: AsyncStream<Void>?

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Unexpected lock state device.")
        }
        return device
    }

    func createSession(
        for _: DeviceDescriptor,
        token _: GenerationToken,
        policy _: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        guard reportsLock else { return PlainConnection() }
        if let signal { return SignalingLockConnection(lock: lock, changes: signal) }
        return LockingConnection(lock: lock)
    }

    func recoverSessionAbsence(for _: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}
