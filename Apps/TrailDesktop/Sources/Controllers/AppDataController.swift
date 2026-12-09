import Foundation
import Observation
import TrailLogging

@MainActor
@Observable
final class AppDataController {
    static let pageSize = 50

    private(set) var presentationState: DesktopAppDataPresentationState = .inactive
    private(set) var contentState: DesktopAppDataLoadState = .idle
    private(set) var tableState: DesktopAppDataLoadState = .idle
    private(set) var capability: DesktopAppDataCapability?
    private(set) var sourceCatalog: DesktopAppDataSourceCatalog?
    private(set) var selectedSourceID: String?
    private(set) var content: DesktopAppDataContent?
    private(set) var selectedTableID: String?
    private(set) var tablePage: DesktopAppDataTablePage?

    private let deviceID: String
    private let service: any DesktopAppDataServicing
    private var target: DesktopAppDataTarget?
    /// One generation per layer: a new source, table or page restarts only its own follower and
    /// the ones under it.
    private var lifecycleRevision: UInt64 = 0
    private var contentRevision: UInt64 = 0
    private var tableRevision: UInt64 = 0
    /// Each follows its topic while the tool shows it: the app's data changing
    /// shows here by itself, there is no reload.
    private var sourceTask: Task<Void, Never>?
    private var contentTask: Task<Void, Never>?
    private var tableTask: Task<Void, Never>?

    var sources: [DesktopAppDataSource] { sourceCatalog?.sources ?? [] }

    var selectedSource: DesktopAppDataSource? {
        guard let selectedSourceID else { return nil }
        return sources.first { $0.id == selectedSourceID }
    }

    /// SQLite's own tables (`sqlite_sequence`…) stay out of the picker unless asked for.
    var showsInternalTables = false {
        didSet {
            guard !showsInternalTables, let selectedTableID,
                  !visibleTables.contains(where: { $0.id == selectedTableID }),
                  let first = visibleTables.first else { return }
            selectTable(first.id)
        }
    }

    var visibleTables: [DesktopAppDataTable] {
        showsInternalTables ? content?.tables ?? [] : content?.visibleTables ?? []
    }

    var hiddenInternalTableCount: Int {
        showsInternalTables ? 0 : content?.hiddenInternalTableCount ?? 0
    }

    var selectedTable: DesktopAppDataTable? {
        guard let selectedTableID else { return nil }
        return visibleTables.first { $0.id == selectedTableID }
    }

    var isBusy: Bool {
        presentationState == .loading || contentState == .loading || tableState == .loading
    }

    init(deviceID: String, service: any DesktopAppDataServicing) {
        self.deviceID = deviceID
        self.service = service
    }

    func setTarget(applicationID: String?) {
        let nextTarget = applicationID.map {
            DesktopAppDataTarget(deviceID: deviceID, applicationID: $0)
        }
        guard nextTarget != target || presentationState == .inactive else { return }

        invalidateInFlightWork()
        target = nextTarget
        resetLoadedData()

        guard let nextTarget else {
            presentationState = .requiresApplication
            return
        }
        presentationState = .loading
        beginSourceFollow(target: nextTarget, revision: lifecycleRevision)
    }

    func selectSource(_ sourceID: String) {
        guard let target,
              sourceID != selectedSourceID,
              sources.contains(where: { $0.id == sourceID })
        else { return }
        selectedSourceID = sourceID
        beginContentFollow(target: target, sourceID: sourceID)
    }

    func selectTable(_ tableID: String) {
        guard let target,
              let sourceID = selectedSourceID,
              tableID != selectedTableID,
              visibleTables.contains(where: { $0.id == tableID })
        else { return }
        selectedTableID = tableID
        beginTableFollow(target: target, sourceID: sourceID, tableID: tableID, offset: 0)
    }

    func previousPage() {
        guard let page = tablePage, page.hasPreviousPage else { return }
        loadPage(offset: max(0, page.offset - Self.pageSize))
    }

    func nextPage() {
        guard let page = tablePage, page.hasNextPage else { return }
        loadPage(offset: page.offset + Self.pageSize)
    }

    func deactivate() {
        invalidateInFlightWork()
        target = nil
        resetLoadedData()
        presentationState = .inactive
    }

    func stop() async {
        let tasks = [sourceTask, contentTask, tableTask]
        invalidateInFlightWork()
        for task in tasks { await task?.value }
        target = nil
        resetLoadedData()
        presentationState = .inactive
    }

    private func loadPage(offset: Int) {
        guard let target,
              let sourceID = selectedSourceID,
              let tableID = selectedTableID,
              capability?.readTable.isUsable == true
        else { return }
        beginTableFollow(target: target, sourceID: sourceID, tableID: tableID, offset: offset)
    }

