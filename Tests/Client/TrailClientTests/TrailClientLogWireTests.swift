import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

private let currentLogProtocolText = TrailProtocolVersion.current.description
private let currentLogWireProtocol = Components.Schemas.ProtocolVersion(
    major: Int(TrailProtocolVersion.current.major),
    minor: Int(TrailProtocolVersion.current.minor)
)

@Suite("TrailClient log backfill wire")
struct TrailClientLogWireTests {
    @Test("Log backfill maps its exact request identity and bounded result")
    func mapsRequestAndResult() async throws {
        let api = LogBackfillAPIStub(output: sampleLogBackfillOutput())
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let result = try await wire.readLogBackfill(
            deviceID: logDeviceID,
            scope: .application,
            applicationID: logApplicationID,
            limit: 17,
            lookbackSeconds: 45,
            source: nil,
            clientKind: .cli,
            clientInstanceID: "cli-log-backfill"
        )

        let input = try #require(await api.recordedInput())
        #expect(input.headers.xTrailProtocolVersion == currentLogProtocolText)
        let body: Components.Schemas.LogBackfillRequest = switch input.body {
        case let .json(body): body
        }
        #expect(body.deviceId == logDeviceID)
        #expect(body.clientKind == .cli)
        #expect(body.clientInstanceId == "cli-log-backfill")
        #expect(body.scope == .application)
        #expect(body.applicationId == logApplicationID)
        #expect(body.limit == 17)
        #expect(body.lookbackSeconds == 45)

        #expect(result.deviceID == logDeviceID)
        #expect(result.sessionID == "session-logs")
        #expect(result.generation == 7)
        #expect(result.scope == .application)
        #expect(result.applicationID == logApplicationID)
        #expect(result.limit == 17)
        #expect(result.lookbackSeconds == 45)
        #expect(result.entries.count == 1)
        #expect(result.entries.first?.severity == .info)
        #expect(result.entries.first?.processID == 103)
        #expect(result.diagnostics.first?.code == "source_limited")
        #expect(result.metadata.protocolVersion == .current)
    }

    @Test("Log backfill round-trips coverageStart and leaves it nil when absent")
    func mapsCoverageStart() async throws {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let partial = OpenAPIWireClient(
            api: LogBackfillAPIStub(output: sampleLogBackfillOutput(coverageStart: start)),
            requestedProtocol: .current
        )
        let withCoverage = try await partial.readLogBackfill(
            deviceID: logDeviceID, scope: .application, applicationID: logApplicationID,
            limit: 17, lookbackSeconds: 45, source: nil, clientKind: .test, clientInstanceID: "test-coverage"
        )
        #expect(withCoverage.coverageStart == start)

        let plain = OpenAPIWireClient(
            api: LogBackfillAPIStub(output: sampleLogBackfillOutput()),
            requestedProtocol: .current
        )
        let without = try await plain.readLogBackfill(
            deviceID: logDeviceID, scope: .application, applicationID: logApplicationID,
            limit: 17, lookbackSeconds: 45, source: nil, clientKind: .test, clientInstanceID: "test-coverage"
        )
        #expect(without.coverageStart == nil)
    }

    @Test("A device selector resolves to the canonical log backfill identity")
    func selectorResolvesToCanonicalDevice() async throws {
        let api = LogBackfillAPIStub(output: sampleLogBackfillOutput())
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let result = try await wire.readLogBackfill(
            deviceID: "@started",
            scope: .application,
            applicationID: logApplicationID,
            limit: 17,
            lookbackSeconds: 45,
            source: nil,
            clientKind: .test,
            clientInstanceID: "test-log-selector"
        )

        #expect(result.deviceID == logDeviceID)
        let input = try #require(await api.recordedInput())
        guard case let .json(body) = input.body else { return }
        #expect(body.deviceId == "@started")
    }

    @Test("A log backfill answered in another protocol is a protocol mismatch")
    func rejectsOtherProtocol() async {
        #expect(currentLogProtocolText != "0.2")
        let api = LogBackfillAPIStub(output: sampleLogBackfillOutput(
            headerProtocol: "0.2",
            metadataProtocol: .init(major: 0, minor: 2)
        ))
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        await expectProtocolMismatch {
            _ = try await wire.readLogBackfill(
                deviceID: logDeviceID,
                scope: .application,
                applicationID: logApplicationID,
                limit: 17,
                lookbackSeconds: 45,
                source: nil,
                clientKind: .test,
                clientInstanceID: "test-log-wire"
            )
        }
    }

