import Foundation
import Testing
@testable import TrailDesktop

@Suite("Desktop Logs controller")
struct LogsControllerTests {
    @MainActor
    @Test("No selected application stays local and requires a target")
    func requiresApplicationWithoutCallingService() async {
        let service = LogsServiceSpy()
        let controller = LogsController(deviceID: "ios:one", service: service)

        await controller.setTarget(applicationID: nil)

        #expect(controller.presentationState == .requiresApplication)
        #expect(await service.snapshot().capabilityCalls == 0)
        #expect(await service.snapshot().backfillApplications.isEmpty)
        #expect(await service.snapshot().followApplications.isEmpty)
    }

    @MainActor
    @Test("Committed filters deduplicate case-insensitively and remain removable")
    func managesFilterTokens() {
        let controller = LogsController(deviceID: "ios:one", service: LogsServiceSpy())

        controller.filterDraft = "level:error"
        controller.commitFilterDraft()
        controller.filterDraft = "LEVEL:ERROR"
        controller.commitFilterDraft()

        #expect(controller.filterTokens.map(\.value) == ["level:error"])
        #expect(controller.hasActiveFilter)

        controller.removeFilterToken(id: "level:error")
        #expect(controller.filterTokens.isEmpty)
        #expect(!controller.hasActiveFilter)
    }

