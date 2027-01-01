import Foundation
import TrailClient

protocol DesktopAppDataServicing: Sendable {
    func appDataCapability(deviceID: String) async throws -> DesktopAppDataCapability
    func appDataSources(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopAppDataSourceCatalog
    func appDataContent(
        deviceID: String,
        applicationID: String,
        sourceID: String
    ) async throws -> DesktopAppDataContent
    func appDataTable(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        tableID: String,
        offset: Int,
        limit: Int,
        includeInternal: Bool
    ) async throws -> DesktopAppDataTablePage

    /// The application's sources as the daemon follows them (`appDataSources` topic, protocol
    /// 1.78): read again when the app's data folder changes. A failed reading is a `.failure`
    /// element, not the end.
    func observeAppDataSources(
        target: DesktopAppDataTarget
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopAppDataSourceCatalog, any Error>>, any Error>
    /// One source's content (`appDataContent` topic).
    func observeAppDataContent(
        target: DesktopAppDataTarget,
        sourceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopAppDataContent, any Error>>, any Error>
    /// One page of one table (`appDataTable` topic).
    func observeAppDataTable(
        target: DesktopAppDataTarget,
        sourceID: String,
        tableID: String,
        offset: Int,
        limit: Int
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopAppDataTablePage, any Error>>, any Error>
}

extension DesktopAppDataServicing {
    /// Services without the observation channel: one reading, then the end. Never a timer.
    func observeAppDataSources(
        target: DesktopAppDataTarget
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopAppDataSourceCatalog, any Error>>, any Error> {
        let service = self
        return Self.singleAppDataReading {
            try await service.appDataSources(deviceID: target.deviceID, applicationID: target.applicationID)
        }
    }

    func observeAppDataContent(
        target: DesktopAppDataTarget,
        sourceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopAppDataContent, any Error>>, any Error> {
        let service = self
        return Self.singleAppDataReading {
            try await service.appDataContent(
                deviceID: target.deviceID,
                applicationID: target.applicationID,
                sourceID: sourceID
            )
        }
    }

    func observeAppDataTable(
        target: DesktopAppDataTarget,
        sourceID: String,
        tableID: String,
        offset: Int,
        limit: Int
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopAppDataTablePage, any Error>>, any Error> {
        let service = self
        return Self.singleAppDataReading {
            try await service.appDataTable(
                deviceID: target.deviceID,
                applicationID: target.applicationID,
                sourceID: sourceID,
                tableID: tableID,
                offset: offset,
                limit: limit,
                includeInternal: false
            )
        }
    }

    private static func singleAppDataReading<Value: Sendable>(
        _ read: @escaping @Sendable () async throws -> Value
    ) -> AsyncThrowingStream<DesktopObserved<Result<Value, any Error>>, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(.value(.success(try await read())))
                } catch is CancellationError {
                    DesktopLog.application.debug("App Data reading cancelled")
                } catch {
                    continuation.yield(.value(.failure(error)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension TrailDesktopService: DesktopAppDataServicing {
    func appDataCapability(deviceID: String) async throws -> DesktopAppDataCapability {
        Self.appDataCapability(
            try await client.toolCapabilities(deviceID: deviceID),
            expectedDeviceID: deviceID
        )
    }

    func appDataSources(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopAppDataSourceCatalog {
        let target = DesktopAppDataTarget(deviceID: deviceID, applicationID: applicationID)
        return try Self.appDataSources(
            try await client.listAppDataSources(
                deviceID: deviceID,
                applicationID: applicationID
            ),
            expectedTarget: target
        )
    }

    func appDataContent(
        deviceID: String,
        applicationID: String,
        sourceID: String
    ) async throws -> DesktopAppDataContent {
        let target = DesktopAppDataTarget(deviceID: deviceID, applicationID: applicationID)
        return try Self.appDataContent(
            try await client.readAppDataContent(
                deviceID: deviceID,
                applicationID: applicationID,
                sourceID: sourceID
            ),
            expectedTarget: target,
            expectedSourceID: sourceID
        )
    }

    func appDataTable(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        tableID: String,
        offset: Int,
        limit: Int,
        includeInternal: Bool
    ) async throws -> DesktopAppDataTablePage {
        let target = DesktopAppDataTarget(deviceID: deviceID, applicationID: applicationID)
        return try Self.appDataTable(
            try await client.readAppDataTable(
                deviceID: deviceID,
                applicationID: applicationID,
                sourceID: sourceID,
                table: tableID,
                offset: offset,
                limit: limit,
                includeInternal: includeInternal
            ),
            expectedTarget: target,
            expectedSourceID: sourceID,
            expectedTableID: tableID,
            expectedOffset: offset
        )
    }

    func observeAppDataSources(
        target: DesktopAppDataTarget
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopAppDataSourceCatalog, any Error>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<AppDataSourceList>>.appDataSources(
                deviceID: target.deviceID,
                applicationID: target.applicationID
            )),
            topic: "appDataSources"
        ) { (reading: TrailObservedReading<AppDataSourceList>) -> Result<DesktopAppDataSourceCatalog, any Error> in
            switch reading {
            case let .available(list): Result { try Self.appDataSources(list, expectedTarget: target) }
            case let .unavailable(error): .failure(error)
            }
        }
    }

    func observeAppDataContent(
        target: DesktopAppDataTarget,
        sourceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopAppDataContent, any Error>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<AppDataContentResult>>.appDataContent(
                deviceID: target.deviceID,
                applicationID: target.applicationID,
                sourceID: sourceID
            )),
            topic: "appDataContent"
        ) { (reading: TrailObservedReading<AppDataContentResult>) -> Result<DesktopAppDataContent, any Error> in
            switch reading {
            case let .available(result):
                Result { try Self.appDataContent(result, expectedTarget: target, expectedSourceID: sourceID) }
            case let .unavailable(error): .failure(error)
            }
        }
    }

    func observeAppDataTable(
        target: DesktopAppDataTarget,
        sourceID: String,
        tableID: String,
        offset: Int,
        limit: Int
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopAppDataTablePage, any Error>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<AppDataTableResult>>.appDataTable(
                deviceID: target.deviceID,
                applicationID: target.applicationID,
                sourceID: sourceID,
                table: tableID,
                offset: offset,
                limit: limit
            )),
            topic: "appDataTable"
        ) { (reading: TrailObservedReading<AppDataTableResult>) -> Result<DesktopAppDataTablePage, any Error> in
            switch reading {
            case let .available(result):
                Result {
                    try Self.appDataTable(
                        result,
                        expectedTarget: target,
                        expectedSourceID: sourceID,
                        expectedTableID: tableID,
                        expectedOffset: offset
                    )
                }
            case let .unavailable(error): .failure(error)
            }
        }
    }

    static func appDataCapability(
        _ report: ToolCapabilityReport,
        expectedDeviceID: String
    ) -> DesktopAppDataCapability {
        guard report.deviceID == expectedDeviceID else {
            let unavailable = DesktopToolOperationAvailability(
                status: .unavailable,
                diagnostic: DesktopToolDiagnostic(
                    code: "app_data_capability_target_mismatch",
                    message: "The App Data capability belongs to another device."
                )
            )
            return DesktopAppDataCapability(
                listSources: unavailable,
                readContent: unavailable,
                readTable: unavailable
            )
        }
        guard let capability = report.capabilities.first(where: { $0.capabilityID == .appData }) else {
            let unavailable = DesktopToolOperationAvailability(
                status: .unavailable,
                diagnostic: DesktopToolDiagnostic(
                    code: "app_data_capability_missing",
                    message: "The App Data capability was not reported."
                )
            )
            return DesktopAppDataCapability(
                listSources: unavailable,
                readContent: unavailable,
                readTable: unavailable
            )
        }
        return DesktopAppDataCapability(
            listSources: appDataOperation("listSources", in: capability),
            readContent: appDataOperation("readContent", in: capability),
            readTable: appDataOperation("readTable", in: capability)
        )
    }

    static func appDataSources(
        _ result: AppDataSourceList,
        expectedTarget: DesktopAppDataTarget
    ) throws -> DesktopAppDataSourceCatalog {
        try validateAppDataTarget(
            deviceID: result.deviceID,
            applicationID: result.applicationID,
            expectedTarget: expectedTarget,
            prefix: "app_data_sources"
        )
        var sourceIDs: Set<String> = []
        let sources = try result.sources.map { source in
            guard sourceIDs.insert(source.sourceID).inserted else {
                throw DesktopAppDataServiceError.invalidResponse("app_data_sources_duplicate_id")
            }
            return DesktopAppDataSource(
                id: source.sourceID,
                kind: appDataSourceKind(source.kind),
                name: source.name
            )
        }
        return DesktopAppDataSourceCatalog(
            target: expectedTarget,
            sessionID: result.sessionID,
            generation: result.generation,
            sources: sources,
            note: result.note,
            truncated: result.truncated,
            correlationID: result.metadata.correlationID
        )
    }

    static func appDataContent(
        _ result: AppDataContentResult,
        expectedTarget: DesktopAppDataTarget,
        expectedSourceID: String
    ) throws -> DesktopAppDataContent {
        try validateAppDataTarget(
            deviceID: result.deviceID,
            applicationID: result.applicationID,
            expectedTarget: expectedTarget,
            prefix: "app_data_content"
        )
        guard result.sourceID == expectedSourceID else {
            throw DesktopAppDataServiceError.invalidResponse("app_data_content_source_mismatch")
        }

        var tableIDs: Set<String> = []
        let tables = try result.tables.map { table in
            guard tableIDs.insert(table.name).inserted else {
                throw DesktopAppDataServiceError.invalidResponse("app_data_content_duplicate_table")
            }
            return DesktopAppDataTable(
                id: table.name,
                rowCount: table.rowCount,
                rowCountIsLowerBound: table.rowCountIsLowerBound == true,
                isInternal: table.isInternal
            )
        }
        let groups = result.groups.enumerated().map { groupIndex, group in
            DesktopAppDataGroup(
                id: groupIndex,
                name: group.name,
                entries: group.entries.enumerated().map { entryIndex, entry in
                    DesktopAppDataEntry(
                        id: entryIndex,
                        key: entry.key,
                        value: entry.value,
                        type: entry.type,
                        truncated: entry.truncated
                    )
                },
                truncated: group.truncated
            )
        }
        let kind: DesktopAppDataContentKind = switch result.kind {
        case .keyValue: .keyValue
        case .tables: .tables
        }
        return DesktopAppDataContent(
            target: expectedTarget,
            sessionID: result.sessionID,
            generation: result.generation,
            sourceID: result.sourceID,
            kind: kind,
            groups: groups,
            tables: tables,
            note: result.note,
            truncated: result.truncated,
            correlationID: result.metadata.correlationID
        )
    }

    static func appDataTable(
        _ result: AppDataTableResult,
        expectedTarget: DesktopAppDataTarget,
        expectedSourceID: String,
        expectedTableID: String,
        expectedOffset: Int
    ) throws -> DesktopAppDataTablePage {
        try validateAppDataTarget(
            deviceID: result.deviceID,
            applicationID: result.applicationID,
            expectedTarget: expectedTarget,
            prefix: "app_data_table"
        )
        guard result.sourceID == expectedSourceID else {
            throw DesktopAppDataServiceError.invalidResponse("app_data_table_source_mismatch")
        }
        guard result.table == expectedTableID else {
            throw DesktopAppDataServiceError.invalidResponse("app_data_table_name_mismatch")
        }
        guard result.offset == expectedOffset else {
            throw DesktopAppDataServiceError.invalidResponse("app_data_table_offset_mismatch")
        }
        guard Int64(result.offset) <= result.totalRows else {
            throw DesktopAppDataServiceError.invalidResponse("app_data_table_total_rows_invalid")
        }
        return DesktopAppDataTablePage(
            target: expectedTarget,
            sessionID: result.sessionID,
            generation: result.generation,
            sourceID: result.sourceID,
            tableID: result.table,
            columns: result.columns,
            rows: result.rows.enumerated().map { index, values in
                DesktopAppDataTableRow(id: result.offset + index, values: values)
            },
            totalRows: result.totalRows,
            totalRowsIsLowerBound: result.totalRowsIsLowerBound == true,
            offset: result.offset,
            truncated: result.truncated,
            note: result.note,
            correlationID: result.metadata.correlationID
        )
    }
}

private extension TrailDesktopService {
    static func appDataOperation(
        _ operationID: String,
        in capability: ToolCapabilityAvailability
    ) -> DesktopToolOperationAvailability {
        guard let operation = capability.operations.first(where: { $0.operationID == operationID }) else {
            return DesktopToolOperationAvailability(
                status: .unavailable,
                diagnostic: DesktopToolDiagnostic(
                    code: "app_data_\(operationID)_missing",
                    message: "The App Data operation was not reported."
                )
            )
        }
        let status: DesktopToolOperationStatus = switch operation.status {
        case .ready: .ready
        case .degraded: .degraded
        case .unavailable: .unavailable
        }
        return DesktopToolOperationAvailability(
            status: status,
            diagnostic: (operation.diagnostic ?? capability.diagnostic).map {
                DesktopToolDiagnostic(code: $0.code, message: $0.message)
            }
        )
    }

    static func validateAppDataTarget(
        deviceID: String,
        applicationID: String,
        expectedTarget: DesktopAppDataTarget,
        prefix: String
    ) throws {
        guard deviceID == expectedTarget.deviceID else {
            throw DesktopAppDataServiceError.invalidResponse("\(prefix)_device_mismatch")
        }
        guard applicationID == expectedTarget.applicationID else {
            throw DesktopAppDataServiceError.invalidResponse("\(prefix)_application_mismatch")
        }
    }

    static func appDataSourceKind(_ kind: AppDataSourceKind) -> DesktopAppDataSourceKind {
        switch kind {
        case .userDefaults: .userDefaults
        case .asyncStorage: .asyncStorage
        case .sqlite: .sqlite
        case .room: .room
        case .coreData: .coreData
        case .mmkv: .mmkv
        case .file: .file
        }
    }
}
