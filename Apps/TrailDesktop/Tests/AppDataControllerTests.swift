import Foundation
import Testing
@testable import TrailDesktop

@Suite("Desktop App Data controller")
struct AppDataControllerTests {
    @MainActor
    @Test("No application selected stays local")
    func requiresApplicationWithoutServiceCalls() async {
        let service = AppDataServiceSpy()
        let controller = AppDataController(deviceID: "ios:one", service: service)

        controller.setTarget(applicationID: nil)

        #expect(controller.presentationState == .requiresApplication)
        #expect(await service.snapshot().capabilityCalls == 0)
        #expect(await service.snapshot().sourceApplications.isEmpty)
    }

    @MainActor
    @Test("Content unavailability does not hide discovered sources")
    func operationCapabilitiesRemainIndependent() async {
        let target = DesktopAppDataTarget(deviceID: "ios:one", applicationID: "app.one")
        let service = AppDataServiceSpy(
            capability: makeCapability(readContent: .unavailable),
            catalogs: [target.applicationID: catalog(target: target)]
        )
        let controller = AppDataController(deviceID: target.deviceID, service: service)

        controller.setTarget(applicationID: target.applicationID)

        #expect(await eventually {
            if case .unavailable = controller.contentState { return true }
            return false
        })
        #expect(controller.presentationState == .ready)
        #expect(controller.sources.map(\.id) == ["source-one"])
        #expect(controller.selectedSourceID == "source-one")
        #expect(await service.snapshot().contentRequests.isEmpty)
        await controller.stop()
    }

    @MainActor
    @Test("First visible table loads with fifty-row pagination")
    func automaticallyLoadsFirstVisibleTableAndPaginates() async {
        let target = DesktopAppDataTarget(deviceID: "android:pixel", applicationID: "app.one")
        let sourceID = "databases/items.db"
        let content = tableContent(target: target, sourceID: sourceID)
        let service = AppDataServiceSpy(
            catalogs: [target.applicationID: catalog(target: target, sourceID: sourceID)],
            contents: [AppDataContentKey(applicationID: target.applicationID, sourceID: sourceID): content],
            pages: [
                AppDataPageKey(applicationID: target.applicationID, tableID: "items", offset: 0):
                    page(target: target, sourceID: sourceID, offset: 0, rowCount: 50),
                AppDataPageKey(applicationID: target.applicationID, tableID: "items", offset: 50):
                    page(target: target, sourceID: sourceID, offset: 50, rowCount: 5),
            ]
        )
        let controller = AppDataController(deviceID: target.deviceID, service: service)

        controller.setTarget(applicationID: target.applicationID)

        #expect(await eventually { controller.tablePage?.offset == 0 })
        #expect(controller.selectedSourceID == sourceID)
        #expect(controller.selectedTableID == "items")
        #expect(controller.visibleTables.map(\.id) == ["items"])
        let firstRequest = await service.snapshot().tableRequests.first
        #expect(firstRequest?.tableID == "items")
        #expect(firstRequest?.offset == 0)
        #expect(firstRequest?.limit == 50)
        #expect(firstRequest?.includeInternal == false)

        controller.nextPage()

        #expect(await eventually { controller.tablePage?.offset == 50 })
        #expect(controller.tablePage?.rows.count == 5)
        #expect(await service.snapshot().tableRequests.last?.offset == 50)
        await controller.stop()
    }

    @MainActor
    @Test("A target change rejects late content")
    func targetGenerationRejectsStaleContent() async {
        let firstTarget = DesktopAppDataTarget(deviceID: "ios:one", applicationID: "app.one")
        let secondTarget = DesktopAppDataTarget(deviceID: "ios:one", applicationID: "app.two")
        let gate = AppDataGate()
        let service = AppDataServiceSpy(
            catalogs: [
                firstTarget.applicationID: catalog(target: firstTarget, sourceID: "first"),
                secondTarget.applicationID: catalog(target: secondTarget, sourceID: "second"),
            ],
            contents: [
                AppDataContentKey(applicationID: firstTarget.applicationID, sourceID: "first"):
                    keyValueContent(target: firstTarget, sourceID: "first", value: "stale"),
                AppDataContentKey(applicationID: secondTarget.applicationID, sourceID: "second"):
                    keyValueContent(target: secondTarget, sourceID: "second", value: "fresh"),
            ]
        )
        await service.blockContent(applicationID: firstTarget.applicationID, with: gate)
        let controller = AppDataController(deviceID: firstTarget.deviceID, service: service)

        controller.setTarget(applicationID: firstTarget.applicationID)
        #expect(await eventually {
            await service.snapshot().contentRequests.contains {
                $0.applicationID == firstTarget.applicationID
            }
        })

        controller.setTarget(applicationID: secondTarget.applicationID)
        #expect(await eventually {
            controller.content?.target == secondTarget
                && controller.content?.groups.first?.entries.first?.value == "fresh"
        })

        await gate.open()
        for _ in 0..<10 { await Task.yield() }

        #expect(controller.content?.target == secondTarget)
        #expect(controller.content?.groups.first?.entries.first?.value == "fresh")
        await controller.stop()
    }

    @MainActor
    @Test("A table observation that throws shows failed and follows again on the next signal")
    func tableObservationFailureRecovers() async {
        let target = DesktopAppDataTarget(deviceID: "android:pixel", applicationID: "app.one")
        let sourceID = "databases/items.db"
        let service = AppDataServiceSpy(
            failsFirstTableObservation: true,
            catalogs: [target.applicationID: catalog(target: target, sourceID: sourceID)],
            contents: [AppDataContentKey(applicationID: target.applicationID, sourceID: sourceID):
                tableContent(target: target, sourceID: sourceID)],
            pages: [AppDataPageKey(applicationID: target.applicationID, tableID: "items", offset: 0):
                page(target: target, sourceID: sourceID, offset: 0, rowCount: 3)]
        )
        let controller = AppDataController(deviceID: target.deviceID, service: service)

        controller.setTarget(applicationID: target.applicationID)

        #expect(await eventually { controller.tablePage?.rows.count == 3 })
        #expect(controller.tableState == .ready)
        await controller.stop()
    }
}

