import Foundation
import Testing
@testable import TrailTools
import TrailRuntimeTestSupport

/// Scripted socket: answers each request through `reply`, pushes events on demand, can drop.
private actor FakeCDPSocket: CDPTransport {
    private var inbox: [String] = []
    private var waiter: CheckedContinuation<String, any Error>?
    private var dropped = false
    private var closeError: any Error = URLError(.networkConnectionLost)
    private(set) var sent: [String] = []
    private let reply: @Sendable (_ id: Int, _ method: String) -> String?

    init(reply: @escaping @Sendable (_ id: Int, _ method: String) -> String?) {
        self.reply = reply
    }

    func send(_ text: String) async throws {
        sent.append(text)
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
        if let answer = reply(object["id"] as! Int, object["method"] as! String) { push(answer) }
    }

    func receive() async throws -> String {
        // Frames already received are read before the close, as on a real socket.
        if !inbox.isEmpty { return inbox.removeFirst() }
        if dropped { throw closeError }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func push(_ frame: String) {
        if let waiter { self.waiter = nil; waiter.resume(returning: frame) } else { inbox.append(frame) }
    }

    func drop(with error: any Error = URLError(.networkConnectionLost)) {
        dropped = true
        closeError = error
        waiter?.resume(throwing: error)
        waiter = nil
    }

    func close() async { drop() }
}

@Suite("CDP connection")
struct CDPConnectionTests {
    @Test("A call returns its own result, matched by id")
    func callReturnsResult() async throws {
        let socket = FakeCDPSocket { id, method in
            method == "Runtime.evaluate"
                ? #"{"id":\#(id),"result":{"result":{"type":"number","value":2}}}"#
                : #"{"id":\#(id),"result":{}}"#
        }
        let cdp = CDPConnection(transport: socket)
        let data = try await cdp.call("Runtime.evaluate")
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect((object?["result"] as? [String: Any])?["value"] as? Int == 2)
    }

    @Test("A CDP error surfaces as remote, e.g. an unsupported domain")
    func remoteError() async {
        let socket = FakeCDPSocket { id, _ in
            #"{"id":\#(id),"error":{"code":-32601,"message":"Unsupported method 'Network.enable'"}}"#
        }
        let cdp = CDPConnection(transport: socket)
        await #expect(throws: CDPError.remote(code: -32601, message: "Unsupported method 'Network.enable'")) {
            try await cdp.call("Network.enable")
        }
    }

    @Test("Events stream out and the stream ends when the socket drops")
    func eventsThenDrop() async throws {
        let socket = FakeCDPSocket { id, _ in #"{"id":\#(id),"result":{}}"# }
        let cdp = CDPConnection(transport: socket)
        try await cdp.call("Network.enable")
        let events = await cdp.subscribe()
        await socket.push(#"{"method":"Network.requestWillBeSent","params":{"requestId":"2"}}"#)
        await socket.drop()
        var methods: [String] = []
        for await event in events { methods.append(event.method) }
        #expect(methods == ["Network.requestWillBeSent"])
        #expect(await cdp.isClosed)
        guard case .ended = await cdp.closeCause else {
            Issue.record("a dropped socket ends the session, it is not a displacement")
            return
        }
        await #expect(throws: CDPError.self) { try await cdp.call("Runtime.enable") }
    }

    @Test("Every reader of a shared session gets every event")
    func fanOut() async throws {
        let socket = FakeCDPSocket { id, _ in #"{"id":\#(id),"result":{}}"# }
        let cdp = CDPConnection(transport: socket)
        try await cdp.call("Runtime.enable")
        let logs = await cdp.subscribe()
        let network = await cdp.subscribe()
        await socket.push(#"{"method":"Runtime.consoleAPICalled","params":{}}"#)
        await socket.push(#"{"method":"Network.requestWillBeSent","params":{}}"#)
        await socket.drop()
        var seenByLogs: [String] = []
        for await event in logs { seenByLogs.append(event.method) }
        var seenByNetwork: [String] = []
        for await event in network { seenByNetwork.append(event.method) }
        #expect(seenByLogs == ["Runtime.consoleAPICalled", "Network.requestWillBeSent"])
        #expect(seenByNetwork == seenByLogs)
        // A reader that comes after the end gets a finished stream, not a hang.
        for await _ in await cdp.subscribe() { Issue.record("no event after the end") }
    }

    @Test("Another debugger taking the app is told apart from a socket that ended")
    func displacedByAnotherDebugger() async throws {
        let socket = FakeCDPSocket { id, _ in #"{"id":\#(id),"result":{}}"# }
        let cdp = CDPConnection(transport: socket)
        try await cdp.call("Runtime.enable")
        let events = await cdp.subscribe()
        let reason = "[NEW_DEBUGGER_OPENED] New debugger opened for the same app instance"
        await socket.drop(with: CDPTransportClosed(code: 1000, reason: reason))
        for await _ in events {}
        #expect(await cdp.closeCause == .displaced(reason))
    }

    @Test("Trail closing the session is its own cause")
    func closedByTrail() async throws {
        let socket = FakeCDPSocket { id, _ in #"{"id":\#(id),"result":{}}"# }
        let cdp = CDPConnection(transport: socket)
        try await cdp.call("Runtime.enable")
        await cdp.close()
        #expect(await cdp.closeCause == .closedByTrail)
    }

    @Test("A call nobody answers times out instead of hanging", .timeLimit(.minutes(1)))
    func timeout() async {
        let socket = FakeCDPSocket { _, _ in nil }
        let clock = FakeRuntimeClock()
        let cdp = CDPConnection(transport: socket, callTimeout: .seconds(5), clock: clock)
        let call = Task { try await cdp.call("Network.getResponseBody") }
        await clock.waitForPendingSleeps(1)
        clock.advance(by: 5_000_000_000)
        await #expect(throws: CDPError.timedOut(method: "Network.getResponseBody")) {
            try await call.value
        }
    }
}
