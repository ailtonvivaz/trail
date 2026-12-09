import MCP
import Testing
import TrailClient
import TrailLogging

@testable import TrailMCP

/// The server remembers what it last showed the agent, so the wait that follows needs no
/// `baseline`. The memory is per server instance; these tests drive the real tools through the
/// catalog to prove they share one.
@Suite("TrailMCP observation memory")
struct TrailMCPObservationMemoryTests {
    private typealias Fixtures = TrailMCPBudgetFixtures

    private func reference(
        device: String = Fixtures.deviceID,
        application: String = Fixtures.applicationID,
        mutation: UInt64 = 1
    ) -> ObservationReference {
        ObservationReference(
            snapshotID: "snapshot-\(mutation)",
            deviceID: device,
            applicationID: application,
            sessionID: "session",
            generation: 1,
            mutationSequence: mutation,
            semanticFingerprint: String(repeating: "a", count: 64)
        )
    }

    // MARK: The memory itself

    @Test("an observation is found by device and application, and the newest replaces the older")
    func keyedByDeviceAndApplication() async {
        let memory = TrailMCPObservationMemory()
        let first = reference(mutation: 1)
        let second = reference(mutation: 2)
        let other = reference(application: "com.example.Other", mutation: 3)

        #expect(await memory.lastObservation(deviceID: Fixtures.deviceID, applicationID: nil) == nil)

        await memory.record(semantic: first, visual: nil, deviceSelector: nil)
        await memory.record(semantic: other, visual: nil, deviceSelector: nil)
        await memory.record(semantic: second, visual: nil, deviceSelector: nil)

        let found = await memory.lastObservation(
            deviceID: Fixtures.deviceID, applicationID: Fixtures.applicationID)
        #expect(found?.semantic == second)
        let otherFound = await memory.lastObservation(
            deviceID: Fixtures.deviceID, applicationID: "com.example.Other")
        #expect(otherFound?.semantic == other)
        #expect(
            await memory.lastObservation(deviceID: "android:other", applicationID: Fixtures.applicationID)
                == nil)
        // No application named: the device's latest observation.
        #expect(
            await memory.lastObservation(deviceID: Fixtures.deviceID, applicationID: nil)?.semantic
                == second)
    }

    @Test("a device named by selector finds what was recorded under that selector")
    func selectorAlias() async {
        let memory = TrailMCPObservationMemory()
        let observed = reference()
        await memory.record(semantic: observed, visual: nil, deviceSelector: "@started")

        let bySelector = await memory.lastObservation(
            deviceID: "@started", applicationID: Fixtures.applicationID)
        let byCanonical = await memory.lastObservation(
            deviceID: Fixtures.deviceID, applicationID: Fixtures.applicationID)
        #expect(bySelector?.semantic == observed)
        #expect(byCanonical?.semantic == observed)
    }

    @Test("a newer semantic observation drops the older visual reference")
    func newerObservationReplacesVisual() async {
        let memory = TrailMCPObservationMemory()
        let visual = VisualObservationReference(
            deviceID: Fixtures.deviceID, sessionID: "session", generation: 1, mutationSequence: 1,
            epoch: 1, sequence: 1, fingerprint: String(repeating: "b", count: 64))
        await memory.record(semantic: reference(mutation: 1), visual: visual, deviceSelector: nil)
        await memory.record(semantic: reference(mutation: 2), visual: nil, deviceSelector: nil)

        let found = await memory.lastObservation(
            deviceID: Fixtures.deviceID, applicationID: Fixtures.applicationID)
        #expect(found?.visual == nil)
    }

    @Test("two memories do not share state")
    func noGlobalState() async {
        let first = TrailMCPObservationMemory()
        let second = TrailMCPObservationMemory()
        await first.record(semantic: reference(), visual: nil, deviceSelector: nil)

        #expect(
            await second.lastObservation(
                deviceID: Fixtures.deviceID, applicationID: Fixtures.applicationID) == nil)
    }

    @Test("concurrent recordings and lookups finish with the last writer's value intact")
    func concurrentAccess() async {
        let memory = TrailMCPObservationMemory()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<50 {
                group.addTask {
                    await memory.record(
                        semantic: self.reference(mutation: UInt64(index)),
                        visual: nil,
                        deviceSelector: nil
                    )
                    _ = await memory.lastObservation(
                        deviceID: Fixtures.deviceID, applicationID: Fixtures.applicationID)
                }
            }
        }
        #expect(
            await memory.lastObservation(
                deviceID: Fixtures.deviceID, applicationID: Fixtures.applicationID) != nil)
    }

    // MARK: The tools of one catalog share it

    @Test("snapshot, then change: the wait starts from the snapshot")
    func snapshotThenChange() async throws {
        let snapshot = Fixtures.screen(mutationSequence: 21)
        var handlers = baseHandlers()
        handlers.capturePerceptionSnapshot = { _, _ in snapshot }
        let (catalog, client) = makeCatalog(handlers: handlers)

        _ = try await call(catalog, "snapshot", [
            "deviceId": .string(Fixtures.deviceID),
            "applicationId": .string(Fixtures.applicationID),
        ])
        _ = try await call(catalog, "wait_for_screen_change", changeWait())

        #expect(try await waitBaseline(client) == snapshot.reference)
    }

    @Test("action, then change: the wait starts from the action's screen")
    func actionThenChange() async throws {
        let policy = try InputCompletionPolicy(
            mode: .change,
            signal: .semantic,
            applicationID: nil,
            timeoutMilliseconds: SynchronizationLimits.defaultTimeoutMilliseconds,
            pollIntervalMilliseconds: SynchronizationLimits.defaultPollIntervalMilliseconds,
            quietWindowMilliseconds: SynchronizationLimits.defaultQuietWindowMilliseconds,
            visualDifferenceThresholdPermille: SynchronizationLimits.defaultVisualDifferenceThresholdPermille
        )
        let receipt = try Fixtures.tapWithWait(policy: policy)
        var handlers = baseHandlers()
        handlers.performInput = { _, _, _, _ in receipt }
        let (catalog, client) = makeCatalog(handlers: handlers)

        _ = try await call(catalog, "tap", [
            "deviceId": .string(Fixtures.deviceID),
            "query": ["label": "Wi-Fi"],
            "completion": ["mode": "change", "signal": "semantic"],
        ])
        _ = try await call(catalog, "wait_for_screen_change", changeWait())

        #expect(
            try await waitBaseline(client) == receipt.synchronization?.terminalSnapshot?.reference)
    }

    @Test("scroll, then change: the wait starts from the scroll's screen")
    func scrollThenChange() async throws {
        let scrolled = Fixtures.scrollResult(
            deviceID: Fixtures.deviceID, applicationID: Fixtures.applicationID)
        var handlers = baseHandlers()
        handlers.scroll = { _ in scrolled }
        let (catalog, client) = makeCatalog(handlers: handlers)

        _ = try await call(catalog, "scroll", [
            "deviceId": .string(Fixtures.deviceID),
            "applicationId": .string(Fixtures.applicationID),
        ])
        _ = try await call(catalog, "wait_for_screen_change", changeWait())

        #expect(try await waitBaseline(client) == scrolled.terminalSnapshot?.reference)
    }

    @Test("an action without a wait stores nothing: change still asks for a read")
    func dispatchActionStoresNothing() async throws {
        let receipt = try Fixtures.tapDispatch()
        var handlers = baseHandlers()
        handlers.performInput = { _, _, _, _ in receipt }
        let (catalog, client) = makeCatalog(handlers: handlers)

        _ = try await call(catalog, "tap", [
            "deviceId": .string(Fixtures.deviceID),
            "query": ["label": "Wi-Fi"],
        ])

        await #expect(throws: TrailMCPArgumentError(message: SynchronizationTool.noObservationGuidance)) {
            _ = try await self.call(catalog, "wait_for_screen_change", self.changeWait())
        }
        #expect(await client.invocations.filter(\.isWait).isEmpty)
    }

    @Test("a fresh server has no observation, whatever another server saw")
    func serversDoNotShare() async throws {
        let snapshot = Fixtures.screen(mutationSequence: 21)
        var handlers = baseHandlers()
        handlers.capturePerceptionSnapshot = { _, _ in snapshot }
        let (first, _) = makeCatalog(handlers: handlers)
        let (second, _) = makeCatalog(handlers: handlers)

        _ = try await call(first, "snapshot", [
            "deviceId": .string(Fixtures.deviceID),
            "applicationId": .string(Fixtures.applicationID),
        ])

        await #expect(throws: TrailMCPArgumentError(message: SynchronizationTool.noObservationGuidance)) {
            _ = try await self.call(second, "wait_for_screen_change", self.changeWait())
        }
    }

    // MARK: Helpers

    private func baseHandlers() -> FakeTrailMCPClient.Handlers {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.waitForSynchronization = { _, _, policy, baseline, visual in
            SynchronizationWaitResult(
                synchronization: SynchronizationResult(
                    mode: policy.mode,
                    signal: policy.signal,
                    terminal: .changed,
                    changed: true,
                    observationCount: 1,
                    baseline: baseline,
                    visualBaseline: visual,
                    timing: SynchronizationTiming(
                        firstChangeNanoseconds: nil, settleNanoseconds: nil, totalNanoseconds: 1)
                ),
                metadata: Fixtures.metadata()
            )
        }
        return handlers
    }

    private func makeCatalog(
        handlers: FakeTrailMCPClient.Handlers
    ) -> ([TrailMCPToolDefinition], FakeTrailMCPClient) {
        let client = FakeTrailMCPClient(handlers: handlers)
        let catalog = TrailMCPToolCatalog.current(
            client: client,
            environmentDeviceID: nil,
            logger: TrailLogger(.mcp, "tests.observation-memory")
        )
        return (catalog, client)
    }

    private func call(
        _ catalog: [TrailMCPToolDefinition],
        _ name: String,
        _ arguments: [String: Value]
    ) async throws -> CallTool.Result {
        let definition = try #require(catalog.first { $0.tool.name == name })
        return try await definition.handler(arguments)
    }

    private func changeWait() -> [String: Value] {
        [
            "deviceId": .string(Fixtures.deviceID),
            "applicationId": .string(Fixtures.applicationID),
            "signal": "semantic",
        ]
    }

    private func waitBaseline(_ client: FakeTrailMCPClient) async throws -> ObservationReference? {
        let waits = await client.invocations.compactMap { invocation -> ObservationReference?? in
            if case let .waitForSynchronization(_, _, _, baseline, _) = invocation { return .some(baseline) }
            return nil
        }
        return try #require(waits.last)
    }
}

extension FakeTrailMCPClient.Invocation {
    fileprivate var isWait: Bool {
        if case .waitForSynchronization = self { return true }
        return false
    }
}
