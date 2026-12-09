import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailAPITypes
@testable import TrailDaemon

@Suite("Rotation lock observation topic", .timeLimit(.minutes(1)))
struct RotationLockObservationTopicTests {
    @Test("A device state topic, listed with the daemon's other topics")
    func descriptor() throws {
        let descriptor = Self.descriptor(
            signals: { _ in AsyncStream<Void> { $0.finish() } },
            read: { _ in throw TrailError(code: .internal, message: "unused") }
        )
        #expect(descriptor.name == "rotationLock")
        #expect(descriptor.topicClass == .state)
        #expect(descriptor.scope == .device)
    }

    @Test("A physical Android device reads at start and again on the change signal")
    func readsOnSignal() async throws {
        let lock = Mutex(DeviceRotationLock(automatic: true, changedByTrail: false, lockedTurns: nil))
        let (signals, signal) = AsyncStream<Void>.makeStream()
        let opened = Mutex(0)
        let deviceID = try DeviceID(namespace: .androidDevice, nativeIdentifier: "TESTSERIAL01")
        let descriptor = Self.descriptor(
            signals: { _ in
                opened.withLock { $0 += 1 }
                return signals
            },
            read: { deviceID in try Self.response(deviceID, lock.withLock { $0 }) }
        )
        let bodies = try await Self.run(descriptor, deviceID: deviceID)
        defer { bodies.stop() }

        try await eventually { bodies.count == 1 }
        let first = try Self.state(bodies.last)
        #expect(first["automatic"] as? Bool == true)
        #expect(first["changedByTrail"] as? Bool == false)
        #expect(first["lockedTurns"] == nil)
        try await eventually { opened.withLock { $0 } == 1 }

        // The Settings app (not Trail) turned auto-rotate off.
        lock.withLock { $0 = DeviceRotationLock(automatic: false, changedByTrail: false, lockedTurns: 1) }
        signal.yield()
        try await eventually { bodies.count == 2 }
        let second = try Self.state(bodies.last)
        #expect(second["automatic"] as? Bool == false)
        #expect(second["changedByTrail"] as? Bool == false)
        #expect(second["lockedTurns"] as? Int == 1)

        // A signal for a change the read does not show emits nothing.
        signal.yield()
        try await Task.sleep(for: .milliseconds(300))
        #expect(bodies.count == 2)
    }

    @Test("Before the Runner the signal is refused and the observer reads on the locked-Runner poll exception")
    func pollsWhileTheRunnerIsDown() async throws {
        let lock = Mutex(DeviceRotationLock(automatic: true, changedByTrail: false, lockedTurns: nil))
        let deviceID = try DeviceID(namespace: .androidDevice, nativeIdentifier: "TESTSERIAL01")
        let descriptor = Self.descriptor(
            signals: { _ in throw TrailError.deviceLocked(capability: "rotation lock changes") },
            read: { deviceID in try Self.response(deviceID, lock.withLock { $0 }) }
        )
        let bodies = try await Self.run(descriptor, deviceID: deviceID)
        defer { bodies.stop() }

        try await eventually { bodies.count == 1 }
        lock.withLock { $0 = DeviceRotationLock(automatic: false, changedByTrail: true, lockedTurns: 3) }
        // The unsignaled cadence is the exception's own: one second.
        try await eventually { bodies.count == 2 }
        #expect(try Self.state(bodies.last)["lockedTurns"] as? Int == 3)
    }

    @Test("A device with no rotation lock is read once and never on a timer or a signal")
    func constantWithoutLock() async throws {
        let reads = Mutex(0)
        let opened = Mutex(0)
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: UUID().uuidString)
        let descriptor = Self.descriptor(
            signals: { _ in
                opened.withLock { $0 += 1 }
                return AsyncStream<Void> { $0.finish() }
            },
            read: { _ in
                reads.withLock { $0 += 1 }
                throw TrailError(code: .capabilityUnavailable, message: "No rotation lock.")
            }
        )
        let bodies = try await Self.run(descriptor, deviceID: deviceID)
        defer { bodies.stop() }

        try await eventually { bodies.count == 1 }
        try await Task.sleep(for: .milliseconds(1_300))
        #expect(bodies.count == 1)
        #expect(reads.withLock { $0 } == 1)
        #expect(opened.withLock { $0 } == 0)
        let body = try #require(bodies.last)
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["state"] as? String == "unavailable")
    }

    @Test("The locked-Runner poll exception names the rotation lock")
    func pollExceptionNamesTheTopic() {
        #expect(ObservationPollExceptions.androidLockedRunner.topics.contains("rotationLock"))
    }

    @Test("The wire state carries the turns only while locked")
    func wireState() throws {
        let deviceID = try DeviceID(namespace: .androidDevice, nativeIdentifier: "TESTSERIAL01")
        let automatic = try Self.response(deviceID, DeviceRotationLock(automatic: true, changedByTrail: false, lockedTurns: nil))
        #expect(automatic.state.lockedTurns == nil)
        let locked = try Self.response(deviceID, DeviceRotationLock(automatic: false, changedByTrail: true, lockedTurns: 2))
        #expect(locked.state.automatic == false)
        #expect(locked.state.changedByTrail)
        #expect(locked.state.lockedTurns == 2)
    }

    // MARK: Support

    private static func descriptor(
        signals: @escaping @Sendable (DeviceID) async throws -> AsyncStream<Void>,
        read: @escaping @Sendable (DeviceID) async throws -> Components.Schemas.DeviceRotationLockResponse
    ) -> ObservationTopicDescriptor {
        ObservationTopicRegistry.rotationLock(
            signals: signals,
            recoveries: { AsyncStream { $0.finish() } },
            read: read
        )
    }

    private static func response(
        _ deviceID: DeviceID,
        _ state: DeviceRotationLock
    ) throws -> Components.Schemas.DeviceRotationLockResponse {
        try DaemonWireMapper.deviceRotationLock(
            DeviceRotationLockObservation(deviceID: deviceID, sessionID: "session-1", generation: 1, state: state),
            correlationID: "observation",
            protocolVersion: .current
        )
    }

    private static func run(_ descriptor: ObservationTopicDescriptor, deviceID: DeviceID) async throws -> FeedBodies {
        let feed = try await descriptor.makeFeed(
            ObservationKey(topic: "rotationLock", deviceID: deviceID),
            ObservationClientIdentity(kind: "test", instanceID: "rotation-lock")
        )
        let bodies = FeedBodies()
        bodies.start(Task {
            try await feed.run { body in bodies.append(body) }
        })
        return bodies
    }

    /// The `data.state` of an available reading.
    private static func state(_ body: Data?) throws -> [String: Any] {
        let body = try #require(body)
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["state"] as? String == "available")
        let data = try #require(object["data"] as? [String: Any])
        return try #require(data["state"] as? [String: Any])
    }
}

private func eventually(_ condition: @Sendable () -> Bool) async throws {
    while !condition() {
        try await Task.sleep(for: .milliseconds(5))
    }
}

private final class FeedBodies: Sendable {
    private let state = Mutex((bodies: [Data](), task: Task<Void, any Error>?.none))

    func start(_ task: Task<Void, any Error>) {
        state.withLock { $0.task = task }
    }

    func append(_ body: Data) {
        state.withLock { $0.bodies.append(body) }
    }

    func stop() {
        state.withLock { $0.task }?.cancel()
    }

    var count: Int { state.withLock { $0.bodies.count } }
    var last: Data? { state.withLock { $0.bodies.last } }
}
