import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("Session lifecycle rollback and generation races")
struct SessionLifecycleConcurrencyTests {
    @Test(
        "every setup failure rolls back in reverse and permits a clean retry",
        arguments: setupFailureCases
    )
    fileprivate func setupFailureRollback(testCase: SetupFailureCase) async throws {
        let fixture = try await Fixture.make(nativeIDs: ["rollback"])
        let deviceID = fixture.devices[0].deviceID
        await testCase.inject(into: fixture.adapter)

        let failure = await Self.openFailure(
            runtime: fixture.runtime,
            deviceID: deviceID,
            owner: try Self.owner("failed")
        )
        #expect(failure == testCase.expectedCode)
        #expect(await fixture.runtime.sessionSnapshots() == [])
        #expect(await fixture.adapter.activeSessionCount() == 0)
        #expect(await fixture.adapter.activeSetupResourceCount() == 0)

        let failedJournal = await fixture.adapter.recordedSetupJournal()
        #expect(Self.normalizedJournal(failedJournal) == testCase.expectedJournal)

        await testCase.clear(from: fixture.adapter)
        let retry = try await fixture.runtime.openSession(
            deviceID: deviceID,
            owner: try Self.owner("retry")
        )
        try await closingOnExit({ await retry.close() }) {
            #expect(retry.access.generation == 2)
            #expect(await fixture.adapter.activeSessionCount() == 1)
            #expect(
                await fixture.adapter.activeSetupResourceCount(for: deviceID)
                    == FakeSessionSetupResource.allCases.count
            )

            await retry.close()
        }
        let report = await fixture.runtime.shutdown()
        #expect(report.cleanupFailures.isEmpty)
        #expect(await fixture.adapter.activeSessionCount() == 0)
        #expect(await fixture.adapter.activeSetupResourceCount() == 0)
    }

    @Test("invalidation admitted before acquire fences until teardown completes")
    func invalidationBeforeAcquire() async throws {
        let fixture = try await Fixture.make(nativeIDs: ["invalidate-first"])
        let deviceID = fixture.devices[0].deviceID
        let old = try await fixture.runtime.openSession(
            deviceID: deviceID,
            owner: try Self.owner("old")
        )
        try await closingOnExit({ await old.close() }) {
            let oldSessionID = old.access.sessionID
            let shutdown = await fixture.adapter.barrier(for: .shutdown)
            await shutdown.close()

            await fixture.runtime.invalidateSession(
                deviceID: deviceID,
                reason: Self.invalidationReason
            )
            await shutdown.waitForArrivals(1)

            let acquireStarted = FakeStageBarrier()
            let replacementTask = Task {
                await acquireStarted.arriveAndWait()
                return try await fixture.runtime.openSession(
                    deviceID: deviceID,
                    owner: try Self.owner("replacement")
                )
            }
            await acquireStarted.waitForArrivals(1)

            try await closingOnExit({ await shutdown.open(); await Self.closeOutcome(replacementTask) }) {
                #expect(await fixture.adapter.activeSessionCount() == 1)
                #expect(await fixture.adapter.createCount() == 1)
                #expect(
                    await fixture.adapter.recordedEvents().filter {
                        $0.stage == .shutdown && $0.sessionID == oldSessionID
                    }.count == 1
                )

                await shutdown.open()
                let replacement = try await replacementTask.value
                #expect(replacement.access.generation == old.access.generation + 1)
                #expect(await fixture.adapter.activeSessionCount() == 1)
                #expect(await fixture.adapter.createCount() == 2)

                await old.close()
                let snapshot = try #require((await fixture.runtime.sessionSnapshots()).first)
                #expect(snapshot.sessionID == replacement.access.sessionID)
                #expect(snapshot.refcount == 1)
                #expect(snapshot.staleReleaseCount == 1)

                await replacement.close()
            }
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("acquire admitted before invalidation is fenced as one old generation")
    func acquireBeforeInvalidation() async throws {
        let fixture = try await Fixture.make(nativeIDs: ["acquire-first"])
        let deviceID = fixture.devices[0].deviceID
        let first = try await fixture.runtime.openSession(
            deviceID: deviceID,
            owner: try Self.owner("first")
        )
        try await closingOnExit({ await first.close() }) {
            let invalidateGate = FakeStageBarrier(open: false)
            let invalidation = Task {
                await invalidateGate.arriveAndWait()
                await fixture.runtime.invalidateSession(
                    deviceID: deviceID,
                    reason: Self.invalidationReason
                )
            }
            await invalidateGate.waitForArrivals(1)

            let second = try await fixture.runtime.openSession(
                deviceID: deviceID,
                owner: try Self.owner("second")
            )
            try await closingOnExit({ await second.close() }) {
                #expect(second.access.sessionID == first.access.sessionID)
                #expect(second.access.generation == first.access.generation)

                let shutdown = await fixture.adapter.barrier(for: .shutdown)
                await shutdown.close()
                await invalidateGate.open()
                await invalidation.value
                await shutdown.waitForArrivals(1)

                let replacementTask = Task {
                    try await fixture.runtime.openSession(
                        deviceID: deviceID,
                        owner: try Self.owner("replacement")
                    )
                }
                try await closingOnExit({ await shutdown.open(); await Self.closeOutcome(replacementTask) }) {
                    #expect(await fixture.adapter.activeSessionCount() == 1)
                    #expect(await fixture.adapter.createCount() == 1)

                    await shutdown.open()
                    let replacement = try await replacementTask.value
                    #expect(replacement.access.generation == first.access.generation + 1)
                    #expect(await fixture.adapter.activeSessionCount() == 1)

                    await first.close()
                    await second.close()
                    let snapshot = try #require((await fixture.runtime.sessionSnapshots()).first)
                    #expect(snapshot.sessionID == replacement.access.sessionID)
                    #expect(snapshot.refcount == 1)
                    #expect(snapshot.staleReleaseCount == 2)

                    await replacement.close()
                }
            }
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("idle sweep admitted before acquire blocks the next generation")
    func idleSweepBeforeAcquire() async throws {
        let fixture = try await Fixture.make(
            nativeIDs: ["sweep-first"],
            idleRetentionNanoseconds: 10
        )
        let deviceID = fixture.devices[0].deviceID
        let old = try await fixture.runtime.openSession(
            deviceID: deviceID,
            owner: try Self.owner("old")
        )
        await old.close()
        fixture.clock.advance(by: 10)

        let shutdown = await fixture.adapter.barrier(for: .shutdown)
        await shutdown.close()
        let sweep = Task { await fixture.runtime.retireIdleSessions() }
        await shutdown.waitForArrivals(1)

        let replacementTask = Task {
            try await fixture.runtime.openSession(
                deviceID: deviceID,
                owner: try Self.owner("replacement")
            )
        }
        try await closingOnExit({ await shutdown.open(); await Self.closeOutcome(replacementTask) }) {
            #expect(await fixture.adapter.activeSessionCount() == 1)
            #expect(await fixture.adapter.createCount() == 1)

            await shutdown.open()
            await sweep.value
            let replacement = try await replacementTask.value
            #expect(replacement.access.generation == old.access.generation + 1)
            #expect(await fixture.adapter.activeSessionCount() == 1)

            await replacement.close()
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("acquire admitted before idle sweep preserves the current generation")
    func acquireBeforeIdleSweep() async throws {
        let fixture = try await Fixture.make(
            nativeIDs: ["acquire-before-sweep"],
            idleRetentionNanoseconds: 10
        )
        let deviceID = fixture.devices[0].deviceID
        let first = try await fixture.runtime.openSession(
            deviceID: deviceID,
            owner: try Self.owner("first")
        )
        await first.close()
        fixture.clock.advance(by: 10)

        let sweepGate = FakeStageBarrier(open: false)
        let sweep = Task {
            await sweepGate.arriveAndWait()
            await fixture.runtime.retireIdleSessions()
        }
        await sweepGate.waitForArrivals(1)

        let acquired = try await fixture.runtime.openSession(
            deviceID: deviceID,
            owner: try Self.owner("acquired")
        )
        try await closingOnExit({ await acquired.close() }) {
            await sweepGate.open()
            await sweep.value

            #expect(acquired.access.sessionID == first.access.sessionID)
            #expect(acquired.access.generation == first.access.generation)
            #expect(await fixture.adapter.createCount() == 1)
            #expect(
                await fixture.adapter.recordedEvents().filter { $0.stage == .shutdown }.isEmpty
            )
            let snapshot = try #require((await fixture.runtime.sessionSnapshots()).first)
            #expect(snapshot.refcount == 1)
            #expect(snapshot.owners.count == 1)

            await acquired.close()
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("repeated teardown is idempotent and does not disturb device B")
    func repeatedTeardownIsPerDeviceAndIdempotent() async throws {
        let fixture = try await Fixture.make(nativeIDs: ["A", "B"])
        let deviceA = fixture.devices[0].deviceID
        let deviceB = fixture.devices[1].deviceID
        let handleA = try await fixture.runtime.openSession(
            deviceID: deviceA,
            owner: try Self.owner("A-old")
        )
        try await closingOnExit({ await handleA.close() }) {
            let firstASessionID = handleA.access.sessionID
            let handleB = try await fixture.runtime.openSession(
                deviceID: deviceB,
                owner: try Self.owner("B")
            )

            try await closingOnExit({ await handleB.close() }) {
                let shutdown = await fixture.adapter.barrier(for: .shutdown)
                await shutdown.close()
                await withDiscardingTaskGroup { group in
                    for _ in 0..<64 {
                        group.addTask {
                            await fixture.runtime.invalidateSession(
                                deviceID: deviceA,
                                reason: Self.invalidationReason
                            )
                        }
                    }
                }
                await shutdown.waitForArrivals(1)
                await withDiscardingTaskGroup { group in
                    for _ in 0..<64 {
                        group.addTask { await handleA.close() }
                    }
                }

                #expect(await fixture.adapter.activeSessionCount() == 2)
                #expect(
                    await fixture.adapter.recordedEvents().filter {
                        $0.stage == .shutdown && $0.sessionID == firstASessionID
                    }.count == 1
                )
                #expect(
                    await fixture.adapter.recordedEvents().filter {
                        $0.stage == .shutdown && $0.deviceID == deviceB
                    }.isEmpty
                )
                _ = try await handleB.access.ping()

                let replacementTask = Task {
                    try await fixture.runtime.openSession(
                        deviceID: deviceA,
                        owner: try Self.owner("A-replacement")
                    )
                }
                try await closingOnExit({ await shutdown.open(); await Self.closeOutcome(replacementTask) }) {
                    await shutdown.open()
                    let replacementA = try await replacementTask.value
                    #expect(replacementA.access.generation == handleA.access.generation + 1)
                    #expect(await fixture.adapter.activeSessionCount() == 2)
                    #expect(
                        await fixture.adapter.activeSetupResourceCount(for: deviceA)
                            == FakeSessionSetupResource.allCases.count
                    )

                    let firstACleanup = await fixture.adapter.recordedSetupJournal().filter {
                        $0.sessionID == firstASessionID && $0.action == .rolledBack
                    }
                    #expect(
                        firstACleanup.map(\.resource)
                            == Array(FakeSessionSetupResource.allCases.reversed())
                    )
                    #expect(Dictionary(grouping: firstACleanup, by: \.resource).values.allSatisfy {
                        $0.count == 1
                    })

                    await replacementA.close()
                }
                // The replacement handle is closed by now; its Session identity is still readable.
                let replacementA = try await replacementTask.value
                let liveSnapshots = await fixture.runtime.sessionSnapshots()
                let snapshotA = try #require(liveSnapshots.first { $0.deviceID == deviceA })
                let snapshotB = try #require(liveSnapshots.first { $0.deviceID == deviceB })
                #expect(snapshotA.sessionID == replacementA.access.sessionID)
                #expect(snapshotA.refcount == 0)
                #expect(snapshotA.owners.isEmpty)
                #expect(snapshotA.claims.isEmpty)
                #expect(snapshotB.sessionID == handleB.access.sessionID)
                #expect(snapshotB.refcount == 1)
                #expect(snapshotB.owners.count == 1)
                _ = try await handleB.access.ping()

                await handleB.close()
                let reports = await withTaskGroup(of: RuntimeShutdownReport.self) { group in
                    for _ in 0..<32 {
                        group.addTask { await fixture.runtime.shutdown() }
                    }
                    var reports: [RuntimeShutdownReport] = []
                    for await report in group {
                        reports.append(report)
                    }
                    return reports
                }

                #expect(reports.count == 32)
                #expect(reports.allSatisfy { $0.cleanupFailures.isEmpty })
                #expect((await fixture.runtime.sessionSnapshots()).isEmpty)
                #expect(await fixture.adapter.activeSessionCount() == 0)
                #expect(await fixture.adapter.activeSetupResourceCount() == 0)

                let teardownCounts = Dictionary(
                    grouping: await fixture.adapter.recordedEvents().filter { $0.stage == .shutdown },
                    by: { $0.sessionID }
                ).mapValues { $0.count }
                #expect(teardownCounts.values.allSatisfy { $0 == 1 })
                #expect(
                    await fixture.adapter.recordedEvents().filter { $0.stage == .adapterShutdown }.count
                        == 1
                )
            }
        }
    }

    private static let invalidationReason = TrailError(
        code: .deviceChanged,
        message: "The deterministic test invalidated the Session."
    )

    private static func openFailure(
        runtime: RuntimeCoordinator,
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async -> TrailErrorCode? {
        do {
            let unexpected = try await runtime.openSession(deviceID: deviceID, owner: owner)
            await unexpected.close()
            Issue.record("The injected setup stage should fail.")
            return nil
        } catch let error as TrailError {
            return error.code
        } catch {
            Issue.record("Expected TrailError, got \(type(of: error)).")
            return nil
        }
    }

    /// Closes the handle a spawned open resolved to, if any, so an aborted test never drops it.
    private static func closeOutcome(_ task: Task<SessionHandle, any Error>) async {
        if let handle = try? await task.value {
            await handle.close()
        }
    }

    private static func normalizedJournal(
        _ entries: [FakeSessionSetupJournalEntry]
    ) -> [String] {
        entries.map { "\($0.action.rawValue):\($0.resource.rawValue)" }
    }

    @Test("the daemon's shutdown lets each ready connection put things back first; an idle retirement does not")
    func runtimeShutdownPreparation() async throws {
        let fixture = try await Fixture.make(
            nativeIDs: ["prepare-idle", "prepare-shutdown"],
            idleRetentionNanoseconds: 10
        )
        let idle = try await fixture.runtime.openSession(
            deviceID: fixture.devices[0].deviceID,
            owner: try Self.owner("idle")
        )
        await idle.close()
        fixture.clock.advance(by: 10)
        let teardown = await fixture.adapter.barrier(for: .shutdown)
        await fixture.runtime.retireIdleSessions()
        await teardown.waitForArrivals(1)
        let afterRetire = await fixture.adapter.recordedEvents()
        #expect(afterRetire.contains { $0.stage == .shutdown })
        #expect(!afterRetire.contains { $0.stage == .prepareShutdown })

        let live = try await fixture.runtime.openSession(
            deviceID: fixture.devices[1].deviceID,
            owner: try Self.owner("live")
        )
        await live.close()
        _ = await fixture.runtime.shutdown()
        let stages = await fixture.adapter.recordedEvents()
            .filter { $0.sessionID == live.access.sessionID }
            .map(\.stage)
        let prepared = try #require(stages.firstIndex(of: .prepareShutdown))
        let tornDown = try #require(stages.firstIndex(of: .shutdown))
        #expect(prepared < tornDown)
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "lifecycle-\(suffix)",
            operation: "lifecycle.test",
            correlationID: "correlation-\(suffix)"
        )
    }

    private static func device(nativeID: String) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID),
            platform: .iOS,
            environment: .simulator,
            name: "Device \(nativeID)",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-\(nativeID)",
            observedMonotonicNanoseconds: 1
        )
    }

    private struct Fixture {
        let devices: [DeviceDescriptor]
        let adapter: FakeSessionAdapter
        let clock: FakeRuntimeClock
        let runtime: RuntimeCoordinator

        static func make(
            nativeIDs: [String],
            idleRetentionNanoseconds: UInt64 = RuntimePolicy.default.idleRetentionNanoseconds
        ) async throws -> Fixture {
            let devices = try nativeIDs.map(SessionLifecycleConcurrencyTests.device(nativeID:))
            let adapter = FakeSessionAdapter(devices: devices)
            let clock = FakeRuntimeClock()
            let runtime = try RuntimeCoordinator(
                daemonBootID: "daemon-lifecycle",
                adapters: [adapter],
                policy: RuntimePolicy(idleRetentionNanoseconds: idleRetentionNanoseconds),
                clock: clock,
                idGenerator: FakeIDGenerator()
            )
            return Fixture(devices: devices, adapter: adapter, clock: clock, runtime: runtime)
        }
    }
}

