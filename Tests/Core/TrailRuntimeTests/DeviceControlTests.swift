import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport

@Suite("Single-agent device control state")
struct DeviceControlStateTests {
    private let device = try! DeviceID(namespace: .iOSSimulator, nativeIdentifier: "CTRL-1")
    private let otherDevice = try! DeviceID(namespace: .androidEmulator, nativeIdentifier: "CTRL-2")
    private let second: UInt64 = 1_000_000_000

    private func owner(
        _ instanceID: String,
        kind: SessionClientKind = .mcp,
        name: String? = nil
    ) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: kind,
            clientInstanceID: instanceID,
            operation: "input.tap",
            correlationID: "corr-\(instanceID)",
            clientName: name
        )
    }

    @Test("One agent acquires control, refreshes across calls, and blocks competing agents with holder details")
    func exclusiveAgentReservationAndConflict() throws {
        var state = DeviceControlState()
        let claude = try owner("mcp-claude", kind: .mcp, name: "Claude Code")
        let codex = try owner("cli-codex", kind: .cli, name: "Codex")

        let first = try state.beginOpening(deviceID: device, owner: claude, token: "tok-1", now: second)
        #expect(first.changed)
        #expect(first.createdNewReservation)
        #expect(state.holder(for: device, now: second) == DeviceControlHolder(
            clientKind: .mcp,
            clientInstanceID: "mcp-claude",
            clientName: "Claude Code",
            active: true,
            sinceMonotonicNanoseconds: second
        ))
        _ = state.bindLease(deviceID: device, token: "tok-1", leaseID: "lease-1", now: second)

        // Competing agent is refused with structured holder details.
        var caughtConflict: TrailError?
        do {
            _ = try state.beginOpening(deviceID: device, owner: codex, token: "tok-codex", now: 2 * second)
        } catch let error as TrailError {
            caughtConflict = error
        }
        let conflict = try #require(caughtConflict)
        #expect(conflict.code == .deviceControlConflict)
        #expect(conflict.retryable == true)
        #expect(conflict.details.filter { $0.key != "remediation" } == [
            .init(key: "deviceId", value: device.rawValue),
            .init(key: "holderInstanceId", value: "mcp-claude"),
            .init(key: "holderKind", value: "mcp"),
            .init(key: "holderActive", value: "true"),
            .init(key: "holderName", value: "Claude Code"),
        ])

        // Same agent can open a second concurrent lease cleanly.
        let secondOpen = try state.beginOpening(deviceID: device, owner: claude, token: "tok-2", now: 3 * second)
        #expect(!secondOpen.changed)
        #expect(!secondOpen.createdNewReservation)
        _ = state.bindLease(deviceID: device, token: "tok-2", leaseID: "lease-2", now: second)

        // Another device stays completely independent.
        let onOther = try state.beginOpening(deviceID: otherDevice, owner: codex, token: "tok-other", now: 4 * second)
        #expect(onOther.createdNewReservation)
        #expect(state.holder(for: otherDevice, now: 4 * second)?.clientInstanceID == "cli-codex")
    }

    @Test("Desktop, Remote, daemon, and test clients never acquire control or conflict with agents")
    func nonAgentClientsNeverBlock() throws {
        var state = DeviceControlState()
        let claude = try owner("mcp-claude", kind: .mcp, name: "Claude Code")
        let desktop = try owner("desktop-1", kind: .desktop, name: "Trail Desktop")
        let remote = try owner("remote-1", kind: .remote, name: "iPhone")
        let daemon = try owner("traild-obs", kind: .daemon, name: nil)
        let test = try owner("test-1", kind: .test, name: nil)

        for nonAgent in [desktop, remote, daemon, test] {
            let result = try state.beginOpening(deviceID: device, owner: nonAgent, token: "tok-h", now: second)
            #expect(!result.createdNewReservation)
            #expect(!result.changed)
            #expect(state.holder(for: device, now: second) == nil)
        }

        // Even while an agent holds control, Desktop and Remote open sessions without conflict.
        let acquired = try state.beginOpening(deviceID: device, owner: claude, token: "tok-c", now: 2 * second)
        #expect(acquired.createdNewReservation)
        for human in [desktop, remote] {
            let humanOpen = try state.beginOpening(deviceID: device, owner: human, token: "tok-h2", now: 3 * second)
            #expect(!humanOpen.createdNewReservation)
            #expect(!humanOpen.changed)
        }
        #expect(state.holder(for: device, now: 3 * second)?.clientInstanceID == "mcp-claude")
    }

    @Test("Inactivity grace holds for 15 seconds after the last lease closes, then expires cleanly")
    func inactivityGraceAndExpiry() throws {
        var state = DeviceControlState()
        let claude = try owner("mcp-claude", kind: .mcp, name: "Claude Code")
        let codex = try owner("cli-codex", kind: .cli, name: "Codex")

        _ = try state.beginOpening(deviceID: device, owner: claude, token: "tok-1", now: second)
        _ = state.bindLease(deviceID: device, token: "tok-1", leaseID: "lease-1", now: second)

        // Closing the last lease transitions holder to idle and arms the 15s grace deadline.
        let released = state.leaseReleased(deviceID: device, leaseID: "lease-1", now: 2 * second)
        #expect(released)
        #expect(state.holder(for: device, now: 2 * second)?.active == false)
        #expect(state.nextDeadline() == 2 * second + DeviceControlState.defaultGraceNanoseconds)

        // Competing agent is still blocked during grace.
        var graceError: TrailError?
        do {
            _ = try state.beginOpening(deviceID: device, owner: codex, token: "tok-x", now: 10 * second)
        } catch let error as TrailError {
            graceError = error
        }
        #expect(graceError?.code == .deviceControlConflict)
        #expect(graceError?.details.contains(.init(key: "holderActive", value: "false")) == true)

        // Re-entry by the same agent keeps the original sinceMonotonicNanoseconds and clears deadline.
        let refreshed = try state.beginOpening(deviceID: device, owner: claude, token: "tok-2", now: 12 * second)
        #expect(refreshed.changed)
        #expect(state.holder(for: device, now: 12 * second)?.active == true)
        #expect(state.holder(for: device, now: 12 * second)?.sinceMonotonicNanoseconds == second)
        #expect(state.nextDeadline() == nil)
        _ = state.bindLease(deviceID: device, token: "tok-2", leaseID: "lease-2", now: second)

        // Release again and expire after 15s.
        let released2 = state.leaseReleased(deviceID: device, leaseID: "lease-2", now: 20 * second)
        #expect(released2)
        let beforeExpiry = state.expire(now: 20 * second + DeviceControlState.defaultGraceNanoseconds - 1)
        #expect(beforeExpiry.isEmpty)
        let atExpiry = state.expire(now: 20 * second + DeviceControlState.defaultGraceNanoseconds)
        #expect(atExpiry == [device])
        #expect(state.holder(for: device, now: 35 * second) == nil)

        // Competing agent now acquires control immediately.
        let codexOpen = try state.beginOpening(deviceID: device, owner: codex, token: "tok-codex", now: 40 * second)
        #expect(codexOpen.createdNewReservation)
        #expect(state.holder(for: device, now: 40 * second)?.clientInstanceID == "cli-codex")
    }

    @Test("A lease released before its bind starts the owner's grace and leaves no lease nobody releases")
    func leaseReleasedBeforeItsBindLeavesNothingHeld() throws {
        var state = DeviceControlState()
        let claude = try owner("mcp-claude", kind: .mcp, name: "Claude Code")
        let codex = try owner("cli-codex", kind: .cli, name: "Codex")

        _ = try state.beginOpening(deviceID: device, owner: claude, token: "tok-1", now: second)
        // The retire released the lease between the slot's grant and the bind.
        let earlyRelease = state.leaseReleased(deviceID: device, leaseID: "lease-1", now: 2 * second)
        #expect(!earlyRelease)
        _ = state.bindLease(deviceID: device, token: "tok-1", leaseID: "lease-1", now: 3 * second)

        #expect(state.holder(for: device, now: 3 * second)?.active == false)
        #expect(state.nextDeadline() == 3 * second + DeviceControlState.defaultGraceNanoseconds)

        // Nothing keeps the device locked: after the grace another agent acquires it.
        let afterGrace = 3 * second + DeviceControlState.defaultGraceNanoseconds
        let expired = state.expire(now: afterGrace)
        #expect(expired == [device])
        let codexOpen = try state.beginOpening(deviceID: device, owner: codex, token: "tok-codex", now: afterGrace)
        #expect(codexOpen.createdNewReservation)
    }

    @Test("A release with no open pending is stale and records nothing")
    func staleReleaseRecordsNothing() throws {
        var state = DeviceControlState()
        let claude = try owner("mcp-claude", kind: .mcp, name: "Claude Code")

        _ = try state.beginOpening(deviceID: device, owner: claude, token: "tok-1", now: second)
        _ = state.bindLease(deviceID: device, token: "tok-1", leaseID: "lease-1", now: second)
        // A repeated release of the same lease (the sink and the handle both report it).
        _ = state.leaseReleased(deviceID: device, leaseID: "lease-1", now: 2 * second)
        let repeated = state.leaseReleased(deviceID: device, leaseID: "lease-1", now: 2 * second)
        #expect(!repeated)

        // A new open and its lease are not affected by the old release ids.
        _ = try state.beginOpening(deviceID: device, owner: claude, token: "tok-2", now: 3 * second)
        _ = state.bindLease(deviceID: device, token: "tok-2", leaseID: "lease-2", now: 3 * second)
        #expect(state.holder(for: device, now: 4 * second)?.active == true)
        #expect(state.nextDeadline() == nil)
    }

    @Test("Take Over clears active, pending, and grace reservations without re-arming grace or locking out agents")
    func takeOverClearsImmediatelyWithoutHumanLock() throws {
        var state = DeviceControlState()
        let claude = try owner("mcp-claude", kind: .mcp, name: "Claude Code")
        let codex = try owner("cli-codex", kind: .cli, name: "Codex")

        _ = try state.beginOpening(deviceID: device, owner: claude, token: "tok-1", now: second)
        _ = state.bindLease(deviceID: device, token: "tok-1", leaseID: "lease-1", now: second)

        // Human clicks Take Over while Claude's lease is still in flight.
        let release = state.releaseControl(deviceID: device, now: 2 * second)
        #expect(release.changed)
        #expect(release.previous?.clientInstanceID == "mcp-claude")
        #expect(state.holder(for: device, now: 2 * second) == nil)
        #expect(state.nextDeadline() == nil)

        // Releasing again is an idempotent no-op.
        let repeatRelease = state.releaseControl(deviceID: device, now: 2 * second)
        #expect(!repeatRelease.changed)
        #expect(repeatRelease.previous == nil)

        // When Claude's in-flight lease finishes later, it must NOT re-arm grace or resurrect control.
        let lateRelease = state.leaseReleased(deviceID: device, leaseID: "lease-1", now: 3 * second)
        #expect(!lateRelease)
        #expect(state.holder(for: device, now: 3 * second) == nil)
        #expect(state.nextDeadline() == nil)

        // No human lock: Codex can acquire cleanly on its next action.
        let reacquired = try state.beginOpening(deviceID: device, owner: codex, token: "tok-2", now: 4 * second)
        #expect(reacquired.createdNewReservation)
        #expect(state.holder(for: device, now: 4 * second)?.clientInstanceID == "cli-codex")
    }

    @Test("A failed session open cancels its pending reservation and leaves no ghost lock")
    func failedOpenLeavesNoGhostLock() throws {
        var state = DeviceControlState()
        let claude = try owner("mcp-claude", kind: .mcp, name: "Claude Code")
        let codex = try owner("cli-codex", kind: .cli, name: "Codex")

        _ = try state.beginOpening(deviceID: device, owner: claude, token: "tok-fail", now: second)
        #expect(state.holder(for: device, now: second)?.clientInstanceID == "mcp-claude")
        let cancelled = state.cancelOpening(
            deviceID: device,
            token: "tok-fail",
            createdNewReservation: true,
            now: 2 * second
        )
        #expect(cancelled)
        #expect(state.holder(for: device, now: 2 * second) == nil)
        #expect(state.nextDeadline() == nil)

        // Competing agent acquires cleanly right after the failed open.
        let codexOpen = try state.beginOpening(deviceID: device, owner: codex, token: "tok-ok", now: 3 * second)
        #expect(codexOpen.createdNewReservation)
    }

    @Test("Stopping the device clears any held or grace reservation")
    func deviceStoppedClearsControl() throws {
        var state = DeviceControlState()
        let claude = try owner("mcp-claude", kind: .mcp, name: "Claude Code")
        _ = try state.beginOpening(deviceID: device, owner: claude, token: "tok-1", now: second)
        _ = state.bindLease(deviceID: device, token: "tok-1", leaseID: "lease-1", now: second)
        let cleared = state.deviceStopped(deviceID: device)
        #expect(cleared)
        #expect(state.holder(for: device, now: 2 * second) == nil)
        let clearedAgain = state.deviceStopped(deviceID: device)
        #expect(!clearedAgain)
    }
}

