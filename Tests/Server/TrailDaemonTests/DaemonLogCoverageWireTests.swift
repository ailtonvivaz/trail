import Foundation
import Testing
@testable import TrailRuntime
import TrailTools
@testable import TrailDaemon

@Suite("Daemon log backfill coverageStart wire")
struct DaemonLogCoverageWireTests {
    private let deviceID = DeviceID(rawValue: "ios-device:COVERAGE")!

    private func result(coverageStart: Date?) throws -> LogBackfillResult {
        LogBackfillResult(
            deviceID: deviceID,
            sessionID: "session-coverage",
            generation: 1,
            request: try LogBackfillRequest(scope: .device, lookbackSeconds: 60),
            entries: [],
            truncated: false,
            droppedLineCount: 0,
            diagnostics: [SafeDiagnostic(code: "ios_device_log_backfill_partial", message: "Partial.")],
            coverageStart: coverageStart
        )
    }

    @Test("coverageStart reaches the wire response and its absence stays absent")
    func mapsCoverageStart() throws {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let with = try DaemonWireMapper.logBackfill(
            result(coverageStart: start),
            correlationID: "corr-coverage",
            protocolVersion: .current
        )
        #expect(with.coverageStart == start)
        #expect(with.diagnostics.first?.code == "ios_device_log_backfill_partial")

        let without = try DaemonWireMapper.logBackfill(
            result(coverageStart: nil),
            correlationID: "corr-coverage",
            protocolVersion: .current
        )
        #expect(without.coverageStart == nil)
    }

    @Test("coverageStart crosses the wire")
    func coverageStartCrossesTheWire() throws {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let gated = try DaemonWireMapper.logBackfill(
            result(coverageStart: start),
            correlationID: "corr-coverage",
            protocolVersion: ProtocolVersion(major: 0, minor: 1)
        )
        #expect(gated.coverageStart == start)
    }

    @Test("the domain result round-trips coverageStart through Codable")
    func codableRoundTrip() throws {
        let original = try result(coverageStart: Date(timeIntervalSince1970: 1_790_000_000))
        let decoded = try JSONDecoder().decode(LogBackfillResult.self, from: JSONEncoder().encode(original))
        #expect(decoded == original)
    }
}