private enum SetupFailurePoint: Sendable {
    case resolve
    case createBoundary
    case resource(FakeSessionSetupResource)
    case readinessPing
}

private struct SetupFailureCase: Sendable, CustomTestStringConvertible {
    let point: SetupFailurePoint
    let expectedCode: TrailErrorCode
    let expectedJournal: [String]

    var testDescription: String {
        switch point {
        case .resolve:
            "resolve"
        case .createBoundary:
            "create-boundary"
        case let .resource(resource):
            resource.rawValue
        case .readinessPing:
            "readiness-ping"
        }
    }

    func inject(into adapter: FakeSessionAdapter) async {
        let fault = FakeStageFault(
            error: TrailError(code: expectedCode, message: "Injected setup failure.")
        )
        switch point {
        case .resolve:
            await adapter.setFault(fault, at: .resolve)
        case .createBoundary:
            await adapter.setFault(fault, at: .create)
        case let .resource(resource):
            await adapter.setSetupFault(fault, at: resource)
        case .readinessPing:
            await adapter.setFault(fault, at: .ping)
        }
    }

    func clear(from adapter: FakeSessionAdapter) async {
        switch point {
        case .resolve:
            await adapter.setFault(nil, at: .resolve)
        case .createBoundary:
            await adapter.setFault(nil, at: .create)
        case let .resource(resource):
            await adapter.setSetupFault(nil, at: resource)
        case .readinessPing:
            await adapter.setFault(nil, at: .ping)
        }
    }
}

