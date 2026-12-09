import Testing
import TrailAndroidShared
@testable import TrailAndroidToolsShared
import TrailTools

@Suite("Android logcat threadtime parser")
struct AndroidLogBackfillParserTests {
    @Test("Threadtime fields and Android priorities map without losing raw source")
    func parsesThreadtime() throws {
        let raw = "2026-01-02 03:04:05.678  4321  8765 E Checkout Worker: failed: card declined"
        let request = try LogBackfillRequest(scope: .device)
        let payload = AndroidLogBackfillParser().parse(raw + "\n", request: request)
        let entry = try #require(payload.entries.first)

        #expect(entry.raw == raw)
        #expect(entry.sourceTimestamp == "2026-01-02 03:04:05.678")
        #expect(entry.sourceLevel == "E")
        #expect(entry.severity == .error)
        #expect(entry.tag == "Checkout Worker")
        #expect(entry.message == "failed: card declined")
        #expect(entry.processID == 4321)
        #expect(entry.threadID == 8765)
    }

    @Test("Every proven Android priority maps to the stable Trail severity", arguments: [
        ("A", LogSeverity.critical),
        ("F", LogSeverity.critical),
        ("E", LogSeverity.error),
        ("W", LogSeverity.warning),
        ("I", LogSeverity.info),
        ("D", LogSeverity.debug),
        ("V", LogSeverity.trace),
        ("S", LogSeverity.unknown),
    ])
    func mapsPriority(level: String, severity: LogSeverity) throws {
        let request = try LogBackfillRequest(scope: .device)
        let line = "01-02 03:04:05.678  10  11 \(level) Tag: message"
        let payload = AndroidLogBackfillParser().parse(line, request: request)
        #expect(payload.entries.first?.severity == severity)
    }

    @Test("Headers are ignored while continuations survive and bounded drops stay explicit")
    func reportsSourceDrops() throws {
        let request = try LogBackfillRequest(scope: .device, limit: 1)
        let output = """
        --------- beginning of main

        fatal exception continuation
        01-02 03:04:05.678  10  11 I Tag: first
        01-02 03:04:05.679  10  11 W Tag: second
        01-02 03:04:05.680  10  11 I Tag: message-that-is-too-long
        """
        let payload = AndroidLogBackfillParser().parse(
            output,
            request: request,
            maximumRawLineBytes: 50,
        )

        #expect(payload.entries.map(\.message) == ["second"])
        #expect(payload.truncated)
        #expect(payload.droppedLineCount == 3)
        #expect(payload.diagnostics.map(\.code) == [
            "android_log_lines_oversized",
            "android_log_result_limited",
        ])
        #expect(payload.diagnostics.map { $0.fields.first?.value } == ["1", "2"])
    }

    @Test("Brief records and stack-trace continuations preserve the Node oracle behavior")
    func preservesBriefAndContinuationLines() throws {
        let request = try LogBackfillRequest(scope: .device)
        let payload = AndroidLogBackfillParser().parse(
            "D/Worker( 1234): detail\njava.lang.IllegalStateException: fatal exception\n",
            request: request,
        )
        #expect(payload.entries.map(\.message) == [
            "detail",
            "java.lang.IllegalStateException: fatal exception",
        ])
        #expect(payload.entries.map(\.severity) == [.debug, .error])
        #expect(payload.entries.first?.tag == "Worker")
        #expect(payload.droppedLineCount == 0)
    }

    @Test("Backfill retains only the newest bounded entries while counting every older record")
    func boundsRetainedEntriesDuringParsing() throws {
        let request = try LogBackfillRequest(scope: .device, limit: 3)
        let output = (0 ..< 5000).map {
            "01-02 03:04:05.678  10  11 I Tag: message-\($0)"
        }.joined(separator: "\n")
        let payload = AndroidLogBackfillParser().parse(output, request: request)

        #expect(payload.entries.map(\.message) == [
            "message-4997",
            "message-4998",
            "message-4999",
        ])
        #expect(payload.truncated)
        #expect(payload.droppedLineCount == 4997)
        #expect(payload.diagnostics.last?.code == "android_log_result_limited")
        #expect(payload.diagnostics.last?.fields == [.init(key: "count", value: "4997")])
    }

    @Test("proc-style CRLF and whitespace-only records do not create false entries")
    func handlesCRLFAndWhitespace() throws {
        let request = try LogBackfillRequest(scope: .device)
        let payload = AndroidLogBackfillParser().parse(
            "01-02 03:04:05.678  10  11 I Tag: hello\r\n\r\n   \r\n",
            request: request,
        )
        #expect(payload.entries.map(\.message) == ["hello"])
        #expect(payload.droppedLineCount == 0)
    }

    @Test("The line framer reports one oversized record and resumes at the next newline")
    func framesBoundedLines() {
        var framer = AndroidLogLineFramer(maximumLineBytes: 4)
        let bytes = Array("12345\nok\r\n".utf8)
        let events = bytes.withUnsafeBufferPointer { framer.consume($0) } + framer.finish()
        #expect(events.count == 2)
        if case .oversized = events[0] {} else { Issue.record("Expected oversized marker") }
        if case let .line(line) = events[1] {
            #expect(line == "ok")
        } else {
            Issue.record("Expected resumed line")
        }
    }

    @Test("A CRLF terminator does not make an exactly bounded payload oversized")
    func framesExactlyBoundedCRLFLine() {
        var framer = AndroidLogLineFramer(maximumLineBytes: 4)
        let bytes = Array("1234\r\n".utf8)
        let events = bytes.withUnsafeBufferPointer { framer.consume($0) } + framer.finish()
        #expect(events.count == 1)
        if case let .line(line) = events[0] {
            #expect(line == "1234")
        } else {
            Issue.record("Expected an exactly bounded CRLF line")
        }
    }

    @Test("Guest epoch clock produces the exact documented logcat cutoff")
    func computesGuestRelativeCutoff() {
        #expect(AndroidLogcatTime.cutoffEpoch(
            guestDateOutput: "1785760144.119\n",
            lookbackSeconds: 30,
        ) == "1785760114.119")
        #expect(AndroidLogcatTime.cutoffEpoch(
            guestDateOutput: "100.005\n",
            lookbackSeconds: 1,
        ) == "99.005")
        #expect(AndroidLogcatTime.cutoffEpoch(
            guestDateOutput: "not-supported\n",
            lookbackSeconds: 30,
        ) == nil)
        #expect(AndroidLogcatTime.cutoffEpoch(
            guestDateOutput: "1.000\n",
            lookbackSeconds: 2,
        ) == nil)
    }
}
