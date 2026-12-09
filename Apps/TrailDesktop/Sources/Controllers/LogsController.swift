import Foundation
import Observation
import Synchronization
import TrailLogging

@MainActor
@Observable
final class LogsController {
    private(set) var availability: DesktopLogsCapability?
    private(set) var presentationState: LogsPresentationState = .idle
    private(set) var records: [DesktopLogRecord] = []
    private(set) var presentationRecords: [DesktopLogRecord] = [] {
        didSet { refreshPresentedRecords() }
    }
    /// The presented lines that pass the filter. Filtered once per change of the lines or the filter,
    /// not per read: the list, its status bar and its buttons read it several times per render, and
    /// refiltering ten thousand lines of a physical iPhone each time held the main thread.
    private(set) var presentedRecords: [DesktopLogRecord] = []
    private(set) var selectedRecordID: UInt64?
    private(set) var pendingCount = 0
    private(set) var droppedLineCount = 0
    private(set) var isTruncated = false
    private(set) var diagnosticCodes: [String] = []
    private(set) var filterTokens: [DesktopLogFilterToken] = [] {
        didSet {
            refreshPendingCount()
            refreshPresentedRecords()
        }
    }
    private(set) var fieldValues = DesktopLogFieldValues()
    /// Where the log Trail kept of a physical iPhone starts; older lines are only in the archive.
    private(set) var coverageStart: Date?
    private(set) var archiveExport: ArchiveExportState = .idle

    enum ArchiveExportState: Equatable {
        case idle
        /// The iPhone builds the archive: tens of seconds, no percentage.
        case exporting
        case exported(DesktopLogArchiveExport)
        case failed(PresentationError)
    }

    var filterDraft = "" {
        didSet {
            refreshPendingCount()
            refreshPresentedRecords()
        }
    }

    private let deviceID: String
    private let service: any DesktopLogsServicing
    private let recordLimit: Int
    private let maximumReconnectCount: Int
    private var desiredApplicationID: String?
    private var lifecycleRevision: UInt64 = 0
    private var nextRecordID: UInt64 = 0
    private var pipelineTask: Task<Void, Never>?
    private(set) var isExplicitlyPaused = false
    private var isHovering = false
    /// Whether the list shows its newest line (the person did not scroll up).
    private(set) var isAtNewest = true
    private var presentationAnchorID: UInt64 = 0
    private var archiveTask: Task<Void, Never>?

    var filterSuggestions: [DesktopLogFilterSuggestion] {
        DesktopLogFilterSuggestion.suggestions(
            for: filterDraft,
            fieldValues: fieldValues,
            limit: 32
        )
    }

    var hasActiveFilter: Bool {
        !filterTokens.isEmpty
            || DesktopLogFilter.isCommittable(filterDraft)
    }

    var selectedRecord: DesktopLogRecord? {
        guard let selectedRecordID else { return nil }
        return presentationRecords.first { $0.id == selectedRecordID }
    }

    var isPresentationPaused: Bool {
        isExplicitlyPaused || isHovering || selectedRecordID != nil || !isAtNewest
    }

    init(
        deviceID: String,
        service: any DesktopLogsServicing,
        recordLimit: Int = 10_000,
        maximumReconnectCount: Int = 3
    ) {
        precondition(recordLimit > 0)
        precondition(maximumReconnectCount >= 0)
        self.deviceID = deviceID
        self.service = service
        self.recordLimit = recordLimit
        self.maximumReconnectCount = maximumReconnectCount
    }

    func setTarget(applicationID: String?) async {
        let normalizedApplicationID = applicationID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextApplicationID = normalizedApplicationID?.isEmpty == false ? normalizedApplicationID : nil
        guard desiredApplicationID != nextApplicationID || presentationState == .idle else { return }
        await transition(to: nextApplicationID, force: false)
    }

    func retry() async {
        await transition(to: desiredApplicationID, force: true)
    }

    /// Writes the iPhone's own `.logarchive` into `directory`; progress and result show in
    /// `archiveExport`.
    func exportArchive(to directory: URL) {
        guard archiveTask == nil else { return }
        archiveExport = .exporting
        let service = self.service
        let deviceID = self.deviceID
        archiveTask = Task { [weak self] in
            defer { self?.archiveTask = nil }
            do {
                let export = try await service.exportLogArchive(deviceID: deviceID, directory: directory)
                try Task.checkCancellation()
                self?.archiveExport = .exported(export)
            } catch is CancellationError {
                DesktopLog.tools.debug("Log archive export cancelled")
                self?.archiveExport = .idle
            } catch {
                DesktopLog.tools.error("Log archive export failed code=\(error: error)")
                self?.archiveExport = .failed(PresentationError.map(error))
            }
        }
    }

