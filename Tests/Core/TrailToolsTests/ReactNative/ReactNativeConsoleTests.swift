import Foundation
import Testing
@testable import TrailTools

/// Payloads as RN 0.86 on iOS sent them (sample app, Hermes).
private enum LiveConsole {
    static let agentNotice = #"{"type":"info","timestamp":1793469871860.769,"context":"main#InstanceAgent","args":[{"type":"string","value":"NOTE: You are using an unsupported debugging client."}],"executionContextId":1}"#

    static let before = #"{"args":[{"type":"string","value":"trail-probe-before"},{"className":"Object","description":"Object","objectId":"1","type":"object"}],"executionContextId":1,"stackTrace":{"callFrames":[{"columnNumber":11,"functionName":"global","lineNumber":0,"scriptId":"6","url":""}]},"timestamp":1793469871242.553,"type":"log"}"#

    static let objects = #"{"args":[{"type":"string","value":"obj"},{"className":"Object","description":"Object","objectId":"6","preview":{"description":"Object","overflow":false,"properties":[{"name":"a","type":"object","value":"Object"},{"name":"s","type":"string","value":"x"}],"type":"object"},"type":"object"},{"className":"Array","description":"Array(2)","objectId":"7","preview":{"description":"Array(2)","overflow":false,"properties":[{"name":"0","type":"number","value":"3"},{"name":"1","type":"number","value":"4"}],"subtype":"array","type":"object"},"subtype":"array","type":"object"},{"subtype":"null","type":"object","value":null},{"type":"undefined"},{"type":"boolean","value":true},{"type":"number","value":1.5},{"type":"number","value":42}],"executionContextId":1,"stackTrace":{"callFrames":[{"columnNumber":39,"functionName":"anonymous","lineNumber":1168,"scriptId":"8","url":"http://127.0.0.1:8081/node_modules/expo-router/entry.bundle//&platform=ios&dev=true"}]},"timestamp":1793470019866.472,"type":"log"}"#

    static let uncaught = #"{"args":[{"className":"Error","description":"TypeError: Cannot read property 'x' of null\n    at anonymous (:1:21)","objectId":"8","subtype":"error","type":"object"}],"executionContextId":1,"timestamp":1793470019900.0,"type":"error"}"#

    static let thrown = #"{"timestamp":1793470019950.0,"exceptionDetails":{"exceptionId":1,"text":"Uncaught","lineNumber":0,"columnNumber":0,"exception":{"type":"object","subtype":"error","className":"Error","description":"Error: boom\n    at f (app.js:3:9)"},"stackTrace":{"callFrames":[{"functionName":"f","url":"app.js","lineNumber":2,"columnNumber":8,"scriptId":"1"}]}}}"#
}

@Suite("React Native console")
struct ReactNativeConsoleTests {
    @Test("A console call keeps its level, its arguments as the console would print them, and its stack")
    func consoleCall() throws {
        let entry = try #require(try ReactNativeConsoleMapper.consoleCall(Data(LiveConsole.objects.utf8)))
        #expect(entry.source == .javascript)
        #expect(entry.severity == .info)
        #expect(entry.sourceLevel == "log")
        #expect(entry.message == #"obj {a: Object, s: "x"} [3, 4] null undefined true 1.5 42"#)
        #expect(entry.sourceTimestamp?.hasPrefix("2026-10-31 ") == true)
        #expect(LogSourceMerge.date(entry.sourceTimestamp) != nil)
        let frame = try #require(entry.javascript?.stack.first)
        #expect(frame.url == "http://127.0.0.1:8081/node_modules/expo-router/entry.bundle//&platform=ios&dev=true")
        #expect(frame.line == 1169)
        #expect(frame.column == 40)
        #expect(entry.javascript?.isException == false)
    }

    @Test("The inspector's own notice is not the app's log")
    func agentNoticeDropped() throws {
        #expect(try ReactNativeConsoleMapper.consoleCall(Data(LiveConsole.agentNotice.utf8)) == nil)
    }

    @Test("An uncaught error reported by React Native reads as its message and stack")
    func uncaughtError() throws {
        let entry = try #require(try ReactNativeConsoleMapper.consoleCall(Data(LiveConsole.uncaught.utf8)))
        #expect(entry.severity == .error)
        #expect(entry.message.hasPrefix("TypeError: Cannot read property 'x' of null"))
    }

    @Test("A thrown exception is an error entry marked as an exception")
    func exceptionThrown() throws {
        let entry = try ReactNativeConsoleMapper.exception(Data(LiveConsole.thrown.utf8))
        #expect(entry.severity == .error)
        #expect(entry.message.hasPrefix("Error: boom"))
        #expect(entry.javascript?.isException == true)
        #expect(entry.javascript?.stack.first == JavaScriptStackFrame(functionName: "f", url: "app.js", line: 3, column: 9))
    }

    @Test("A replayed object without preview is shown from its own properties")
    func replayedObjectPreview() async throws {
        let entries = try await ReactNativeConsoleReader.backfill(
            CDPConnection(transport: ReplayingSocket(replay: [LiveConsole.before])), limit: 10
        )
        #expect(entries.map(\.message) == [#"trail-probe-before {id: "failure", count: 2, nested: Object}"#])
    }

