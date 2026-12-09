import Foundation
import Logging
import MCP
import Testing
import TrailLogging

@testable import TrailMCP

@Suite("Client compatibility transport")
struct TrailMCPClientCompatibilityTests {
    private let logger = TrailLogger(.mcp, "tests")

    @Test("Codex's initialize decodes once its object-valued experimental capabilities are dropped")
    func codexInitialize() throws {
        let codex = Data(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{"experimental":{"codex/auth-change":{}},"elicitation":{"form":{},"url":{}}},"clientInfo":{"name":"codex-mcp-client","title":"Codex","version":"0.167.0"}}}"#.utf8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(Request<Initialize>.self, from: codex) }

        let rewritten = TrailMCPClientCompatibilityTransport.compatible(codex, logger: logger)
        let request = try JSONDecoder().decode(Request<Initialize>.self, from: rewritten)
        #expect(request.params.capabilities.experimental == nil)
        #expect(request.params.capabilities.elicitation != nil)
        #expect(request.params.clientInfo.name == "codex-mcp-client")
    }

    @Test("everything else passes through byte for byte")
    func passThrough() {
        let messages = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"experimental":{"x":"y"}},"clientInfo":{"name":"c","version":"1"}}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_devices","arguments":{"note":"initialize"}}}"#,
            "not json",
        ]
        for message in messages {
            let data = Data(message.utf8)
            #expect(TrailMCPClientCompatibilityTransport.compatible(data, logger: logger) == data)
        }
    }

    @Test("a burst of initialize, initialized and tools/list is all answered, initialize first")
    func burstAfterInitialize() async throws {
        let burst = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"burst","version":"1"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#,
        ]
        let base = BurstTransport(messages: burst.map { Data($0.utf8) })
        let transport = TrailMCPClientCompatibilityTransport(
            base: base,
            logger: logger,
            libraryLogger: Logging.Logger(label: "dev.trail.mcp.compat-tests") { _ in SwiftLogNoOpLogHandler() }
        )
        let server = TrailMCPServer(client: FakeTrailMCPClient(), environmentDeviceID: nil, version: "test")
        try await server.start(transport: transport)

        let sent = await base.waitForSent(count: 3)
        await server.stop()

        let responses = try sent.map { try #require(try JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        // The initialize answer leaves first (nothing reaches the SDK before it); the rest are each
        // answered once, in whatever order the SDK's per-message tasks finish (JSON-RPC pairs by id).
        let ids = responses.map { $0["id"] as? Int }
        #expect(ids.first == 1)
        #expect(Set(ids.compactMap { $0 }) == [1, 2, 3] && ids.count == 3)
        #expect(responses.allSatisfy { $0["result"] != nil && $0["error"] == nil })
    }

    @Test(.timeLimit(.minutes(1)))
    func endOfInputReleasesHeldMessagesAndCompletesTheStream() async throws {
        let burst = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
        ]
        // The initialize response never goes through `send`; the peer then closes its input.
        let base = BurstTransport(messages: burst.map { Data($0.utf8) }, endsInput: true)
        let transport = TrailMCPClientCompatibilityTransport(
            base: base,
            logger: logger,
            libraryLogger: Logging.Logger(label: "dev.trail.mcp.compat-tests") { _ in SwiftLogNoOpLogHandler() }
        )
        var received: [Data] = []
        for try await message in await transport.receive() { received.append(message) }
        #expect(received.count == 2)
    }
}

/// A transport whose peer writes every message at once and that records what the server sends back.
private actor BurstTransport: Transport {
    nonisolated let logger = Logging.Logger(label: "dev.trail.mcp.burst-transport") { _ in SwiftLogNoOpLogHandler() }
    private let messages: [Data]
    private var sent: [Data] = []
    private var waiter: (count: Int, continuation: CheckedContinuation<[Data], Never>)?

    private let endsInput: Bool

    init(messages: [Data], endsInput: Bool = false) {
        self.messages = messages
        self.endsInput = endsInput
    }

    func connect() async throws {}
    func disconnect() async {}

    func send(_ data: Data) async throws {
        sent.append(data)
        if let waiter, sent.count >= waiter.count {
            self.waiter = nil
            waiter.continuation.resume(returning: sent)
        }
    }

    func receive() -> AsyncThrowingStream<Data, any Error> {
        let messages = self.messages
        let endsInput = self.endsInput
        // Stays open after the burst, like stdin of a client that waits for the answers.
        return AsyncThrowingStream { continuation in
            for message in messages { continuation.yield(message) }
            if endsInput { continuation.finish() }
        }
    }

    func waitForSent(count: Int) async -> [Data] {
        if sent.count >= count { return sent }
        return await withCheckedContinuation { waiter = (count, $0) }
    }
}
