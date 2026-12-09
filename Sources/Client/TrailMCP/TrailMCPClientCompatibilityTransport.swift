import Foundation
import Logging
import TrailLogging
import MCP

/// Lets clients the MCP Swift SDK cannot decode in full still connect.
///
/// swift-sdk 0.12.1 types `capabilities.experimental` as `[String: String]`, while the spec allows
/// any object per key. Codex sends `"experimental": {"codex/auth-change": {}}`, the SDK fails the
/// whole `initialize` with -32603, and Codex never connects. Trail reads nothing from
/// `experimental`, so an `initialize` whose `experimental` holds a value that is not a string
/// reaches the SDK without that key. Every other message passes through untouched.
///
/// The SDK handles each incoming message in its own task and, in strict mode, answers a request that
/// reaches it before `initialize` finished with an error. A client that writes `initialize` and its
/// next requests in one burst would lose them, so every message that arrives after `initialize` is
/// held until the `initialize` response has been written, then released in arrival order.
actor TrailMCPClientCompatibilityTransport: Transport {
    private let base: any Transport
    /// What the `Transport` protocol asks for: the SDK's own swift-log logger.
    nonisolated let logger: Logging.Logger
    private nonisolated let log: TrailLogger
    private nonisolated let gate = InitializeGate()

    init(base: any Transport, logger: TrailLogger, libraryLogger: Logging.Logger) {
        log = logger
        self.logger = libraryLogger
        self.base = base
    }

    func connect() async throws { try await base.connect() }

    func disconnect() async { await base.disconnect() }

    func send(_ data: Data) async throws {
        do {
            try await base.send(data)
        } catch {
            gate.responseSent(data, logger: log)
            throw error
        }
        gate.responseSent(data, logger: log)
    }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        let base = self.base
        let log = self.log
        let gate = self.gate
        return AsyncThrowingStream { continuation in
            gate.attach(continuation)
            let task = Task {
                do {
                    for try await data in await base.receive() {
                        gate.incoming(Self.compatible(data, logger: log), logger: log)
                    }
                    gate.finish(nil, logger: log)
                } catch {
                    gate.finish(error, logger: log)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func compatible(_ data: Data, logger: TrailLogger) -> Data {
        // Cheap check first: only an initialize request is ever rewritten.
        guard data.range(of: Data("\"initialize\"".utf8)) != nil,
              var message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              message["method"] as? String == "initialize",
              var params = message["params"] as? [String: Any],
              var capabilities = params["capabilities"] as? [String: Any],
              let experimental = capabilities["experimental"] as? [String: Any],
              experimental.values.contains(where: { !($0 is String) })
        else { return data }
        capabilities.removeValue(forKey: "experimental")
        params["capabilities"] = capabilities
        message["params"] = params
        do {
            let rewritten = try JSONSerialization.data(withJSONObject: message)
            logger.debug(
                "Dropped client experimental capabilities the MCP SDK cannot decode",
                ["keys": .private(experimental.keys.sorted())]
            )
            return rewritten
        } catch {
            logger.debug(
                "Could not rewrite initialize; passing it through",
                ["error.type": .type(of: error)]
            )
            return data
        }
    }
}

/// Orders the messages of a client that writes `initialize` and what follows in one burst: after the
/// `initialize` request goes to the SDK, later messages wait for its response and then follow in order.
/// `NSLock` rather than `Synchronization.Mutex`: TrailMCP's import boundary is Foundation-only
/// (`TrailMCPSecurityTests`). Every access to `storage` goes through `state.withLock`.
private final class InitializeGate: @unchecked Sendable {
    private struct State {
        var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation?
        /// The `id` of the `initialize` request whose response is pending, as a comparable string.
        var pendingInitializeID: String?
        var held: [Data] = []
    }

    private let state = LockedState(State())

    func attach(_ continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation) {
        state.withLock { $0.continuation = continuation }
    }

    func incoming(_ data: Data, logger: TrailLogger) {
        state.withLock { state in
            if state.pendingInitializeID != nil {
                state.held.append(data)
                return
            }
            if let id = Self.initializeID(in: data) { state.pendingInitializeID = id }
            state.continuation?.yield(data)
        }
    }

    /// End of the client's input. Messages still held are waiting for an `initialize` response that never
    /// went through `send` (the SDK rejected it without answering): release them to the SDK in order and
    /// complete the stream, otherwise the process would wait forever on an input that already ended.
    func finish(_ error: Swift.Error?, logger: TrailLogger) {
        state.withLock { state in
            if !state.held.isEmpty {
                logger.debug(
                    "Input ended with messages held and no initialize response; releasing them",
                    ["count": .private(state.held.count)]
                )
                for message in state.held { state.continuation?.yield(message) }
                state.held = []
            }
            state.pendingInitializeID = nil
            Self.complete(&state, error)
        }
    }

    /// Called for every outgoing message; the response to the pending `initialize` opens the gate.
    func responseSent(_ data: Data, logger: TrailLogger) {
        state.withLock { state in
            guard let pending = state.pendingInitializeID,
                  Self.responseID(in: data) == pending
            else { return }
            state.pendingInitializeID = nil
            let held = state.held
            state.held = []
            if !held.isEmpty {
                logger.debug(
                    "Released messages that arrived before the initialize response",
                    ["count": .private(held.count)]
                )
            }
            for message in held {
                // A held `initialize` (a client that repeats it) keeps the gate closed again.
                if state.pendingInitializeID != nil {
                    state.held.append(message)
                } else {
                    if let id = Self.initializeID(in: message) { state.pendingInitializeID = id }
                    state.continuation?.yield(message)
                }
            }
        }
    }

    private static func complete(_ state: inout State, _ error: Swift.Error?) {
        if let error { state.continuation?.finish(throwing: error) } else { state.continuation?.finish() }
    }

    private static func initializeID(in data: Data) -> String? {
        guard data.range(of: Data("\"initialize\"".utf8)) != nil,
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              message["method"] as? String == "initialize",
              let id = message["id"]
        else { return nil }
        return "\(id)"
    }

    private static func responseID(in data: Data) -> String? {
        guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              message["method"] == nil,
              message["result"] != nil || message["error"] != nil,
              let id = message["id"]
        else { return nil }
        return "\(id)"
    }
}

/// A value guarded by an `NSLock`, with the same `withLock` shape as `Mutex`.
private final class LockedState<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
