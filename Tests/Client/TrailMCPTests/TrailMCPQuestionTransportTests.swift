import Foundation
import MCP
import Testing
import TrailLogging

@testable import TrailMCP

@Suite("TrailMCP questions to the person", .timeLimit(.minutes(1)))
struct TrailMCPQuestionTransportTests {
    private static let form = CreateElicitation.Parameters.FormParameters(message: "Delete it?")
    private static let yes: Value = ["action": "accept", "content": ["confirm": true]]

    @Test("an answer reaches who asked and nobody else; every other message passes, in order")
    func answered() async throws {
        let wire = try await Wire()
        async let answer = wire.questions.ask(Self.form)

        let question = try await wire.nextSent()
        #expect(question["method"] == "elicitation/create")
        #expect(question["params"]?.objectValue?["message"] == "Delete it?")
        let id = try #require(question["id"])

        try await wire.reply(["id": 1, "method": "ping"])
        try await wire.reply(["id": id, "result": Self.yes])
        try await wire.reply(["id": 2, "method": "ping"])

        #expect(try await answer == .init(action: .accept, content: ["confirm": true]))
        #expect(try await wire.nextReceived()["id"] == 1)
        #expect(try await wire.nextReceived()["id"] == 2)
    }

    @Test("questions side by side each get their own answer")
    func sideBySide() async throws {
        let wire = try await Wire()
        async let first = wire.questions.ask(.init(message: "First?"))
        async let second = wire.questions.ask(.init(message: "Second?"))

        let questions = [try await wire.nextSent(), try await wire.nextSent()]
        for question in questions.reversed() {
            let isFirst = question["params"]?.objectValue?["message"] == "First?"
            let id = try #require(question["id"])
            try await wire.reply(["id": id, "result": ["action": .string(isFirst ? "accept" : "decline")]])
        }

        #expect(try await first?.action == .accept)
        #expect(try await second?.action == .decline)
    }

    @Test("a question nobody answers ends by itself, and the client is told to stop asking it")
    func unanswered() async throws {
        let wire = try await Wire(limit: .zero)

        #expect(try await wire.questions.ask(Self.form) == nil)

        let question = try await wire.nextSent()
        let takenBack = try await wire.nextSent()
        #expect(question["method"] == "elicitation/create")
        #expect(takenBack["method"] == "notifications/cancelled")
        #expect(takenBack["params"]?.objectValue?["requestId"] == question["id"])
    }

    @Test("an answer that comes after its question ended reaches nobody")
    func lateAnswer() async throws {
        let wire = try await Wire(limit: .zero)
        #expect(try await wire.questions.ask(Self.form) == nil)
        let id = try #require(try await wire.nextSent()["id"])

        try await wire.reply(["id": id, "result": Self.yes])
        try await wire.reply(["id": 1, "method": "ping"])

        #expect(try await wire.nextReceived()["id"] == 1)
    }

    @Test("a cancelled call takes its question back")
    func cancelledCall() async throws {
        let wire = try await Wire()
        let call = Task { try await wire.questions.ask(Self.form) }
        let question = try await wire.nextSent()

        call.cancel()

        await #expect(throws: CancellationError.self) { try await call.value }
        let takenBack = try await wire.nextSent()
        #expect(takenBack["method"] == "notifications/cancelled")
        #expect(takenBack["params"]?.objectValue?["requestId"] == question["id"])
    }

    @Test("a client that goes away ends the question")
    func clientGone() async throws {
        let wire = try await Wire()
        let call = Task { try await wire.questions.ask(Self.form) }
        _ = try await wire.nextSent()

        await wire.disconnectClient()

        await #expect(throws: MCPError.connectionClosed) { try await call.value }
    }

    @Test(
        "a client that refuses the question, or answers what Trail cannot read, ends it with an error",
        arguments: [
            (["error": ["code": -32_601, "message": "Unknown method"]], -32_601),
            (["result": ["action": "perhaps"]], -32_700),
        ] as [([String: Value], Int)]
    )
    func failedAnswer(answer: [String: Value], code: Int) async throws {
        let wire = try await Wire()
        let call = Task { try await wire.questions.ask(Self.form) }
        let id = try #require(try await wire.nextSent()["id"])

        try await wire.reply(answer.merging(["id": id]) { $1 })

        let error = await #expect(throws: MCPError.self) { try await call.value }
        #expect(error?.code == code)
    }

    /// Trail's end of the connection, with its questions, and the client's end, played by hand.
    private struct Wire {
        let questions: TrailMCPQuestionTransport
        private let client: InMemoryTransport
        private let received: AsyncThrowingStream<Data, any Error>
        private let sent: AsyncThrowingStream<Data, any Error>

        /// The default limit outlasts every test: only a question that should end unanswered gets `.zero`.
        init(limit: Duration = .seconds(3_600)) async throws {
            let pair = await InMemoryTransport.createConnectedPair()
            let questions = TrailMCPQuestionTransport(
                base: pair.server,
                limit: limit,
                logger: TrailLogger(.mcp, "tests"),
                libraryLogger: pair.server.logger
            )
            try await pair.client.connect()
            try await questions.connect()
            self.questions = questions
            client = pair.client
            received = await questions.receive()
            sent = await pair.client.receive()
        }

        /// The next message Trail wrote to the client.
        func nextSent() async throws -> [String: Value] { try await Self.next(sent) }

        /// The next message of the client that went on to the SDK.
        func nextReceived() async throws -> [String: Value] { try await Self.next(received) }

        func reply(_ message: [String: Value]) async throws {
            try await client.send(JSONEncoder().encode(message.merging(["jsonrpc": "2.0"]) { $1 }))
        }

        func disconnectClient() async { await client.disconnect() }

        private static func next(_ stream: AsyncThrowingStream<Data, any Error>) async throws -> [String: Value] {
            let data = try #require(try await stream.first { _ in true })
            return try #require(try JSONDecoder().decode(Value.self, from: data).objectValue)
        }
    }
}
