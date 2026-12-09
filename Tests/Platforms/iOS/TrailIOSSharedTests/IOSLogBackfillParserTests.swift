import Testing
import TrailTools
@testable import TrailIOSShared

struct IOSLogBackfillParserTests {
    @Test("The parser preserves raw NDJSON and maps Apple fields to neutral logs")
    func preservesRawAndMapsAppleFields() throws {
        let request = try LogBackfillRequest(scope: .device, limit: 2, lookbackSeconds: 30)
        let firstRaw = "  {\"timestamp\":\"2026-08-02T12:00:00Z\",\"messageType\":\"Error\",\"eventMessage\":\"first\",\"processImagePath\":\"/Applications/Trail Sample.app/Trail Sample\",\"subsystem\":\"com.example.trail\",\"category\":\"network\",\"processID\":42,\"threadIdentifier\":\"43\"}  \r"
        let secondRaw = "{\"messageType\":\"Debug\",\"eventMessage\":\"second\"}"

        let payload = IOSLogBackfillParser().parse(
            retainedLines: [firstRaw, secondRaw, "{\"count\":2,\"finished\":1}"],
            request: request,
            maxLineBytes: LogBackfillLimits.maximumRawLineBytes,
            tailDiscardedLineCount: 0
        )

        #expect(payload.entries.count == 2)
        #expect(payload.entries[0].raw == firstRaw)
        #expect(payload.entries[0].severity == .error)
        #expect(payload.entries[0].sourceTimestamp == "2026-08-02T12:00:00Z")
        #expect(payload.entries[0].sourceLevel == "Error")
        #expect(payload.entries[0].message == "first")
        #expect(payload.entries[0].process == "Trail Sample")
        #expect(payload.entries[0].subsystem == "com.example.trail")
        #expect(payload.entries[0].category == "network")
        #expect(payload.entries[0].tag == "com.example.trail")
        #expect(payload.entries[0].processID == 42)
        #expect(payload.entries[0].threadID == 43)
        #expect(payload.entries[1].severity == .debug)
        #expect(payload.truncated == false)
        #expect(payload.droppedLineCount == 0)
    }

    @Test("A real event with count and finished fields is not mistaken for the log trailer")
    func keepsEventsThatOnlyResembleTheControlTrailer() throws {
        let request = try LogBackfillRequest(scope: .device, limit: 1, lookbackSeconds: 30)
        let payload = IOSLogBackfillParser().parse(
            retainedLines: [
                "{\"count\":1,\"finished\":1,\"eventMessage\":\"real event\",\"messageType\":\"Info\"}",
                "{\"count\":1,\"finished\":1}",
            ],
            request: request,
            maxLineBytes: LogBackfillLimits.maximumRawLineBytes,
            tailDiscardedLineCount: 0
        )

        #expect(payload.entries.map(\.message) == ["real event"])
        #expect(payload.entries.map(\.severity) == [.info])
        #expect(payload.truncated == false)
        #expect(payload.droppedLineCount == 0)
    }

    @Test("The parser ignores only the exact log-show acquisition event")
    func ignoresOnlyExactLogShowAcquisitionEvent() throws {
        let request = try LogBackfillRequest(scope: .device, limit: 1, lookbackSeconds: 30)
        let selfEvent = "{\"processImagePath\":\"/usr/bin/log\",\"subsystem\":\"com.apple.log\",\"eventMessage\":\"log run noninteractively with args: 'log' 'show' --style ndjson\"}"
        let payload = IOSLogBackfillParser().parse(
            retainedLines: [
                "{\"eventMessage\":\"real event\",\"messageType\":\"Info\"}",
                selfEvent,
                "{\"count\":2,\"finished\":1}",
            ],
            request: request,
            maxLineBytes: LogBackfillLimits.maximumRawLineBytes,
            tailDiscardedLineCount: 0
        )

        #expect(payload.entries.map(\.message) == ["real event"])
        #expect(payload.truncated == false)
        #expect(payload.droppedLineCount == 0)
    }

    @Test("Near-matches to the log-show acquisition event remain observable")
    func preservesNearMatchesToLogShowAcquisitionEvent() throws {
        let request = try LogBackfillRequest(scope: .device, limit: 4, lookbackSeconds: 30)
        let payload = IOSLogBackfillParser().parse(
            retainedLines: [
                "{\"processImagePath\":\"/usr/bin/logger\",\"subsystem\":\"com.apple.log\",\"eventMessage\":\"log run noninteractively args: 'log' 'show'\"}",
                "{\"processImagePath\":\"/usr/bin/log\",\"subsystem\":\"com.example.log\",\"eventMessage\":\"log run noninteractively args: 'log' 'show'\"}",
                "{\"processImagePath\":\"/usr/bin/log\",\"subsystem\":\"com.apple.log\",\"eventMessage\":\"prefix log run noninteractively args: 'log' 'show'\"}",
                "{\"processImagePath\":\"/usr/bin/log\",\"subsystem\":\"com.apple.log\",\"eventMessage\":\"log run noninteractively args: 'log' 'stream'\"}",
            ],
            request: request,
            maxLineBytes: LogBackfillLimits.maximumRawLineBytes,
            tailDiscardedLineCount: 0
        )

        #expect(payload.entries.count == 4)
        #expect(payload.entries.map(\.message) == [
            "log run noninteractively args: 'log' 'show'",
            "log run noninteractively args: 'log' 'show'",
            "prefix log run noninteractively args: 'log' 'show'",
            "log run noninteractively args: 'log' 'stream'",
        ])
        #expect(payload.truncated == false)
        #expect(payload.droppedLineCount == 0)
    }

    @Test("The parser counts malformed, oversized, tail-dropped, and result-limited lines")
    func reportsBoundedDropDiagnostics() throws {
        let request = try LogBackfillRequest(scope: .device, limit: 2, lookbackSeconds: 30)
        let oversized = String(
            repeating: "x",
            count: LogBackfillLimits.maximumRawLineBytes + 1
        )
        let payload = IOSLogBackfillParser().parse(
            retainedLines: [
                "{\"eventMessage\":\"oldest\",\"messageType\":\"Info\"}",
                "{\"eventMessage\":\"middle\",\"messageType\":\"Notice\"}",
                "{\"eventMessage\":\"newest\",\"messageType\":\"Fault\"}",
                "not NDJSON",
                oversized,
            ],
            request: request,
            maxLineBytes: LogBackfillLimits.maximumRawLineBytes,
            tailDiscardedLineCount: 2
        )

        #expect(payload.entries.map(\.message) == ["middle", "newest"])
        #expect(payload.entries.map(\.severity) == [.notice, .critical])
        #expect(payload.truncated)
        #expect(payload.droppedLineCount == 5)
        #expect(
            payload.diagnostics.map(\.code) == [
                "ios_simulator_log_tail_truncated",
                "ios_simulator_log_lines_malformed",
                "ios_simulator_log_lines_oversized",
                "ios_simulator_log_result_limited",
            ]
        )
    }
}
