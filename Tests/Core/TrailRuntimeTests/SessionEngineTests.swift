import Testing
@testable import TrailRuntime
import TrailRuntimeTestSupport

struct SessionEngineTests {
    @Test("One hundred concurrent acquires share one creation and own distinct leases")
    func concurrentAcquireCohort() async throws {
        let fixture = try await Fixture.make()
        // Every acquire reports an outcome instead of throwing, so a failure in one task can never
        // drop the handles the other tasks already acquired.
        let outcomes = await withTaskGroup(of: Result<SessionHandle, any Error>.self) { group in
            for index in 0 ..< 100 {
                group.addTask {
                    await fixture.runtime.openSessionOutcome(
                        deviceID: fixture.device.deviceID,
                        owner: Result { try Self.owner(index) },
                    )
                }
            }
            var outcomes: [Result<SessionHandle, any Error>] = []
            for await outcome in group {
                outcomes.append(outcome)
            }
            return outcomes
        }
        let handles = outcomes.compactMap { try? $0.get() }

        try await closingOnExit({ await Self.closeAll(handles) }) {
            for outcome in outcomes {
                _ = try outcome.get()
            }
            let snapshots = await fixture.runtime.sessionSnapshots()
            let snapshot = try #require(snapshots.first)
            let createCount = await fixture.adapter.createCount()
            #expect(handles.count == 100)
            #expect(snapshot.refcount == 100)
            #expect(snapshot.owners.count == 100)
            #expect(createCount == 1)

            await Self.closeAll(handles)
            let afterClose = try #require(await (fixture.runtime.sessionSnapshots()).first)
            #expect(afterClose.refcount == 0)
            #expect(afterClose.owners.isEmpty)
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("Different devices create in parallel while the same device remains single-flight")
    func devicesProgressIndependently() async throws {
        let first = try Self.device(nativeID: "A", name: "A")
        let second = try Self.device(nativeID: "B", name: "B")
        let adapter = FakeSessionAdapter(devices: [first, second])
        let createBarrier = await adapter.barrier(for: .create)
        await createBarrier.close()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon",
            adapters: [adapter],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator(),
        )

        // Outcomes, not throwing `async let`s: a failed sibling must not orphan the other handle.
        async let firstOutcome = runtime.openSessionOutcome(
            deviceID: first.deviceID,
            owner: Result { try Self.owner(1) },
        )
        async let secondOutcome = runtime.openSessionOutcome(
            deviceID: second.deviceID,
            owner: Result { try Self.owner(2) },
        )
        await createBarrier.waitForArrivals(2)
        let arrivals = await createBarrier.arrivals
        #expect(arrivals == 2)
        await createBarrier.open()

        let outcomes = await [firstOutcome, secondOutcome]
        let acquired = outcomes.compactMap { try? $0.get() }
        try await closingOnExit({ await Self.closeAll(acquired) }) {
            for outcome in outcomes {
                _ = try outcome.get()
            }
            await Self.closeAll(acquired)
        }
        _ = await runtime.shutdown()
    }

    @Test("Scoped operations release once on success and failure")
    func scopedRelease() async throws {
        let fixture = try await Fixture.make()
        let value = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(1),
        ) { access in
            _ = try await access.ping()
            return 42
        }
        #expect(value == 42)
        #expect(await (fixture.runtime.sessionSnapshots()).first?.refcount == 0)

        do {
            let _: Int = try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: Self.owner(2),
            ) { _ in
                throw TrailError(code: .internal, message: "expected")
            }
            Issue.record("The scoped operation should throw")
        } catch let error as TrailError {
            #expect(error.code == .internal)
        }
        #expect(await (fixture.runtime.sessionSnapshots()).first?.refcount == 0)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A ready Session reacquires through its connection without platform rediscovery")
    func readyReacquireUsesConnectionFence() async throws {
        let fixture = try await Fixture.make()
        let first = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(1),
        )
        await first.close()
        await fixture.adapter.setFault(
            FakeStageFault(
                error: TrailError(code: .deviceNotReady, message: "rediscovery must not run"),
            ),
            at: .resolve,
        )

