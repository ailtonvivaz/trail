import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP App Data tool")
struct TrailMCPAppDataToolTests {
    @Test("input variants and output models are closed and explicit")
    func schemaContract() throws {
        let definition = try #require(
            AppDataTool.definitions(client: FakeTrailMCPClient(), environmentDeviceID: nil).first
        )

        #expect(definition.tool.name == "get_app_data")
        #expect(definition.tool.annotations.readOnlyHint == true)
        #expect(definition.tool.annotations.destructiveHint == false)
        #expect(definition.tool.annotations.idempotentHint == true)
        #expect(definition.tool.annotations.openWorldHint == false)

        let input = try schemaObject(definition.tool.inputSchema)
        #expect(input["$schema"] == .string(TrailMCPSchema.dialect))
        let variants = try #require(input["oneOf"]?.arrayValue)
        #expect(variants.count == 3)
        for variant in variants {
            let object = try schemaObject(variant)
            #expect(object["additionalProperties"] == false)
            let properties = try #require(object["properties"]?.objectValue)
            #expect(properties["operation"] != nil)
            #expect(properties["deviceId"] != nil)
        }

        let output = try schemaObject(try #require(definition.tool.outputSchema))
        #expect(output["$schema"] == .string(TrailMCPSchema.dialect))
        let outputs = try #require(output["anyOf"]?.arrayValue)
        #expect(outputs.count == 3)
        for variant in outputs {
            #expect(try schemaObject(variant)["additionalProperties"] == false)
        }

        let sourceOutput = try schemaObject(outputs[0])
        let sourceProperties = try #require(sourceOutput["properties"]?.objectValue)
        let sources = try schemaObject(try #require(sourceProperties["sources"]))
        #expect(
            try schemaObject(try #require(sources["items"]))["additionalProperties"] == false
        )

        let contentOutput = try schemaObject(outputs[1])
        let contentProperties = try #require(contentOutput["properties"]?.objectValue)
        let groups = try schemaObject(try #require(contentProperties["groups"]))
        let group = try schemaObject(try #require(groups["items"]))
        #expect(group["additionalProperties"] == false)
        let groupProperties = try #require(group["properties"]?.objectValue)
        let entries = try schemaObject(try #require(groupProperties["entries"]))
        #expect(
            try schemaObject(try #require(entries["items"]))["additionalProperties"] == false
        )
        let tables = try schemaObject(try #require(contentProperties["tables"]))
        #expect(
            try schemaObject(try #require(tables["items"]))["additionalProperties"] == false
        )
    }

    @Test("sources, content, and table dispatch one exact client call")
    func everyDispatch() async throws {
        let sourceList = appDataSourcesFixture()
        let content = appDataContentFixture()
        let table = appDataTableFixture()
        let fake = FakeTrailMCPClient(
            handlers: .init(
                listAppDataSources: { _, _ in sourceList },
                readAppDataContent: { _, _, _ in content },
                readAppDataTable: { _, _, _, _, _, _, _ in table }
            )
        )
        let definition = try #require(
            AppDataTool.definitions(client: fake, environmentDeviceID: "ios:environment").first
        )

        let sourcesResult = try await definition.handler([
            "operation": "sources",
            "deviceId": "ios:explicit",
            "applicationId": "dev.trail.Sample",
        ])
        let contentResult = try await definition.handler([
            "operation": "content",
            "applicationId": "dev.trail.Sample",
            "sourceId": "Library/Preferences/dev.trail.Sample.plist",
        ])
        let defaultTableResult = try await definition.handler([
            "operation": "table",
            "applicationId": "dev.trail.Sample",
            "sourceId": "Documents/sample.sqlite",
            "table": "items",
        ])
        _ = try await definition.handler([
            "operation": "table",
            "deviceId": "ios:explicit",
            "applicationId": "dev.trail.Sample",
            "sourceId": "Documents/sample.sqlite",
            "table": "metadata",
            "offset": 50,
            "limit": 25,
            "includeInternal": true,
        ])
        let expectedSourceList = try Value(sourceList)
        let expectedContent = try Value(content)
        let expectedTable = try Value(table)

        #expect(sourcesResult.structuredContent == expectedSourceList)
        #expect(contentResult.structuredContent == expectedContent)
        #expect(defaultTableResult.structuredContent == expectedTable)
        #expect(
            await fake.invocations == [
                .listAppDataSources(
                    deviceID: "ios:explicit",
                    applicationID: "dev.trail.Sample"
                ),
                .readAppDataContent(
                    deviceID: "ios:environment",
                    applicationID: "dev.trail.Sample",
                    sourceID: "Library/Preferences/dev.trail.Sample.plist"
                ),
                .readAppDataTable(
                    deviceID: "ios:environment",
                    applicationID: "dev.trail.Sample",
                    sourceID: "Documents/sample.sqlite",
                    table: "items",
                    offset: 0,
                    limit: 50,
                    includeInternal: false
                ),
                .readAppDataTable(
                    deviceID: "ios:explicit",
                    applicationID: "dev.trail.Sample",
                    sourceID: "Documents/sample.sqlite",
                    table: "metadata",
                    offset: 50,
                    limit: 25,
                    includeInternal: true
                ),
            ]
        )
    }

    @Test("every operation's output conforms to the closed output schema")
    func outputConformsToSchema() async throws {
        let fake = FakeTrailMCPClient(
            handlers: .init(
                listAppDataSources: { _, _ in appDataSourcesFixture() },
                readAppDataContent: { _, _, _ in appDataContentFixture() },
                readAppDataTable: { _, _, _, _, _, _, _ in appDataTableFixture() }
            )
        )
        let definition = try #require(
            AppDataTool.definitions(client: fake, environmentDeviceID: "ios:environment").first
        )
        let schema = try #require(definition.tool.outputSchema)
        let calls: [[String: Value]] = [
            ["operation": "sources", "applicationId": "dev.trail.Sample"],
            [
                "operation": "content", "applicationId": "dev.trail.Sample",
                "sourceId": "Library/Preferences/dev.trail.Sample.plist",
            ],
            [
                "operation": "table", "applicationId": "dev.trail.Sample",
                "sourceId": "Documents/sample.sqlite", "table": "items",
            ],
        ]

        for arguments in calls {
            let output = try #require(try await definition.handler(arguments).structuredContent)
            #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
        }
    }

    @Test("invalid discriminants, shapes, and variant fields fail before dispatch")
    func strictArguments() async throws {
        let fake = FakeTrailMCPClient()
        let definition = try #require(
            AppDataTool.definitions(client: fake, environmentDeviceID: nil).first
        )
        let invalidArguments: [[String: Value]] = [
            [:],
            ["operation": "delete", "applicationId": "dev.trail.Sample"],
            ["operation": "sources"],
            [
                "operation": "sources",
                "applicationId": "dev.trail.Sample",
                "sourceId": "not-valid-for-this-variant",
            ],
            ["operation": "content", "applicationId": "dev.trail.Sample"],
            [
                "operation": "table",
                "applicationId": "dev.trail.Sample",
                "sourceId": "sample.sqlite",
                "table": "items",
                "includeInternal": "yes",
            ],
            [
                "operation": "table",
                "applicationId": "dev.trail.Sample",
                "sourceId": "sample.sqlite",
                "table": "items",
                "token": "secret",
            ],
        ]

        for arguments in invalidArguments {
            await #expect(throws: TrailMCPArgumentError.self) {
                _ = try await definition.handler(arguments)
            }
        }
        #expect(await fake.invocations.isEmpty)
    }