    @Test("Log metadata must exactly equal the selected protocol header")
    func rejectsMetadataProtocolMismatch() async {
        let api = LogBackfillAPIStub(output: sampleLogBackfillOutput(
            metadataProtocol: .init(major: 0, minor: 2)
        ))
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        do {
            _ = try await wire.readLogBackfill(
                deviceID: logDeviceID,
                scope: .application,
                applicationID: logApplicationID,
                limit: 17,
                lookbackSeconds: 45,
                source: nil,
                clientKind: .test,
                clientInstanceID: "test-log-wire"
            )
            Issue.record("Expected a protocol mismatch")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
            #expect(error.message == "The daemon response metadata selected an incompatible protocol version.")
            #expect(error.details == [
                .init(key: "requested", value: currentLogProtocolText),
                .init(key: "received", value: "0.2"),
            ])
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Log backfill rejects a response for another request", arguments: LogIdentityMismatch.allCases)
    fileprivate func rejectsIdentityMismatch(mismatch: LogIdentityMismatch) async {
        let api = LogBackfillAPIStub(output: mismatch.output())
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        await expectProtocolMismatch {
            _ = try await wire.readLogBackfill(
                deviceID: logDeviceID,
                scope: .application,
                applicationID: logApplicationID,
                limit: 17,
                lookbackSeconds: 45,
                source: nil,
                clientKind: .test,
                clientInstanceID: "test-log-wire"
            )
        }
    }

    @Test("Malformed log output is rejected before reaching the public model", arguments: LogOutputCorruption.allCases)
    fileprivate func rejectsMalformedOutput(corruption: LogOutputCorruption) async {
        let api = LogBackfillAPIStub(output: corruption.output())
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        await expectProtocolMismatch {
            _ = try await wire.readLogBackfill(
                deviceID: logDeviceID,
                scope: .application,
                applicationID: logApplicationID,
                limit: 17,
                lookbackSeconds: 45,
                source: nil,
                clientKind: .test,
                clientInstanceID: "test-log-wire"
            )
        }
    }

    @Test("Log backfill preserves typed daemon errors")
    func preservesErrorEnvelope() async {
        let api = LogBackfillAPIStub(output: .default(
            statusCode: 409,
            .init(
                headers: .init(xTrailProtocolVersion: currentLogProtocolText),
                body: .json(.init(
                    ok: false,
                    error: .init(
                        code: .applicationNotRunning,
                        message: "The application is not running.",
                        retryable: false,
                        correlationId: "corr-log-error",
                        details: [.init(key: "applicationId", value: logApplicationID)],
                        causes: []
                    )
                ))
            )
        ))
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        do {
            _ = try await wire.readLogBackfill(
                deviceID: logDeviceID,
                scope: .application,
                applicationID: logApplicationID,
                limit: 17,
                lookbackSeconds: 45,
                source: nil,
                clientKind: .test,
                clientInstanceID: "test-log-wire"
            )
            Issue.record("Expected the daemon error")
        } catch let error as TrailClientError {
            #expect(error.code == .applicationNotRunning)
            #expect(error.correlationID == "corr-log-error")
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }
}

private let logDeviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"
private let logApplicationID = "com.example.Sample"

private enum LogIdentityMismatch: CaseIterable {
    case scope
    case application
    case limit
    case lookback

    func output() -> Operations.ReadLogBackfill.Output {
        switch self {
        case .scope:
            sampleLogBackfillOutput(scope: .device, applicationID: nil)
        case .application:
            sampleLogBackfillOutput(applicationID: "com.example.Other")
        case .limit:
            sampleLogBackfillOutput(limit: 16)
        case .lookback:
            sampleLogBackfillOutput(lookbackSeconds: 44)
        }
    }
}

private enum LogOutputCorruption: CaseIterable {
    case emptyRaw
    case oversizedRaw
    case excessAggregateRawBytes
    case oversizedMessage
    case negativeProcessID
    case excessEntries
    case excessDiagnostics
    case truncationWithoutDroppedLines
    case droppedLinesWithoutTruncation
    case invalidDiagnostic

    func output() -> Operations.ReadLogBackfill.Output {
        switch self {
        case .emptyRaw:
            return sampleLogBackfillOutput(entries: [sampleLogEntry(raw: "")])
        case .oversizedRaw:
            return sampleLogBackfillOutput(entries: [sampleLogEntry(
                raw: String(repeating: "x", count: 256 * 1_024 + 1)
            )])
        case .excessAggregateRawBytes:
            let largestAllowedEntry = sampleLogEntry(
                raw: String(repeating: "x", count: 256 * 1_024)
            )
            return sampleLogBackfillOutput(
                limit: 65,
                entries: Array(repeating: largestAllowedEntry, count: 64) + [sampleLogEntry(raw: "x")]
            )
        case .oversizedMessage:
            return sampleLogBackfillOutput(entries: [sampleLogEntry(
                message: String(repeating: "x", count: 128 * 1_024 + 1)
            )])
        case .negativeProcessID:
            return sampleLogBackfillOutput(entries: [sampleLogEntry(processID: -1)])
        case .excessEntries:
            return sampleLogBackfillOutput(entries: Array(repeating: sampleLogEntry(), count: 18))
        case .excessDiagnostics:
            return sampleLogBackfillOutput(
                diagnostics: Array(repeating: sampleDiagnostic(), count: 33)
            )
        case .truncationWithoutDroppedLines:
            return sampleLogBackfillOutput(truncated: true, droppedLineCount: 0)
        case .droppedLinesWithoutTruncation:
            return sampleLogBackfillOutput(truncated: false, droppedLineCount: 1)
        case .invalidDiagnostic:
            return sampleLogBackfillOutput(diagnostics: [.init(
                code: "",
                message: "Missing code.",
                fields: []
            )])
        }
    }
}

private actor LogBackfillAPIStub: APIProtocol {
    private let output: Operations.ReadLogBackfill.Output
    private var input: Operations.ReadLogBackfill.Input?

    init(output: Operations.ReadLogBackfill.Output) {
        self.output = output
    }

    func readLogBackfill(
        _ input: Operations.ReadLogBackfill.Input
    ) async throws -> Operations.ReadLogBackfill.Output {
        self.input = input
        return output
    }

    func recordedInput() -> Operations.ReadLogBackfill.Input? { input }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        _ = input
        throw UnexpectedLogAPICall()
    }

