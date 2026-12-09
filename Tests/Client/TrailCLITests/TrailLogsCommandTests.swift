import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI logs")
struct TrailLogsCommandTests {
    @Test("logs uses shared device precedence and app-scoped defaults")
    func applicationScope() async throws {
        let capture = LogsCommandCapture()
        let backend = LogsCommandBackend(
            devices: logDevices("ios:explicit", "ios:environment")
        )

        try await TrailCommand.execute(
            arguments: ["logs", "--device", "ios:explicit", "--app", "com.example.Trail"],
            environment: backend.environment(
                variables: ["TRAIL_DEVICE": "ios:environment"],
                capture: capture
            )
        )

        #expect(backend.calls == ["logs:ios:explicit"])
        let request = try #require(backend.request)
        #expect(request.deviceID == "ios:explicit")
        #expect(request.scope == .application)
        #expect(request.applicationID == "com.example.Trail")
        #expect(request.limit == 200)
        #expect(request.lookbackSeconds == 30)
        #expect(capture.standardOutput.contains("severity=notice"))
        #expect(capture.standardError.isEmpty)
    }

    @Test("logs without --app uses the device scope")
    func deviceScope() async throws {
        let capture = LogsCommandCapture()
        let backend = LogsCommandBackend(
            devices: logDevices("ios:environment")
        )

        try await TrailCommand.execute(
            arguments: ["logs", "--limit", "17", "--seconds", "9"],
            environment: backend.environment(
                variables: ["TRAIL_DEVICE": "ios:environment"],
                capture: capture
            )
        )

        let request = try #require(backend.request)
        #expect(request.deviceID == "ios:environment")
        #expect(request.scope == .device)
        #expect(request.applicationID == nil)
        #expect(request.limit == 17)
        #expect(request.lookbackSeconds == 9)
    }

    @Test("JSON emits the complete typed response while response diagnostics use stderr")
    func jsonResponseAndDiagnostics() async throws {
        let capture = LogsCommandCapture()
        let backend = LogsCommandBackend(
            devices: logDevices("ios:one"),
            diagnostics: [SafeDiagnostic(
                code: "log_output_truncated",
                message: "The bounded log output omitted older entries.",
                fields: [.init(key: "droppedLineCount", value: "4")]
            )]
        )

        try await TrailCommand.execute(
            arguments: ["logs", "--json"],
            environment: backend.environment(capture: capture)
        )

        let envelope = try decodeLogsObject(capture.standardOutput)
        #expect(envelope["schemaVersion"] as? Int == 1)
        #expect(envelope["command"] as? String == "logs")
        #expect(envelope["status"] as? String == "success")
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["deviceId"] as? String == "@started")
        #expect(data["sessionId"] as? String == "session-logs")
        #expect(data["scope"] as? String == "device")
        #expect(data["limit"] as? Int == 200)
        #expect(data["lookbackSeconds"] as? Int == 30)
        #expect(data["truncated"] as? Bool == true)
        #expect(data["droppedLineCount"] as? Int == 4)
        let entries = try #require(data["entries"] as? [[String: Any]])
        #expect(entries.count == 1)
        #expect(entries[0]["raw"] as? String == logEntry.raw)
        #expect(entries[0]["message"] as? String == logEntry.message)
        let diagnostics = try #require(data["diagnostics"] as? [[String: Any]])
        #expect(diagnostics[0]["code"] as? String == "log_output_truncated")
        #expect(capture.standardError.contains("diagnostic [log_output_truncated]"))
    }

    @Test("human output is one terminal-safe deterministic line per log entry")
    func humanOutput() async throws {
        let capture = LogsCommandCapture()
        let unsafeEntry = LogEntry(
            raw: "raw\n\u{001B}[31m",
            sourceTimestamp: "2026-08-02T12:00:00Z",
            sourceLevel: "Notice",
            severity: .notice,
            message: "hello\t\"Trail\"\\\rworld",
            tag: "tag\none",
            process: "Trail\u{202E}",
            subsystem: "com.example.trail",
            category: "ui",
            processID: 42,
            threadID: 7
        )
        let backend = LogsCommandBackend(
            devices: logDevices("ios:one"),
            entries: [unsafeEntry]
        )

        try await TrailCommand.execute(
            arguments: ["logs"],
            environment: backend.environment(capture: capture)
        )

        #expect(capture.standardOutput == "timestamp=\"2026-08-02T12:00:00Z\" "
            + "level=\"Notice\" severity=notice source=system process=\"Trail\\u{202E}\" "
            + "pid=42 thread=7 subsystem=\"com.example.trail\" category=\"ui\" "
            + "tag=\"tag\\none\" message=\"hello\\t\\\"Trail\\\"\\\\\\rworld\" "
            + "raw=\"raw\\n\\u{1B}[31m\"\n")
        #expect(capture.standardOutput.split(separator: "\n").count == 1)
        #expect(!capture.standardOutput.contains("\u{001B}"))
    }

    @Test("invalid bounds fail with typed errors before device discovery")
    func invalidBounds() async throws {
        for (arguments, expectedField) in [
            (["logs", "--limit", "0", "--json"], "limit"),
            (["logs", "--seconds", "301", "--json"], "lookbackSeconds"),
        ] {
            let capture = LogsCommandCapture()
            let backend = LogsCommandBackend(devices: logDevices("ios:one"))

            await expectLogsFailure(
                arguments: arguments,
                environment: backend.environment(capture: capture)
            )

            #expect(backend.calls.isEmpty)
            let envelope = try decodeLogsObject(capture.standardOutput)
            let error = try #require(envelope["error"] as? [String: Any])
            #expect(error["code"] as? String == "invalid_argument")
            let details = try #require(error["details"] as? [[String: Any]])
            #expect(details.contains { $0["key"] as? String == "field"
                && $0["value"] as? String == expectedField })
            #expect(capture.standardError.contains("error [invalid_argument]"))
        }
    }

    @Test("logs exposes finite backfill and forward follow options")
    func commandSurface() async throws {
        let command = try await TrailCommand.asyncParseAsRoot([
            "logs", "--device", "ios:one", "--app", "com.example.Trail",
            "--limit", "12", "--seconds", "8", "--json",
        ])
        let logs = try #require(command as? LogsCommand)
        #expect(logs.device == "ios:one")
        #expect(logs.app == "com.example.Trail")
        #expect(logs.limit == 12)
        #expect(logs.seconds == 8)
        #expect(logs.json)

        let followCommand = try await TrailCommand.asyncParseAsRoot(["logs", "--follow"])
        let followed = try #require(followCommand as? LogsCommand)
        #expect(followed.follow)
    }
}