    @Test("semantic App Data validation is delegated exactly once")
    func semanticValidationIsDelegated() async throws {
        let fake = FakeTrailMCPClient(
            handlers: .init(listAppDataSources: { _, _ in
                throw TrailClientError(code: .invalidArgument, message: "Invalid application.")
            })
        )
        let definition = try #require(
            AppDataTool.definitions(client: fake, environmentDeviceID: nil).first
        )

        await #expect(throws: TrailClientError.self) {
            _ = try await definition.handler([
                "operation": "sources",
                "applicationId": "",
            ])
        }
        #expect(
            await fake.invocations == [
                .listAppDataSources(deviceID: "@started", applicationID: "")
            ]
        )
    }

    private func schemaObject(_ value: Value) throws -> [String: Value] {
        try #require(value.objectValue)
    }
}

private func appDataSourcesFixture() -> AppDataSourceList {
    AppDataSourceList(
        deviceID: "ios:canonical",
        sessionID: "session-app-data",
        generation: 5,
        applicationID: "dev.trail.Sample",
        sources: [
            AppDataSource(
                kind: .userDefaults,
                name: "UserDefaults",
                sourceID: "Library/Preferences/dev.trail.Sample.plist"
            )
        ],
        note: "Read-only.",
        truncated: false,
        metadata: appDataMetadata
    )
}

private func appDataContentFixture() -> AppDataContentResult {
    AppDataContentResult(
        deviceID: "ios:canonical",
        sessionID: "session-app-data",
        generation: 5,
        applicationID: "dev.trail.Sample",
        sourceID: "Library/Preferences/dev.trail.Sample.plist",
        kind: .keyValue,
        groups: [
            AppDataGroup(
                name: "standard",
                entries: [
                    AppDataEntry(
                        key: "theme",
                        value: "dark",
                        type: "string",
                        truncated: false
                    )
                ],
                truncated: false
            )
        ],
        tables: [AppDataTable(name: "items", rowCount: 3, isInternal: true)],
        note: "Content read from the container.",
        truncated: false,
        metadata: appDataMetadata
    )
}

private func appDataTableFixture() -> AppDataTableResult {
    AppDataTableResult(
        deviceID: "ios:canonical",
        sessionID: "session-app-data",
        generation: 5,
        applicationID: "dev.trail.Sample",
        sourceID: "Documents/sample.sqlite",
        table: "items",
        columns: ["id", "name"],
        rows: [["1", "sample"]],
        totalRows: 1,
        offset: 0,
        truncated: false,
        note: "One row.",
        metadata: appDataMetadata
    )
}

private let appDataMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "mcp-app-data"
)