    func listDevices(_ input: Operations.ListDevices.Input) async throws -> Operations.ListDevices.Output {
        _ = input
        throw UnexpectedLogAPICall()
    }

    func listSessions(_ input: Operations.ListSessions.Input) async throws -> Operations.ListSessions.Output {
        _ = input
        throw UnexpectedLogAPICall()
    }

    func probeSession(_ input: Operations.ProbeSession.Input) async throws -> Operations.ProbeSession.Output {
        _ = input
        throw UnexpectedLogAPICall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw UnexpectedLogAPICall()
    }

    func captureScreenImage(_ input: Operations.CaptureScreenImage.Input) async throws -> Operations.CaptureScreenImage.Output {
        _ = input
        throw UnexpectedLogAPICall()
    }

    func capturePerceptionSnapshot(
        _ input: Operations.CapturePerceptionSnapshot.Input
    ) async throws -> Operations.CapturePerceptionSnapshot.Output {
        _ = input
        throw UnexpectedLogAPICall()
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw UnexpectedLogAPICall()
    }

    func waitForSynchronization(
        _ input: Operations.WaitForSynchronization.Input
    ) async throws -> Operations.WaitForSynchronization.Output {
        _ = input
        throw UnexpectedLogAPICall()
    }

    func shutdownDaemon(
        _ input: Operations.ShutdownDaemon.Input
    ) async throws -> Operations.ShutdownDaemon.Output {
        _ = input
        throw UnexpectedLogAPICall()
    }
}

private struct UnexpectedLogAPICall: Error {}

private func sampleLogBackfillOutput(
    deviceID: String = logDeviceID,
    scope: Components.Schemas.LogBackfillScope = .application,
    applicationID: String? = logApplicationID,
    limit: Int = 17,
    lookbackSeconds: Int = 45,
    entries: [Components.Schemas.LogEntry] = [sampleLogEntry()],
    truncated: Bool = false,
    droppedLineCount: Int = 0,
    diagnostics: [Components.Schemas.SafeDiagnostic] = [sampleDiagnostic()],
    coverageStart: Date? = nil,
    headerProtocol: String = currentLogProtocolText,
    metadataProtocol: Components.Schemas.ProtocolVersion = currentLogWireProtocol
) -> Operations.ReadLogBackfill.Output {
    .ok(.init(
        headers: .init(xTrailProtocolVersion: headerProtocol),
        body: .json(.init(
            deviceId: deviceID,
            sessionId: "session-logs",
            generation: 7,
            scope: scope,
            applicationId: applicationID,
            limit: limit,
            lookbackSeconds: lookbackSeconds,
            coverageStart: coverageStart,
            entries: entries,
            truncated: truncated,
            droppedLineCount: droppedLineCount,
            diagnostics: diagnostics,
            metadata: .init(protocolVersion: metadataProtocol, correlationId: "corr-logs")
        ))
    ))
}

private func sampleLogEntry(
    raw: String = #"{"eventMessage":"Loaded"}"#,
    message: String = "Loaded",
    processID: Int? = 103
) -> Components.Schemas.LogEntry {
    .init(
        raw: raw,
        sourceTimestamp: "2026-08-02T13:00:00Z",
        sourceLevel: "default",
        severity: .info,
        message: message,
        tag: "Trail",
        process: "Sample",
        subsystem: "com.example.Sample",
        category: "lifecycle",
        processId: processID,
        threadId: 4
    )
}

private func sampleDiagnostic() -> Components.Schemas.SafeDiagnostic {
    .init(
        code: "source_limited",
        message: "The source omitted older lines.",
        fields: [.init(key: "source", value: "unified-log")]
    )
}

private func expectProtocolMismatch(
    _ operation: () async throws -> Void
) async {
    do {
        try await operation()
        Issue.record("Expected a protocol mismatch")
    } catch let error as TrailClientError {
        #expect(error.code == .protocolMismatch)
    } catch {
        Issue.record("Unexpected error type: \(error)")
    }
}
