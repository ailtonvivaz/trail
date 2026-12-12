import Foundation
import HTTPTypes
import Testing
@testable import TrailDaemon
@testable import TrailRuntime

@Suite struct DeviceDriverPresenceTests {
    private let device = try! DeviceID(namespace: .iOSSimulator, nativeIdentifier: "AAAA")
    private let other = try! DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel")
    private let second: UInt64 = 1_000_000_000

    private func owner(
        _ instanceID: String,
        kind: SessionClientKind = .cli,
        name: String? = nil,
        at acquired: UInt64 = 0,
        operation: String = "input.tap"
    ) -> SessionOwnerSnapshot {
        SessionOwnerSnapshot(
            ownerID: "owner-\(instanceID)-\(acquired)",
            clientKind: kind,
            clientInstanceID: instanceID,
            operation: operation,
            correlationID: "corr",
            acquiredMonotonicNanoseconds: acquired,
            clientName: name
        )
    }

    private func session(_ deviceID: DeviceID, _ owners: [SessionOwnerSnapshot]) -> SessionSnapshot {
        SessionSnapshot(
            deviceID: deviceID,
            sessionID: "session-\(deviceID.rawValue)",
            daemonBootID: "boot",
            generation: 1,
            bootIdentity: nil,
            state: .ready,
            readiness: .ready,
            owners: owners,
            claims: [],
            refcount: owners.count,
            health: .healthy,
            createdMonotonicNanoseconds: 0,
            idleSinceMonotonicNanoseconds: nil,
            lastFailure: nil,
            staleReleaseCount: 0
        )
    }

    @Test func clientsWithALeaseArePresentOldestFirst() {
        var presence = DeviceDriverPresence()
        let changed = presence.apply([
            session(device, [
                owner("cli-claude-s1", name: "Claude Code", at: 5 * second),
                owner("desktop-1", kind: .desktop, name: "Trail · lane", at: 2 * second, operation: "screen.stream"),
            ]),
        ], now: 6 * second)
        #expect(changed == [device])
        let drivers = presence.drivers(for: device)
        #expect(drivers.map(\.author.instanceID) == ["desktop-1", "cli-claude-s1"])
        #expect(drivers.allSatisfy { $0.active })
        #expect(drivers.last?.author.name == "Claude Code")
        #expect(presence.drivers(for: other).isEmpty)
    }

    @Test func theDaemonsOwnAndTestOwnersNeverCount() {
        var presence = DeviceDriverPresence()
        let changed = presence.apply([
            session(device, [
                owner("traild-observations", kind: .daemon),
                owner("traild-crash-capture", kind: .daemon),
                owner("test-1", kind: .test),
                owner("legacy", kind: .unknown),
            ]),
        ], now: second)
        #expect(changed.isEmpty)
        #expect(presence.drivers(for: device).isEmpty)
        #expect(presence.nextDeadline() == nil)
    }

    @Test func severalLeasesOfOneClientAreOneEntry() {
        var presence = DeviceDriverPresence()
        _ = presence.apply([
            session(device, [
                owner("mcp-1", kind: .mcp, name: "Codex", at: 3 * second),
                owner("mcp-1", kind: .mcp, at: 1 * second, operation: "screen.image"),
            ]),
        ], now: 4 * second)
        let drivers = presence.drivers(for: device)
        #expect(drivers.count == 1)
        #expect(drivers.first?.sinceMonotonicNanoseconds == 1 * second)
        #expect(drivers.first?.author.name == "Codex")
    }

    @Test func aClientStaysFifteenSecondsAfterItsLastLease() {
        var presence = DeviceDriverPresence()
        _ = presence.apply([session(device, [owner("cli-claude-s1", name: "Claude Code", at: second)])], now: second)

        // The command ended: the Session has no owner left, or no Session at all.
        let released = presence.apply([], now: 2 * second)
        #expect(released == [device])
        #expect(presence.drivers(for: device).map(\.active) == [false])
        #expect(presence.nextDeadline() == 2 * second + DeviceDriverPresence.grace)

        // Nothing changes before the deadline.
        #expect(presence.expire(now: 2 * second + DeviceDriverPresence.grace - 1).isEmpty)
        #expect(presence.drivers(for: device).count == 1)

        #expect(presence.expire(now: 2 * second + DeviceDriverPresence.grace) == [device])
        #expect(presence.drivers(for: device).isEmpty)
        #expect(presence.nextDeadline() == nil)
    }

