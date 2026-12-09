import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailDaemon

@Suite("Permissions observation topic", .timeLimit(.minutes(1)))
struct PermissionsObservationTopicTests {
    @Test("The topic is registered as a device state topic")
    func registered() throws {
        let registry = ObservationTopicRegistry.standard(application: try Self.makeApplication().application)
        let descriptor = try #require(registry.descriptor(named: "permissions"))
        #expect(descriptor.topicClass == .state)
        #expect(descriptor.scope == .device)
    }

    @Test("A missing, malformed or extra parameter, or no device, refuses the subscription")
    func refusesBadKeys() async throws {
        let (application, deviceID) = try Self.makeApplication()
        let descriptor = try #require(
            ObservationTopicRegistry.permissionTopics(application: application).first
        )
        let client = ObservationClientIdentity(kind: "test", instanceID: "permissions")
        let refused: [ObservationKey] = [
            ObservationKey(topic: "permissions", deviceID: deviceID),
            ObservationKey(topic: "permissions", deviceID: deviceID, parameters: ["applicationId": ""]),
            ObservationKey(topic: "permissions", deviceID: deviceID, parameters: ["applicationId": "not an id"]),
            ObservationKey(
                topic: "permissions",
                deviceID: deviceID,
                parameters: ["applicationId": "com.trail.sample", "intervalMs": "100"]
            ),
            ObservationKey(topic: "permissions", parameters: ["applicationId": "com.trail.sample"]),
        ]
        for key in refused {
            await #expect(throws: TrailError.self) {
                _ = try await descriptor.makeFeed(key, client)
            }
        }
    }

    @Test("A device whose provider cannot list permissions is an unavailable reading, not an end")
    func unavailableReading() async throws {
        let (application, deviceID) = try Self.makeApplication()
        let descriptor = try #require(
            ObservationTopicRegistry.permissionTopics(application: application).first
        )
        let feed = try await descriptor.makeFeed(
            ObservationKey(topic: "permissions", deviceID: deviceID, parameters: ["applicationId": "com.trail.sample"]),
            ObservationClientIdentity(kind: "test", instanceID: "permissions")
        )
        let first = FirstBody()
        let running = Task {
            try await feed.run { body in first.keep(body) }
        }
        defer { running.cancel() }
        let body = await first.value()
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["state"] as? String == "unavailable")
        #expect(object["error"] is [String: Any])
    }

    private static func makeApplication() throws -> (application: DaemonApplication, deviceID: DeviceID) {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: UUID().uuidString)
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Permissions iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: UUID().uuidString,
            observedMonotonicNanoseconds: 1
        )
        let clock = FakeRuntimeClock(now: 1_000)
        let service = try DaemonRuntimeService(
            daemonBootID: UUID().uuidString,
            adapters: [FakeSessionAdapter(devices: [device])],
            clock: clock,
            idGenerator: FakeIDGenerator()
        )
        return (DaemonApplication(runtimeService: service, screenStreamClock: clock), deviceID)
    }
}

/// The first body a feed emits, awaited.
private final class FirstBody: Sendable {
    private struct State {
        var body: Data?
        var waiters: [CheckedContinuation<Data, Never>] = []
    }

    private let state = Mutex(State())

    func keep(_ body: Data) {
        let waiters = state.withLock { state -> [CheckedContinuation<Data, Never>] in
            guard state.body == nil else { return [] }
            state.body = body
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(returning: body) }
    }

    func value() async -> Data {
        await withCheckedContinuation { continuation in
            let body = state.withLock { state -> Data? in
                if let body = state.body { return body }
                state.waiters.append(continuation)
                return nil
            }
            if let body { continuation.resume(returning: body) }
        }
    }
}
