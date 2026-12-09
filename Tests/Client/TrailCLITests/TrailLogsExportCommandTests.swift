import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI logs export")
struct TrailLogsExportCommandTests {
    @Test("logs export forwards device, lookback and destination, and prints the archive path")
    func forwardsTheRequest() async throws {
        let backend = ExportBackend()
        try await TrailCommand.execute(
            arguments: [
                "logs", "export", "--device", "ios:phone", "--archive", "/tmp/trail-archives", "--lookback", "120",
            ],
            environment: backend.environment()
        )
        let request = try #require(backend.request)
        #expect(request.deviceID == "ios:phone")
        #expect(request.lookbackSeconds == 120)
        #expect(request.destination == "/tmp/trail-archives")
        #expect(backend.output.contains("/tmp/trail-archives/device-x.logarchive"))
        #expect(backend.output.contains("MB"))
    }

    @Test("Without --lookback the whole archive is asked for, and --json carries the typed result")
    func wholeArchiveJSON() async throws {
        let backend = ExportBackend()
        try await TrailCommand.execute(
            arguments: ["logs", "export", "--archive", "/tmp/a", "--json"],
            environment: backend.environment(variables: ["TRAIL_DEVICE": "ios:env"])
        )
        let request = try #require(backend.request)
        #expect(request.deviceID == "ios:env")
        #expect(request.lookbackSeconds == nil)
        let data = try #require(backend.output.data(using: .utf8))
        let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(envelope["command"] as? String == "logs.export")
        let payload = try #require(envelope["data"] as? [String: Any])
        #expect(payload["path"] as? String == "/tmp/a/device-x.logarchive")
        #expect(payload["bytes"] as? Int == 3_145_728)
    }

    @Test("A lookback below one second fails before any call")
    func invalidLookback() async {
        let backend = ExportBackend()
        do {
            try await TrailCommand.execute(
                arguments: ["logs", "export", "--archive", "/tmp/a", "--lookback", "0", "--json"],
                environment: backend.environment()
            )
            Issue.record("Expected invalid_argument")
        } catch {
            #expect(backend.request == nil)
            #expect(backend.output.contains("invalid_argument"))
        }
    }

    @Test("A relative --archive is resolved against the current directory")
    func relativeDestination() async throws {
        let backend = ExportBackend()
        try await TrailCommand.execute(
            arguments: ["logs", "export", "--archive", "out"],
            environment: backend.environment(currentDirectory: URL(fileURLWithPath: "/work/project", isDirectory: true))
        )
        #expect(backend.request?.destination == "/work/project/out")
    }

    @Test("logs export parses as a subcommand and plain logs still parses")
    func parses() async throws {
        let export = try await TrailCommand.asyncParseAsRoot(["logs", "export", "--archive", "/tmp/a"])
        let parsed = try #require(export as? LogsExportCommand)
        #expect(parsed.archive == "/tmp/a")
        #expect(parsed.lookback == nil)
        let plain = try await TrailCommand.asyncParseAsRoot(["logs", "--app", "com.example.App"])
        #expect(plain is LogsCommand)
    }
}

private struct ExportRequest: Equatable, Sendable {
    let deviceID: String
    let lookbackSeconds: Int?
    let destination: String
}

private final class ExportBackend: Sendable {
    private struct State: Sendable {
        var request: ExportRequest?
        var output = ""
    }

    private let state = Mutex(State())
    var request: ExportRequest? { state.withLock { $0.request } }
    var output: String { state.withLock { $0.output } }

    func environment(
        variables: [String: String] = [:],
        currentDirectory: URL = URL(fileURLWithPath: "/tmp", isDirectory: true)
    ) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: variables,
            daemonStatus: { .stopped },
            ensureDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
            shutdownDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
            devices: { throw TrailClientError(code: .internal, message: "unexpected") },
            sessions: { throw TrailClientError(code: .internal, message: "unexpected") },
            probeSession: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
            exportLogArchive: { deviceID, lookback, destination in
                self.state.withLock {
                    $0.request = ExportRequest(deviceID: deviceID, lookbackSeconds: lookback, destination: destination)
                }
                return LogArchiveExport(
                    path: destination + "/device-x.logarchive",
                    bytes: 3_145_728,
                    durationMilliseconds: 41_000,
                    metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-export")
                )
            },
            openSessionHold: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
            currentDirectory: currentDirectory,
            waitForInterrupt: {},
            writeStandardOutput: { value in self.state.withLock { $0.output += value } },
            writeStandardError: { value in self.state.withLock { $0.output += value } }
        )
    }
}
