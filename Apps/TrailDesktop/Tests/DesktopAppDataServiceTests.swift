import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop App Data service boundary")
struct DesktopAppDataServiceTests {
    @Test("Capability operations remain independent")
    func mapsCapabilityOperations() {
        let capability = TrailDesktopService.appDataCapability(
            ToolCapabilityReport(
                providerID: "provider",
                deviceID: "android:pixel",
                sessionID: "session",
                generation: 1,
                capabilities: [
                    ToolCapabilityAvailability(
                        capabilityID: .appData,
                        status: .degraded,
                        operations: [
                            ToolOperationAvailability(operationID: "listSources", status: .ready),
                            ToolOperationAvailability(
                                operationID: "readContent",
                                status: .degraded,
                                diagnostic: SafeDiagnostic(
                                    code: "app_data_run_as_conditional",
                                    message: "Provider diagnostic"
                                )
                            ),
                            ToolOperationAvailability(
                                operationID: "readTable",
                                status: .unavailable,
                                diagnostic: SafeDiagnostic(
                                    code: "host_sqlite_missing",
                                    message: "Provider diagnostic"
                                )
                            ),
                        ]
                    ),
                ],
                metadata: metadata
            ),
            expectedDeviceID: "android:pixel"
        )

        #expect(capability.listSources.status == .ready)
        #expect(capability.readContent.status == .degraded)
        #expect(capability.readContent.diagnostic?.code == "app_data_run_as_conditional")
        #expect(capability.readTable.status == .unavailable)
        #expect(capability.readTable.diagnostic?.code == "host_sqlite_missing")
    }

    @Test("Key-value content preserves types and truncation")
    func mapsKeyValueContent() throws {
        let target = DesktopAppDataTarget(
            deviceID: "ios:simulator",
            applicationID: "com.example.app"
        )
        let content = try TrailDesktopService.appDataContent(
            AppDataContentResult(
                deviceID: target.deviceID,
                sessionID: "session",
                generation: 4,
                applicationID: target.applicationID,
                sourceID: "Library/Preferences/com.example.app.plist",
                kind: .keyValue,
                groups: [
                    AppDataGroup(
                        name: "standard",
                        entries: [
                            AppDataEntry(
                                key: "feature.enabled",
                                value: "true",
                                type: "Bool",
                                truncated: true
                            ),
                        ],
                        truncated: true
                    ),
                ],
                note: "Provider note",
                truncated: true,
                metadata: metadata
            ),
            expectedTarget: target,
            expectedSourceID: "Library/Preferences/com.example.app.plist"
        )

        let entry = try #require(content.groups.first?.entries.first)
        #expect(content.kind == .keyValue)
        #expect(content.truncated)
        #expect(content.groups.first?.truncated == true)
        #expect(entry.key == "feature.enabled")
        #expect(entry.type == "Bool")
        #expect(entry.truncated)
    }

    @Test("Table pages preserve paging identity")
    func mapsTablePage() throws {
        let target = DesktopAppDataTarget(
            deviceID: "android:pixel",
            applicationID: "com.example.app"
        )
        let page = try TrailDesktopService.appDataTable(
            AppDataTableResult(
                deviceID: target.deviceID,
                sessionID: "session",
                generation: 2,
                applicationID: target.applicationID,
                sourceID: "databases/items.db",
                table: "items",
                columns: ["id", "name"],
                rows: [["51", "Trail"]],
                totalRows: 80,
                offset: 50,
                metadata: metadata
            ),
            expectedTarget: target,
            expectedSourceID: "databases/items.db",
            expectedTableID: "items",
            expectedOffset: 50
        )

        #expect(page.offset == 50)
        #expect(page.rows.first?.id == 50)
        #expect(page.rows.first?.values == ["51", "Trail"])
        #expect(page.hasPreviousPage)
        #expect(page.hasNextPage)
    }

    @Test("Content from another source is rejected")
    func rejectsSourceMismatch() {
        let target = DesktopAppDataTarget(
            deviceID: "ios:simulator",
            applicationID: "com.example.app"
        )
        let result = AppDataContentResult(
            deviceID: target.deviceID,
            sessionID: "session",
            generation: 1,
            applicationID: target.applicationID,
            sourceID: "unexpected",
            kind: .keyValue,
            metadata: metadata
        )

        #expect(throws: DesktopAppDataServiceError.invalidResponse(
            "app_data_content_source_mismatch"
        )) {
            try TrailDesktopService.appDataContent(
                result,
                expectedTarget: target,
                expectedSourceID: "expected"
            )
        }
    }
}

private let metadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "app-data-test"
)