    @MainActor
    @Test("Backfill and follow are presented newest first with monotonic IDs")
    func combinesBackfillAndFollowNewestFirst() async {
        let source = LogsTestSource()
        let service = LogsServiceSpy(
            backfill: backfill([entry("old"), entry("new")]),
            followPlans: [.source(source)]
        )
        let controller = LogsController(deviceID: "ios:one", service: service)

        await controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .live })
        #expect(controller.records.map(\.entry.message) == ["new", "old"])

        await source.yield(.entry(sequence: 44, entry: entry("live")))
        #expect(await eventually { controller.records.first?.entry.message == "live" })
        #expect(controller.records.map(\.entry.message) == ["live", "new", "old"])
        #expect(controller.records.map(\.id) == controller.records.map(\.id).sorted(by: >))
        #expect(controller.records.first?.sourceSequence == 44)

        await controller.stop()
        #expect(await source.closeCallCount() == 1)
    }

    @MainActor
    @Test("Follow events reach the list in batches, not one main-actor update per line")
    func batchesFollowEvents() async {
        let source = LogsTestSource()
        let batches = FollowBatchRecorder()
        // A physical iPhone logs hundreds of lines a second: all of them arrive before the reader runs.
        for index in 0 ..< 200 {
            await source.yield(.entry(sequence: UInt64(index), entry: entry("line \(index)")))
        }
        await source.yield(.closed(sequence: 200, reason: "ended"))

        let result = await LogsController.consume(
            subscription: source.subscription(),
            batchInterval: .milliseconds(20)
        ) { update in
            if case let .events(events) = update { batches.record(events) }
        }

        guard case .closed = result else {
            Issue.record("expected the follow to end closed, got \(result)")
            return
        }
        #expect(batches.events.count == 201)
        #expect(batches.events.first == .entry(sequence: 0, entry: entry("line 0")))
        #expect(batches.events.last == .closed(sequence: 200, reason: "ended"))
        #expect(batches.calls < 10)
        #expect(await source.closeCallCount() == 1)
    }

    @MainActor
    @Test("Lines the list could not take in time are reported as dropped, never piled up without bound")
    func pendingFollowEventsAreBounded() async {
        let source = LogsTestSource(capacity: 30_000)
        let batches = FollowBatchRecorder()
        for index in 0 ..< 25_000 {
            await source.yield(.entry(sequence: UInt64(index), entry: entry("line")))
        }
        await source.yield(.closed(sequence: 25_000, reason: "ended"))

        // A long interval: everything is read before the first batch goes out.
        _ = await LogsController.consume(subscription: source.subscription(), batchInterval: .seconds(30)) { update in
            if case let .events(events) = update { batches.record(events) }
        }

        let dropped = batches.events.reduce(0) { total, event in
            if case let .dropped(_, count, reason) = event, reason == .bufferOverflow { return total + count }
            return total
        }
        let entries = batches.events.filter { if case .entry = $0 { true } else { false } }.count
        #expect(dropped > 0)
        #expect(entries + dropped == 25_000)
        #expect(entries <= 20_000)
    }

    @MainActor
    @Test("Lines the daemon already dropped stay in the total when the queue trims them")
    func trimmedDroppedEventsKeepTheirCount() async {
        let source = LogsTestSource(capacity: 30_000)
        let batches = FollowBatchRecorder()
        // A drop report first, so it is among the oldest events the overflow trims.
        await source.yield(.dropped(sequence: 0, count: 7, reason: .malformedSourceLine))
        for index in 1 ... 25_000 {
            await source.yield(.entry(sequence: UInt64(index), entry: entry("line")))
        }
        await source.yield(.closed(sequence: 25_001, reason: "ended"))

        _ = await LogsController.consume(subscription: source.subscription(), batchInterval: .seconds(30)) { update in
            if case let .events(events) = update { batches.record(events) }
        }

        let dropped = batches.events.reduce(0) { total, event in
            if case let .dropped(_, count, _) = event { return total + count }
            return total
        }
        let entries = batches.events.filter { if case .entry = $0 { true } else { false } }.count
        #expect(entries + dropped == 25_007)
    }

    @MainActor
    @Test("The retained log buffer is bounded to exactly ten thousand newest rows")
    func boundsRetainedRows() async {
        let entries = (0..<10_005).map { entry("row-\($0)") }
        let service = LogsServiceSpy(
            configuredCapability: logsCapability(backfill: .ready, follow: .unavailable),
            backfill: backfill(entries)
        )
        let controller = LogsController(deviceID: "ios:one", service: service)

        await controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .finite })
        #expect(controller.records.count == 10_000)
        #expect(controller.records.first?.entry.message == "row-10004")
        #expect(controller.records.last?.entry.message == "row-5")
        #expect(controller.records.map(\.id) == controller.records.map(\.id).sorted(by: >))
    }

    @MainActor
    @Test("Anchored presentation keeps capturing and counts only matching pending rows")
    func filtersPendingRowsWhilePresentationIsAnchored() async {
        let source = LogsTestSource()
        let service = LogsServiceSpy(
            backfill: backfill([entry("keep initial", severity: .error)]),
            followPlans: [.source(source)]
        )
        let controller = LogsController(deviceID: "ios:one", service: service)
        await controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .live })

        controller.filterDraft = "keep"
        controller.commitFilterDraft()
        controller.filterDraft = "level:error"
        controller.commitFilterDraft()
        controller.togglePause()
        let anchoredIDs = controller.presentedRecords.map(\.id)

        await source.yield(.entry(sequence: 1, entry: entry("discard", severity: .error)))
        await source.yield(.entry(sequence: 2, entry: entry("keep info", severity: .info)))
        await source.yield(.entry(sequence: 3, entry: entry("keep error", severity: .error)))
        #expect(await eventually { controller.records.count == 4 })

        #expect(controller.presentedRecords.map(\.id) == anchoredIDs)
        #expect(controller.pendingCount == 1)
        #expect(controller.isExplicitlyPaused)
        #expect(controller.isPresentationPaused)

        controller.selectRecord(controller.presentedRecords.first?.id)
        controller.revealPending()
        #expect(!controller.isPresentationPaused)
        #expect(controller.selectedRecord == nil)
        #expect(controller.pendingCount == 0)
        #expect(controller.presentedRecords.map(\.entry.message) == ["keep error", "keep initial"])
        await controller.stop()
    }

    @MainActor
    @Test("Hover, selection, and scroll position each anchor presentation")
    func allPresentationAnchorsPauseWithoutStoppingCapture() async {
        let source = LogsTestSource()
        let service = LogsServiceSpy(followPlans: [.source(source)])
        let controller = LogsController(deviceID: "ios:one", service: service)
        await controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .live })

        controller.setHovering(true)
        #expect(controller.isPresentationPaused)
        controller.setHovering(false)
        #expect(!controller.isPresentationPaused)

        await source.yield(.entry(sequence: 1, entry: entry("selectable")))
        #expect(await eventually { !controller.presentedRecords.isEmpty })
        controller.selectRecord(controller.presentedRecords.first?.id)
        #expect(controller.isPresentationPaused)
        controller.selectRecord(nil)
        #expect(!controller.isPresentationPaused)

        controller.setAtNewest(false)
        #expect(controller.isPresentationPaused)
        controller.setAtNewest(true)
        #expect(!controller.isPresentationPaused)
        await controller.stop()
    }

    @MainActor
    @Test("Clear is local and the existing follow source continues")
    func clearDoesNotRestartFollow() async {
        let source = LogsTestSource()
        let service = LogsServiceSpy(
            backfill: backfill([entry("existing")]),
            followPlans: [.source(source)]
        )
        let controller = LogsController(deviceID: "ios:one", service: service)
        await controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .live })

        controller.clear()
        #expect(controller.records.isEmpty)
        #expect(await service.snapshot().followApplications == ["app.one"])

        await source.yield(.entry(sequence: 1, entry: entry("after clear")))
        #expect(await eventually { controller.records.first?.entry.message == "after clear" })
        #expect(await service.snapshot().followApplications == ["app.one"])
        await controller.stop()
    }

    @MainActor
    @Test("Autocomplete values only grow while the current target remains active")
    func autocompleteValuesSurviveTrimmingAndClear() async {
        let service = LogsServiceSpy(
            configuredCapability: logsCapability(backfill: .ready, follow: .unavailable),
            backfill: backfill([
                entry("first", category: "Networking"),
                entry("second", category: "Navigation"),
            ])
        )
        let controller = LogsController(
            deviceID: "ios:one",
            service: service,
            recordLimit: 1
        )

        await controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .finite })
        #expect(controller.records.map(\.entry.message) == ["second"])

        controller.filterDraft = "category:n"
        #expect(controller.filterSuggestions.map(\.label) == [
            "category:Navigation",
            "category:Networking",
        ])

        controller.clear()
        #expect(controller.filterSuggestions.map(\.label) == [
            "category:Navigation",
            "category:Networking",
        ])
    }

    @MainActor
    @Test("Truncation, drops, and diagnostics remain visible")
    func exposesLossAndTruncationDiagnostics() async {
        let source = LogsTestSource()
        let service = LogsServiceSpy(
            backfill: DesktopLogBackfill(
                entries: [entry("existing")],
                truncated: true,
                droppedLineCount: 2,
                diagnosticCodes: ["backfill_truncated"]
            ),
            followPlans: [.source(source)]
        )
        let controller = LogsController(deviceID: "ios:one", service: service)
        await controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .live })

        await source.yield(.dropped(
            sequence: 2,
            count: 3,
            reason: .bufferOverflow
        ))
        #expect(await eventually { controller.droppedLineCount == 5 })
        #expect(controller.isTruncated)
        #expect(controller.diagnosticCodes.contains("backfill_truncated"))
        #expect(controller.diagnosticCodes.contains("buffer_overflow"))
        await controller.stop()
    }

    @MainActor
    @Test("A retryable terminal error reconnects and closes every source once")
    func reconnectsAndClosesEachAttemptOnce() async {
        let first = LogsTestSource()
        let second = LogsTestSource()
        let service = LogsServiceSpy(followPlans: [.source(first), .source(second)])
        let controller = LogsController(deviceID: "ios:one", service: service)
        await controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .live })

        await first.finish(throwing: LogsTestError.retryable)
        #expect(await eventually {
            await service.snapshot().followApplications.count == 2
                && controller.presentationState == .live
        })
        #expect(await first.closeCallCount() == 1)

        await controller.stop()
        #expect(await first.closeCallCount() == 1)
        #expect(await second.closeCallCount() == 1)
    }

    @MainActor
    @Test("Reconnect attempts are bounded to three")
    func reconnectAttemptsAreBounded() async {
        let service = LogsServiceSpy(followPlans: [
            .failure(.retryable),
            .failure(.retryable),
            .failure(.retryable),
            .failure(.retryable),
            .source(LogsTestSource()),
        ])
        let controller = LogsController(deviceID: "ios:one", service: service)

        await controller.setTarget(applicationID: "app.one")
        #expect(await eventually {
            if case .failed = controller.presentationState { return true }
            return false
        })
        #expect(await service.snapshot().followApplications.count == 4)
    }

    @MainActor
    @Test("Target replacement closes the previous source before opening the next")
    func targetReplacementAndStopCloseExactlyOnce() async {
        let first = LogsTestSource()
        let second = LogsTestSource()
        let service = LogsServiceSpy(followPlans: [.source(first), .source(second)])
        let controller = LogsController(deviceID: "ios:one", service: service)
        await controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .live })

        await controller.setTarget(applicationID: "app.two")
        #expect(await eventually { controller.presentationState == .live })
        #expect(await service.snapshot().followApplications == ["app.one", "app.two"])
        #expect(await first.closeCallCount() == 1)

        await controller.stop()
        #expect(await first.closeCallCount() == 1)
        #expect(await second.closeCallCount() == 1)
        #expect(controller.presentationState == .idle)
    }

    @MainActor
    @Test("Backfill and follow availability are independent")
    func capabilityOperationsAreIndependent() async {
        let finiteService = LogsServiceSpy(
            configuredCapability: logsCapability(backfill: .ready, follow: .unavailable),
            backfill: backfill([entry("finite")])
        )
        let finite = LogsController(deviceID: "ios:one", service: finiteService)
        await finite.setTarget(applicationID: "app.one")
        #expect(await eventually { finite.presentationState == .finite })
        #expect(finite.records.map(\.entry.message) == ["finite"])
        #expect(await finiteService.snapshot().followApplications.isEmpty)

        let liveSource = LogsTestSource()
        let liveService = LogsServiceSpy(
            configuredCapability: logsCapability(backfill: .unavailable, follow: .ready),
            followPlans: [.source(liveSource)]
        )
        let live = LogsController(deviceID: "ios:one", service: liveService)
        await live.setTarget(applicationID: "app.two")
        #expect(await eventually { live.presentationState == .live })
        #expect(await liveService.snapshot().backfillApplications.isEmpty)
        await live.stop()
    }
}