    func dismissArchiveExport() {
        guard archiveTask == nil else { return }
        archiveExport = .idle
    }

    func stop() async {
        archiveTask?.cancel()
        archiveTask = nil
        archiveExport = .idle
        desiredApplicationID = nil
        lifecycleRevision &+= 1
        await cancelPipeline()
        fieldValues = DesktopLogFieldValues()
        resetSessionState(to: .idle)
    }

    func commitFilterDraft() {
        guard DesktopLogFilter.isCommittable(filterDraft),
              let token = DesktopLogFilterToken(filterDraft)
        else { return }
        addFilterToken(token)
        filterDraft = ""
    }

    func applyFilterSuggestion(_ suggestion: DesktopLogFilterSuggestion) {
        if let fieldDraft = suggestion.fieldDraft {
            filterDraft = fieldDraft
            return
        }
        guard let token = suggestion.token else { return }
        addFilterToken(token)
        filterDraft = ""
    }

    /// Adds the token, or removes it when it is already applied (the filter menu's toggles).
    func toggleFilterToken(_ value: String) {
        guard let token = DesktopLogFilterToken(value) else { return }
        if filterTokens.contains(where: { $0.id == token.id }) {
            filterTokens.removeAll { $0.id == token.id }
        } else {
            addFilterToken(token)
        }
    }

    /// The one source the list is limited to (a `source:` token), or nil for every source.
    var sourceFilter: DesktopLogSource? {
        filterTokens.lazy.compactMap { token -> DesktopLogSource? in
            let value = token.value.lowercased()
            guard value.hasPrefix("source:") else { return nil }
            return DesktopLogSource(rawValue: String(value.dropFirst("source:".count)))
        }.first
    }

    func setSourceFilter(_ source: DesktopLogSource?) {
        filterTokens.removeAll { $0.value.lowercased().hasPrefix("source:") }
        if let source, let token = DesktopLogFilterToken("source:\(source.rawValue)") { addFilterToken(token) }
    }

    func removeFilterToken(id: DesktopLogFilterToken.ID) {
        filterTokens.removeAll { $0.id == id }
    }

    func clearFilterDraft() {
        filterDraft = ""
    }

    func togglePause() {
        updatePresentationInput {
            isExplicitlyPaused.toggle()
        }
    }

    func setHovering(_ hovering: Bool) {
        guard isHovering != hovering else { return }
        updatePresentationInput {
            isHovering = hovering
        }
    }

    func setAtNewest(_ atNewest: Bool) {
        guard isAtNewest != atNewest else { return }
        updatePresentationInput {
            isAtNewest = atNewest
        }
    }

    func selectRecord(_ id: UInt64?) {
        let nextID = id.flatMap { candidate in
            presentationRecords.contains { $0.id == candidate } ? candidate : nil
        }
        guard selectedRecordID != nextID else { return }
        updatePresentationInput {
            selectedRecordID = nextID
        }
    }

    func revealPending() {
        isExplicitlyPaused = false
        isHovering = false
        isAtNewest = true
        selectedRecordID = nil
        synchronizePresentation()
    }

    func clear() {
        records.removeAll(keepingCapacity: true)
        presentationRecords.removeAll(keepingCapacity: true)
        selectedRecordID = nil
        presentationAnchorID = nextRecordID
        pendingCount = 0
        droppedLineCount = 0
        isTruncated = false
        diagnosticCodes.removeAll(keepingCapacity: true)
    }

    private func transition(to applicationID: String?, force: Bool) async {
        if !force, desiredApplicationID == applicationID, presentationState != .idle { return }
        let targetChanged = desiredApplicationID != applicationID
        desiredApplicationID = applicationID
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        await cancelPipeline()
        guard revision == lifecycleRevision, desiredApplicationID == applicationID else { return }
        if targetChanged {
            fieldValues = DesktopLogFieldValues()
        }

        guard let applicationID else {
            resetSessionState(to: .requiresApplication)
            return
        }

        resetSessionState(to: .loading)
        let service = self.service
        let deviceID = self.deviceID
        let maximumReconnectCount = self.maximumReconnectCount
        let update: UpdateHandler = { [weak self] update in
            self?.apply(update, revision: revision)
        }
        pipelineTask = Task {
            await Self.runPipeline(
                service: service,
                deviceID: deviceID,
                applicationID: applicationID,
                maximumReconnectCount: maximumReconnectCount,
                update: update
            )
            update(.finished)
        }
    }

