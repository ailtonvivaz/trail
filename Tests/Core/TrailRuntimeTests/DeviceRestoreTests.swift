import Foundation
import Synchronization
import Testing
@testable import TrailRuntime

/// What Trail changed on a device is written before the change and undone by the Runtime.
@Suite("Device restore ledger")
struct DeviceRestoreTests {
    // MARK: Moments

    @Test("Each moment picks its own entries")
    func momentsPickTheirEntries() {
        let me = "me"
        func entry(owner: String, lifetime: DeviceRestoreLifetime, session: String) -> DeviceRestoreEntry {
            DeviceRestoreEntry(
                key: .clipboardText,
                original: Data("x".utf8),
                lifetime: lifetime,
                owner: owner,
                sessionID: session,
                recordedAt: Date(timeIntervalSince1970: 1)
            )
        }
        let ownSession = entry(owner: me, lifetime: .session, session: "s1")
        let ownEarlier = entry(owner: me, lifetime: .session, session: "s0")
        let ownDaemon = entry(owner: me, lifetime: .daemon, session: "s0")
        let deadDaemon = entry(owner: "dead", lifetime: .daemon, session: "s9")

        let acquisition = DeviceRestoreMoment.acquisition(sessionID: "s1")
        #expect(acquisition.applies(to: deadDaemon, processOwner: me))
        #expect(acquisition.applies(to: ownEarlier, processOwner: me))
        #expect(!acquisition.applies(to: ownSession, processOwner: me))
        #expect(!acquisition.applies(to: ownDaemon, processOwner: me))

        let end = DeviceRestoreMoment.sessionEnd(sessionID: "s1")
        #expect(end.applies(to: ownSession, processOwner: me))
        #expect(!end.applies(to: ownEarlier, processOwner: me))
        #expect(!end.applies(to: ownDaemon, processOwner: me))
        #expect(!end.applies(to: deadDaemon, processOwner: me))

        let shutdown = DeviceRestoreMoment.runtimeShutdown
        #expect(shutdown.applies(to: ownSession, processOwner: me))
        #expect(shutdown.applies(to: ownDaemon, processOwner: me))
        #expect(!shutdown.applies(to: deadDaemon, processOwner: me))
    }

    // MARK: Ledgers

    @Test("The ledger keeps the first original of a key")
    func firstOriginalWins() throws {
        let device = try Self.deviceID("ledger-first")
        let (file, directory) = Self.fileLedger()
        defer { try? FileManager.default.removeItem(at: directory) }
        for ledger in [InMemoryDeviceRestoreLedger() as any DeviceRestoreLedger, file] {
            try ledger.record(Self.entry(.locationSimulation, original: "first"), for: device)
            try ledger.record(Self.entry(.locationSimulation, original: "second"), for: device)
            try ledger.record(Self.entry(.clipboardText, original: "clip"), for: device)
            let entries = try ledger.entries(for: device)
            #expect(entries.count == 2)
            #expect(entries.first { $0.key == .locationSimulation }?.original == Data("first".utf8))
            try ledger.remove(.locationSimulation, for: device)
            #expect(try ledger.entries(for: device).map(\.key) == [.clipboardText])
        }
    }

    @Test("The file ledger survives a restart, is private to the user and is named by a hash")
    func fileLedgerPersists() throws {
        let (ledger, directory) = Self.fileLedger()
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = try Self.deviceID("Pixel_Physical")
        let other = try Self.deviceID("Other")
        try ledger.record(Self.entry(.clipboardText, original: "before"), for: device)

        // A new instance on the same directory is the daemon that started afterwards.
        let reopened = FileDeviceRestoreLedger(directory: directory)
        #expect(try reopened.entries(for: device).map(\.original) == [Data("before".utf8)])
        #expect(try reopened.entries(for: other).isEmpty)

        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(files.count == 1)
        #expect(!files[0].contains("Pixel"))
        let file = directory.appendingPathComponent(files[0]).path
        let filePermissions = try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int
        let directoryPermissions = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
        #expect(filePermissions == 0o600)
        #expect(directoryPermissions == 0o700)

        try reopened.remove(.clipboardText, for: device)
        #expect(try reopened.entries(for: device).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        // Removing what is not there is not an error.
        try reopened.remove(.clipboardText, for: device)
    }