@Suite("RuntimeCoordinator single-agent device control")
struct RuntimeCoordinatorDeviceControlTests {
    private let second: UInt64 = 1_000_000_000

    private func makeFixture() throws -> (RuntimeCoordinator, DeviceID, FakeRuntimeClock) {
        let fixture = try makeFixtureWithAdapter()
        return (fixture.0, fixture.1, fixture.2)
    }

    private func makeFixtureWithAdapter() throws -> (RuntimeCoordinator, DeviceID, FakeRuntimeClock, FakeSessionAdapter) {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "SIM-CTRL-1")
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "iPhone Control",
            runtime: "iOS 27",
            observedState: .started,
            bootIdentity: "boot-ctrl",
            observedMonotonicNanoseconds: 1
        )
        let clock = FakeRuntimeClock(now: second)
        let adapter = FakeSessionAdapter(devices: [device])
        let coordinator = try RuntimeCoordinator(
            daemonBootID: "boot-daemon",
            adapters: [adapter],
            clock: clock,
            idGenerator: FakeIDGenerator()
        )
        return (coordinator, deviceID, clock, adapter)
    }

    @Test("A restart inside the Session keeps the agent's control, so no other agent can open the device")
    func restartInSessionKeepsControl() async throws {
        let (coordinator, deviceID, _, adapter) = try makeFixtureWithAdapter()
        defer { Task { await coordinator.shutdown() } }
        await adapter.setRestartsInSession(true)

        let claude = try SessionOwnerRequest(
            clientKind: .mcp,
            clientInstanceID: "mcp-claude",
            operation: "input.tap",
            correlationID: "c1",
            clientName: "Claude Code"
        )
        let codex = try SessionOwnerRequest(
            clientKind: .cli,
            clientInstanceID: "cli-codex",
            operation: "input.tap",
            correlationID: "c2",
            clientName: "Codex"
        )

        let handle = try await coordinator.openSession(deviceID: deviceID, owner: claude)
        _ = try await coordinator.restartDevice(deviceID: deviceID)
        #expect(await adapter.inSessionRestarts().count == 1)

        // The Session and its lease rode through the reboot: the agent still holds the device.
        let holder = await coordinator.deviceControlHolder(for: deviceID)
        #expect(holder?.clientInstanceID == "mcp-claude")
        #expect(holder?.active == true)

        var caughtConflict: TrailError?
        do {
            _ = try await coordinator.openSession(deviceID: deviceID, owner: codex)
        } catch let error as TrailError {
            caughtConflict = error
        }
        #expect(caughtConflict?.code == .deviceControlConflict)
        await handle.close()
    }

    @Test("Coordinator enforces single-agent control, allows Desktop/Remote concurrently, and clears on Take Over")
    func coordinatorExclusiveControlAndTakeOver() async throws {
        let (coordinator, deviceID, clock) = try makeFixture()
        defer { Task { await coordinator.shutdown() } }

        let claude = try SessionOwnerRequest(
            clientKind: .mcp,
            clientInstanceID: "mcp-claude",
            operation: "input.tap",
            correlationID: "c1",
            clientName: "Claude Code"
        )
        let codex = try SessionOwnerRequest(
            clientKind: .cli,
            clientInstanceID: "cli-codex",
            operation: "input.tap",
            correlationID: "c2",
            clientName: "Codex"
        )
        let desktop = try SessionOwnerRequest(
            clientKind: .desktop,
            clientInstanceID: "desktop-1",
            operation: "screen.stream",
            correlationID: "c3",
            clientName: "Trail Desktop"
        )
        let remote = try SessionOwnerRequest(
            clientKind: .remote,
            clientInstanceID: "remote-1",
            operation: "screen.stream",
            correlationID: "c4",
            clientName: "iPhone"
        )

        // Claude runs one finite operation; grace keeps control for 15s.
        _ = try await coordinator.withSession(deviceID: deviceID, owner: claude) { _ in true }
        let holderAfterCall = await coordinator.deviceControlHolder(for: deviceID)
        #expect(holderAfterCall?.clientInstanceID == "mcp-claude")
        #expect(holderAfterCall?.active == false)

        // Desktop and Remote open concurrent sessions while Claude controls the device.
        let desktopHandle = try await coordinator.openSession(deviceID: deviceID, owner: desktop)
        let remoteHandle = try await coordinator.openSession(deviceID: deviceID, owner: remote)
        defer {
            Task {
                await desktopHandle.close()
                await remoteHandle.close()
            }
        }

        // Competing agent Codex is blocked with device_control_conflict.
        var caughtConflict: TrailError?
        do {
            _ = try await coordinator.openSession(deviceID: deviceID, owner: codex)
        } catch let error as TrailError {
            caughtConflict = error
        }
        let conflict = try #require(caughtConflict)
        #expect(conflict.code == .deviceControlConflict)
        #expect(conflict.details.contains(.init(key: "holderName", value: "Claude Code")))

        // Human Take Over clears control immediately without retiring the Session.
        let previous = await coordinator.releaseDeviceControl(for: deviceID)
        #expect(previous?.clientInstanceID == "mcp-claude")
        #expect(await coordinator.deviceControlHolder(for: deviceID) == nil)

        // Codex acquires control cleanly right after Take Over.
        _ = try await coordinator.withSession(deviceID: deviceID, owner: codex) { _ in true }
        #expect(await coordinator.deviceControlHolder(for: deviceID)?.clientInstanceID == "cli-codex")

        // Advancing FakeRuntimeClock past 15s expires Codex's idle grace automatically.
        clock.advance(by: DeviceControlState.defaultGraceNanoseconds + second)
        #expect(await coordinator.deviceControlHolder(for: deviceID) == nil)
    }
}
