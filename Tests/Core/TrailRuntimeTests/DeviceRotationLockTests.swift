import Synchronization
import Testing
@testable import TrailRuntime

@Suite("Device rotation lock", .timeLimit(.minutes(1)))
struct DeviceRotationLockTests {
    @Test("A Session reads and changes its device's rotation lock through the connection, ordered as a mutation")
    func readAndSet() async throws {
        let box = RotationBox()
        let (runtime, device) = try Self.runtime(RotationAdapter(device: try Self.device(), box: box, signal: nil))

        let result = try await runtime.withSession(deviceID: device.deviceID, owner: try Self.owner("set")) { access in
            let before = try await access.rotationLock()
            let receipt = try await access.setRotationAutomatic(false)
            let after = try await access.rotationLock()
            return (before, receipt, after)
        }

        #expect(result.0.state == DeviceRotationLock(automatic: true, changedByTrail: false, lockedTurns: nil))
        #expect(result.0.deviceID == device.deviceID)
        #expect(result.1.label == "device.rotation-lock.set")
        #expect(result.2.state == DeviceRotationLock(automatic: false, changedByTrail: true, lockedTurns: 0))
        #expect(box.sets == [false])
        _ = await runtime.shutdown()
    }

    @Test("A connection without a rotation lock refuses it as capability_unavailable, read, set and signal alike")
    func refusedWithoutSupport() async throws {
        let (runtime, device) = try Self.runtime(PlainRotationAdapter(device: try Self.device()))
        let owner = try Self.owner("plain")
        for operation in [
            { @Sendable (access: DeviceSessionAccess) in _ = try await access.rotationLock() },
            { @Sendable (access: DeviceSessionAccess) in _ = try await access.setRotationAutomatic(true) },
            { @Sendable (access: DeviceSessionAccess) in _ = try await access.observeRotationLockChanges() },
        ] {
            await #expect {
                try await runtime.withSession(deviceID: device.deviceID, owner: owner) { access in
                    try await operation(access)
                }
            } throws: { error in
                (error as? TrailError)?.code == .capabilityUnavailable
            }
        }
        _ = await runtime.shutdown()
    }

    @Test("A Session exposes its connection's rotation lock change signal")
    func signalIsExposed() async throws {
        let (changes, signal) = AsyncStream<Void>.makeStream()
        let (runtime, device) = try Self.runtime(
            RotationAdapter(device: try Self.device(), box: RotationBox(), signal: changes)
        )
        let received = try await runtime.withSession(deviceID: device.deviceID, owner: try Self.owner("signal")) { access in
            let stream = try await access.observeRotationLockChanges()
            signal.yield()
            var iterator = stream.makeAsyncIterator()
            return await iterator.next() != nil
        }
        #expect(received)
        _ = await runtime.shutdown()
    }

    @Test("A connection that locks but cannot signal refuses only the signal")
    func signalRefusedWithoutSupport() async throws {
        let (runtime, device) = try Self.runtime(
            RotationAdapter(device: try Self.device(), box: RotationBox(), signal: nil)
        )
        await #expect {
            try await runtime.withSession(deviceID: device.deviceID, owner: try Self.owner("nosignal")) { access in
                _ = try await access.observeRotationLockChanges()
            }
        } throws: { error in
            (error as? TrailError)?.code == .capabilityUnavailable
        }
        _ = await runtime.shutdown()
    }

    private static func runtime(_ adapter: some SessionAdapter) throws -> (RuntimeCoordinator, DeviceDescriptor) {
        let device = try Self.device()
        return (try RuntimeCoordinator(daemonBootID: "daemon-rotation-lock", adapters: [adapter]), device)
    }

    private static func device() throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .androidDevice, nativeIdentifier: "rotation-lock"),
            platform: .android,
            environment: .physical,
            name: "Rotation Lock Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-rotation-lock",
            physicalConnection: PhysicalDeviceConnection(transports: [.usb], activeTransport: .usb, hardwareModel: "moto g54"),
            observedMonotonicNanoseconds: 1
        )
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "rotation-lock-\(suffix)",
            operation: "rotation.lock",
            correlationID: "correlation-\(suffix)"
        )
    }
}

private final class RotationBox: Sendable {
    private let state = Mutex((lock: DeviceRotationLock(automatic: true, changedByTrail: false, lockedTurns: nil), sets: [Bool]()))
    var lock: DeviceRotationLock { state.withLock { $0.lock } }
    var sets: [Bool] { state.withLock { $0.sets } }

    func set(automatic: Bool) {
        state.withLock {
            $0.sets.append(automatic)
            $0.lock = DeviceRotationLock(automatic: automatic, changedByTrail: !automatic, lockedTurns: automatic ? nil : 0)
        }
    }
}

private struct RotationConnection: DeviceRotationLockConnection {
    let box: RotationBox
    func ping() async throws {}
    func rotationLock() async throws -> DeviceRotationLock { box.lock }
    func setRotationAutomatic(_ automatic: Bool) async throws { box.set(automatic: automatic) }
    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
}

private struct SignalingRotationConnection: DeviceRotationLockChangeObserving {
    let box: RotationBox
    let changes: AsyncStream<Void>
    func ping() async throws {}
    func rotationLock() async throws -> DeviceRotationLock { box.lock }
    func setRotationAutomatic(_ automatic: Bool) async throws { box.set(automatic: automatic) }
    func rotationLockChanges() async throws -> AsyncStream<Void> { changes }
    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
}

private struct PlainRotationConnection: DeviceSessionConnection {
    func ping() async throws {}
    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
}

private struct RotationAdapter: SessionAdapter {
    let adapterID = "rotation-lock-adapter"
    let namespace = DeviceNamespace.androidDevice
    let device: DeviceDescriptor
    let box: RotationBox
    let signal: AsyncStream<Void>?

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }
    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor { device }

    func createSession(
        for _: DeviceDescriptor,
        token _: GenerationToken,
        policy _: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        if let signal { return SignalingRotationConnection(box: box, changes: signal) }
        return RotationConnection(box: box)
    }

    func recoverSessionAbsence(for _: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

private struct PlainRotationAdapter: SessionAdapter {
    let adapterID = "plain-rotation-adapter"
    let namespace = DeviceNamespace.androidDevice
    let device: DeviceDescriptor

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }
    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor { device }

    func createSession(
        for _: DeviceDescriptor,
        token _: GenerationToken,
        policy _: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        PlainRotationConnection()
    }

    func recoverSessionAbsence(for _: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}
