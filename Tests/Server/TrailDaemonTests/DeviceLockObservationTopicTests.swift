import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailAPITypes
@testable import TrailDaemon

@Suite("deviceLock observation topic", .timeLimit(.minutes(1)))
struct DeviceLockObservationTopicTests {
    @Test("A physical device is re-read on its lock change signal, not on the safety interval")
    func physicalDeviceReadsOnLockSignal() async throws {
        let lock = Mutex(Components.Schemas.DeviceLockState.locked)
        let (signals, signal) = AsyncStream<Void>.makeStream()
        let opened = Mutex<[DeviceID]>([])
        let descriptor = ObservationTopicRegistry.deviceLockTopic(
            signals: { deviceID, _ in
                opened.withLock { $0.append(deviceID) }
                return signals
            },
            recoveries: { AsyncStream<Void> { $0.finish() } },
            read: { _ in Self.probe(lock: lock.withLock { $0 }) }
        )
        let deviceID = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008150-0001")
        let feed = try await descriptor.makeFeed(
            ObservationKey(topic: ObservationTopicRegistry.deviceLockTopicName, deviceID: deviceID),
            ObservationClientIdentity(kind: "test", instanceID: "device-lock")
        )
        let (bodies, bodyContinuation) = AsyncStream<Data>.makeStream()
        let running = Task {
            try await feed.run { body in bodyContinuation.yield(body) }
        }
        defer {
            running.cancel()
            bodyContinuation.finish()
        }

        var iterator = bodies.makeAsyncIterator()
        #expect(try Self.lock(await iterator.next()) == "locked")
        #expect(opened.withLock { $0 } == [deviceID])

        // The user unlocked the device: only the signal can wake the read (the safety net is 30 s).
        lock.withLock { $0 = .unlocked }
        signal.yield()
        #expect(try Self.lock(await iterator.next()) == "unlocked")
    }

    private static func lock(_ body: Data?) throws -> String? {
        let body = try #require(body)
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["state"] as? String == "available")
        let data = try #require(object["data"] as? [String: Any])
        return data["deviceLock"] as? String
    }

    private static func probe(
        lock: Components.Schemas.DeviceLockState
    ) -> Components.Schemas.SessionProbeResponse {
        .init(
            session: .init(
                deviceId: "ios-device:00008150-0001",
                sessionId: "session-1",
                daemonBootId: "boot",
                generation: 1,
                state: .ready,
                readiness: .ready,
                owners: [],
                claims: [],
                refcount: 0,
                health: .healthy,
                createdMonotonicNanoseconds: 1,
                idleSinceMonotonicNanoseconds: nil,
                staleReleaseCount: 0
            ),
            released: true,
            roundTripMilliseconds: 1,
            deviceLock: lock,
            metadata: .init(
                protocolVersion: .init(major: 0, minor: 1),
                correlationId: "observation"
            )
        )
    }
}
