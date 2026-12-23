import Foundation
import Synchronization
import Testing
@testable import TrailRuntime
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
        _ = state.bindLease(deviceID: device, token: "tok-1", leaseID: "lease-1")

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
        _ = state.bindLease(deviceID: device, token: "tok-2", leaseID: "lease-2")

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

        // Even while an agent holds control, Desktop and Mobile open sessions without conflict.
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
        _ = state.bindLease(deviceID: device, token: "tok-1", leaseID: "lease-1")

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
        _ = state.bindLease(deviceID: device, token: "tok-2", leaseID: "lease-2")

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
        _ = state.bindLease(deviceID: device, token: "tok-1", leaseID: "lease-1")

        // The grace runs from when the lease ended, not from when its bind arrived.
        #expect(state.holder(for: device, now: 3 * second)?.active == false)
        #expect(state.nextDeadline() == 2 * second + DeviceControlState.defaultGraceNanoseconds)

        // Nothing keeps the device locked: after the grace another agent acquires it.
        let afterGrace = 2 * second + DeviceControlState.defaultGraceNanoseconds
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
        _ = state.bindLease(deviceID: device, token: "tok-1", leaseID: "lease-1")
        // A repeated release of the same lease (the sink and the handle both report it).
        _ = state.leaseReleased(deviceID: device, leaseID: "lease-1", now: 2 * second)
        let repeated = state.leaseReleased(deviceID: device, leaseID: "lease-1", now: 2 * second)
        #expect(!repeated)

        // A new open and its lease are not affected by the old release ids.
        _ = try state.beginOpening(deviceID: device, owner: claude, token: "tok-2", now: 3 * second)
        _ = state.bindLease(deviceID: device, token: "tok-2", leaseID: "lease-2")
        #expect(state.holder(for: device, now: 4 * second)?.active == true)
        #expect(state.nextDeadline() == nil)
    }

    @Test("Take Over clears active, pending, and grace reservations without re-arming grace or locking out agents")
    func takeOverClearsImmediatelyWithoutHumanLock() throws {
        var state = DeviceControlState()
        let claude = try owner("mcp-claude", kind: .mcp, name: "Claude Code")
        let codex = try owner("cli-codex", kind: .cli, name: "Codex")

        _ = try state.beginOpening(deviceID: device, owner: claude, token: "tok-1", now: second)
        _ = state.bindLease(deviceID: device, token: "tok-1", leaseID: "lease-1")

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
        let cancelled = state.cancelOpening(deviceID: device, token: "tok-fail")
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
        _ = state.bindLease(deviceID: device, token: "tok-1", leaseID: "lease-1")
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

        // Desktop and Mobile open concurrent sessions while Claude controls the device.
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

/// One step of an agent's open, applied to `DeviceControlState` at its own time.
private enum ControlStep: Sendable, CustomStringConvertible {
    case cancel(token: String)
    case bind(token: String, lease: String)
    case release(lease: String)
    case abandon(lease: String)

    var description: String {
        switch self {
        case let .cancel(token): "cancel \(token)"
        case let .bind(token, lease): "bind \(token)→\(lease)"
        case let .release(lease): "release \(lease)"
        case let .abandon(lease): "abandon \(lease)"
        }
    }
}

/// Every order of `sequences` that keeps each sequence's own order.
private func interleavings<Element>(_ sequences: [[Element]]) -> [[Element]] {
    let remaining = sequences.filter { !$0.isEmpty }
    guard !remaining.isEmpty else { return [[]] }
    var result: [[Element]] = []
    for index in remaining.indices {
        var rest = remaining
        let head = rest[index].removeFirst()
        for tail in interleavings(rest) {
            result.append([head] + tail)
        }
    }
    return result
}

@Suite("Device control grace comes only from granted leases")
struct DeviceControlGraceTests {
    private let device = try! DeviceID(namespace: .iOSSimulator, nativeIdentifier: "CTRL-GRACE")
    private let second: UInt64 = 1_000_000_000
    private let grace = DeviceControlState.defaultGraceNanoseconds

    private func owner(_ instanceID: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .mcp,
            clientInstanceID: instanceID,
            operation: "input.tap",
            correlationID: "corr-\(instanceID)"
        )
    }

    /// Runs `steps` one second apart from 2 s, after two opens of the same agent at 1 s
    /// (`creator` made the reservation, `duplicate` joined it). Returns the time of each step.
    private func run(_ steps: [ControlStep], on state: inout DeviceControlState) throws -> [UInt64] {
        let agent = try owner("mcp-agent")
        let created = try state.beginOpening(deviceID: device, owner: agent, token: "creator", now: second)
        #expect(created.createdNewReservation)
        let joined = try state.beginOpening(deviceID: device, owner: agent, token: "duplicate", now: second)
        #expect(!joined.createdNewReservation)
        var times: [UInt64] = []
        for (offset, step) in steps.enumerated() {
            let now = UInt64(offset + 2) * second
            times.append(now)
            switch step {
            case let .cancel(token): _ = state.cancelOpening(deviceID: device, token: token)
            case let .bind(token, lease): _ = state.bindLease(deviceID: device, token: token, leaseID: lease)
            case let .release(lease): _ = state.leaseReleased(deviceID: device, leaseID: lease, now: now)
            case let .abandon(lease): _ = state.abandonLease(deviceID: device, leaseID: lease)
            }
        }
        return times
    }

    @Test("Two failed opens of one agent leave the device free, whichever fails first")
    func failedOpensLeaveTheDeviceFreeInAnyOrder() throws {
        let orders = interleavings([[ControlStep.cancel(token: "creator")], [.cancel(token: "duplicate")]])
        #expect(orders.count == 2)
        for order in orders {
            var state = DeviceControlState()
            let times = try run(order, on: &state)
            let end = try #require(times.last)
            #expect(state.holder(for: device, now: end) == nil, "\(order)")
            #expect(state.nextDeadline() == nil, "\(order)")
            // Another agent is admitted at once, without waiting out a grace nobody used.
            let other = try state.beginOpening(deviceID: device, owner: owner("cli-other"), token: "other", now: end)
            #expect(other.createdNewReservation, "\(order)")
        }
    }

    @Test("A lease used and closed keeps its grace whatever the failed open does, in every order")
    func aUsedLeaseKeepsItsGraceInEveryOrder() throws {
        // The duplicate's lease is used and closed; the creator's open fails. The release may also
        // reach control before the bind (a retire released the lease between grant and bind).
        let used = interleavings([
            [ControlStep.cancel(token: "creator")],
            [.bind(token: "duplicate", lease: "lease-1"), .release(lease: "lease-1")],
        ])
        let releasedBeforeBind = interleavings([
            [ControlStep.cancel(token: "creator")],
            [.release(lease: "lease-1"), .bind(token: "duplicate", lease: "lease-1")],
        ])
        let swappedRoles = interleavings([
            [ControlStep.cancel(token: "duplicate")],
            [.bind(token: "creator", lease: "lease-1"), .release(lease: "lease-1")],
        ])
        let orders = used + releasedBeforeBind + swappedRoles
        #expect(orders.count == 9)
        for order in orders {
            var state = DeviceControlState()
            let times = try run(order, on: &state)
            let releaseIndex = try #require(order.firstIndex { if case .release = $0 { true } else { false } })
            let releasedAt = times[releaseIndex]
            let end = try #require(times.last)
            #expect(state.holder(for: device, now: end)?.active == false, "\(order)")
            #expect(state.nextDeadline() == releasedAt + grace, "\(order)")
            #expect(state.holder(for: device, now: releasedAt + grace - 1) != nil, "\(order)")
            #expect(state.holder(for: device, now: releasedAt + grace) == nil, "\(order)")
            #expect(throws: TrailError.self, "\(order)") {
                try state.beginOpening(deviceID: device, owner: owner("cli-other"), token: "other", now: end)
            }
        }
    }

    @Test("A lease bound but never handed over is a failed open: no grace, in either order")
    func anAbandonedLeaseStartsNoGrace() throws {
        let orders = interleavings([
            [ControlStep.cancel(token: "creator")],
            [.bind(token: "duplicate", lease: "lease-1"), .abandon(lease: "lease-1"), .release(lease: "lease-1")],
        ])
        for order in orders {
            var state = DeviceControlState()
            let times = try run(order, on: &state)
            let end = try #require(times.last)
            #expect(state.holder(for: device, now: end) == nil, "\(order)")
            #expect(state.nextDeadline() == nil, "\(order)")
        }
    }

    @Test("A failed open during the grace neither renews nor shortens it")
    func aFailedOpenNeverMovesTheGrace() throws {
        var state = DeviceControlState()
        let agent = try owner("mcp-agent")
        _ = try state.beginOpening(deviceID: device, owner: agent, token: "used", now: second)
        _ = state.bindLease(deviceID: device, token: "used", leaseID: "lease-1")
        _ = state.leaseReleased(deviceID: device, leaseID: "lease-1", now: 2 * second)
        #expect(state.nextDeadline() == 2 * second + grace)

        // The same agent tries again during the grace; both opens fail, in either order.
        for (first, last) in [("retry-a", "retry-b"), ("retry-d", "retry-c")] {
            _ = try state.beginOpening(deviceID: device, owner: agent, token: first, now: 3 * second)
            _ = try state.beginOpening(deviceID: device, owner: agent, token: last, now: 4 * second)
            #expect(state.holder(for: device, now: 5 * second)?.active == true)
            #expect(state.nextDeadline() == nil)
            _ = state.cancelOpening(deviceID: device, token: first)
            _ = state.cancelOpening(deviceID: device, token: last)
            #expect(state.nextDeadline() == 2 * second + grace)
            #expect(state.holder(for: device, now: 5 * second)?.active == false)
        }
        #expect(state.holder(for: device, now: 2 * second + grace - 1)?.sinceMonotonicNanoseconds == second)
        #expect(state.holder(for: device, now: 2 * second + grace) == nil)
    }

    @Test("An open pending past the grace keeps control while it waits, and its failure frees the device")
    func anOpenPendingPastTheGraceFreesTheDeviceWhenItFails() throws {
        var state = DeviceControlState()
        let agent = try owner("mcp-agent")
        _ = try state.beginOpening(deviceID: device, owner: agent, token: "used", now: second)
        _ = state.bindLease(deviceID: device, token: "used", leaseID: "lease-1")
        _ = state.leaseReleased(deviceID: device, leaseID: "lease-1", now: 2 * second)

        _ = try state.beginOpening(deviceID: device, owner: agent, token: "slow", now: 3 * second)
        let pastGrace = 2 * second + grace + second
        #expect(state.expire(now: pastGrace).isEmpty)
        #expect(state.holder(for: device, now: pastGrace)?.active == true)

        _ = state.cancelOpening(deviceID: device, token: "slow")
        #expect(state.holder(for: device, now: pastGrace) == nil)
        #expect(state.expire(now: pastGrace) == [device])
        let other = try state.beginOpening(deviceID: device, owner: owner("cli-other"), token: "other", now: pastGrace)
        #expect(other.createdNewReservation)
    }

    @Test("A later lease release renews the grace; an earlier one bound late does not shorten it")
    func theLatestReleaseSetsTheGrace() throws {
        var state = DeviceControlState()
        let agent = try owner("mcp-agent")
        _ = try state.beginOpening(deviceID: device, owner: agent, token: "first", now: second)
        _ = try state.beginOpening(deviceID: device, owner: agent, token: "second", now: second)
        _ = try state.beginOpening(deviceID: device, owner: agent, token: "third", now: second)
        // lease-early ended at 2 s before its bind; lease-late ends at 5 s.
        _ = state.leaseReleased(deviceID: device, leaseID: "lease-early", now: 2 * second)
        _ = state.bindLease(deviceID: device, token: "first", leaseID: "lease-late")
        _ = state.leaseReleased(deviceID: device, leaseID: "lease-late", now: 5 * second)
        _ = state.bindLease(deviceID: device, token: "second", leaseID: "lease-early")
        _ = state.cancelOpening(deviceID: device, token: "third")
        #expect(state.nextDeadline() == 5 * second + grace)
    }

    @Test("An open from before Take Over or a device stop never moves the new holder or its grace")
    func anOpenFromAnEarlierGenerationLeavesTheNewHolderAlone() throws {
        for clearing in ["takeOver", "stopped"] {
            var state = DeviceControlState()
            let agent = try owner("mcp-agent")
            let next = try owner("mcp-next")
            _ = try state.beginOpening(deviceID: device, owner: agent, token: "old-bound", now: second)
            _ = try state.beginOpening(deviceID: device, owner: agent, token: "old-failed", now: second)
            if clearing == "takeOver" {
                _ = state.releaseControl(deviceID: device, now: 2 * second)
            } else {
                _ = state.deviceStopped(deviceID: device)
            }
            _ = try state.beginOpening(deviceID: device, owner: next, token: "new", now: 3 * second)
            _ = state.bindLease(deviceID: device, token: "new", leaseID: "lease-new")
            _ = state.leaseReleased(deviceID: device, leaseID: "lease-new", now: 4 * second)
            _ = try state.beginOpening(deviceID: device, owner: next, token: "new-pending", now: 5 * second)

            // The earlier generation's opens finish late: one bound and used, one failed.
            let lateBind = state.bindLease(deviceID: device, token: "old-bound", leaseID: "lease-old")
            let lateRelease = state.leaseReleased(deviceID: device, leaseID: "lease-old", now: 6 * second)
            let lateCancel = state.cancelOpening(deviceID: device, token: "old-failed")
            #expect(!lateBind && !lateRelease && !lateCancel, "\(clearing)")
            #expect(state.holder(for: device, now: 6 * second)?.clientInstanceID == "mcp-next", "\(clearing)")

            _ = state.cancelOpening(deviceID: device, token: "new-pending")
            #expect(state.nextDeadline() == 4 * second + grace, "\(clearing)")
        }
    }
}

