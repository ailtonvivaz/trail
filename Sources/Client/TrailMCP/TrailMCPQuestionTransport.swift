import Foundation
import Logging
import TrailLogging
import MCP

/// Carries the questions Trail asks the person, so that none of them can hold an agent for good.
///
/// swift-sdk 0.12.1 waits for the answer to `elicitation/create` with no limit, goes on waiting after the
/// agent's call was cancelled, and never says which request it sent, so a question could not be taken back.
/// Here Trail sends that request itself, under an id of its own, and takes the answer before the SDK sees
/// it. A question that ends unanswered is cancelled (`notifications/cancelled`), so the client can close its
/// dialog, and an answer that comes later changes nothing. Every other message passes through untouched, in
/// order.
actor TrailMCPQuestionTransport: Transport {
    private enum Ending: Sendable {
        case answered(Swift.Result<CreateElicitation.Result, MCPError>)
        case expired
    }

    /// The part of a message that says whether it answers a question: an answer has an id and no method.
    private struct Envelope: Decodable {
        let id: ID?
        let method: String?
    }

    private static let idPrefix = "trail-question-"

    private let base: any Transport
    private let limit: Duration
    /// What the `Transport` protocol asks for: the SDK's own swift-log logger.
    nonisolated let logger: Logging.Logger
    private let log: TrailLogger
    private var open: [String: AsyncStream<Ending>.Continuation] = [:]

    /// `limit` is how long each question waits for the person.
    init(base: any Transport, limit: Duration, logger: TrailLogger, libraryLogger: Logging.Logger) {
        self.base = base
        self.limit = limit
        self.logger = libraryLogger
        log = logger
    }

    func connect() async throws { try await base.connect() }

    func disconnect() async {
        await base.disconnect()
        endQuestions()
    }

    func send(_ data: Data) async throws { try await base.send(data) }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        let (messages, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        let task = Task {
            do {
                for try await data in await base.receive() where !takesAnswer(in: data) {
                    continuation.yield(data)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
            endQuestions()
        }
        continuation.onTermination = { _ in task.cancel() }
        return messages
    }

    /// Asks the person with a form. Nil when nobody answered within the limit.
    func ask(_ form: CreateElicitation.Parameters.FormParameters) async throws -> CreateElicitation.Result? {
        let id = Self.idPrefix + UUID().uuidString
        let (endings, ending) = AsyncStream<Ending>.makeStream(bufferingPolicy: .bufferingOldest(1))
        // Before the request goes out: the answer can come back while it is still being written.
        open[id] = ending
        defer { open[id] = nil }
        try await write(CreateElicitation.request(id: .string(id), .form(form)))
        switch await firstEnding(of: endings) {
        case let .answered(answer):
            return try answer.get()
        case .expired:
            await takeBack(id, reason: "Nobody answered in time.")
            return nil
        case nil:
            // The agent's call was cancelled, or the client went away.
            await takeBack(id, reason: "The call that asked has ended.")
            try Task.checkCancellation()
            throw MCPError.connectionClosed
        }
    }

    /// What ended the question first; nil when it was neither the person nor the limit.
    private func firstEnding(of endings: AsyncStream<Ending>) async -> Ending? {
        let limit = self.limit
        return await withTaskGroup(of: Ending?.self) { group in
            group.addTask { await endings.first { _ in true } }
            group.addTask {
                try? await Task.sleep(for: limit)
                // Woken early, the question ended some other way.
                return Task.isCancelled ? nil : .expired
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    /// Whether `data` answers a question of Trail, which the SDK knows nothing about.
    private func takesAnswer(in data: Data) -> Bool {
        // Cheap check first: only an answer carries an id made here.
        guard data.range(of: Data(Self.idPrefix.utf8)) != nil,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.method == nil,
              case let .string(id)? = envelope.id,
              id.hasPrefix(Self.idPrefix)
        else { return false }
        guard let ending = open[id] else {
            log.debug("An answer came after its question had ended; nothing runs", ["question": .private(id)])
            return true
        }
        do {
            ending.yield(.answered(try JSONDecoder().decode(Response<CreateElicitation>.self, from: data).result))
        } catch {
            log.debug("Trail MCP could not read the answer to a question", ["error": .error(error)])
            ending.yield(.answered(.failure(.parseError("The client's answer to Trail's question could not be read."))))
        }
        return true
    }

    /// The client is gone, so nobody will answer.
    private func endQuestions() {
        for ending in open.values { ending.finish() }
    }

    /// Tells the client to stop asking.
    private func takeBack(_ id: String, reason: String) async {
        do {
            try await write(CancelledNotification.message(.init(requestId: .string(id), reason: reason)))
        } catch {
            log.debug("Trail MCP could not take a question back", ["error": .error(error)])
        }
    }

    /// Writes one message from a task of its own: the agent's call may be cancelled, and that would stop a
    /// long write halfway and leave the client a broken line.
    private func write(_ message: some Encodable) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(message)
        let base = self.base
        try await Task { try await base.send(data) }.value
    }
}