    private func resetLoadedData() {
        capability = nil
        sourceCatalog = nil
        selectedSourceID = nil
        content = nil
        contentState = .idle
        selectedTableID = nil
        tablePage = nil
        tableState = .idle
    }

    private func invalidateInFlightWork() {
        lifecycleRevision &+= 1
        stopContentFollow()
        sourceTask?.cancel()
        sourceTask = nil
    }

    private func stopContentFollow() {
        contentRevision &+= 1
        contentTask?.cancel()
        contentTask = nil
        stopTableFollow()
    }

    private func stopTableFollow() {
        tableRevision &+= 1
        tableTask?.cancel()
        tableTask = nil
    }

    // MARK: Followers

    private func beginSourceFollow(target: DesktopAppDataTarget, revision: UInt64) {
        let service = self.service
        sourceTask = Task { [weak self] in
            do {
                let capability = try await service.appDataCapability(deviceID: target.deviceID)
                try Task.checkCancellation()
                guard let self, self.isCurrent(target: target, revision: revision) else { return }
                self.capability = capability
                guard capability.listSources.isUsable else {
                    presentationState = .unavailable(Self.capabilityError(
                        operation: capability.listSources,
                        fallbackCode: "app_data_list_sources_unavailable"
                    ))
                    return
                }
                let observation = await service.observeAppDataSources(target: target)
                for try await observed in observation {
                    guard self.isCurrent(target: target, revision: revision) else { return }
                    switch observed {
                    case let .value(.success(catalog)): adoptSources(catalog, target: target)
                    case let .value(.failure(error)):
                        // A failed reading is a fact now; the next reading may bring the sources back.
                        DesktopLog.application.debug("App Data sources unavailable code=\(error: error)")
                        stopContentFollow()
                        presentationState = .failed(Self.presentationError(error))
                    case let .stale(error):
                        DesktopLog.application.debug("App Data sources follow is reconnecting code=\(error: error)")
                    case .current, .gap:
                        break
                    }
                }
            } catch is CancellationError {
                DesktopLog.application.debug("App Data source follow cancelled")
            } catch {
                guard let self, self.isCurrent(target: target, revision: revision) else { return }
                presentationState = .failed(Self.presentationError(error))
                DesktopLog.application.error("App Data source follow failed code=\(error: error)")
                // No button: read again when the sources topic next speaks (or the daemon is back).
                let signal = await service.observeAppDataSources(target: target)
                guard await ObservationRetrySignal.shouldRetry(after: signal),
                      self.isCurrent(target: target, revision: revision) else { return }
                resetLoadedData()
                beginSourceFollow(target: target, revision: revision)
            }
        }
    }

    /// Keeps the selected source while it still exists; otherwise the first one.
    private func adoptSources(_ catalog: DesktopAppDataSourceCatalog, target: DesktopAppDataTarget) {
        sourceCatalog = catalog
        guard let first = catalog.sources.first else {
            stopContentFollow()
            selectedSourceID = nil
            content = nil
            contentState = .idle
            selectedTableID = nil
            tablePage = nil
            tableState = .idle
            presentationState = .empty
            return
        }
        presentationState = .ready
        if let selectedSourceID, catalog.sources.contains(where: { $0.id == selectedSourceID }), contentTask != nil {
            return
        }
        selectedSourceID = first.id
        beginContentFollow(target: target, sourceID: first.id)
    }

    private func beginContentFollow(target: DesktopAppDataTarget, sourceID: String) {
        stopContentFollow()
        content = nil
        selectedTableID = nil
        tablePage = nil
        tableState = .idle
        guard let capability else { return }
        guard capability.readContent.isUsable else {
            contentState = .unavailable(Self.capabilityError(
                operation: capability.readContent,
                fallbackCode: "app_data_read_content_unavailable"
            ))
            return
        }
        contentState = .loading
        let revision = contentRevision
        let service = self.service
        contentTask = Task { [weak self] in
            let observation = await service.observeAppDataContent(target: target, sourceID: sourceID)
            do {
                for try await observed in observation {
                    guard let self, self.contentRevision == revision, self.target == target else { return }
                    switch observed {
                    case let .value(.success(content)): adoptContent(content, target: target, sourceID: sourceID)
                    case let .value(.failure(error)):
                        DesktopLog.application.debug("App Data content unavailable code=\(error: error)")
                        stopTableFollow()
                        contentState = .failed(Self.presentationError(error))
                    case let .stale(error):
                        DesktopLog.application.debug("App Data content follow is reconnecting code=\(error: error)")
                    case .current, .gap:
                        break
                    }
                }
                // The stream ended: free the slot so the next sources reading starts a follower.
                guard let self, self.contentRevision == revision else { return }
                self.contentTask = nil
            } catch is CancellationError {
                DesktopLog.application.debug("App Data content follow cancelled")
            } catch {
                guard let self, self.contentRevision == revision, self.target == target else { return }
                DesktopLog.application.debug("App Data content follow failed code=\(error: error)")
                stopTableFollow()
                contentState = .failed(Self.presentationError(error))
                contentTask = nil
                // No button: follow again when the content topic next speaks (or the daemon is back).
                let signal = await service.observeAppDataContent(target: target, sourceID: sourceID)
                guard await ObservationRetrySignal.shouldRetry(after: signal),
                      self.contentRevision == revision, self.target == target else { return }
                beginContentFollow(target: target, sourceID: sourceID)
            }
        }
    }

