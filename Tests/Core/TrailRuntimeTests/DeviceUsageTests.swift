import Foundation
import Synchronization
import Testing
@testable import TrailRuntime
import TrailRuntimeTestSupport

@Suite("Device use: the daemon keeps the Session of a device the user asked to use", .timeLimit(.minutes(1)))
struct DeviceUsageTests {
    @Test("Use takes ownership, opens the Session and reports the device in use")
    func useOpensAndHolds() async throws {
        let fixture = try await Fixture.make()

        let usage = try await fixture.use()

        #expect(usage.state == .inUse)
        #expect(usage.requested)
        #expect(fixture.registry.owns(fixture.deviceID))
        #expect(await fixture.adapter.activeSessionCount() == 1)
        let snapshot = try #require(await fixture.runtime.sessionSnapshots().first)
        #expect(snapshot.state == .ready)
        // The keeper's lease is the daemon's own: it never counts as a client.
        #expect(snapshot.owners.map(\.clientKind) == [.daemon])
        #expect(snapshot.owners.map(\.operation) == ["device.use"])
        _ = await fixture.runtime.shutdown()
        #expect(!fixture.registry.owns(fixture.deviceID))
    }

    @Test("The device stays in use after the client that asked for it is gone")
    func useOutlivesTheClient() async throws {
        let fixture = try await Fixture.make()
        _ = try await fixture.use()

        let handle = try await fixture.runtime.openSession(deviceID: fixture.deviceID, owner: try Fixture.owner("cli"))
        await handle.close()
        fixture.clock.advance(by: 10)
        await fixture.runtime.retireIdleSessions()

        #expect(await fixture.runtime.deviceUsage()[fixture.deviceID]?.state == .inUse)
        #expect(await fixture.adapter.activeSessionCount() == 1)
        #expect(fixture.registry.owns(fixture.deviceID))
        _ = await fixture.runtime.shutdown()
    }