/// Counts the ids the runtime makes per prefix, so a test can wait until an open has reserved
/// control and queued on its device (both make an id) without sleeping.
private final class ObservedIDGenerator: RuntimeIDGenerator, Sendable {
    private struct State {
        var sequence: UInt64 = 0
        var counts: [String: Int] = [:]
        var observers: [(prefix: String, count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state = Mutex(State())

    func makeID(prefix: String) -> String {
        let (id, ready) = state.withLock { state in
            state.sequence &+= 1
            state.counts[prefix, default: 0] += 1
            let count = state.counts[prefix] ?? 0
            let ready = state.observers.filter { $0.prefix == prefix && $0.count <= count }
            state.observers.removeAll { $0.prefix == prefix && $0.count <= count }
            return ("\(prefix)-\(state.sequence)", ready.map(\.continuation))
        }
        for continuation in ready { continuation.resume() }
        return id
    }

    func waitFor(_ count: Int, withPrefix prefix: String) async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state in
                guard (state.counts[prefix] ?? 0) < count else { return true }
                state.observers.append((prefix, count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }
}

@Suite("RuntimeCoordinator device control grace across waiting opens")
struct RuntimeCoordinatorDeviceControlGraceTests {
    private let second: UInt64 = 1_000_000_000

    private func agent(_ instanceID: String, correlation: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .mcp,
            clientInstanceID: instanceID,
            operation: "input.tap",
            correlationID: correlation
        )
    }

    @Test("Two opens of one agent that wait on the device and are cancelled leave it free, in either order",
          arguments: [true, false])
    func cancelledWaitingOpensLeaveTheDeviceFree(creatorFailsFirst: Bool) async throws {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "SIM-CTRL-WAIT")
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
        let ids = ObservedIDGenerator()
        let coordinator = try RuntimeCoordinator(
            daemonBootID: "boot-daemon",
            adapters: [adapter],
            clock: clock,
            idGenerator: ids
        )
        let create = await adapter.barrier(for: .create)
        await create.close()

        // The creator reserves control and starts the Session; the duplicate joins as a waiter.
        let creator = Task { try await coordinator.openSession(deviceID: deviceID, owner: agent("mcp-agent", correlation: "c1")) }
        await create.waitForArrivals(1)
        await ids.waitFor(1, withPrefix: "waiter")
        let duplicate = Task { try await coordinator.openSession(deviceID: deviceID, owner: agent("mcp-agent", correlation: "c2")) }
        await ids.waitFor(2, withPrefix: "waiter")
        #expect(await coordinator.deviceControlHolder(for: deviceID)?.active == true)

        for task in creatorFailsFirst ? [creator, duplicate] : [duplicate, creator] {
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
        }

        // Neither open was granted a lease, so nothing holds the device: no grace at all.
        #expect(await coordinator.deviceControlHolder(for: deviceID) == nil)
        clock.advance(by: DeviceControlState.defaultGraceNanoseconds - 1)
        #expect(await coordinator.deviceControlHolder(for: deviceID) == nil)

        await create.open()
        _ = try await coordinator.withSession(deviceID: deviceID, owner: agent("cli-other", correlation: "c3")) { _ in true }
        #expect(await coordinator.deviceControlHolder(for: deviceID)?.clientInstanceID == "cli-other")
        await coordinator.shutdown()
    }
}

@Suite("Device control change feed")
struct DeviceControlChangeFeedTests {
    private func agent(_ instanceID: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .mcp,
            clientInstanceID: instanceID,
            operation: "input.tap",
            correlationID: "corr-\(instanceID)"
        )
    }