private struct LogsRequest: Sendable {
    let deviceID: String
    let scope: LogBackfillScope
    let applicationID: String?
    let limit: Int
    let lookbackSeconds: Int
}

private final class LogsCommandBackend: Sendable {
    private struct State: Sendable {
        var calls: [String] = []
        var request: LogsRequest?
    }

    private let state = Mutex(State())
    private let devicesValue: DeviceList
    private let entries: [LogEntry]
    private let diagnostics: [SafeDiagnostic]

    init(
        devices: DeviceList,
        entries: [LogEntry] = [logEntry],
        diagnostics: [SafeDiagnostic] = []
    ) {
        devicesValue = devices
        self.entries = entries
        self.diagnostics = diagnostics
    }

    var calls: [String] { state.withLock { $0.calls } }
    var request: LogsRequest? { state.withLock { $0.request } }

    func environment(
        variables: [String: String] = [:],
        capture: LogsCommandCapture
    ) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: variables,
            daemonStatus: { .stopped },
            ensureDaemon: { throw logsUnexpectedOperation() },
            shutdownDaemon: { throw logsUnexpectedOperation() },
            devices: {
                self.state.withLock { $0.calls.append("devices") }
                return self.devicesValue
            },
            sessions: { throw logsUnexpectedOperation() },
            probeSession: { _ in throw logsUnexpectedOperation() },
            readLogBackfill: { deviceID, scope, applicationID, limit, lookbackSeconds, _ in
                self.state.withLock { state in
                    state.calls.append("logs:\(deviceID)")
                    state.request = LogsRequest(
                        deviceID: deviceID,
                        scope: scope,
                        applicationID: applicationID,
                        limit: limit,
                        lookbackSeconds: lookbackSeconds
                    )
                }
                return LogBackfillResult(
                    deviceID: deviceID,
                    sessionID: "session-logs",
                    generation: 3,
                    scope: scope,
                    applicationID: applicationID,
                    limit: limit,
                    lookbackSeconds: lookbackSeconds,
                    entries: self.entries,
                    truncated: true,
                    droppedLineCount: 4,
                    diagnostics: self.diagnostics,
                    metadata: ResponseMetadata(
                        protocolVersion: .current,
                        correlationID: "corr-logs"
                    )
                )
            },
            openSessionHold: { _ in throw logsUnexpectedOperation() },
            waitForInterrupt: {},
            writeStandardOutput: { capture.appendStandardOutput($0) },
            writeStandardError: { capture.appendStandardError($0) }
        )
    }
}

private final class LogsCommandCapture: Sendable {
    private struct State: Sendable {
        var standardOutput = ""
        var standardError = ""
    }

    private let state = Mutex(State())

    var standardOutput: String { state.withLock { $0.standardOutput } }
    var standardError: String { state.withLock { $0.standardError } }

    func appendStandardOutput(_ value: String) {
        state.withLock { $0.standardOutput += value }
    }

    func appendStandardError(_ value: String) {
        state.withLock { $0.standardError += value }
    }
}

private let logEntry = LogEntry(
    raw: "2026-08-02 Trail[42:7] ready",
    sourceTimestamp: "2026-08-02T12:00:00Z",
    sourceLevel: "Notice",
    severity: .notice,
    message: "ready",
    tag: "Trail",
    process: "Trail",
    subsystem: "com.example.trail",
    category: "lifecycle",
    processID: 42,
    threadID: 7
)

private func logDevices(_ identifiers: String...) -> DeviceList {
    DeviceList(
        devices: identifiers.map { identifier in
            DeviceDescriptor(
                deviceID: identifier,
                reference: identifier,
                platform: .ios,
                environment: .simulator,
                name: identifier,
                runtime: "iOS 27.2",
                observedState: .started,
                bootIdentity: "boot-\(identifier)",
                sessionReadiness: .ready,
                diagnostic: nil,
                observedMonotonicNanoseconds: 1
            )
        },
        diagnostics: [],
        metadata: ResponseMetadata(
            protocolVersion: .current,
            correlationID: "corr-log-devices"
        )
    )
}

private func expectLogsFailure(
    arguments: [String],
    environment: TrailCommandEnvironment
) async {
    do {
        try await TrailCommand.execute(arguments: arguments, environment: environment)
        Issue.record("Expected logs command failure: \(arguments.joined(separator: " "))")
    } catch {
        // `runCommand` emitted the stable error envelope before returning ExitCode.failure.
    }
}

private func decodeLogsObject(_ value: String) throws -> [String: Any] {
    let data = try #require(value.data(using: .utf8))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func logsUnexpectedOperation() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected logs CLI test operation.")
}