    private func cancelPipeline() async {
        let task = pipelineTask
        pipelineTask = nil
        task?.cancel()
        await task?.value
    }

    private func resetSessionState(to state: LogsPresentationState) {
        availability = nil
        presentationState = state
        coverageStart = nil
        records.removeAll(keepingCapacity: true)
        presentationRecords.removeAll(keepingCapacity: true)
        selectedRecordID = nil
        pendingCount = 0
        droppedLineCount = 0
        isTruncated = false
        diagnosticCodes.removeAll(keepingCapacity: true)
        isExplicitlyPaused = false
        isHovering = false
        isAtNewest = true
        presentationAnchorID = nextRecordID
    }

    private func updatePresentationInput(_ mutation: () -> Void) {
        let wasPaused = isPresentationPaused
        mutation()
        let isPaused = isPresentationPaused
        if wasPaused != isPaused {
            synchronizePresentation()
        } else {
            refreshPendingCount()
        }
    }

    private func synchronizePresentation() {
        presentationRecords = records
        presentationAnchorID = nextRecordID
        pendingCount = 0
    }

    private func refreshPresentationAfterIngestion() {
        if isPresentationPaused {
            refreshPendingCount()
        } else {
            synchronizePresentation()
        }
    }

    private func refreshPendingCount() {
        guard isPresentationPaused else {
            pendingCount = 0
            return
        }
        let filter = currentFilter
        pendingCount = records.reduce(into: 0) { count, record in
            if record.id > presentationAnchorID, filter.matches(record.entry) {
                count += 1
            }
        }
    }

    private func refreshPresentedRecords() {
        let filter = currentFilter
        presentedRecords = presentationRecords.filter { filter.matches($0.entry) }
    }

    private var currentFilter: DesktopLogFilter {
        var tokens = filterTokens
        if DesktopLogFilter.isCommittable(filterDraft),
           let draftToken = DesktopLogFilterToken(filterDraft)
        {
            tokens.append(draftToken)
        }
        return DesktopLogFilter(tokens: tokens)
    }

    private func addFilterToken(_ token: DesktopLogFilterToken) {
        guard !filterTokens.contains(where: { $0.id == token.id }) else { return }
        filterTokens.append(token)
    }

    private func apply(_ update: PipelineUpdate, revision: UInt64) {
        guard revision == lifecycleRevision else { return }
        switch update {
        case let .capability(capability):
            availability = capability
            appendCapabilityDiagnostics(capability)
        case let .backfill(backfill):
            apply(backfill)
        case .live:
            presentationState = .live
        case let .events(events):
            apply(events)
        case let .reconnecting(attempt):
            presentationState = .reconnecting(attempt: attempt)
        case .finite:
            presentationState = .finite
        case .closed:
            presentationState = .closed
        case let .backfillFailed(error):
            appendDiagnosticCode(error.technicalCode)
        case let .unavailable(error):
            presentationState = .unavailable(error)
        case let .failed(error):
            presentationState = .failed(error)
        case .finished:
            pipelineTask = nil
        }
    }

    private func apply(_ backfill: DesktopLogBackfill) {
        var backfillRecords: [DesktopLogRecord] = []
        backfillRecords.reserveCapacity(min(backfill.entries.count, recordLimit))
        for entry in backfill.entries {
            fieldValues.observe(entry)
            backfillRecords.append(makeRecord(entry: entry, sourceSequence: nil))
        }
        records = Array(backfillRecords.reversed().prefix(recordLimit))
        isTruncated = backfill.truncated
        coverageStart = backfill.coverageStart
        droppedLineCount = saturatedSum(droppedLineCount, backfill.droppedLineCount)
        for code in backfill.diagnosticCodes {
            appendDiagnosticCode(code)
        }
        refreshPresentationAfterIngestion()
    }

    private func apply(_ events: [DesktopLogFollowEvent]) {
        var ingestedEntry = false
        for event in events {
            switch event {
            case let .entry(sequence, entry):
                fieldValues.observe(entry)
                records.insert(makeRecord(entry: entry, sourceSequence: sequence), at: 0)
                ingestedEntry = true
            case let .dropped(_, count, reason):
                droppedLineCount = saturatedSum(droppedLineCount, count)
                appendDiagnosticCode(reason.rawValue)
            case let .closed(_, reason):
                appendDiagnosticCode(reason)
            }
        }
        if records.count > recordLimit {
            records.removeLast(records.count - recordLimit)
        }
        if ingestedEntry {
            refreshPresentationAfterIngestion()
        } else {
            refreshPendingCount()
        }
    }

