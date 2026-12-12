import Foundation
import MCP
import Testing
@testable import TrailClient
@testable import TrailMCP

@Suite("crashes")
struct TrailMCPCrashesToolTests {
    private static let frame = CrashFrame(
        index: 1, image: "Example", symbol: "f()", symbolOffset: 12, imageOffset: 4_096,
        file: "App.swift", line: 9, raw: "at f(App.swift:9)"
    )

    /// Every optional field set: a closed schema must still accept it.
    private static let summary = CrashSummary(
        id: "01JCRASH000000000000000000",
        deviceID: "ios-simulator:11111111-2222-3333-4444-555555555555",
        applicationID: "app.example",
        processName: "Example",
        processID: 42,
        processRole: .application,
        discovery: .live,
        kind: .objcException,
        completeness: .provisional,
        pendingReason: .awaitingSystemReport,
        occurredAt: Date(timeIntervalSince1970: 1_800_000_000),
        exception: CrashException(type: "EXC_CRASH", signal: "SIGABRT", subtype: "s", codes: "0x0", termination: "Abort trap: 6"),
        message: "*** Terminating app due to uncaught exception",
        application: CrashApplicationInfo(version: "1.0", build: "1"),
        frames: [frame]
    )

    private static let report = CrashReport(
        id: summary.id,
        deviceID: summary.deviceID,
        applicationID: summary.applicationID,
        processName: summary.processName,
        processID: summary.processID,
        processRole: .application,
        discovery: .live,
        kind: .objcException,
        completeness: .complete,
        pendingReason: nil,
        occurredAt: summary.occurredAt,
        exception: summary.exception,
        message: summary.message,
        crashedThread: CrashThread(index: 0, name: "main", queue: "com.apple.main-thread", frames: [frame]),
        exceptionFrames: [frame],
        javascriptFrames: [JavaScriptStackFrame(functionName: "App", url: "index.bundle", line: 3, column: 9, isInternal: true)],
        application: CrashApplicationInfo(version: "1.0", build: "1"),
        osVersion: "iOS 27.0",
        systemReportID: "INCIDENT",
        sources: [CrashSource(kind: .systemReport, reference: "/x.ips", file: "sources/x.ips", excerpt: "raw", capturedAt: summary.occurredAt, systemReportID: "INCIDENT")]
    )

    private func definition(_ handlers: FakeTrailMCPClient.Handlers) throws -> TrailMCPToolDefinition {
        try #require(CrashesTool.definitions(client: FakeTrailMCPClient(handlers: handlers)).routed)
    }

    @Test("list sends the filters and conforms to the closed output schema")
    func listConforms() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.listCrashes = { query in
            #expect(query.applicationID == "app.example")
            #expect(query.includeSystem)
            #expect(query.since != nil)
            return CrashListResult(crashes: [Self.summary], metadata: TrailMCPConformanceFixtures.metadata)
        }
        let definition = try definition(handlers)
        let result = try await definition.handler([
            "action": "list", "applicationId": "app.example", "includeSystem": true, "since": "10m",
        ])
        let output = try #require(result.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(definition.tool.outputSchema)) == [])
    }

    @Test("read full waits as asked and conforms")
    func readConforms() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.readCrash = { reference, detail, wait in
            #expect(reference == "01JC")
            #expect(detail == .full)
            #expect(wait == .seconds(20))
            return CrashReadResult(summary: Self.summary, report: Self.report, path: "/tmp/crashes/01JCRASH000000000000000000", metadata: TrailMCPConformanceFixtures.metadata)
        }
        let definition = try definition(handlers)
        let result = try await definition.handler(["action": "read", "crashId": "01JC", "detail": "full", "waitSeconds": 20])
        let output = try #require(result.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(definition.tool.outputSchema)) == [])
    }

    @Test("Crash filters bind only the environment default", arguments: [
        ("Phone", nil, "@session:mcp-reader:Phone"),
        ("Phone", "Other", "Other"),
        (nil, nil, nil),
    ] as [(String?, String?, String?)])
    func listUsesEnvironmentDevice(environment: String?, explicit: String?, expected: String?) async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.listCrashes = { query in
            #expect(query.deviceID == expected)
            return CrashListResult(crashes: [], metadata: TrailMCPConformanceFixtures.metadata)
        }
        let definition = try #require(CrashesTool.definitions(
            client: FakeTrailMCPClient(handlers: handlers, deviceSessionID: "mcp-reader"),
            environmentDeviceID: environment
        ).routed)
        var arguments: [String: Value] = ["action": "list"]
        if let explicit { arguments["deviceId"] = .string(explicit) }
        _ = try await definition.handler(arguments)
    }

    @Test("read refuses a wait over 30 s and a missing crashId")
    func readArguments() async throws {
        let definition = try definition(FakeTrailMCPClient.Handlers())
        await #expect(throws: (any Error).self) { _ = try await definition.handler(["action": "read", "crashId": "x", "waitSeconds": 31]) }
        await #expect(throws: (any Error).self) { _ = try await definition.handler(["action": "read"]) }
    }
}
