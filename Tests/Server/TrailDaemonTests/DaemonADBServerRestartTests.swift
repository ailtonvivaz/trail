import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport

@testable import TrailDaemon

@Suite("adb server restart route", .timeLimit(.minutes(1)))
struct DaemonADBServerRestartTests {
    private static func makeHandler() throws -> DaemonOpenAPIHandler {
        let service = try DaemonRuntimeService(
            daemonBootID: "adb-restart-boot",
            adapters: [],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        return DaemonOpenAPIHandler(
            application: DaemonApplication(runtimeService: service),
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-adb-restart")
        )
    }

    @Test("Without an adapter that owns an adb server the restart is capability_unavailable")
    func noProvider() async throws {
        let handler = try Self.makeHandler()
        let output = try await SessionCallConfirmation.$isConfirmed.withValue(true) {
            try await handler.restartADBServer(.init(headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText)))
        }
        guard case let .default(_, response) = output else {
            Issue.record("Expected an error response.")
            return
        }
        let error = try response.body.json.error
        #expect(error.code == .capabilityUnavailable)
    }

    @Test("Without the person's confirmation the daemon refuses, names the effect and restarts nothing")
    func requiresConfirmation() async throws {
        let handler = try Self.makeHandler()
        let output = try await handler.restartADBServer(.init(headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText)))
        guard case let .default(status, response) = output else {
            Issue.record("Expected an error response.")
            return
        }
        let error = try response.body.json.error
        #expect(error.code == .confirmationRequired)
        #expect(status != 204)
        #expect(error.details.contains { $0.key == "effect" && $0.value == "adb.server.restart" })
    }

    private struct FixedCorrelationIDGenerator: DaemonCorrelationIDGenerating {
        let value: String

        func makeCorrelationID() -> String { value }
    }
}