@MainActor
private final class FollowBatchRecorder {
    private(set) var events: [DesktopLogFollowEvent] = []
    private(set) var calls = 0

    func record(_ batch: [DesktopLogFollowEvent]) {
        calls += 1
        events += batch
    }
}

private enum LogsTestError: Error, Sendable {
    case retryable
}

private actor LogsTestSource {
    private let continuation: AsyncThrowingStream<DesktopLogFollowEvent, any Error>.Continuation
    nonisolated let events: AsyncThrowingStream<DesktopLogFollowEvent, any Error>
    private var closeCalls = 0

    init(capacity: Int = 256) {
        let pair = AsyncThrowingStream<DesktopLogFollowEvent, any Error>.makeStream(
            bufferingPolicy: .bufferingOldest(capacity)
        )
        events = pair.stream
        continuation = pair.continuation
    }

    func yield(_ event: DesktopLogFollowEvent) {
        continuation.yield(event)
    }

    func finish(throwing error: (any Error)? = nil) {
        continuation.finish(throwing: error)
    }

    func close() {
        closeCalls += 1
        continuation.finish()
    }

    func closeCallCount() -> Int { closeCalls }

    nonisolated func subscription() -> DesktopLogFollowSubscription {
        DesktopLogFollowSubscription(
            sessionID: UUID().uuidString,
            generation: 1,
            events: events,
            close: { await self.close() }
        )
    }
}