    /// Keeps the selected table (and its page) while it is still there; otherwise the first one.
    private func adoptContent(_ content: DesktopAppDataContent, target: DesktopAppDataTarget, sourceID: String) {
        self.content = content
        contentState = content.isEmpty ? .empty : .ready
        guard content.kind == .tables, let firstTable = visibleTables.first else {
            stopTableFollow()
            selectedTableID = nil
            tablePage = nil
            tableState = .idle
            return
        }
        if let selectedTableID, visibleTables.contains(where: { $0.id == selectedTableID }), tableTask != nil {
            return
        }
        selectedTableID = firstTable.id
        beginTableFollow(target: target, sourceID: sourceID, tableID: firstTable.id, offset: 0)
    }

    private func beginTableFollow(target: DesktopAppDataTarget, sourceID: String, tableID: String, offset: Int) {
        stopTableFollow()
        tablePage = nil
        guard let capability else { return }
        guard capability.readTable.isUsable else {
            tableState = .unavailable(Self.capabilityError(
                operation: capability.readTable,
                fallbackCode: "app_data_read_table_unavailable"
            ))
            return
        }
        tableState = .loading
        let revision = tableRevision
        let service = self.service
        tableTask = Task { [weak self] in
            let observation = await service.observeAppDataTable(
                target: target,
                sourceID: sourceID,
                tableID: tableID,
                offset: offset,
                limit: Self.pageSize
            )
            do {
                for try await observed in observation {
                    guard let self, self.tableRevision == revision, self.target == target else { return }
                    switch observed {
                    case let .value(.success(page)):
                        tablePage = page
                        tableState = page.rows.isEmpty ? .empty : .ready
                    case let .value(.failure(error)):
                        DesktopLog.application.debug("App Data table unavailable code=\(error: error)")
                        tableState = .failed(Self.presentationError(error))
                    case let .stale(error):
                        DesktopLog.application.debug("App Data table follow is reconnecting code=\(error: error)")
                    case .current, .gap:
                        break
                    }
                }
                guard let self, self.tableRevision == revision else { return }
                self.tableTask = nil
            } catch is CancellationError {
                DesktopLog.application.debug("App Data table follow cancelled")
            } catch {
                guard let self, self.tableRevision == revision, self.target == target else { return }
                DesktopLog.application.debug("App Data table follow failed code=\(error: error)")
                tableState = .failed(Self.presentationError(error))
                tableTask = nil
                let signal = await service.observeAppDataTable(
                    target: target,
                    sourceID: sourceID,
                    tableID: tableID,
                    offset: offset,
                    limit: Self.pageSize
                )
                guard await ObservationRetrySignal.shouldRetry(after: signal),
                      self.tableRevision == revision, self.target == target else { return }
                beginTableFollow(target: target, sourceID: sourceID, tableID: tableID, offset: offset)
            }
        }
    }

    private func isCurrent(target: DesktopAppDataTarget, revision: UInt64) -> Bool {
        self.target == target && lifecycleRevision == revision
    }

    private static func capabilityError(
        operation: DesktopToolOperationAvailability,
        fallbackCode: String
    ) -> PresentationError {
        PresentationError(
            kind: .capability,
            localizationKey: "error.capability_unavailable",
            technicalCode: operation.diagnostic?.code ?? fallbackCode,
            retryable: true
        )
    }

    private static func presentationError(_ error: any Error) -> PresentationError {
        if let serviceError = error as? DesktopAppDataServiceError {
            return PresentationError(
                kind: .unexpected,
                localizationKey: "error.unexpected",
                technicalCode: serviceError.technicalCode,
                retryable: true
            )
        }
        return PresentationError.map(error)
    }
}