    @Test func comingBackWithinTheGraceKeepsThePresenceAndItsStart() {
        var presence = DeviceDriverPresence()
        _ = presence.apply([session(device, [owner("cli-claude-s1", at: second)])], now: second)
        _ = presence.apply([], now: 2 * second)
        let back = presence.apply([session(device, [owner("cli-claude-s1", at: 10 * second)])], now: 10 * second)
        #expect(back == [device])
        let drivers = presence.drivers(for: device)
        #expect(drivers.map(\.active) == [true])
        #expect(drivers.first?.sinceMonotonicNanoseconds == second)
        #expect(presence.nextDeadline() == nil)
    }

    @Test func anUnchangedSnapshotChangesNothing() {
        var presence = DeviceDriverPresence()
        let snapshots = [session(device, [owner("cli-1", at: second)])]
        _ = presence.apply(snapshots, now: second)
        #expect(presence.apply(snapshots, now: 3 * second).isEmpty)
    }

    @Test func aNameLearnedLaterReplacesNone() {
        var presence = DeviceDriverPresence()
        _ = presence.apply([session(device, [owner("mcp-1", kind: .mcp, at: second)])], now: second)
        let named = presence.apply(
            [session(device, [owner("mcp-1", kind: .mcp, name: "Claude Code", at: 4 * second)])],
            now: 4 * second
        )
        #expect(named == [device])
        #expect(presence.drivers(for: device).first?.author.name == "Claude Code")
    }

    private func change(
        _ kind: SessionLeaseChange.Kind,
        _ instanceID: String,
        lease: String,
        clientKind: SessionClientKind = .cli,
        name: String? = nil,
        at time: UInt64
    ) -> SessionLeaseChange {
        var leaseOwner = owner(instanceID, kind: clientKind, name: name, at: time)
        leaseOwner.leaseID = lease
        return SessionLeaseChange(
            kind: kind,
            deviceID: device,
            leaseID: lease,
            owner: leaseOwner,
            timestampMonotonicNanoseconds: time
        )
    }

    @Test func aLeaseTakenAndLetGoBetweenReadsStillShowsItsClient() {
        var presence = DeviceDriverPresence()
        _ = presence.apply([], now: 0)
        #expect(presence.record(change(.acquired, "cli-gemini-pid-9", lease: "l1", name: "Gemini CLI", at: second),
                                now: second) == [device])
        #expect(presence.record(change(.released, "cli-gemini-pid-9", lease: "l1", at: second + 5),
                                now: second + 5) == [device])
        let drivers = presence.drivers(for: device)
        #expect(drivers.map(\.author.name) == ["Gemini CLI"])
        #expect(drivers.map(\.active) == [false])
        #expect(presence.nextDeadline() == second + 5 + DeviceDriverPresence.grace)
    }

    @Test func aClientIsActiveUntilItsLastLeaseEnds() {
        var presence = DeviceDriverPresence()
        _ = presence.record(change(.acquired, "mcp-1", lease: "a", clientKind: .mcp, at: second), now: second)
        _ = presence.record(change(.acquired, "mcp-1", lease: "b", clientKind: .mcp, at: 2 * second), now: 2 * second)
        #expect(presence.record(change(.released, "mcp-1", lease: "a", clientKind: .mcp, at: 3 * second),
                                now: 3 * second).isEmpty)
        #expect(presence.drivers(for: device).map(\.active) == [true])
        _ = presence.record(change(.released, "mcp-1", lease: "b", clientKind: .mcp, at: 4 * second), now: 4 * second)
        #expect(presence.drivers(for: device).map(\.active) == [false])
    }

    @Test func aSeededLeaseEndsByItsChange() {
        var presence = DeviceDriverPresence()
        var seeded = owner("desktop-1", kind: .desktop, at: second)
        seeded.leaseID = "l7"
        _ = presence.apply([session(device, [seeded])], now: second)
        // Taken again while the Sessions were read: nothing changes.
        #expect(presence.record(change(.acquired, "desktop-1", lease: "l7", clientKind: .desktop, at: second),
                                now: 2 * second).isEmpty)
        _ = presence.record(change(.released, "desktop-1", lease: "l7", clientKind: .desktop, at: 3 * second),
                            now: 3 * second)
        #expect(presence.drivers(for: device).map(\.active) == [false])
    }

    @Test func theDaemonsOwnLeaseChangesNeverCount() {
        var presence = DeviceDriverPresence()
        #expect(presence.record(change(.acquired, "traild-observations", lease: "d", clientKind: .daemon, at: 1),
                                now: 1).isEmpty)
        #expect(presence.drivers(for: device).isEmpty)
    }

    @Test func wireCarriesClientActiveAndSince() {
        var presence = DeviceDriverPresence()
        _ = presence.apply([session(device, [owner("cli-1", name: "Ghostty", at: 7)])], now: 8)
        let holder = DeviceControlHolder(
            clientKind: .cli,
            clientInstanceID: "cli-1",
            clientName: "Ghostty",
            active: true,
            sinceMonotonicNanoseconds: 7
        )
        let wire = DaemonWireMapper.deviceDrivers(
            presence.drivers(for: device),
            controller: holder,
            deviceID: device
        )
        #expect(wire.deviceId == device.rawValue)
        #expect(wire.drivers.count == 1)
        #expect(wire.drivers.first?.client.kind == .cli)
        #expect(wire.drivers.first?.client.instanceId == "cli-1")
        #expect(wire.drivers.first?.client.name == "Ghostty")
        #expect(wire.drivers.first?.active == true)
        #expect(wire.drivers.first?.sinceMonotonicNanoseconds == 7)
        #expect(wire.controller?.client.instanceId == "cli-1")
        #expect(wire.controller?.client.name == "Ghostty")
        #expect(wire.controller?.active == true)
    }

    @Test func clearGraceDropsIdleDriverImmediatelyOnTakeOver() {
        var presence = DeviceDriverPresence()
        _ = presence.apply([session(device, [owner("mcp-claude", kind: .mcp, name: "Claude Code", at: second)])], now: second)
        _ = presence.apply([], now: 2 * second)
        #expect(presence.drivers(for: device).map(\.active) == [false])
        let cleared = presence.clearGrace(for: device, instanceID: "mcp-claude")
        #expect(cleared)
        #expect(presence.drivers(for: device).isEmpty)
        #expect(presence.nextDeadline() == nil)
        let clearedAgain = presence.clearGrace(for: device, instanceID: "mcp-claude")
        #expect(!clearedAgain)
    }
}

