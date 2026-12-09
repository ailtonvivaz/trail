import Foundation
import TrailRuntime

public extension TrailToolbox {
    func listAppDataSources(
        _ request: AppDataListSourcesRequest,
        using access: DeviceSessionAccess
    ) async throws -> AppDataSourceListResult {
        let context = ToolSessionContext(access: access)
        let provider = try appDataProvider(for: context)
        let payload = try await provider.listAppDataSources(request, for: context)
        try Task.checkCancellation()
        try validate(payload, providerID: provider.providerID)
        return AppDataSourceListResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            applicationID: request.applicationID,
            sources: payload.sources,
            note: payload.note,
            truncated: payload.truncated
        )
    }

    func readAppDataContent(
        _ request: AppDataReadContentRequest,
        using access: DeviceSessionAccess
    ) async throws -> AppDataContentResult {
        let context = ToolSessionContext(access: access)
        let provider = try appDataProvider(for: context)
        let content = try await provider.readAppDataContent(request, for: context)
        try Task.checkCancellation()
        try validate(content, providerID: provider.providerID)
        return AppDataContentResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            applicationID: request.applicationID,
            sourceID: request.sourceID,
            content: content
        )
    }

    func readAppDataTable(
        _ request: AppDataReadTableRequest,
        using access: DeviceSessionAccess
    ) async throws -> AppDataTableResult {
        let context = ToolSessionContext(access: access)
        let provider = try appDataProvider(for: context)
        let page = try await provider.readAppDataTable(request, for: context)
        try Task.checkCancellation()
        try validate(page, request: request, providerID: provider.providerID)
        return AppDataTableResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            applicationID: request.applicationID,
            sourceID: request.sourceID,
            table: request.table,
            page: page
        )
    }
}

private extension TrailToolbox {
    func appDataProvider(for context: ToolSessionContext) throws -> any AppDataToolProvider {
        let provider = try provider(for: context)
        guard let appDataProvider = provider as? any AppDataToolProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not implement App Data.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "capability", value: ToolCapabilityID.appData.rawValue),
                ]
            )
        }
        return appDataProvider
    }

    func validate(_ payload: AppDataSourceListPayload, providerID: String) throws {
        guard payload.sources.count <= AppDataLimits.maximumSources else {
            throw providerError(providerID: providerID, field: "sources", message: "App Data provider returned too many sources.")
        }
        try validateNote(payload.note, providerID: providerID)
        var sourceIDs: Set<String> = []
        for source in payload.sources {
            try Task.checkCancellation()
            try AppDataContract.validateSourceID(source.sourceID)
            guard source.name.lengthOfBytes(using: .utf8) <= AppDataLimits.maximumNameBytes,
                  sourceIDs.insert(source.sourceID).inserted
            else {
                throw providerError(providerID: providerID, field: "sources", message: "App Data provider returned invalid or duplicate source metadata.")
            }
        }
    }

    func validate(_ content: AppDataContent, providerID: String) throws {
        switch content {
        case let .keyValue(groups, note, _):
            guard groups.count <= AppDataLimits.maximumGroups else {
                throw providerError(providerID: providerID, field: "groups", message: "App Data provider returned too many groups.")
            }
            try validateNote(note, providerID: providerID)
            for group in groups {
                try Task.checkCancellation()
                guard group.name.lengthOfBytes(using: .utf8) <= AppDataLimits.maximumNameBytes,
                      group.entries.count <= AppDataLimits.maximumEntriesPerGroup
                else {
                    throw providerError(providerID: providerID, field: "entries", message: "App Data provider returned an oversized group.")
                }
                for entry in group.entries {
                    guard entry.key.lengthOfBytes(using: .utf8) <= AppDataLimits.maximumNameBytes,
                          entry.value.lengthOfBytes(using: .utf8) <= AppDataLimits.maximumCellBytes
                    else {
                        throw providerError(providerID: providerID, field: "entry", message: "App Data provider returned an oversized entry.")
                    }
                }
            }
        case let .tables(tables, note, _):
            guard tables.count <= AppDataLimits.maximumTables else {
                throw providerError(providerID: providerID, field: "tables", message: "App Data provider returned too many tables.")
            }
            try validateNote(note, providerID: providerID)
            for table in tables {
                guard table.rowCount >= 0,
                      table.name.lengthOfBytes(using: .utf8) <= AppDataLimits.maximumNameBytes
                else {
                    throw providerError(providerID: providerID, field: "table", message: "App Data provider returned invalid table metadata.")
                }
            }
        }
    }

    func validate(
        _ page: AppDataTablePage,
        request: AppDataReadTableRequest,
        providerID: String
    ) throws {
        guard page.offset == request.offset,
              page.totalRows >= 0,
              page.columns.count <= AppDataLimits.maximumColumns,
              page.rows.count <= request.limit,
              page.rows.allSatisfy({ $0.count == page.columns.count }),
              page.rows.joined().allSatisfy({
                  $0.lengthOfBytes(using: .utf8) <= AppDataLimits.maximumCellBytes
              })
        else {
            throw providerError(providerID: providerID, field: "page", message: "App Data provider returned an invalid table page.")
        }
        try validateNote(page.note, providerID: providerID)
    }

    func validateNote(_ note: String?, providerID: String) throws {
        guard let note else { return }
        guard note.lengthOfBytes(using: .utf8) <= AppDataLimits.maximumNoteBytes else {
            throw providerError(providerID: providerID, field: "note", message: "App Data provider returned an oversized note.")
        }
    }

    func providerError(providerID: String, field: String, message: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: message,
            details: [.init(key: "providerId", value: providerID), .init(key: "field", value: field)]
        )
    }
}
