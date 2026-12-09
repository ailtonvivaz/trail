import Foundation
import Testing
@testable import TrailDaemon
import TrailRuntime
import TrailTools

/// A React Native target whose console holds `buffered` calls (replayed on Runtime.enable).
private actor ConsoleTarget: CDPTransport {
    private let buffered: [String]
    private var inbox: [String] = []
    private var waiter: CheckedContinuation<String, any Error>?
    private(set) var closed = false

    init(buffered: [String]) { self.buffered = buffered }

    func send(_ text: String) async throws {
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
        if object["method"] as? String == "Runtime.enable" {
            for message in buffered { log(message) }
        }
        push(#"{"id":\#(object["id"] as! Int),"result":{}}"#)
    }

    func log(_ message: String, at milliseconds: Double = Date().timeIntervalSince1970 * 1_000) {
        push(#"{"method":"Runtime.consoleAPICalled","params":{"type":"log","timestamp":\#(milliseconds),"args":[{"type":"string","value":"\#(message)"}]}}"#)
    }

    func end() {
        closed = true
        waiter?.resume(throwing: URLError(.networkConnectionLost))
        waiter = nil
    }

    func receive() async throws -> String {
        if closed { throw URLError(.networkConnectionLost) }
        if !inbox.isEmpty { return inbox.removeFirst() }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func close() async { end() }

    private func push(_ frame: String) {
        if let waiter { self.waiter = nil; waiter.resume(returning: frame) } else { inbox.append(frame) }
    }
}

/// Hands out one prepared target per connect, in order.
private final class Targets: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [ConsoleTarget]
    init(_ queue: [ConsoleTarget]) { self.queue = queue }
    func next() -> ConsoleTarget {
        lock.lock(); defer { lock.unlock() }
        return queue.count > 1 ? queue.removeFirst() : queue[0]
    }
}

private let deviceID = DeviceID(rawValue: "ios-simulator:JS-LOGS")!

private func located(_ state: ReactNativeInspectionState) -> DaemonJavaScriptLogs.Locate {
    { _ in
        ReactNativeInspectorLocator.Located(
            status: ReactNativeStatus(state: state, metro: state == .connected ? ReactNativeTrafficFixtures.endpoint : nil),
            target: state == .connected ? ReactNativeTrafficFixtures.target : nil
        )
    }
}

private func systemBackfill(_ request: LogBackfillRequest, entries: [LogEntry]) -> LogBackfillResult {
    LogBackfillResult(
        deviceID: deviceID, sessionID: "session", generation: 1, request: request,
        entries: entries, truncated: false, droppedLineCount: 0, diagnostics: []
    )
}

@Suite("Daemon JavaScript logs")
struct DaemonJavaScriptLogsTests {
    @Test("Backfill interleaves the app's console with the system log by time")
    func backfillMerges() async throws {
        let now = Date()
        let target = ConsoleTarget(buffered: [])
        let logs = DaemonJavaScriptLogs(connect: { _, _ in CDPConnection(transport: target) })
        // Buffered calls one and three seconds ago; the system entry sits between them.
        let request = try LogBackfillRequest(scope: .application, applicationID: "com.example.network", lookbackSeconds: 30)
        let oneSecond = now.addingTimeInterval(-1).timeIntervalSince1970 * 1_000
        let threeSeconds = now.addingTimeInterval(-3).timeIntervalSince1970 * 1_000
        let stale = now.addingTimeInterval(-120).timeIntervalSince1970 * 1_000
        await target.log("stale", at: stale)
        await target.log("older js", at: threeSeconds)
        await target.log("newer js", at: oneSecond)
        let system = LogEntry(
            raw: "system", severity: .info,
            sourceTimestamp: LogSourceMerge.timestamp(now.addingTimeInterval(-2)), message: "system"
        )

        let result = try await logs.backfill(
            request, system: systemBackfill(request, entries: [system]), locate: located(.connected), now: now
        )
        #expect(result.entries.map(\.message) == ["older js", "system", "newer js"])
        #expect(result.entries.map(\.source) == [.javascript, .system, .javascript])
    }

    @Test("Without Metro the system log stands; asking for JavaScript only says why there is none")
    func backfillWithoutMetro() async throws {
        let logs = DaemonJavaScriptLogs(connect: { _, _ in Issue.record("no connect"); throw CancellationError() })
        let both = try LogBackfillRequest(scope: .application, applicationID: "com.example.network")
        let system = LogEntry(raw: "s", severity: .info, message: "s")
        let result = try await logs.backfill(both, system: systemBackfill(both, entries: [system]), locate: located(.noMetro))
        #expect(result.entries == [system])

        let javascriptOnly = try LogBackfillRequest(scope: .application, applicationID: "com.example.network", source: .javascript)
        await #expect(throws: TrailError.self) {
            _ = try await logs.backfill(javascriptOnly, system: systemBackfill(javascriptOnly, entries: []), locate: located(.noMetro))
        }
        #expect(throws: TrailError.self) {
            _ = try LogBackfillRequest(scope: .device, source: .javascript)
        }
    }

    @Test("Follow skips the replay, and after a relaunch it reattaches and keeps the new process's logs")
    func followReattaches() async throws {
        let first = ConsoleTarget(buffered: ["already seen"])
        let second = ConsoleTarget(buffered: ["new process started"])
        let targets = Targets([first, second])
        let logs = DaemonJavaScriptLogs(
            connect: { _, _ in CDPConnection(transport: targets.next()) },
            reattachDelay: .milliseconds(1)
        )
        let subscription = try await logs.follow(applicationID: "com.example.network", locate: located(.connected))
        await first.log("live")
        await first.end()

        var messages: [String] = []
        for try await event in subscription.events {
            if case let .entry(entry) = event { messages.append(entry.message) }
            if messages.count == 2 { break }
        }
        #expect(messages == ["live", "new process started"])
        await subscription.close()
        #expect(await second.closed)
    }

    @Test("Source and the JavaScript detail go on the wire")
    func sourceAndJavaScriptDetail() {
        let entry = LogEntry(
            raw: "{}", severity: .error, message: "boom", source: .javascript,
            javascript: JavaScriptLogDetail(
                consoleType: "error", isException: false,
                stack: [JavaScriptStackFrame(functionName: "f", url: "/app.bundle", line: 3, column: 9)]
            )
        )
        let current = DaemonWireMapper.logEntry(entry)
        #expect(current.source == .javascript)
        #expect(current.javascript?.stack.first?.line == 3)
    }
}
