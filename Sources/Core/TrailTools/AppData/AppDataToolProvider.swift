public protocol AppDataToolProvider: ToolProvider {
    func listAppDataSources(
        _ request: AppDataListSourcesRequest,
        for context: ToolSessionContext
    ) async throws -> AppDataSourceListPayload

    func readAppDataContent(
        _ request: AppDataReadContentRequest,
        for context: ToolSessionContext
    ) async throws -> AppDataContent

    func readAppDataTable(
        _ request: AppDataReadTableRequest,
        for context: ToolSessionContext
    ) async throws -> AppDataTablePage
}