    private func makeRecord(
        entry: DesktopLogEntry,
        sourceSequence: UInt64?
    ) -> DesktopLogRecord {
        nextRecordID &+= 1
        return DesktopLogRecord(id: nextRecordID, sourceSequence: sourceSequence, entry: entry)
    }

    private func appendCapabilityDiagnostics(_ capability: DesktopLogsCapability) {
        if let code = capability.backfill.diagnostic?.code { appendDiagnosticCode(code) }
        if let code = capability.follow.diagnostic?.code { appendDiagnosticCode(code) }
    }

    private func appendDiagnosticCode(_ code: String) {
        guard !code.isEmpty, !diagnosticCodes.contains(code) else { return }
        diagnosticCodes.append(code)
    }

    private func saturatedSum(_ lhs: Int, _ rhs: Int) -> Int {
        guard rhs > 0 else { return lhs }
        return lhs > Int.max - rhs ? Int.max : lhs + rhs
    }
}

extension LogsController {
    enum PipelineUpdate: Sendable {
        case capability(DesktopLogsCapability)
        case backfill(DesktopLogBackfill)
        case live
        case events([DesktopLogFollowEvent])
        case reconnecting(attempt: Int)
        case finite
        case closed
        case backfillFailed(PresentationError)
        case unavailable(PresentationError)
        case failed(PresentationError)
        case finished
    }

    enum FollowTermination {
        case ended
        case closed
    }

    typealias UpdateHandler = @MainActor @Sendable (PipelineUpdate) -> Void

    nonisolated static func runPipeline(
        service: any DesktopLogsServicing,
        deviceID: String,
        applicationID: String,
        maximumReconnectCount: Int,
        update: UpdateHandler
    ) async {
        do {
            let capability = try await service.logsCapability(deviceID: deviceID)
            try Task.checkCancellation()
            await update(.capability(capability))

            guard capability.hasReadyOperation else {
                await update(.unavailable(capabilityUnavailableError(capability)))
                return
            }

            var backfillError: PresentationError?
            if capability.backfill.isReady {
                do {
                    let backfill = try await service.logBackfill(
                        deviceID: deviceID,
                        applicationID: applicationID
                    )
                    try Task.checkCancellation()
                    await update(.backfill(backfill))
                } catch is CancellationError {
                    return
                } catch {
                    let mapped = PresentationError.map(error)
                    backfillError = mapped
                    await update(.backfillFailed(mapped))
                }
            }

            guard capability.follow.isReady else {
                if let backfillError {
                    await update(.failed(backfillError))
                } else {
                    await update(.finite)
                }
                return
            }

            await follow(
                service: service,
                deviceID: deviceID,
                applicationID: applicationID,
                maximumReconnectCount: maximumReconnectCount,
                update: update
            )
        } catch is CancellationError {
            DesktopLog.tools.debug("Logs pipeline cancelled")
        } catch {
            await update(.failed(PresentationError.map(error)))
        }
    }

    nonisolated static func follow(
        service: any DesktopLogsServicing,
        deviceID: String,
        applicationID: String,
        maximumReconnectCount: Int,
        update: UpdateHandler
    ) async {
        var reconnectCount = 0

        while !Task.isCancelled {
            let subscription: DesktopLogFollowSubscription
            do {
                subscription = try await service.followLogs(
                    deviceID: deviceID,
                    applicationID: applicationID
                )
            } catch is CancellationError {
                return
            } catch {
                let mapped = PresentationError.map(error)
                guard mapped.retryable, reconnectCount < maximumReconnectCount else {
                    await update(.failed(mapped))
                    return
                }
                reconnectCount += 1
                await update(.reconnecting(attempt: reconnectCount))
                await Task.yield()
                continue
            }

            if Task.isCancelled {
                await close(subscription)
                return
            }

            await update(.live)
            let result = await consume(subscription: subscription, update: update)
            if Task.isCancelled { return }

            switch result {
            case let .failed(error):
                let mapped = PresentationError.map(error)
                guard mapped.retryable, reconnectCount < maximumReconnectCount else {
                    await update(.failed(mapped))
                    return
                }
            case .ended, .closed:
                guard reconnectCount < maximumReconnectCount else {
                    await update(.closed)
                    return
                }
            case .cancelled:
                return
            }

            reconnectCount += 1
            await update(.reconnecting(attempt: reconnectCount))
            await Task.yield()
        }
    }