    @Test("A corrupt ledger file is set aside, never deleted, and the ledger starts empty")
    func corruptFileIsQuarantined() throws {
        let (ledger, directory) = Self.fileLedger()
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = try Self.deviceID("corrupt")
        try ledger.record(Self.entry(.clipboardText, original: "a"), for: device)
        let file = try #require(try FileManager.default.contentsOfDirectory(atPath: directory.path).first)
        try Data("not json".utf8).write(to: directory.appendingPathComponent(file))
        #expect(try ledger.entries(for: device).isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let quarantined = try #require(names.first { $0.contains(".corrupt-") })
        #expect(try Data(contentsOf: directory.appendingPathComponent(quarantined)) == Data("not json".utf8))
        try ledger.record(Self.entry(.clipboardText, original: "b"), for: device)
        #expect(try ledger.entries(for: device).map(\.original) == [Data("b".utf8)])
    }

    @Test("A read error other than a missing file fails record and remove without touching the file")
    func readErrorDoesNotOverwritePendingEntries() throws {
        let (ledger, directory) = Self.fileLedger()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let device = try Self.deviceID("unreadable")
        try ledger.record(Self.entry(.clipboardText, original: "a"), for: device)
        let file = try #require(try FileManager.default.contentsOfDirectory(atPath: directory.path).first)
        let fileURL = directory.appendingPathComponent(file)
        let before = try Data(contentsOf: fileURL)
        // An unreadable file (not a missing one).
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path) }
        guard (try? Data(contentsOf: fileURL)) == nil else { return }  // e.g. running as root

        #expect(throws: (any Error).self) { try ledger.entries(for: device) }
        #expect(throws: (any Error).self) {
            try ledger.record(Self.entry(.locationSimulation, original: "b"), for: device)
        }
        #expect(throws: (any Error).self) { try ledger.remove(.clipboardText, for: device) }

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        #expect(try Data(contentsOf: fileURL) == before)
        #expect(try ledger.entries(for: device).map(\.original) == [Data("a".utf8)])
    }

    // MARK: Lifecycle through the Runtime

    @Test("A Session's change is undone when the Session ends")
    func undoneAtSessionEnd() async throws {
        let fixture = try RestoreFixture()
        try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("end")
        ) { access in
            try await access.recordRestore(.locationSimulation, original: "Paris")
            // Written before the change: the ledger already has it.
            #expect(try fixture.ledger.entries(for: fixture.device.deviceID).count == 1)
        }
        await fixture.runtime.invalidateSession(
            deviceID: fixture.device.deviceID,
            reason: TrailError(code: .sessionStale, message: "Ended by the test.")
        )
        // The next Session waits for the retirement, so the undo has run when it opens.
        try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("end-next")
        ) { _ in }
        #expect(fixture.connections.restoredKeys == [.locationSimulation])
        #expect(try fixture.ledger.entries(for: fixture.device.deviceID).isEmpty)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A `.daemon` entry outlives the Session and goes when the daemon stops")
    func daemonLifetimeGoesAtShutdown() async throws {
        let fixture = try RestoreFixture()
        try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("daemon")
        ) { access in
            try await access.recordRestore(
                .screenReaderTalkBack,
                original: ["enabled": true],
                lifetime: .daemon
            )
        }
        await fixture.runtime.invalidateSession(
            deviceID: fixture.device.deviceID,
            reason: TrailError(code: .sessionStale, message: "Ended by the test.")
        )
        try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("daemon-next")
        ) { _ in }
        // Another Session did not undo it.
        #expect(fixture.connections.restoredKeys.isEmpty)
        #expect(try fixture.ledger.entries(for: fixture.device.deviceID).count == 1)

        _ = await fixture.runtime.shutdown()
        #expect(fixture.connections.restoredKeys == [.screenReaderTalkBack])
        #expect(try fixture.ledger.entries(for: fixture.device.deviceID).isEmpty)
    }

    @Test("What a dead daemon left is undone before the new Session is used")
    func deadDaemonEntriesAreUndoneAtAcquisition() async throws {
        let fixture = try RestoreFixture()
        try fixture.ledger.record(
            DeviceRestoreEntry(
                key: .accessibilityReduceMotion,
                original: Data("false".utf8),
                lifetime: .session,
                owner: "a-daemon-that-died",
                sessionID: "old-session",
                recordedAt: Date(timeIntervalSince1970: 10)
            ),
            for: fixture.device.deviceID
        )
        try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("acquisition")
        ) { _ in
            // Already undone when the Session is handed out.
            #expect(fixture.connections.restoredKeys == [.accessibilityReduceMotion])
            #expect((try? fixture.ledger.entries(for: fixture.device.deviceID))?.isEmpty == true)
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("A failed undo stays in the ledger, shows as restore_pending and is retried")
    func failedUndoStaysAndIsRetried() async throws {
        let fixture = try RestoreFixture(failingRestores: 1)
        try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("fail")
        ) { access in
            try await access.recordRestore(.clipboardText, original: "secret clipboard")
        }
        await fixture.runtime.invalidateSession(
            deviceID: fixture.device.deviceID,
            reason: TrailError(code: .sessionStale, message: "Ended by the test.")
        )
        // The next Session acquires and retries what the first could not undo.
        let diagnostics = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("fail-next")
        ) { _ in
            await fixture.runtime.discoverDevices().diagnostics
        }
        // The first attempt failed (session end) and the acquisition then succeeded.
        #expect(fixture.connections.restoredKeys == [.clipboardText])
        #expect(try fixture.ledger.entries(for: fixture.device.deviceID).isEmpty)
        #expect(diagnostics.allSatisfy { $0.code != "restore_pending" })
        _ = await fixture.runtime.shutdown()
    }

    @Test("A restore that keeps failing is reported as restore_pending without the saved value")
    func persistentFailureIsReported() async throws {
        let fixture = try RestoreFixture(failingRestores: Int.max)
        try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("pending")
        ) { access in
            try await access.recordRestore(.clipboardText, original: "secret clipboard")
        }
        await fixture.runtime.invalidateSession(
            deviceID: fixture.device.deviceID,
            reason: TrailError(code: .sessionStale, message: "Ended by the test.")
        )
        // The next Session retires the failed one, tries at acquisition and fails again.
        let reported = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("pending-next")
        ) { _ in
            await fixture.runtime.discoverDevices().diagnostics
        }
        let pending = try #require(reported.first { $0.code == "restore_pending" })
        #expect(pending.fields.contains(.init(key: "restoreKey", value: "clipboard.text")))
        #expect(!pending.message.contains("secret"))
        #expect(!pending.fields.contains { $0.value.contains("secret") })
        #expect(try fixture.ledger.entries(for: fixture.device.deviceID).count == 1)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A leftover simulated location that cannot be cleared is reported by name and stays in the ledger")
    func lingeringLocationSimulationIsReported() async throws {
        let fixture = try RestoreFixture(failingRestores: Int.max)
        try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("loc")
        ) { access in
            try await access.recordRestore(.locationSimulation, original: "x")
        }
        await fixture.runtime.invalidateSession(
            deviceID: fixture.device.deviceID,
            reason: TrailError(code: .sessionStale, message: "Ended by the test.")
        )
        let reported = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("loc-next")
        ) { _ in
            await fixture.runtime.discoverDevices().diagnostics
        }
        let active = try #require(reported.first { $0.code == "ios_device_location_simulation_active" })
        #expect(active.fields.contains(.init(key: "restoreKey", value: "location.simulation")))
        #expect(try fixture.ledger.entries(for: fixture.device.deviceID).count == 1)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A ledger that cannot be written aborts the change")
    func writeFailureAbortsTheChange() async throws {
        let fixture = try RestoreFixture(ledger: ThrowingLedger())
        await #expect {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try fixture.owner("write-fail")
            ) { access in
                try await access.recordRestore(.clipboardText, original: "x")
            }
        } throws: { error in
            (error as? TrailError)?.code == .internal
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("A connection that cannot restore refuses a record and is never touched by the ledger")
    func connectionWithoutRestoreIsUnchanged() async throws {
        let ledger = InMemoryDeviceRestoreLedger()
        let fixture = try RestoreFixture(ledger: ledger, conformsToRestoring: false)
        // A stale entry for this device must not be run against a connection that cannot undo it.
        try ledger.record(Self.entry(.clipboardText, original: "stale"), for: fixture.device.deviceID)
        await #expect {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try fixture.owner("plain")
            ) { access in
                try await access.recordRestore(.locationSimulation, original: "x")
            }
        } throws: { error in
            (error as? TrailError)?.code == .capabilityUnavailable
        }
        #expect(try ledger.entries(for: fixture.device.deviceID).map(\.key) == [.clipboardText])
        _ = await fixture.runtime.shutdown()
    }

    @Test("The provider forgets an entry it undid itself")
    func forgetRemovesTheEntry() async throws {
        let fixture = try RestoreFixture()
        try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("forget")
        ) { access in
            try await access.recordRestore(.locationSimulation, original: "Paris")
            try await access.forgetRestore(.locationSimulation)
            #expect(try fixture.ledger.entries(for: fixture.device.deviceID).isEmpty)
        }
        _ = await fixture.runtime.shutdown()
        #expect(fixture.connections.restoredKeys.isEmpty)
    }

    // MARK: Helpers

    private static func deviceID(_ name: String) throws -> DeviceID {
        try DeviceID(namespace: .androidEmulator, nativeIdentifier: name)
    }

    private static func entry(_ key: DeviceRestoreKey, original: String) -> DeviceRestoreEntry {
        DeviceRestoreEntry(
            key: key,
            original: Data(original.utf8),
            lifetime: .session,
            owner: DeviceRestoreProcess.owner,
            sessionID: "session",
            recordedAt: Date(timeIntervalSince1970: 100)
        )
    }

    private static func fileLedger() -> (ledger: FileDeviceRestoreLedger, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-restore-\(UUID().uuidString)", isDirectory: true)
        return (FileDeviceRestoreLedger(directory: directory), directory)
    }
}