    @Test("Release ends the Session, gives the ownership back and leaves nothing running")
    func releaseLeavesNothing() async throws {
        let fixture = try await Fixture.make()
        _ = try await fixture.use()
        let handle = try await fixture.runtime.openSession(deviceID: fixture.deviceID, owner: try Fixture.owner("agent"))

        #expect(await fixture.runtime.releaseDevice(deviceID: fixture.deviceID))

        try await Fixture.eventually { await fixture.adapter.activeSessionCount() == 0 }
        try await Fixture.eventually { !fixture.registry.owns(fixture.deviceID) }
        #expect(await fixture.runtime.deviceUsage()[fixture.deviceID]?.requested == false)
        #expect(await fixture.runtime.deviceUsage()[fixture.deviceID]?.state == .free)
        // The agent's lease ended with an explicit reason, not a silent hang.
        await #expect(throws: TrailError.self) { _ = try await handle.access.ping() }
        await handle.close()
        // Nothing reopens it.
        fixture.runtime.noteDeviceAvailability()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await fixture.adapter.createCount() == 1)
        #expect(await fixture.runtime.releaseDevice(deviceID: fixture.deviceID) == false)
        _ = await fixture.runtime.shutdown()
    }

    @Test("Release without a request touches nothing: the clients driving the device keep their Session")
    func releaseWithoutRequestKeepsClients() async throws {
        let fixture = try await Fixture.make()
        let handle = try await fixture.runtime.openSession(deviceID: fixture.deviceID, owner: try Fixture.owner("cli"))

        #expect(await fixture.runtime.releaseDevice(deviceID: fixture.deviceID) == false)

        try await handle.access.ping()
        #expect(await fixture.adapter.activeSessionCount() == 1)
        await handle.close()
        _ = await fixture.runtime.shutdown()
    }

    @Test("A finite command with no request opens and lets go: ownership returns when the Session idles out")
    func finiteCommandWithoutRequest() async throws {
        let fixture = try await Fixture.make()
        let runtime = fixture.runtime
        let deviceID = fixture.deviceID

        let during = try await runtime.withSession(
            deviceID: deviceID,
            owner: try Fixture.owner("screenshot")
        ) { _ in await runtime.deviceUsage()[deviceID] }

        // The command is counted, but a short command never shows the device as in use.
        #expect(during?.state == .free)
        #expect(during?.activeOperations == 1)
        #expect(during?.requested == false)
        #expect(fixture.registry.owns(deviceID))

        fixture.clock.advance(by: 10)
        await runtime.retireIdleSessions()
        try await fixture.waitForNoSession()

        #expect(!fixture.registry.owns(deviceID))
        #expect(await runtime.deviceUsage()[deviceID]?.state == .free)
        _ = await runtime.shutdown()
    }

    @Test("A Session lost while the use stands reconnects when the device is back")
    func reconnectsWithRequest() async throws {
        let fixture = try await Fixture.make()
        _ = try await fixture.use()

        await fixture.adapter.setLivePowerState(.unavailable, of: fixture.deviceID)
        await fixture.runtime.invalidateSession(
            deviceID: fixture.deviceID,
            reason: TrailError(code: .deviceChanged, message: "The cable came out.", retryable: true)
        )
        try await Fixture.eventually { await fixture.runtime.deviceUsage()[fixture.deviceID]?.state == .reconnecting }
        // The request keeps the ownership while the device is away.
        #expect(await fixture.runtime.deviceUsage()[fixture.deviceID]?.requested == true)
        #expect(fixture.registry.owns(fixture.deviceID))
        #expect(await fixture.adapter.createCount() == 1)

        // Away for longer than the reconnection delay: back, it tries at once.
        fixture.clock.advance(by: 6_000_000_000)
        await fixture.adapter.setLivePowerState(.started, of: fixture.deviceID)
        fixture.runtime.noteDeviceAvailability()

        try await Fixture.eventually { await fixture.runtime.deviceUsage()[fixture.deviceID]?.state == .inUse }
        #expect(await fixture.adapter.createCount() == 2)
        _ = await fixture.runtime.shutdown()
    }

    @Test("An unplugged device in use keeps its ownership through the stopped-device watch")
    func unpluggedKeepsOwnership() async throws {
        let fixture = try await Fixture.make()
        _ = try await fixture.use()

        await fixture.adapter.setLivePowerState(.unavailable, of: fixture.deviceID)
        await fixture.runtime.invalidateSession(
            deviceID: fixture.deviceID,
            reason: TrailError(code: .deviceChanged, message: "The cable came out.", retryable: true)
        )
        try await Fixture.eventually { await fixture.runtime.deviceUsage()[fixture.deviceID]?.state == .reconnecting }
        try await fixture.waitForNoSession()

        // Unplugged is not stopped: the power watch that lets go of a stopped device leaves a used one held.
        await fixture.runtime.retireSessionsOfStoppedDevices()
        #expect(fixture.registry.owns(fixture.deviceID))
        #expect(await fixture.runtime.deviceUsage()[fixture.deviceID]?.requested == true)

        // Released by the user, the device goes.
        await fixture.runtime.releaseDevice(deviceID: fixture.deviceID)
        #expect(!fixture.registry.owns(fixture.deviceID))
        _ = await fixture.runtime.shutdown()
    }

    @Test("Without a request nothing reopens a lost Session")
    func nothingReopensWithoutRequest() async throws {
        let fixture = try await Fixture.make()
        let handle = try await fixture.runtime.openSession(deviceID: fixture.deviceID, owner: try Fixture.owner("cli"))
        await fixture.runtime.invalidateSession(
            deviceID: fixture.deviceID,
            reason: TrailError(code: .deviceChanged, message: "The cable came out.", retryable: true)
        )
        await handle.close()
        try await fixture.waitForNoSession()

        fixture.runtime.noteDeviceAvailability()
        try await Task.sleep(nanoseconds: 50_000_000)

        #expect(await fixture.adapter.createCount() == 1)
        #expect(await fixture.runtime.deviceUsage()[fixture.deviceID]?.state == .free)
        _ = await fixture.runtime.shutdown()
    }

    @Test("Take Over by another Trail erases the request: the loser does not reopen")
    func takeOverErasesRequest() async throws {
        let fixture = try await Fixture.make(watching: true)
        _ = try await fixture.use()

        await fixture.registry.ask(fixture.deviceID)

        try await Fixture.eventually { !fixture.registry.owns(fixture.deviceID) }
        try await fixture.waitForNoSession()
        #expect(await fixture.runtime.deviceUsage()[fixture.deviceID]?.requested != true)
        // The other Trail let go again; the device is reachable, and still nothing reopens.
        fixture.registry.withdraw(fixture.deviceID)
        fixture.runtime.noteDeviceAvailability()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await fixture.adapter.createCount() == 1)
        #expect(!fixture.registry.owns(fixture.deviceID))
        _ = await fixture.runtime.shutdown()
    }

    @Test("A device held by another Trail is refused with its holder and keeps no request")
    func foreignHolderRefused() async throws {
        let fixture = try await Fixture.make()
        fixture.registry.setForeignHolder(of: fixture.deviceID)

        let error = await fixture.useError()

        #expect(error?.code == .deviceInUse)
        #expect(await fixture.runtime.deviceUsage()[fixture.deviceID]?.requested != true)
        #expect(await fixture.adapter.createCount() == 0)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A failure retrying cannot fix stops at failed and keeps the request; trying again can recover")
    func nonRetryableFails() async throws {
        let fixture = try await Fixture.make()
        await fixture.adapter.setFault(
            FakeStageFault(error: TrailError(code: .runnerIncompatible, message: "The Runner does not fit.")),
            at: .create
        )

        let failed = try await fixture.use()

        #expect(failed.state == .failed)
        #expect(failed.requested)
        #expect(failed.failureCode != nil)
        // Nothing keeps trying on its own.
        fixture.runtime.noteDeviceAvailability()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await fixture.runtime.deviceUsage()[fixture.deviceID]?.state == .failed)

        await fixture.adapter.setFault(nil, at: .create)
        let recovered = try await fixture.use()
        #expect(recovered.state == .inUse)
        #expect(recovered.failureCode == nil)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A definite failure that names its reason carries it to the use axis at once")
    func definiteFailureCarriesReason() async throws {
        let fixture = try await Fixture.make()
        await fixture.adapter.setFault(
            FakeStageFault(error: TrailError(
                code: .runnerUnavailable,
                message: "The Runner does not start.",
                retryable: false,
                details: [.init(key: "reason", value: "runner_not_starting")]
            )),
            at: .create
        )

        let failed = try await fixture.use()

        #expect(failed.state == .failed)
        #expect(failed.failureCode == .runnerUnavailable)
        #expect(failed.failureReason == "runner_not_starting")

        await fixture.adapter.setFault(nil, at: .create)
        let recovered = try await fixture.use()
        #expect(recovered.failureReason == nil)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A failure retrying can fix keeps opening and gets there when the device answers")
    func retryableKeepsOpening() async throws {
        let fixture = try await Fixture.make()
        await fixture.adapter.setFault(
            FakeStageFault(error: TrailError(code: .deviceNotReady, message: "Locked.", retryable: true)),
            at: .create
        )
        let runtime = fixture.runtime
        let deviceID = fixture.deviceID
        let waiting = Task { try await runtime.useDevice(deviceID: deviceID, deadline: .seconds(30)) }

        try await Fixture.eventually { await fixture.adapter.createCount() >= 1 }
        try await Fixture.eventually { await runtime.deviceUsage()[deviceID]?.state == .opening }
        #expect(await runtime.deviceUsage()[deviceID]?.requested == true)
        // The request keeps the hold between tries: letting go would signal a holder change per try
        // (each one waking the next at once) and leave a gap for another Trail to take the device.
        try await Fixture.eventually { await fixture.adapter.createCount() >= 1 && fixture.registry.owns(deviceID) }
        let tries = await fixture.adapter.createCount()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(fixture.registry.owns(deviceID))
        #expect(await fixture.adapter.createCount() == tries, "a failed try waits for its backoff delay")

        // A signal with the device still there does not cut the backoff wait: the next try waits
        // for its deadline (the Session clock, a few seconds at most for the first delay).
        runtime.noteDeviceAvailability()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await fixture.adapter.createCount() == tries)

        await fixture.adapter.setFault(nil, at: .create)
        try await Fixture.eventually {
            fixture.clock.advance(by: 5_000_000_000)
            return await fixture.adapter.createCount() > tries
        }

        let usage = try await waiting.value
        #expect(usage.state == .inUse)
        _ = await runtime.shutdown()
    }

    @Test("A virtual device is not used on demand; its use is a client's long lease")
    func virtualIsSticky() async throws {
        let simulator = try Fixture.makeSimulator()
        let adapter = FakeSessionAdapter(devices: [simulator])
        let registry = RecordingOwnershipRegistry()
        let clock = FakeRuntimeClock()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-usage-virtual",
            adapters: [adapter],
            policy: RuntimePolicy(idleRetentionNanoseconds: 10),
            clock: clock,
            idGenerator: FakeIDGenerator(),
            ownership: registry
        )

        await #expect(throws: TrailError.self) {
            _ = try await runtime.useDevice(deviceID: simulator.deviceID, deadline: .seconds(1))
        }

        let handle = try await runtime.openSession(deviceID: simulator.deviceID, owner: try Fixture.owner("desktop-mirror"))
        let held = await runtime.deviceUsage()[simulator.deviceID]
        #expect(held?.state == .inUse)
        #expect(held?.requested == false)
        await handle.close()
        #expect(await runtime.deviceUsage()[simulator.deviceID]?.state == .free)

        // Sticky: the ownership outlives the Session, request or not.
        clock.advance(by: 10)
        await runtime.retireIdleSessions()
        try await Fixture.eventually { await runtime.sessionSnapshots().isEmpty }
        #expect(registry.owns(simulator.deviceID))
        _ = await runtime.shutdown()
    }

    @Test("A keeper task cancelled by a withdrawal cannot turn the use request back on")
    func cancelledKeeperDoesNotRaiseRequest() async throws {
        let fixture = try await Fixture.make()
        let slot = try fixture.runtime.slot(for: fixture.deviceID)

        // Cancelled before it reaches the slot: the write is refused.
        let cancelled = Task {
            while !Task.isCancelled { await Task.yield() }
            try await slot.requestUsageForKeeper()
        }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(await slot.isUsageRequested == false)

        // A live task sets it, and a withdrawal then clears it for good.
        try await Task { try await slot.requestUsageForKeeper() }.value
        #expect(await slot.isUsageRequested)
        await slot.setUsageRequested(false)
        #expect(await slot.isUsageRequested == false)
        _ = await fixture.runtime.shutdown()
    }

    @Test("An expected transient reconnect reopens the Session quietly without flashing reconnecting")
    func transientReconnectReopensQuietly() async throws {
        let device = try Fixture.makePhysical()
        let base = FakeSessionAdapter(adapterID: "fake-ios-device", namespace: .iOSDevice, devices: [device])
        let adapter = TransientReconnectAdapter(wrapping: base)
        let clock = FakeRuntimeClock()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-transient",
            adapters: [adapter],
            policy: RuntimePolicy(idleRetentionNanoseconds: 10),
            clock: clock,
            idGenerator: FakeIDGenerator(),
            ownership: RecordingOwnershipRegistry()
        )
        let observedStates = Mutex<[DeviceUsageState]>([])
        let watcher = Task {
            for await _ in runtime.usageChanges() {
                if let state = await runtime.deviceUsage()[device.deviceID]?.state {
                    observedStates.withLock { states in
                        if states.last != state { states.append(state) }
                    }
                }
            }
        }
        defer { watcher.cancel() }

        let initial = try await runtime.useDevice(deviceID: device.deviceID, deadline: .seconds(10))
        #expect(initial.state == .inUse)
        #expect(await runtime.sessionSnapshots().first?.generation == 1)

        // Retire generation 1 while the adapter declares an expected brief USB mode switch.
        adapter.setExpectsTransientReconnect(true)
        await runtime.invalidateSession(
            deviceID: device.deviceID,
            reason: TrailError(
                code: .deviceNotReady,
                message: "The device's USB mode switched.",
                retryable: true
            )
        )
        try await Fixture.eventually { await runtime.sessionSnapshots().first?.generation == 2 }
        #expect(await runtime.deviceUsage()[device.deviceID]?.state == .inUse)
        #expect(!observedStates.withLock { $0.contains(.reconnecting) })
        _ = await runtime.shutdown()
    }

    // MARK: - Passive owners (the daemon's own reads, the apps)

    @Test("A passive owner never opens a physical device nobody uses", arguments: [
        SessionClientKind.desktop, .remote, .daemon,
    ])
    func passiveOwnerDoesNotOpen(kind: SessionClientKind) async throws {
        let fixture = try await Fixture.make()

        let error = await fixture.openError(try Fixture.owner("read", kind: kind))

        #expect(error?.code == .deviceNotReady)
        #expect(error?.retryable == true)
        #expect(error?.details.first { $0.key == "reason" }?.value == "not_in_use")
        #expect(await fixture.adapter.createCount() == 0)
        #expect(!fixture.registry.owns(fixture.deviceID))
        _ = await fixture.runtime.shutdown()
    }

    @Test("A passive owner is told which Trail holds the device")
    func passiveOwnerHearsTheHolder() async throws {
        let fixture = try await Fixture.make()
        fixture.registry.setForeignHolder(of: fixture.deviceID)

        let error = await fixture.openError(try Fixture.owner("read", kind: .daemon))

        #expect(error?.code == .deviceInUse)
        #expect(await fixture.adapter.createCount() == 0)
        _ = await fixture.runtime.shutdown()
    }

    @Test("With the use request on, a passive owner opens the Session again")
    func passiveOwnerOpensAUsedDevice() async throws {
        let fixture = try await Fixture.make()
        let slot = try fixture.runtime.slot(for: fixture.deviceID)
        await slot.setUsageRequested(true)

        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.deviceID,
            owner: try Fixture.owner("mirror", kind: .desktop)
        )

        #expect(await fixture.adapter.createCount() == 1)
        await handle.close()
        _ = await fixture.runtime.shutdown()
    }

    @Test("A directed command opens the device, and a passive owner reads through its Session")
    func passiveOwnerJoinsADirectedSession() async throws {
        let fixture = try await Fixture.make()
        let command = try await fixture.runtime.openSession(deviceID: fixture.deviceID, owner: try Fixture.owner("tap"))

        let reader = try await fixture.runtime.openSession(
            deviceID: fixture.deviceID,
            owner: try Fixture.owner("read", kind: .daemon)
        )

        #expect(reader.access.sessionID == command.access.sessionID)
        #expect(await fixture.adapter.createCount() == 1)
        await reader.close()
        await command.close()
        _ = await fixture.runtime.shutdown()
    }

    @Test("A Runner lost under a passive owner brings back no new generation")
    func passiveOwnerDoesNotReopenALostRunner() async throws {
        let fixture = try await Fixture.make()
        let command = try await fixture.runtime.openSession(deviceID: fixture.deviceID, owner: try Fixture.owner("tap"))
        await command.close()
        await fixture.adapter.setFault(
            FakeStageFault(error: TrailError(code: .runnerUnavailable, message: "The Runner is gone.", retryable: true)),
            at: .ping
        )

        let error = await fixture.openError(try Fixture.owner("read", kind: .daemon))

        #expect(error?.details.first { $0.key == "reason" }?.value == "not_in_use")
        try await fixture.waitForNoSession()
        #expect(await fixture.adapter.createCount() == 1)
        #expect(!fixture.registry.owns(fixture.deviceID))
        _ = await fixture.runtime.shutdown()
    }

    @Test("A passive lease keeps no Session: it retires when the last directed command is idle")
    func passiveLeaseDoesNotRetain() async throws {
        let fixture = try await Fixture.make()
        let command = try await fixture.runtime.openSession(deviceID: fixture.deviceID, owner: try Fixture.owner("tap"))
        let reader = try await fixture.runtime.openSession(
            deviceID: fixture.deviceID,
            owner: try Fixture.owner("observe", kind: .daemon)
        )

        // While the command holds its lease nothing retires.
        fixture.clock.advance(by: 100)
        await fixture.runtime.retireIdleSessions()
        try await command.access.ping()

        await command.close()
        fixture.clock.advance(by: 9)
        // A reader that comes and goes is no activity: the idle time still counts from the command.
        let visitor = try await fixture.runtime.openSession(
            deviceID: fixture.deviceID,
            owner: try Fixture.owner("visit", kind: .daemon)
        )
        await visitor.close()
        fixture.clock.advance(by: 1)
        await fixture.runtime.retireIdleSessions()

        try await fixture.waitForNoSession()
        #expect(!fixture.registry.owns(fixture.deviceID))
        await reader.close()
        _ = await fixture.runtime.shutdown()
    }

    @Test("Opening on purpose signals the refused readers; a refused reader signals nothing")
    func openingsAreSignaled() async throws {
        let fixture = try await Fixture.make()
        var openings = fixture.runtime.sessionOpenings().makeAsyncIterator()
        let count = Mutex(0)
        let counting = Task { [stream = fixture.runtime.sessionOpenings()] in
            for await _ in stream { count.withLock { $0 += 1 } }
        }
        _ = await fixture.openError(try Fixture.owner("read", kind: .daemon))

        let handle = try await fixture.runtime.openSession(deviceID: fixture.deviceID, owner: try Fixture.owner("tap"))
        #expect(await openings.next() != nil)
        // The Session is open: neither another command nor a reader opens it again.
        let again = try await fixture.runtime.openSession(deviceID: fixture.deviceID, owner: try Fixture.owner("tap"))
        let reader = try await fixture.runtime.openSession(
            deviceID: fixture.deviceID,
            owner: try Fixture.owner("read", kind: .daemon)
        )
        await reader.close()
        await again.close()
        await handle.close()
        _ = await fixture.runtime.shutdown()
        // The shutdown ends the stream: every signal was counted.
        await counting.value
        #expect(count.withLock { $0 } == 1)
    }

    @Test("A virtual device still opens for the apps, and their lease keeps it")
    func virtualOpensForPassiveKinds() async throws {
        let simulator = try Fixture.makeSimulator()
        let adapter = FakeSessionAdapter(devices: [simulator])
        let clock = FakeRuntimeClock()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-usage-virtual-passive",
            adapters: [adapter],
            policy: RuntimePolicy(idleRetentionNanoseconds: 10),
            clock: clock,
            idGenerator: FakeIDGenerator()
        )

        let handle = try await runtime.openSession(
            deviceID: simulator.deviceID,
            owner: try Fixture.owner("mirror", kind: .desktop)
        )
        clock.advance(by: 100)
        await runtime.retireIdleSessions()

        try await handle.access.ping()
        #expect(await adapter.createCount() == 1)
        await handle.close()
        _ = await runtime.shutdown()
    }

    // MARK: - Backoff (keeper with a scripted host)

    private static let second: UInt64 = 1_000_000_000

    @Test("Failed opens wait 5, 10, 20, 40, then 60 s at most")
    func failedOpensBackOff() async throws {
        let rig = try KeeperRig()
        await rig.keeper.request(rig.deviceID)
        try await Fixture.eventually { rig.opens.count >= 1 }

        var now: UInt64 = 0
        var delay = 5 * Self.second
        for _ in 0 ..< 6 {
            await rig.clock.advance(toSleepUntil: now + delay)
            now += delay
            delay = min(delay * 2, 60 * Self.second)
        }
        try await Fixture.eventually { rig.opens.count >= 7 }
        #expect(rig.opens.times == [0, 5, 15, 35, 75, 135, 195].map { $0 * Self.second })
        await rig.keeper.stopAll()
    }

    @Test("A Session that stays open 30 s starts the backoff over")
    func stableSessionResetsBackoff() async throws {
        let fixture = try await Fixture.make()
        _ = try await fixture.use()
        let deviceID = fixture.deviceID
        let adapter = fixture.adapter
        let clock = fixture.clock

        func lose() async {
            await fixture.runtime.invalidateSession(
                deviceID: deviceID,
                reason: TrailError(code: .deviceChanged, message: "The tunnel dropped.", retryable: true)
            )
        }
        /// Moves the Session clock one second at a time, giving the keeper time to park its sleep.
        func advance(upTo seconds: Int, until reached: @Sendable () async -> Bool) async throws -> Bool {
            for _ in 0 ..< seconds {
                try await Task.sleep(nanoseconds: 20_000_000)
                clock.advance(by: Self.second)
                try await Task.sleep(nanoseconds: 20_000_000)
                if await reached() { return true }
            }
            return await reached()
        }

        func settled() async throws {
            try await Fixture.eventually { await fixture.runtime.deviceUsage()[deviceID]?.state == .inUse }
        }

        // Two short Sessions in a row: the first waits at most 5 s, the second 8 to 10 s.
        await lose()
        let firstReopened = try await advance(upTo: 5) { await adapter.createCount() == 2 }
        #expect(firstReopened)
        try await settled()
        await lose()
        let tooEarly = try await advance(upTo: 7) { await adapter.createCount() == 3 }
        #expect(!tooEarly)
        let secondReopened = try await advance(upTo: 3) { await adapter.createCount() == 3 }
        #expect(secondReopened)
        try await settled()

        // The third lives 30 s: it reopens at once, and the next short one waits 5 s, not 16 s.
        clock.advance(by: 30 * Self.second)
        await lose()
        try await Fixture.eventually { await adapter.createCount() == 4 }
        try await settled()
        await lose()
        let reset = try await advance(upTo: 5) { await adapter.createCount() == 5 }
        #expect(reset)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A signal with the device still there does not cut a backoff wait")
    func signalWithDevicePresentKeepsWaiting() async throws {
        let rig = try KeeperRig()
        rig.power.withLock { $0 = .started }
        await rig.keeper.request(rig.deviceID)
        try await Fixture.eventually { rig.opens.count >= 1 }
        await rig.clock.waitForPendingSleeps(1)

        rig.signal.notify()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(rig.opens.count == 1)

        await rig.clock.advance(toSleepUntil: 5 * Self.second)
        try await Fixture.eventually { rig.opens.count >= 2 }
        await rig.keeper.stopAll()
    }

    @Test("A device back from away tries at once when its delay ran out while away, and waits the rest otherwise")
    func signalAfterAwayCutsWait() async throws {
        let rig = try KeeperRig()
        rig.power.withLock { $0 = .started }
        await rig.keeper.request(rig.deviceID)
        try await Fixture.eventually { rig.opens.count >= 1 }
        await rig.clock.waitForPendingSleeps(1)

        rig.power.withLock { $0 = .unavailable }
        let readsBefore = rig.powerReads.withLock { $0 }
        rig.signal.notify()
        try await Fixture.eventually { rig.powerReads.withLock { $0 } >= readsBefore + 2 }
        #expect(rig.opens.count == 1)

        // Away for 6 s, longer than the 5 s delay: back, it tries without waiting more.
        rig.clock.advance(by: 6 * Self.second)
        rig.power.withLock { $0 = .started }
        rig.signal.notify()
        try await Fixture.eventually { rig.opens.count >= 2 }
        #expect(rig.clock.now() == 6 * Self.second)

        // Fails again (delay 10 s), away and back after 1 s: it still waits the 9 s left.
        await rig.clock.waitForPendingSleeps(1)
        rig.power.withLock { $0 = .unavailable }
        rig.signal.notify()
        let readsAway = rig.powerReads.withLock { $0 }
        try await Fixture.eventually { rig.powerReads.withLock { $0 } >= readsAway + 1 }
        rig.clock.advance(by: 1 * Self.second)
        rig.power.withLock { $0 = .started }
        rig.signal.notify()
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.opens.count == 2)
        await rig.clock.advance(toSleepUntil: 16 * Self.second)
        try await Fixture.eventually { rig.opens.count >= 3 }
        await rig.keeper.stopAll()
    }

    @Test("A present device that keeps failing gives up after 10 minutes with the last code")
    func givesUpAfterTenMinutes() async throws {
        let rig = try KeeperRig()
        await rig.keeper.request(rig.deviceID)
        try await Fixture.eventually { rig.opens.count >= 1 }

        var now: UInt64 = 0
        var delay = 5 * Self.second
        for _ in 0 ..< 13 {
            await rig.clock.advance(toSleepUntil: now + delay)
            now += delay
            delay = min(delay * 2, 60 * Self.second)
        }
        try await Fixture.eventually { await rig.keeper.entry(of: rig.deviceID)?.state == .failed }
        #expect(await rig.keeper.entry(of: rig.deviceID)?.failureCode == .deviceNotReady)
        #expect(rig.opens.count == 14)
        #expect(rig.clock.pendingSleeps == 0)
        // Trying again starts the request over.
        await rig.keeper.request(rig.deviceID)
        try await Fixture.eventually { rig.opens.count >= 15 }
        await rig.keeper.stopAll()
    }

    @Test("Time the device is away does not count toward giving up")
    func awayTimeDoesNotCount() async throws {
        let rig = try KeeperRig()
        rig.power.withLock { $0 = .started }
        await rig.keeper.request(rig.deviceID)
        try await Fixture.eventually { rig.opens.count >= 1 }

        // Fail for 375 s with the device present (5, 10, 20, 40, then 60 s delays).
        var now: UInt64 = 0
        var delay = 5 * Self.second
        for _ in 0 ..< 9 {
            await rig.clock.advance(toSleepUntil: now + delay)
            now += delay
            delay = min(delay * 2, 60 * Self.second)
        }
        try await Fixture.eventually { rig.opens.count >= 10 }
        await rig.clock.waitForPendingSleeps(1)

        // The device goes away for far longer than the give-up window.
        rig.power.withLock { $0 = .unavailable }
        let readsBefore = rig.powerReads.withLock { $0 }
        rig.signal.notify()
        try await Fixture.eventually { rig.powerReads.withLock { $0 } >= readsBefore + 2 }
        await rig.clock.waitForPendingSleeps(1)
        rig.clock.advance(by: 700 * Self.second)
        await rig.clock.waitForPendingSleeps(1)
        let opensWhileAway = rig.opens.count

        // It returns and keeps failing: the clock restarts, so one more failure is not the end.
        rig.power.withLock { $0 = .started }
        rig.signal.notify()
        try await Fixture.eventually { rig.opens.count > opensWhileAway }
        await rig.clock.waitForPendingSleeps(1)
        #expect(await rig.keeper.entry(of: rig.deviceID)?.state != .failed)
        await rig.keeper.stopAll()
    }

    /// A keeper whose opens always fail with a retryable error, on a manual clock, with no jitter.
    private struct KeeperRig {
        let deviceID: DeviceID
        let clock = FakeRuntimeClock()
        let signal = DeviceAvailabilitySignal()
        let opens = OpenProbe()
        let power = LockedValue<DeviceObservedState?>(nil)
        let powerReads = LockedValue(0)
        let keeper: DeviceUsageKeeper

        init() throws {
            deviceID = try Fixture.makePhysical().deviceID
            let clock = clock
            let opens = opens
            let power = power
            let powerReads = powerReads
            let host = DeviceUsageKeeper.Host(
                openSession: { _, _ in
                    opens.record(at: clock.now())
                    throw TrailError(code: .deviceNotReady, message: "The tunnel dropped.", retryable: true)
                },
                generations: { _ in AsyncStream { $0.finish() } },
                livePower: { _ in
                    powerReads.withLock { $0 += 1 }
                    return power.withLock { $0 }
                },
                makeOwner: { try Fixture.owner("device.use") },
                requestEnded: { _ in }
            )
            keeper = DeviceUsageKeeper(
                host: host,
                clock: clock,
                reconnectIntervalNanoseconds: 5_000_000_000,
                reconnectCeilingNanoseconds: 60_000_000_000,
                stableSessionNanoseconds: 30_000_000_000,
                giveUpNanoseconds: 600_000_000_000,
                random: { 0 },
                signal: signal,
                changes: UsageChangeHub()
            )
        }
    }

    private final class LockedValue<Value: Sendable>: Sendable {
        private let lock: Mutex<Value>
        init(_ value: Value) { lock = Mutex(value) }
        func withLock<Result: Sendable>(_ body: (inout Value) -> Result) -> Result {
            lock.withLock { body(&$0) }
        }
    }

    private final class OpenProbe: Sendable {
        private let instants = Mutex<[UInt64]>([])
        var count: Int { instants.withLock { $0.count } }
        var times: [UInt64] { instants.withLock { $0 } }
        func record(at instant: UInt64) { instants.withLock { $0.append(instant) } }
    }

    // MARK: - Fixture

    private struct Fixture {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let clock: FakeRuntimeClock
        let registry: RecordingOwnershipRegistry
        let runtime: RuntimeCoordinator

        var deviceID: DeviceID { device.deviceID }

        static func make(watching: Bool = false) async throws -> Fixture {
            let device = try makePhysical()
            let adapter = FakeSessionAdapter(adapterID: "fake-ios-device", namespace: .iOSDevice, devices: [device])
            let clock = FakeRuntimeClock()
            let registry = RecordingOwnershipRegistry()
            let runtime = try RuntimeCoordinator(
                daemonBootID: "daemon-usage",
                adapters: [adapter],
                policy: RuntimePolicy(idleRetentionNanoseconds: 10),
                clock: clock,
                idGenerator: FakeIDGenerator(),
                ownership: registry
            )
            if watching { runtime.startOwnershipWatch() }
            return Fixture(device: device, adapter: adapter, clock: clock, registry: registry, runtime: runtime)
        }

        static func makePhysical() throws -> DeviceDescriptor {
            try DeviceDescriptor(
                deviceID: DeviceID(namespace: .iOSDevice, nativeIdentifier: "usage-iphone"),
                platform: .iOS,
                environment: .physical,
                name: "usage-iphone",
                runtime: "iOS 27.1",
                observedState: .started,
                bootIdentity: "boot-usage-iphone",
                physicalConnection: PhysicalDeviceConnection(
                    transports: [.usb],
                    activeTransport: .usb,
                    hardwareModel: "iPhone18,1"
                ),
                observedMonotonicNanoseconds: 1
            )
        }

        static func makeSimulator() throws -> DeviceDescriptor {
            try DeviceDescriptor(
                deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "usage-sim"),
                platform: .iOS,
                environment: .simulator,
                name: "usage-sim",
                runtime: "iOS 27.0",
                observedState: .started,
                bootIdentity: "boot-usage-sim",
                observedMonotonicNanoseconds: 1
            )
        }

        static func owner(_ operation: String, kind: SessionClientKind = .cli) throws -> SessionOwnerRequest {
            try SessionOwnerRequest(
                clientKind: kind,
                clientInstanceID: "usage-tests",
                operation: operation,
                correlationID: "correlation-\(operation)"
            )
        }

        func use() async throws -> DeviceUsage {
            try await runtime.useDevice(deviceID: deviceID, deadline: .seconds(30))
        }

        func openError(_ owner: SessionOwnerRequest) async -> TrailError? {
            do {
                let handle = try await runtime.openSession(deviceID: deviceID, owner: owner)
                await handle.close()
                return nil
            } catch {
                return error as? TrailError
            }
        }

        func useError() async -> TrailError? {
            do {
                _ = try await use()
                return nil
            } catch {
                return error as? TrailError
            }
        }

        func waitForNoSession() async throws {
            try await Self.eventually { await runtime.sessionSnapshots().isEmpty }
        }

        static func eventually(_ condition: @Sendable () async -> Bool) async throws {
            // A safety bound against a hang, not a budget: it returns as soon as the condition holds.
            for _ in 0..<4_000 {
                if await condition() { return }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            Issue.record("Condition never held")
        }
    }
}