    @Test("A subscriber that is not reading still learns every changed device, however many changes pile up",
          arguments: [15, 16, 17, 64])
    func aBlockedSubscriberLosesNoDevice(changesOfB: Int) async throws {
        let a = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "FEED-A")
        let b = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "FEED-B")
        let control = DeviceControlCoordinator(clock: FakeRuntimeClock(), idGenerator: FakeIDGenerator())
        // Subscribed, but nothing reads it until every change has happened.
        let feed = await control.changes()

        _ = try await control.beginOpening(deviceID: a, owner: agent("mcp-agent"))
        for index in 0..<changesOfB {
            if index.isMultiple(of: 2) {
                _ = try await control.beginOpening(deviceID: b, owner: agent("mcp-other"))
            } else {
                _ = await control.releaseControl(for: b)
            }
        }
        #expect(await control.holder(for: a)?.active == true)
        await control.stop()

        var deliveries: [Set<DeviceID>] = []
        for await changed in feed { deliveries.append(changed) }
        // The pending devices are merged into one wake-up, A among them.
        #expect(deliveries == [[a, b]])
    }

    @Test("Changes made while the subscriber handles one arrive together on its next read")
    func changesDuringAReadAreMerged() async throws {
        let a = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "FEED-A")
        let b = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "FEED-B")
        let control = DeviceControlCoordinator(clock: FakeRuntimeClock(), idGenerator: FakeIDGenerator())
        let feed = await control.changes()
        var reader = feed.makeAsyncIterator()

        _ = try await control.beginOpening(deviceID: a, owner: agent("mcp-agent"))
        #expect(await reader.next() == [a])
        _ = await control.releaseControl(for: a)
        _ = try await control.beginOpening(deviceID: b, owner: agent("mcp-agent"))
        _ = await control.releaseControl(for: b)
        #expect(await reader.next() == [a, b])
        await control.stop()
        #expect(await reader.next() == nil)
    }

    @Test("A subscriber that stops reading and drops its feed is forgotten without being cancelled")
    func aDroppedFeedIsForgotten() async throws {
        let a = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "FEED-A")
        let control = DeviceControlCoordinator(clock: FakeRuntimeClock(), idGenerator: FakeIDGenerator())
        try await readOneChangeAndStop(control, device: a)
        #expect(await control.listenerCount == 1)
        // The next change finds the feed gone and forgets it.
        _ = await control.releaseControl(for: a)
        #expect(await control.listenerCount == 0)
        await control.stop()
    }

    private func readOneChangeAndStop(_ control: DeviceControlCoordinator, device: DeviceID) async throws {
        let feed = await control.changes()
        _ = try await control.beginOpening(deviceID: device, owner: agent("mcp-agent"))
        for await changed in feed {
            #expect(changed == [device])
            break
        }
    }

    @Test("A subscriber whose task is cancelled ends its feed and is forgotten")
    func aCancelledSubscriberEndsItsFeed() async throws {
        let control = DeviceControlCoordinator(clock: FakeRuntimeClock(), idGenerator: FakeIDGenerator())
        let feed = await control.changes()
        let reader = Task {
            var count = 0
            for await _ in feed { count += 1 }
            return count
        }
        reader.cancel()
        #expect(await reader.value == 0)
        await control.stop()
    }
}