private let setupFailureCases: [SetupFailureCase] = [
    SetupFailureCase(
        point: .resolve,
        expectedCode: .deviceNotReady,
        expectedJournal: []
    ),
    SetupFailureCase(
        point: .createBoundary,
        expectedCode: .runnerBuildFailed,
        expectedJournal: []
    ),
    SetupFailureCase(
        point: .resource(.artifactReservation),
        expectedCode: .runnerBuildFailed,
        expectedJournal: [
            "started:artifactReservation",
            "rolledBack:artifactReservation",
        ]
    ),
    SetupFailureCase(
        point: .resource(.runnerProcess),
        expectedCode: .runnerUnavailable,
        expectedJournal: [
            "started:artifactReservation",
            "started:runnerProcess",
            "rolledBack:runnerProcess",
            "rolledBack:artifactReservation",
        ]
    ),
    SetupFailureCase(
        point: .resource(.privateTransport),
        expectedCode: .runnerUnavailable,
        expectedJournal: [
            "started:artifactReservation",
            "started:runnerProcess",
            "started:privateTransport",
            "rolledBack:privateTransport",
            "rolledBack:runnerProcess",
            "rolledBack:artifactReservation",
        ]
    ),
    SetupFailureCase(
        point: .readinessPing,
        expectedCode: .runnerUnavailable,
        expectedJournal: [
            "started:artifactReservation",
            "started:runnerProcess",
            "started:privateTransport",
            "rolledBack:privateTransport",
            "rolledBack:runnerProcess",
            "rolledBack:artifactReservation",
        ]
    ),
]