private struct AppDataContentKey: Hashable, Sendable {
    let applicationID: String
    let sourceID: String
}

private struct AppDataPageKey: Hashable, Sendable {
    let applicationID: String
    let tableID: String
    let offset: Int
}

private struct AppDataContentRequest: Hashable, Sendable {
    let applicationID: String
    let sourceID: String
}

private struct AppDataTableRequest: Hashable, Sendable {
    let applicationID: String
    let sourceID: String
    let tableID: String
    let offset: Int
    let limit: Int
    let includeInternal: Bool
}

private actor AppDataGate {
    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = continuations
        continuations.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

private actor AppDataServiceSpy: DesktopAppDataServicing {
    struct Snapshot: Sendable {
        let capabilityCalls: Int
        let sourceApplications: [String]
        let contentRequests: [AppDataContentRequest]
        let tableRequests: [AppDataTableRequest]
    }

    private let configuredCapability: DesktopAppDataCapability
    private let catalogs: [String: DesktopAppDataSourceCatalog]
    private let contents: [AppDataContentKey: DesktopAppDataContent]
    private let pages: [AppDataPageKey: DesktopAppDataTablePage]
    private var contentGates: [String: AppDataGate] = [:]
    private var capabilityCalls = 0
    private var sourceApplications: [String] = []
    private var contentRequests: [AppDataContentRequest] = []
    private var tableRequests: [AppDataTableRequest] = []
    /// When true the table observation misbehaves like a broken channel: the first stream throws,
    /// the second (the retry signal) says something changed, the rest read normally.
    private let failsFirstTableObservation: Bool
    private var tableObservations = 0

    init(
        failsFirstTableObservation: Bool,
        capability: DesktopAppDataCapability = makeCapability(),
        catalogs: [String: DesktopAppDataSourceCatalog] = [:],
        contents: [AppDataContentKey: DesktopAppDataContent] = [:],
        pages: [AppDataPageKey: DesktopAppDataTablePage] = [:]
    ) {
        self.failsFirstTableObservation = failsFirstTableObservation
        configuredCapability = capability
        self.catalogs = catalogs
        self.contents = contents
        self.pages = pages
    }

    init(
        capability: DesktopAppDataCapability = makeCapability(),
        catalogs: [String: DesktopAppDataSourceCatalog] = [:],
        contents: [AppDataContentKey: DesktopAppDataContent] = [:],
        pages: [AppDataPageKey: DesktopAppDataTablePage] = [:]
    ) {
        failsFirstTableObservation = false
        configuredCapability = capability
        self.catalogs = catalogs
        self.contents = contents
        self.pages = pages
    }

    func observeAppDataTable(
        target: DesktopAppDataTarget,
        sourceID: String,
        tableID: String,
        offset: Int,
        limit: Int
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopAppDataTablePage, any Error>>, any Error> {
        tableObservations += 1
        let observation = tableObservations
        let service = self
        return AsyncThrowingStream { continuation in
            let task = Task {
                if failsFirstTableObservation, observation == 1 {
                    continuation.finish(throwing: AppDataTestError.missingFixture)
                    return
                }
                do {
                    let page = try await service.appDataTable(
                        deviceID: target.deviceID,
                        applicationID: target.applicationID,
                        sourceID: sourceID,
                        tableID: tableID,
                        offset: offset,
                        limit: limit,
                        includeInternal: false
                    )
                    continuation.yield(.value(.success(page)))
                    // The retry signal: a snapshot, then a change.
                    if failsFirstTableObservation, observation == 2 { continuation.yield(.value(.success(page))) }
                    if observation != 2 || !failsFirstTableObservation { continuation.finish() }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func blockContent(applicationID: String, with gate: AppDataGate) {
        contentGates[applicationID] = gate
    }

    func appDataCapability(deviceID _: String) async throws -> DesktopAppDataCapability {
        capabilityCalls += 1
        return configuredCapability
    }

    func appDataSources(
        deviceID _: String,
        applicationID: String
    ) async throws -> DesktopAppDataSourceCatalog {
        sourceApplications.append(applicationID)
        guard let catalog = catalogs[applicationID] else { throw AppDataTestError.missingFixture }
        return catalog
    }

    func appDataContent(
        deviceID _: String,
        applicationID: String,
        sourceID: String
    ) async throws -> DesktopAppDataContent {
        contentRequests.append(AppDataContentRequest(
            applicationID: applicationID,
            sourceID: sourceID
        ))
        if let gate = contentGates[applicationID] { await gate.wait() }
        guard let content = contents[AppDataContentKey(
            applicationID: applicationID,
            sourceID: sourceID
        )] else { throw AppDataTestError.missingFixture }
        return content
    }

    func appDataTable(
        deviceID _: String,
        applicationID: String,
        sourceID: String,
        tableID: String,
        offset: Int,
        limit: Int,
        includeInternal: Bool
    ) async throws -> DesktopAppDataTablePage {
        tableRequests.append(AppDataTableRequest(
            applicationID: applicationID,
            sourceID: sourceID,
            tableID: tableID,
            offset: offset,
            limit: limit,
            includeInternal: includeInternal
        ))
        guard let page = pages[AppDataPageKey(
            applicationID: applicationID,
            tableID: tableID,
            offset: offset
        )] else { throw AppDataTestError.missingFixture }
        return page
    }

    func snapshot() -> Snapshot {
        Snapshot(
            capabilityCalls: capabilityCalls,
            sourceApplications: sourceApplications,
            contentRequests: contentRequests,
            tableRequests: tableRequests
        )
    }
}

private enum AppDataTestError: Error, Sendable {
    case missingFixture
}

private func makeCapability(
    listSources: DesktopToolOperationStatus = .ready,
    readContent: DesktopToolOperationStatus = .ready,
    readTable: DesktopToolOperationStatus = .ready
) -> DesktopAppDataCapability {
    DesktopAppDataCapability(
        listSources: .init(status: listSources, diagnostic: nil),
        readContent: .init(status: readContent, diagnostic: nil),
        readTable: .init(status: readTable, diagnostic: nil)
    )
}

private func catalog(
    target: DesktopAppDataTarget,
    sourceID: String = "source-one"
) -> DesktopAppDataSourceCatalog {
    DesktopAppDataSourceCatalog(
        target: target,
        sessionID: "source-session-\(target.applicationID)",
        generation: 1,
        sources: [DesktopAppDataSource(id: sourceID, kind: .sqlite, name: "Fixture")],
        note: nil,
        truncated: false,
        correlationID: "source-correlation"
    )
}

private func keyValueContent(
    target: DesktopAppDataTarget,
    sourceID: String,
    value: String
) -> DesktopAppDataContent {
    DesktopAppDataContent(
        target: target,
        sessionID: "content-session-\(target.applicationID)",
        generation: 1,
        sourceID: sourceID,
        kind: .keyValue,
        groups: [DesktopAppDataGroup(
            id: 0,
            name: "Fixture",
            entries: [DesktopAppDataEntry(
                id: 0,
                key: "value",
                value: value,
                type: "String",
                truncated: false
            )],
            truncated: false
        )],
        tables: [],
        note: nil,
        truncated: false,
        correlationID: "content-correlation"
    )
}

private func tableContent(
    target: DesktopAppDataTarget,
    sourceID: String
) -> DesktopAppDataContent {
    DesktopAppDataContent(
        target: target,
        sessionID: "content-session",
        generation: 1,
        sourceID: sourceID,
        kind: .tables,
        groups: [],
        tables: [
            DesktopAppDataTable(id: "sqlite_sequence", rowCount: 1, isInternal: true),
            DesktopAppDataTable(id: "items", rowCount: 55, isInternal: false),
        ],
        note: nil,
        truncated: false,
        correlationID: "content-correlation"
    )
}

private func page(
    target: DesktopAppDataTarget,
    sourceID: String,
    offset: Int,
    rowCount: Int
) -> DesktopAppDataTablePage {
    DesktopAppDataTablePage(
        target: target,
        sessionID: "table-session",
        generation: 1,
        sourceID: sourceID,
        tableID: "items",
        columns: ["id"],
        rows: (0..<rowCount).map { index in
            DesktopAppDataTableRow(id: offset + index, values: [String(offset + index)])
        },
        totalRows: 55,
        offset: offset,
        truncated: false,
        note: nil,
        correlationID: "table-correlation"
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
