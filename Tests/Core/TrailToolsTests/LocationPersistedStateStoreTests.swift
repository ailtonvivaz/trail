import Foundation
import Testing
import TrailRuntime
@testable import TrailTools

@Suite("Location persisted state store")
struct LocationPersistedStateStoreTests {
    private func fileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-location-persisted-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("applied-v1.json")
    }

    private func entry(_ name: String) throws -> LocationPersistedStateStore.Entry {
        let coordinates = try LocationCoordinates(latitude: -23.55, longitude: -46.63)
        return .init(
            coordinates: coordinates,
            place: try LocationPlace(name: name, coordinates: coordinates),
            appliedAt: Date(timeIntervalSince1970: 1_700_000_000),
            bootIdentity: "boot-1"
        )
    }

    @Test("Saves per device and a new store reads it back")
    func persistsAndReloads() throws {
        let url = fileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let phone = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "phone")
        let sim = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "sim")
        let store = LocationPersistedStateStore(fileURL: url)
        try store.save(entry("Office"), for: phone)
        try store.save(entry("Home"), for: sim)

        let reloaded = LocationPersistedStateStore(fileURL: url)
        #expect(try reloaded.entry(for: phone) == entry("Office"))
        #expect(try reloaded.entry(for: sim) == entry("Home"))

        reloaded.remove(deviceID: phone)
        let again = LocationPersistedStateStore(fileURL: url)
        #expect(again.entry(for: phone) == nil)
        #expect(try again.entry(for: sim) == entry("Home"))
    }

    @Test("Android devices are never persisted")
    func skipsAndroid() throws {
        let url = fileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let emulator = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "emu")
        let store = LocationPersistedStateStore(fileURL: url)
        try store.save(entry("Office"), for: emulator)
        #expect(store.entry(for: emulator) == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("A corrupt file reads as empty")
    func corruptFileIsEmpty() throws {
        let url = fileURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Data("not json".utf8).write(to: url)
        let sim = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "sim")
        #expect(LocationPersistedStateStore(fileURL: url).entry(for: sim) == nil)
    }

    @Test("Device transition clears the entry; a new Session of the same device keeps it")
    func lifecycleClearing() throws {
        let url = fileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let sim = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "sim")
        let persistence = LocationPersistedStateStore(fileURL: url)
        try persistence.save(entry("Office"), for: sim)
        let applied = LocationAppliedStateStore(persistence: persistence)

        func event(
            _ to: RuntimeSessionLifecyclePhase,
            reason: RuntimeLifecycleTerminalReason? = nil
        ) -> RuntimeLifecycleEvent {
            RuntimeLifecycleEvent(
                timestampMonotonicNanoseconds: 1,
                daemonBootID: "boot",
                deviceID: sim,
                sessionID: "s",
                generation: 1,
                correlationID: "c",
                transition: .session(from: .vacant, to: to),
                terminal: reason.map { RuntimeLifecycleTerminal(reason: $0) }
            )
        }
        applied.record(event(.creating))
        applied.record(event(.retiring, reason: .idleRetentionExpired))
        #expect(persistence.entry(for: sim) != nil)
        applied.record(event(.retiring, reason: .deviceTransition))
        #expect(persistence.entry(for: sim) == nil)
    }

    @Test("An iPhone entry ends with its Session")
    func iPhoneSessionEnd() throws {
        let url = fileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let phone = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "phone")
        let persistence = LocationPersistedStateStore(fileURL: url)
        try persistence.save(entry("Office"), for: phone)
        LocationAppliedStateStore(persistence: persistence).record(
            RuntimeLifecycleEvent(
                timestampMonotonicNanoseconds: 1,
                daemonBootID: "boot",
                deviceID: phone,
                sessionID: "s",
                generation: 1,
                correlationID: "c",
                transition: .session(from: .ready, to: .closed)
            )
        )
        #expect(persistence.entry(for: phone) == nil)
    }

    @Test("A persisted point is adopted only on the boot it was applied on")
    func adoptsOnlyOnTheSameBoot() throws {
        let url = fileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let sim = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "sim")
        let persistence = LocationPersistedStateStore(fileURL: url)
        try persistence.save(entry("Office"), for: sim)
        let key = LocationAppliedStateStore.SessionKey(deviceID: sim, sessionID: "s", generation: 1)

        // Another boot (restart or erase while the daemon was down): nothing is adopted, entry dropped.
        let rebooted = LocationAppliedStateStore(persistence: persistence)
        #expect(rebooted.stateAdoptingPersisted(key: key, bootIdentity: "boot-2") == .unknown)
        #expect(persistence.entry(for: sim) == nil)

        try persistence.save(entry("Office"), for: sim)
        let same = LocationAppliedStateStore(persistence: persistence)
        guard case let .applied(.set(coordinates, provenance, _, place)) =
            same.stateAdoptingPersisted(key: key, bootIdentity: "boot-1")
        else {
            Issue.record("expected the persisted point to be adopted")
            return
        }
        #expect(coordinates == (try entry("Office")).coordinates)
        #expect(provenance == .direct)
        #expect(place?.name == "Office")
    }

    @Test("Trip steps stay in memory; the position it stops on is persisted once")
    func tripStepsAreNotPersisted() throws {
        let url = fileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let sim = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "sim")
        let persistence = LocationPersistedStateStore(fileURL: url)
        let store = LocationAppliedStateStore(persistence: persistence)
        let key = LocationAppliedStateStore.SessionKey(deviceID: sim, sessionID: "s", generation: 1)
        let first = try LocationCoordinates(latitude: 1, longitude: 1)
        let last = try LocationCoordinates(latitude: 2, longitude: 2)

        store.recordSet(first, place: nil, provenance: .trip, key: key, bootIdentity: "boot-1")
        store.recordSet(last, place: nil, provenance: .trip, key: key, bootIdentity: "boot-1")
        #expect(persistence.entry(for: sim) == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))

        store.persistCurrent(key: key, bootIdentity: "boot-1")
        #expect(persistence.entry(for: sim)?.coordinates == last)
        #expect(persistence.entry(for: sim)?.bootIdentity == "boot-1")

        // A direct set persists at once.
        let direct = try LocationCoordinates(latitude: 3, longitude: 3)
        store.recordSet(direct, place: nil, provenance: .direct, key: key, bootIdentity: "boot-1")
        #expect(persistence.entry(for: sim)?.coordinates == direct)
    }
}
