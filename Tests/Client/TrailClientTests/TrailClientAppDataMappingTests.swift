import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient App Data mapping")
struct TrailClientAppDataMappingTests {
    @Test("App Data source mapping preserves bounded identity")
    func mapsSources() throws {
        let result = try GeneratedModelMapper.appDataSources(.init(
            deviceId: "ios-simulator:fixture",
            sessionId: "session-app-data",
            generation: 2,
            applicationId: "com.example.app",
            sources: [.init(
                kind: .userDefaults,
                name: "UserDefaults",
                sourceId: "Library/Preferences/com.example.app.plist"
            )],
            truncated: false,
            metadata: metadata()
        ))
        #expect(result.sources.first?.kind == .userDefaults)
        #expect(result.generation == 2)
    }

    @Test("App Data mapping rejects unsafe daemon source paths")
    func rejectsUnsafeSources() {
        #expect(throws: TrailClientError.self) {
            _ = try GeneratedModelMapper.appDataSources(.init(
                deviceId: "ios-simulator:fixture",
                sessionId: "session-app-data",
                generation: 2,
                applicationId: "com.example.app",
                sources: [.init(kind: .sqlite, name: "unsafe", sourceId: "../outside.sqlite")],
                truncated: false,
                metadata: metadata()
            ))
        }
    }

    @Test("App Data table mapping preserves pagination")
    func mapsTablePage() throws {
        let result = try GeneratedModelMapper.appDataTable(.init(
            deviceId: "ios-simulator:fixture",
            sessionId: "session-app-data",
            generation: 2,
            applicationId: "com.example.app",
            sourceId: "Documents/items.sqlite",
            table: "items",
            columns: ["id", "value"],
            rows: [["2", "two"]],
            totalRows: 3,
            totalRowsIsLowerBound: true,
            offset: 1,
            truncated: false,
            metadata: metadata()
        ))
        #expect(result.offset == 1)
        #expect(result.totalRows == 3)
        #expect(result.totalRowsIsLowerBound == true)
        #expect(result.rows == [["2", "two"]])
    }
}

private func metadata() -> Components.Schemas.ResponseMetadata {
    .init(
        protocolVersion: .init(major: 0, minor: 1),
        correlationId: "corr-app-data"
    )
}