    enum ConsumeResult {
        case ended
        case closed
        case failed(any Error)
        case cancelled
    }

    /// How long follow events gather before they reach the list together. A physical iPhone logs
    /// hundreds of lines a second; one main-actor update per line could not keep up, the follow's
    /// buffer overflowed and the stream reconnected every ~30 s.
    nonisolated static let followBatchInterval: Duration = .milliseconds(100)

    nonisolated static func consume(
        subscription: DesktopLogFollowSubscription,
        batchInterval: Duration = followBatchInterval,
        update: UpdateHandler
    ) async -> ConsumeResult {
        let pending = PendingFollowEvents()
        let result: ConsumeResult
        do {
            // The group ends before this returns, so `update` never outlives the call.
            let termination = try await withoutActuallyEscaping(update) { update in
                try await withThrowingTaskGroup(of: FollowTermination?.self) { group in
                    // Reads as fast as the follow delivers, so its buffer never fills.
                    group.addTask {
                        for try await event in subscription.events {
                            try Task.checkCancellation()
                            pending.append(event)
                            if case .closed = event { return .closed }
                        }
                        return .ended
                    }
                    // Hands what gathered to the list once per interval.
                    group.addTask {
                        while true {
                            try await Task.sleep(for: batchInterval)
                            let batch = pending.drain()
                            if !batch.isEmpty { await update(.events(batch)) }
                        }
                    }
                    defer { group.cancelAll() }
                    while let finished = try await group.next() {
                        if let finished { return finished }
                    }
                    return FollowTermination.ended
                }
            }
            // The last lines, the closing event included, after the reader stopped.
            let rest = pending.drain()
            if !rest.isEmpty { await update(.events(rest)) }
            switch termination {
            case .ended:
                result = .ended
            case .closed:
                result = .closed
            }
        } catch is CancellationError {
            // Cancelled only when the pipeline is torn down (another app, another device, stop):
            // the list is reset, so lines still pending have nowhere to go.
            result = .cancelled
        } catch {
            let rest = pending.drain()
            if !rest.isEmpty { await update(.events(rest)) }
            result = .failed(error)
        }

        await close(subscription)
        return result
    }

    nonisolated static func close(_ subscription: DesktopLogFollowSubscription) async {
        do {
            try await subscription.close()
        } catch {
            DesktopLog.tools.debug(
                "Logs subscription close failed: \(error: error)"
            )
        }
    }

    nonisolated static func capabilityUnavailableError(
        _ capability: DesktopLogsCapability
    ) -> PresentationError {
        let diagnostic = capability.follow.diagnostic ?? capability.backfill.diagnostic
        return PresentationError(
            kind: .capability,
            localizationKey: "error.capability_unavailable",
            technicalCode: diagnostic?.code ?? "logs_capability_unavailable",
            retryable: false
        )
    }
}

/// Follow events read but not yet handed to the list (`LogsController.consume`). Bounded: when the
/// main actor falls behind, the oldest lines go and the list reports them as dropped, like the
/// daemon's own buffer does.
private final class PendingFollowEvents: Sendable {
    static let capacity = 20_000

    private struct State {
        var events: [DesktopLogFollowEvent] = []
        var droppedCount = 0
        var lastDroppedSequence: UInt64 = 0
    }

    private let state = Mutex(State())

    func append(_ event: DesktopLogFollowEvent) {
        state.withLock { state in
            state.events.append(event)
            guard state.events.count > Self.capacity else { return }
            // A tenth at once, so a sustained overflow does not shift the array per line.
            let overflow = state.events.count - Self.capacity * 9 / 10
            for dropped in state.events.prefix(overflow) {
                switch dropped {
                case let .entry(sequence, _):
                    state.droppedCount += 1
                    state.lastDroppedSequence = sequence
                case let .dropped(sequence, count, _):
                    // The daemon already counted these lines as lost: they stay in the total.
                    state.droppedCount += count
                    state.lastDroppedSequence = max(state.lastDroppedSequence, sequence)
                case .closed:
                    break
                }
            }
            state.events.removeFirst(overflow)
        }
    }

    func drain() -> [DesktopLogFollowEvent] {
        state.withLock { state in
            defer {
                state.events.removeAll(keepingCapacity: true)
                state.droppedCount = 0
            }
            guard state.droppedCount > 0 else { return state.events }
            let dropped = DesktopLogFollowEvent.dropped(
                sequence: state.lastDroppedSequence, count: state.droppedCount, reason: .bufferOverflow
            )
            return [dropped] + state.events
        }
    }
}