private actor LogsServiceSpy: DesktopLogsServicing {
    struct Snapshot: Sendable {
        let capabilityCalls: Int
        let backfillApplications: [String]
        let followApplications: [String]
    }

    enum FollowPlan: Sendable {
        case source(LogsTestSource)
        case failure(LogsTestError)
    }

    private let capability: DesktopLogsCapability
    private let configuredBackfill: DesktopLogBackfill
    private var followPlans: [FollowPlan]
    private var capabilityCalls = 0
    private var backfillApplications: [String] = []
    private var followApplications: [String] = []

    init(
        configuredCapability: DesktopLogsCapability = defaultLogsCapability,
        backfill: DesktopLogBackfill = backfill([]),
        followPlans: [FollowPlan] = []
    ) {
        capability = configuredCapability
        configuredBackfill = backfill
        self.followPlans = followPlans
    }

    func logsCapability(deviceID _: String) async throws -> DesktopLogsCapability {
        capabilityCalls += 1
        return capability
    }

    func logBackfill(
        deviceID _: String,
        applicationID: String
    ) async throws -> DesktopLogBackfill {
        backfillApplications.append(applicationID)
        return configuredBackfill
    }

    func followLogs(
        deviceID _: String,
        applicationID: String
    ) async throws -> DesktopLogFollowSubscription {
        followApplications.append(applicationID)
        guard !followPlans.isEmpty else { throw LogsTestError.retryable }
        switch followPlans.removeFirst() {
        case let .source(source):
            return source.subscription()
        case let .failure(error):
            throw error
        }
    }

    func snapshot() -> Snapshot {
        Snapshot(
            capabilityCalls: capabilityCalls,
            backfillApplications: backfillApplications,
            followApplications: followApplications
        )
    }
}

private func operation(
    _ status: DesktopToolOperationStatus
) -> DesktopToolOperationAvailability {
    DesktopToolOperationAvailability(status: status, diagnostic: nil)
}

private let defaultLogsCapability = DesktopLogsCapability(
    backfill: operation(.ready),
    follow: operation(.ready)
)

private func logsCapability(
    backfill: DesktopToolOperationStatus = .ready,
    follow: DesktopToolOperationStatus = .ready
) -> DesktopLogsCapability {
    DesktopLogsCapability(backfill: operation(backfill), follow: operation(follow))
}

private func backfill(_ entries: [DesktopLogEntry]) -> DesktopLogBackfill {
    DesktopLogBackfill(
        entries: entries,
        truncated: false,
        droppedLineCount: 0,
        diagnosticCodes: []
    )
}

private func entry(
    _ message: String,
    severity: DesktopLogSeverity = .info,
    category: String? = nil
) -> DesktopLogEntry {
    DesktopLogEntry(
        raw: message,
        severity: severity,
        message: message,
        category: category
    )
}

@MainActor
private func eventually(
    attempts: Int = 20_000,
    _ predicate: @MainActor () async -> Bool
) async -> Bool {
    for _ in 0..<attempts {
        if await predicate() { return true }
        await Task.yield()
    }
    return false
}