        let second = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(2),
        )

        try await closingOnExit({ await second.close() }) {
            #expect(second.access.sessionID == first.access.sessionID)
            #expect(second.access.generation == first.access.generation)
            #expect(await fixture.adapter.createCount() == 1)
            await second.close()
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("A failed ready-connection fence retires the generation before reacquire")
    func readyFenceFailureRetiresGeneration() async throws {
        let fixture = try await Fixture.make()
        let first = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(1),
        )
        await first.close()
        // A fence failure that another generation cannot fix retires the generation and fails
        // the acquire at once (a Runner loss reopens inside the same open: SessionLeaseReadinessTests).
        await fixture.adapter.setFault(
            FakeStageFault(
                error: TrailError(code: .deviceNotReady, message: "device not ready"),
            ),
            at: .ping,
        )

        do {
            _ = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: Self.owner(2),
            )
            Issue.record("The failed connection fence should reject the acquire")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotReady)
        }

        await fixture.adapter.setFault(nil, at: .ping)
        let replacement = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(3),
        )
        try await closingOnExit({ await replacement.close() }) {
            #expect(replacement.access.generation == first.access.generation + 1)
            #expect(await fixture.adapter.createCount() == 2)
            await replacement.close()
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("Runner maintenance claim conflicts immediately and names its holder")
    func typedClaimConflict() async throws {
        let fixture = try await Fixture.make()
        let first = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(1),
        )
        try await closingOnExit({ await first.close() }) {
            let second = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: Self.owner(2),
            )
            try await closingOnExit({ await second.close() }) {
                let hold = FakeStageBarrier(open: false)
                let firstClaim = Task {
                    try await first.withClaim(.runnerMaintenance) { _ in
                        await hold.arriveAndWait()
                    }
                }
                await hold.waitForArrivals(1)

                do {
                    try await second.withClaim(.runnerMaintenance) { _ in () }
                    Issue.record("The conflicting claim should fail")
                } catch let error as TrailError {
                    #expect(error.code == .claimConflict)
                    #expect(error.details.first?.key == "holderOwnerId")
                }

                await hold.open()
                try await firstClaim.value
                await first.close()
                await second.close()
            }
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("While a Scenario runs, only its own session changes the device; reading still works")
    func scenarioRunReservesTheDevice() async throws {
        let fixture = try await Fixture.make()
        let run = try await fixture.runtime.openSession(deviceID: fixture.device.deviceID, owner: Self.owner(1))
        try await closingOnExit({ await run.close() }) {
            let other = try await fixture.runtime.openSession(deviceID: fixture.device.deviceID, owner: Self.owner(2))
            try await closingOnExit({ await other.close() }) {
                let hold = FakeStageBarrier(open: false)
                let claim = Task {
                    try await run.withClaim(.scenarioRun) { _ in await hold.arriveAndWait() }
                }
                await hold.waitForArrivals(1)

                do {
                    _ = try await other.access.performOrderedMutation(label: "other") {}
                    Issue.record("Another client changed the device during the Run")
                } catch let error as TrailError {
                    #expect(error.code == .claimConflict)
                    #expect(error.details.first { $0.key == "holder" }?.value == "scenarioRun")
                }
                _ = try await run.access.performOrderedMutation(label: "step") {}
                _ = try await other.access.performOrderedMutation(label: "read", changesDevice: false) {}

                await hold.open()
                try await claim.value
                _ = try await other.access.performOrderedMutation(label: "after") {}
            }
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("Mutations execute in explicit admission order")
    func mutationFIFO() async throws {
        let fixture = try await Fixture.make()
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(1),
        )
        try await closingOnExit({ await handle.close() }) {
            let firstGate = FakeStageBarrier(open: false)
            let ledger = OrderLedger()

            let first = Task {
                try await handle.access.performOrderedMutation(label: "first") {
                    await ledger.append("first-start")
                    await firstGate.arriveAndWait()
                    await ledger.append("first-end")
                }
            }
            await firstGate.waitForArrivals(1)
            let second = Task {
                try await handle.access.performOrderedMutation(label: "second") {
                    await ledger.append("second")
                }
            }
            await firstGate.open()

            let firstReceipt = try await first.value
            let secondReceipt = try await second.value
            let values = await ledger.values
            #expect(firstReceipt.sequence < secondReceipt.sequence)
            #expect(values == ["first-start", "first-end", "second"])
            await handle.close()
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("A queued mutation keeps the confirmation of the call that enqueued it (P-b)")
    func mutationKeepsItsOwnConfirmation() async throws {
        let fixture = try await Fixture.make()
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(1),
        )
        try await closingOnExit({ await handle.close() }) {
            let firstGate = FakeStageBarrier(open: false)
            let ledger = OrderLedger()

            let first = Task {
                try await SessionCallConfirmation.$isConfirmed.withValue(true) {
                    try await handle.access.performOrderedMutation(label: "first") {
                        await ledger.append("first-confirmed=\(SessionCallConfirmation.isConfirmed)")
                        await firstGate.arriveAndWait()
                    }
                }
            }
            await firstGate.waitForArrivals(1)
            // Enqueued behind the confirmed one, by a call that did not confirm. It starts from the
            // confirmed mutation's completion, which must not leak its confirmation.
            let second = Task {
                try await handle.access.performOrderedMutation(label: "second") {
                    await ledger.append("second-confirmed=\(SessionCallConfirmation.isConfirmed)")
                }
            }
            await firstGate.open()

            _ = try await first.value
            _ = try await second.value
            #expect(await ledger.values == ["first-confirmed=true", "second-confirmed=false"])
            await handle.close()
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("Invalidation fences an old lease and never changes the next generation refcount")
    func staleLeaseIsFenced() async throws {
        let fixture = try await Fixture.make()
        let old = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(1),
        )
        try await closingOnExit({ await old.close() }) {
            await fixture.runtime.invalidateSession(
                deviceID: fixture.device.deviceID,
                reason: TrailError(code: .deviceChanged, message: "new boot"),
            )
            let replacement = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: Self.owner(2),
            )
            try await closingOnExit({ await replacement.close() }) {
                #expect(replacement.access.generation > old.access.generation)

                do {
                    _ = try await old.access.ping()
                    Issue.record("The old lease should be fenced")
                } catch let error as TrailError {
                    #expect(error.code == .sessionStale)
                }
                await old.close()
                let snapshot = try #require(await (fixture.runtime.sessionSnapshots()).first)
                #expect(snapshot.refcount == 1)
                #expect(snapshot.staleReleaseCount == 1)
                await replacement.close()
            }
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("A device stopped outside Trail loses its Session; a running or unreadable one keeps it")
    func powerWatchRetiresStoppedDevice() async throws {
        let fixture = try await Fixture.make()
        let deviceID = fixture.device.deviceID
        let handle = try await fixture.runtime.openSession(deviceID: deviceID, owner: Self.owner(1))

        try await closingOnExit({ await handle.close() }) {
            // No cheap read, then a running device: the Session stays.
            #expect(await fixture.runtime.retireSessionsOfStoppedDevices().isEmpty)
            await fixture.adapter.setLivePowerState(.started, of: deviceID)
            #expect(await fixture.runtime.retireSessionsOfStoppedDevices().isEmpty)
            _ = try await handle.access.ping()

            // Shutting down (Device Hub closed, `simctl shutdown`): retired at once, Runner included.
            await fixture.adapter.setLivePowerState(.transitioning, of: deviceID)
            #expect(await fixture.runtime.retireSessionsOfStoppedDevices() == [deviceID])
            do {
                _ = try await handle.access.ping()
                Issue.record("The Session of a stopped device should be fenced")
            } catch let error as TrailError {
                #expect(error.code == .sessionStale)
            }
            await handle.close()
        }
        // Retirement tears the connection down in the background.
        var remaining = await fixture.adapter.activeSessionCount()
        for _ in 0 ..< 1_000 where remaining > 0 {
            await Task.yield()
            remaining = await fixture.adapter.activeSessionCount()
        }
        #expect(remaining == 0)
        _ = await fixture.runtime.shutdown()
    }

    @Test("The power watch retires a stopped device on a change signal, not on an interval")
    func powerWatchReactsToChangeSignal() async throws {
        let device = try Self.device(nativeID: "device", name: "iPhone")
        let adapter = FakeSessionAdapter(devices: [device])
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon",
            adapters: [adapter],
            policy: RuntimePolicy(devicePowerWatchIntervalNanoseconds: 3_600_000_000_000),
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator(),
        )
        let (changes, signal) = AsyncStream<Void>.makeStream()
        runtime.startPowerWatch(changes: changes)
        let handle = try await runtime.openSession(deviceID: device.deviceID, owner: Self.owner(1))

        try await closingOnExit({ await handle.close() }) {
            await adapter.setLivePowerState(.transitioning, of: device.deviceID)
            signal.yield()
            var fenced = false
            for _ in 0 ..< 1_000_000 where !fenced {
                do {
                    _ = try await handle.access.ping()
                    await Task.yield()
                } catch let error as TrailError {
                    fenced = error.code == .sessionStale
                }
            }
            #expect(fenced)
            await handle.close()
        }
        signal.finish()
        _ = await runtime.shutdown()
    }

    @Test("A stale lease cannot invalidate its replacement generation")
    func staleLeaseCannotInvalidateReplacement() async throws {
        let fixture = try await Fixture.make()
        let old = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(1),
        )
        try await closingOnExit({ await old.close() }) {
            await fixture.runtime.invalidateSession(
                deviceID: fixture.device.deviceID,
                reason: TrailError(code: .deviceChanged, message: "replace old generation"),
            )
            let replacement = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: Self.owner(2),
            )

            try await closingOnExit({ await replacement.close() }) {
                await old.access.invalidateSession(
                    TrailError(code: .deviceChanged, message: "stale access must be ignored"),
                )

                let receipt = try await replacement.access.ping()
                #expect(receipt.generation == replacement.access.generation)
                let snapshot = try #require(await (fixture.runtime.sessionSnapshots()).first)
                #expect(snapshot.generation == replacement.access.generation)
                #expect(snapshot.refcount == 1)
                await old.close()
                await replacement.close()
            }
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("Deferred invalidation retires the generation after its lease closes")
    func deferredInvalidationSurvivesLeaseClose() async throws {
        let fixture = try await Fixture.make()
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(1),
        )
        try await closingOnExit({ await handle.close() }) {
            let generation = handle.access.generation
            let invalidationInstalled = FakeStageBarrier(open: false)
            let mutation = Task {
                try await handle.access.performOrderedMutation(label: "boot-fence") {
                    await handle.access.invalidateSession(
                        TrailError(code: .deviceChanged, message: "boot changed"),
                    )
                    await invalidationInstalled.arriveAndWait()
                }
            }
            await invalidationInstalled.waitForArrivals(1)

            await handle.close()
            await invalidationInstalled.open()

            do {
                _ = try await mutation.value
                Issue.record("The boot-fenced mutation must surface deviceChanged")
            } catch let error as TrailError {
                #expect(error.code == .deviceChanged)
            }
            let replacement = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: Self.owner(2),
            )
            try await closingOnExit({ await replacement.close() }) {
                #expect(replacement.access.generation == generation + 1)
                await replacement.close()
            }
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("Uncertain teardown quarantines before recovery allows a new generation")
    func quarantineRecovery() async throws {
        let fixture = try await Fixture.make()
        let first = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(1),
        )
        try await closingOnExit({ await first.close() }) {
            await fixture.adapter.setTeardownAbsenceProven(false)
            await fixture.runtime.invalidateSession(
                deviceID: fixture.device.deviceID,
                reason: TrailError(code: .runnerUnavailable, message: "uncertain"),
            )
            await fixture.adapter.setRecoveryAbsenceProven(true)

            let second = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: Self.owner(2),
            )
            try await closingOnExit({ await second.close() }) {
                #expect(second.access.generation > first.access.generation)
                let events = await fixture.adapter.recordedEvents()
                #expect(events.contains { $0.stage == .recover })
                await first.close()
                await second.close()
            }
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("A clean setup failure is not cached and a later acquire succeeds")
    func setupRollbackAllowsRetry() async throws {
        let fixture = try await Fixture.make()
        await fixture.adapter.setFault(
            FakeStageFault(
                error: TrailError(code: .runnerBuildFailed, message: "injected"),
            ),
            at: .create,
        )
        do {
            _ = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: Self.owner(1),
            )
            Issue.record("The injected setup failure should escape")
        } catch let error as TrailError {
            #expect(error.code == .runnerBuildFailed)
        }

        await fixture.adapter.setFault(nil, at: .create)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(2),
        )
        #expect(handle.access.generation == 2)
        await handle.close()
        _ = await fixture.runtime.shutdown()
    }

    @Test("Cancelling the only creation waiter cleans any late resource")
    func cancelledCreationWaiter() async throws {
        let fixture = try await Fixture.make()
        let createBarrier = await fixture.adapter.barrier(for: .create)
        await createBarrier.close()
        let shutdownBarrier = await fixture.adapter.barrier(for: .shutdown)
        let shutdownCompleteBarrier = await fixture.adapter.barrier(for: .shutdownComplete)
        let open = Task {
            try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: Self.owner(1),
            )
        }
        await createBarrier.waitForArrivals(1)
        open.cancel()
        await createBarrier.open()
        do {
            let leaked = try await open.value
            await leaked.close()
            Issue.record("The cancelled waiter should not receive a handle")
        } catch {
            #expect(error is CancellationError || (error as? TrailError)?.code == .cancelled)
        }
        await shutdownBarrier.waitForArrivals(1)
        await shutdownCompleteBarrier.waitForArrivals(1)
        let active = await fixture.adapter.activeSessionCount()
        #expect(active == 0)
        _ = await fixture.runtime.shutdown()
    }

    private static func closeAll(_ handles: [SessionHandle]) async {
        await withDiscardingTaskGroup { group in
            for handle in handles {
                group.addTask { await handle.close() }
            }
        }
    }

    private static func owner(_ index: Int) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "test-\(index)",
            operation: "test.operation",
            correlationID: "correlation-\(index)",
        )
    }

    private static func device(nativeID: String, name: String) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID),
            platform: .iOS,
            environment: .simulator,
            name: name,
            runtime: "iOS",
            observedState: .started,
            bootIdentity: "boot-\(nativeID)",
            observedMonotonicNanoseconds: 1,
        )
    }

    private struct Fixture {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let runtime: RuntimeCoordinator

        static func make() async throws -> Fixture {
            let device = try SessionEngineTests.device(nativeID: "device", name: "iPhone")
            let adapter = FakeSessionAdapter(devices: [device])
            let runtime = try RuntimeCoordinator(
                daemonBootID: "daemon",
                adapters: [adapter],
                clock: FakeRuntimeClock(),
                idGenerator: FakeIDGenerator(),
            )
            return Fixture(device: device, adapter: adapter, runtime: runtime)
        }
    }

    private actor OrderLedger {
        var values: [String] = []

        func append(_ value: String) {
            values.append(value)
        }
    }
}

private extension RuntimeCoordinator {
    /// Opens a Session and reports the outcome as a value, so concurrent opens keep every handle
    /// they acquired even when a sibling fails.
    func openSessionOutcome(
        deviceID: DeviceID,
        owner: Result<SessionOwnerRequest, any Error>,
    ) async -> Result<SessionHandle, any Error> {
        do {
            return .success(try await openSession(deviceID: deviceID, owner: try owner.get()))
        } catch {
            return .failure(error)
        }
    }
}