private final class TransientReconnectAdapter: SessionAdapter, Sendable {
    private let base: FakeSessionAdapter
    private let expecting = Mutex(false)

    init(wrapping base: FakeSessionAdapter) {
        self.base = base
    }

    func setExpectsTransientReconnect(_ value: Bool) {
        expecting.withLock { $0 = value }
    }

    var adapterID: String { base.adapterID }
    var namespace: DeviceNamespace { base.namespace }

    func hostPlatformConfiguration() async -> HostPlatformConfiguration {
        await base.hostPlatformConfiguration()
    }

    func discoverDevices() async throws -> [DeviceDescriptor] {
        try await base.discoverDevices()
    }

    func probeHostReadiness() async throws -> HostReadinessProbe {
        try await base.probeHostReadiness()
    }

    func hostToolchainEvidence() async -> HostToolchainEvidence? {
        await base.hostToolchainEvidence()
    }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        try await base.resolveDevice(deviceID)
    }

    func startDevice(_ deviceID: DeviceID) async throws -> DeviceStartResult {
        try await base.startDevice(deviceID)
    }

    func stopDevice(_ deviceID: DeviceID) async throws -> DeviceStopResult {
        try await base.stopDevice(deviceID)
    }

    func restartDevice(_ deviceID: DeviceID) async throws -> DeviceRestartResult {
        try await base.restartDevice(deviceID)
    }

    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        try await base.createSession(for: device, token: token, policy: policy)
    }

    func livePowerState(of deviceID: DeviceID) async -> DeviceObservedState? {
        await base.livePowerState(of: deviceID)
    }

    func livePreferredRouteAvailable(of deviceID: DeviceID) async -> Bool {
        await base.livePreferredRouteAvailable(of: deviceID)
    }

    func liveUnavailability(of deviceID: DeviceID) async -> SafeDiagnostic? {
        await base.liveUnavailability(of: deviceID)
    }

    func expectsTransientReconnect(of _: DeviceID) async -> Bool {
        expecting.withLock { $0 }
    }

    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        await base.recoverSessionAbsence(for: deviceID)
    }

    func shutdownAdapter() async -> [CleanupFailure] {
        await base.shutdownAdapter()
    }
}