    @Test("Backfill is the replay sent before Runtime.enable answers; follow skips it")
    func backfillAndFollow() async throws {
        let replay = [LiveConsole.agentNotice, LiveConsole.before, LiveConsole.uncaught]
        let backfillSocket = ReplayingSocket(replay: replay)
        let entries = try await ReactNativeConsoleReader.backfill(CDPConnection(transport: backfillSocket), limit: 10)
        #expect(entries.map(\.message) == [#"trail-probe-before {id: "failure", count: 2, nested: Object}"#, "TypeError: Cannot read property 'x' of null\n    at anonymous (:1:21)"])
        #expect(await backfillSocket.closed)

        let limited = try await ReactNativeConsoleReader.backfill(
            CDPConnection(transport: ReplayingSocket(replay: replay)), limit: 1
        )
        #expect(limited.count == 1)

        let followSocket = ReplayingSocket(replay: replay)
        let subscription = try await ReactNativeConsoleReader.follow(CDPConnection(transport: followSocket))
        await followSocket.emit(event: "Runtime.consoleAPICalled", params: LiveConsole.objects)
        await followSocket.emit(event: "Runtime.exceptionThrown", params: LiveConsole.thrown)
        var messages: [String] = []
        for try await event in subscription.events {
            if case let .entry(entry) = event { messages.append(entry.message) }
            if messages.count == 2 { break }
        }
        #expect(messages.first?.hasPrefix("obj ") == true)
        #expect(messages.last?.hasPrefix("Error: boom") == true)
        await subscription.close()
        #expect(await followSocket.closed)
    }
}

/// A target that replays `replay` as console events before answering `Runtime.enable`.
private actor ReplayingSocket: CDPTransport {
    private let replay: [String]
    private var inbox: [String] = []
    private var waiter: CheckedContinuation<String, any Error>?
    private(set) var closed = false

    init(replay: [String]) { self.replay = replay }

    func send(_ text: String) async throws {
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
        let id = object["id"] as! Int
        if object["method"] as? String == "Runtime.enable" {
            for params in replay { emit(event: "Runtime.consoleAPICalled", params: params) }
        }
        if object["method"] as? String == "Runtime.getProperties" {
            push(#"{"id":\#(id),"result":{"result":[{"name":"id","enumerable":true,"value":{"type":"string","value":"failure"}},{"name":"count","enumerable":true,"value":{"type":"number","value":2}},{"name":"nested","enumerable":true,"value":{"type":"object","className":"Object","description":"Object","objectId":"9"}}]}}"#)
            return
        }
        push(#"{"id":\#(id),"result":{}}"#)
    }

    func emit(event: String, params: String) {
        push(#"{"method":"\#(event)","params":\#(params)}"#)
    }

    func receive() async throws -> String {
        if closed { throw URLError(.networkConnectionLost) }
        if !inbox.isEmpty { return inbox.removeFirst() }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func close() async {
        closed = true
        waiter?.resume(throwing: URLError(.networkConnectionLost))
        waiter = nil
    }

    private func push(_ frame: String) {
        if let waiter { self.waiter = nil; waiter.resume(returning: frame) } else { inbox.append(frame) }
    }
}

@Suite("Metro symbolicator")
struct MetroSymbolicatorTests {
    private static let bundle = "http://127.0.0.1:8081/node_modules/expo-router/entry.bundle//&platform=ios&dev=true"

    private static func entry(_ frames: [(Int, Int)]) -> LogEntry {
        LogEntry(
            raw: "{}", severity: .info, message: "m", source: .javascript,
            javascript: JavaScriptLogDetail(
                consoleType: "log", isException: false,
                stack: frames.map { JavaScriptStackFrame(functionName: "f", url: bundle, line: $0.0, column: $0.1) }
            )
        )
    }

    @Test("Distinct frames go to Metro in one request; source files and internal marks come back")
    func symbolicates() async throws {
        let calls = Counter()
        let symbolicator = MetroSymbolicator(endpoint: MetroEndpoint(port: 8081)) { url, body in
            await calls.increment()
            #expect(url.absoluteString == "http://127.0.0.1:8081/symbolicate")
            let request = try JSONSerialization.jsonObject(with: body) as! [String: [[String: Any]]]
            let answer = request["stack"]!.map { frame -> [String: Any] in
                let line = frame["lineNumber"] as! Int
                return line == 1169
                    ? ["file": "/repo/node_modules/@react-native/js-polyfills/console.js", "lineNumber": 667, "column": 38, "methodName": "log", "collapse": true]
                    : ["file": "/repo/src/screens/Network.tsx", "lineNumber": 42, "column": 7, "methodName": "fire", "collapse": false]
            }
            return (try JSONSerialization.data(withJSONObject: ["stack": answer]), 200)
        }
        let entries = [Self.entry([(1169, 40), (56887, 34)]), Self.entry([(1169, 40)])]
        let resolved = await symbolicator.symbolicate(entries)
        #expect(await calls.value == 1)
        let origin = try #require(resolved[0].javascript?.origin)
        #expect(origin.url == "/repo/src/screens/Network.tsx")
        #expect(origin.line == 42)
        #expect(resolved[0].javascript?.stack.first?.isInternal == true)
        #expect(resolved[1].javascript?.stack.first?.url == "/repo/node_modules/@react-native/js-polyfills/console.js")
    }

    @Test("Without Metro the frames keep the bundle path, without its query")
    func fallsBack() async {
        let symbolicator = MetroSymbolicator(endpoint: MetroEndpoint(port: 8081)) { _, _ in
            throw URLError(.cannotConnectToHost)
        }
        let resolved = await symbolicator.symbolicate([Self.entry([(1169, 40)])])
        #expect(resolved[0].javascript?.stack.first?.url == "/node_modules/expo-router/entry.bundle")
        #expect(resolved[0].javascript?.stack.first?.line == 1169)
    }
}

private actor Counter {
    private(set) var value = 0
    func increment() { value += 1 }
}

