import Foundation
import Testing
import TrailAPITypes
@testable import TrailDaemon

@Suite("deviceLock observation memory")
struct DeviceLockObservationMemoryTests {
    @Test("a probe that differs only in per-read measurements answers the value already emitted")
    func unchangedDeviceRepeatsTheEmittedValue() {
        let memory = DeviceLockObservationMemory(observerClientInstanceID: Self.observer)
        let first = Self.probe(roundTrip: 3.2, idleSince: nil, observerOwner: "o-1", acquired: 10)
        let second = Self.probe(roundTrip: 7.9, idleSince: 99, observerOwner: "o-2", acquired: 20)

        #expect(memory.settle(first) == first)
        #expect(memory.settle(second) == first)
    }

    @Test("a lock change, or another client's ownership, is a new value")
    func realChangesAreEmitted() {
        let memory = DeviceLockObservationMemory(observerClientInstanceID: Self.observer)
        let unlocked = Self.probe(roundTrip: 3, idleSince: nil, observerOwner: "o-1", acquired: 10)
        _ = memory.settle(unlocked)

        let locked = Self.probe(lock: .locked, roundTrip: 4, idleSince: nil, observerOwner: "o-2", acquired: 20)
        #expect(memory.settle(locked) == locked)

        let shared = Self.probe(
            lock: .locked,
            roundTrip: 5,
            idleSince: nil,
            observerOwner: "o-3",
            acquired: 30,
            otherOwners: [Self.owner(id: "desktop-1", instance: "desktop", acquired: 25)]
        )
        #expect(memory.settle(shared) == shared)
    }

    // MARK: Helpers

    private static let observer = "traild-observations"

    private static func owner(id: String, instance: String, acquired: Int) -> Components.Schemas.SessionOwner {
        .init(
            ownerId: id,
            clientKind: instance == observer ? .unknown : .desktop,
            clientInstanceId: instance,
            operation: "session.probe",
            correlationId: "observation-device-lock",
            acquiredMonotonicNanoseconds: acquired
        )
    }

    private static func probe(
        lock: Components.Schemas.DeviceLockState = .unlocked,
        roundTrip: Double,
        idleSince: Int?,
        observerOwner: String,
        acquired: Int,
        otherOwners: [Components.Schemas.SessionOwner] = []
    ) -> Components.Schemas.SessionProbeResponse {
        let owners = [owner(id: observerOwner, instance: observer, acquired: acquired)] + otherOwners
        return .init(
            session: .init(
                deviceId: "ios-simulator:7639d677-0000-4000-8000-000000000001",
                sessionId: "session-1",
                daemonBootId: "boot",
                generation: 1,
                state: .ready,
                readiness: .ready,
                owners: owners,
                claims: [],
                refcount: owners.count,
                health: .healthy,
                createdMonotonicNanoseconds: 1,
                idleSinceMonotonicNanoseconds: idleSince,
                staleReleaseCount: 0
            ),
            released: true,
            roundTripMilliseconds: roundTrip,
            deviceLock: lock,
            metadata: .init(
                protocolVersion: .init(major: 0, minor: 1),
                correlationId: "observation"
            )
        )
    }
}