@Suite struct DaemonClientIdentityWireTests {
    private func request(name: String?) -> HTTPRequest {
        var request = HTTPRequest(method: .post, scheme: "http", authority: "127.0.0.1:1", path: "/v0/sessions")
        if let name {
            request.headerFields[DaemonWireHeaders.clientName] = name
        }
        return request
    }

    @Test func clientNameHeaderIsPercentDecodedAndSanitized() {
        #expect(DaemonWireHeaders.clientName(in: request(name: "Trail%20%C2%B7%20lane-1")) == "Trail · lane-1")
        #expect(DaemonWireHeaders.clientName(in: request(name: "Claude%20Code")) == "Claude Code")
        #expect(DaemonWireHeaders.clientName(in: request(name: nil)) == nil)
        #expect(DaemonWireHeaders.clientName(in: request(name: "%0A%20")) == nil)
        // Not percent-decodable: shown as nothing, never an error.
        #expect(DaemonWireHeaders.clientName(in: request(name: "%E0%A4%A")) == nil)
        let long = String(repeating: "a", count: 200)
        #expect(DaemonWireHeaders.clientName(in: request(name: long))?.utf8.count == SessionClientName.maximumBytes)
    }

    @Test func aPairedDeviceIsNamedByItsPairingRecordWhateverItsHeaderSays() {
        let record = RemoteClientRecord(
            clientID: "client-1",
            deviceName: " Ada's iPhone\u{0007} ",
            deviceModel: "iPhone18,1",
            keyFingerprint: "00",
            certificateDER: Data([1]),
            pairedAt: Date(),
            lastSeenAt: nil
        )
        let paired = DaemonRemoteRequest.Caller(client: record, sourceAddress: "192.0.2.1")
        DaemonRemoteRequest.$caller.withValue(paired) {
            #expect(DaemonWireHeaders.clientName(in: request(name: "Trail%20Desktop")) == "Ada's iPhone")
            #expect(DaemonWireHeaders.clientName(in: request(name: nil)) == "Ada's iPhone")
        }
        // Pairing, before a record exists: no name, and never the header's.
        let pairing = DaemonRemoteRequest.Caller(client: nil, sourceAddress: "192.0.2.1")
        DaemonRemoteRequest.$caller.withValue(pairing) {
            #expect(DaemonWireHeaders.clientName(in: request(name: "Claude%20Code")) == nil)
        }
    }

    @Test func aClientCannotClaimTheDaemonKind() {
        #expect(throws: TrailError.self) { try DaemonWireMapper.sessionClientKind(.daemon) }
        #expect((try? DaemonWireMapper.sessionClientKind(.cli)) == .cli)
    }

    @Test func ownersKeepTheSanitizedName() throws {
        let owner = try SessionOwnerRequest(
            clientKind: .cli,
            clientInstanceID: "cli-1",
            operation: "input.tap",
            correlationID: "corr",
            clientName: " Claude\u{0007} Code "
        )
        #expect(owner.clientName == "Claude Code")
    }
}