// MARK: - Fakes

private final class RestoreConnections: Sendable {
    private let restored = Mutex<[DeviceRestoreKey]>([])
    private let failuresLeft: Mutex<Int>

    init(failingRestores: Int) {
        failuresLeft = Mutex(failingRestores)
    }

    var restoredKeys: [DeviceRestoreKey] { restored.withLock { $0 } }

    func restore(_ entry: DeviceRestoreEntry) throws {
        let fail = failuresLeft.withLock { left -> Bool in
            guard left > 0 else { return false }
            if left != Int.max { left -= 1 }
            return true
        }
        if fail {
            throw TrailError(code: .deviceNotReady, message: "The device did not answer.")
        }
        restored.withLock { $0.append(entry.key) }
    }
}

private struct RestoringConnection: DeviceRestoring {
    let connections: RestoreConnections
    func ping() async throws {}
    func restore(_ entry: DeviceRestoreEntry) async throws { try connections.restore(entry) }
    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
}

private struct NonRestoringConnection: DeviceSessionConnection {
    func ping() async throws {}
    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
}

private struct ThrowingLedger: DeviceRestoreLedger {
    func record(_: DeviceRestoreEntry, for _: DeviceID) throws {
        throw TrailError(code: .internal, message: "Disk full.")
    }
    func entries(for _: DeviceID) throws -> [DeviceRestoreEntry] { [] }
    func remove(_: DeviceRestoreKey, for _: DeviceID) throws {}
}

private struct RestoreAdapter: SessionAdapter {
    let adapterID = "restore-adapter"
    let namespace = DeviceNamespace.androidEmulator
    let device: DeviceDescriptor
    let connections: RestoreConnections
    let conformsToRestoring: Bool

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Unexpected restore device.")
        }
        return device
    }

    func createSession(
        for _: DeviceDescriptor,
        token _: GenerationToken,
        policy _: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        conformsToRestoring
            ? RestoringConnection(connections: connections)
            : NonRestoringConnection()
    }

    func recoverSessionAbsence(for _: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

private struct RestoreFixture {
    let device: DeviceDescriptor
    let runtime: RuntimeCoordinator
    let ledger: any DeviceRestoreLedger
    let connections: RestoreConnections

    init(
        failingRestores: Int = 0,
        ledger: any DeviceRestoreLedger = InMemoryDeviceRestoreLedger(),
        conformsToRestoring: Bool = true
    ) throws {
        device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .androidEmulator, nativeIdentifier: "restore"),
            platform: .android,
            environment: .emulator,
            name: "Restore Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-restore",
            observedMonotonicNanoseconds: 1
        )
        self.ledger = ledger
        connections = RestoreConnections(failingRestores: failingRestores)
        runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-restore",
            adapters: [RestoreAdapter(
                device: device,
                connections: connections,
                conformsToRestoring: conformsToRestoring
            )],
            restoreLedger: ledger
        )
    }

    func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "restore-\(suffix)",
            operation: "device.restore",
            correlationID: "correlation-\(suffix)"
        )
    }
}
