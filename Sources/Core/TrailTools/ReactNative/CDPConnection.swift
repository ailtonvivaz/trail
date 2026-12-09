import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import TrailRuntime

/// One text WebSocket, abstracted so the CDP session is testable without a server.
public protocol CDPTransport: Sendable {
    func send(_ text: String) async throws
    /// Next text frame; throws when the socket closes.
    func receive() async throws -> String
    func close() async
}

public enum CDPError: Error, Hashable, Sendable {
    /// The target answered with a CDP error (e.g. `Unsupported method`).
    case remote(code: Int, message: String)
    /// The socket closed before an answer arrived (app killed, Metro restarted, origin rejected).
    case closed(String)
    case timedOut(method: String)
    case malformed(String)
}

/// Why a debugger session ended.
public enum CDPCloseCause: Hashable, Sendable {
    /// Another debugger took the app: a React Native that allows one debugger at a time closes the
    /// older session with `[NEW_DEBUGGER_OPENED]`. Reconnecting would take the app back from it.
    case displaced(String)
    /// The socket ended for any other reason (app killed, Metro restarted, network).
    case ended(String)
    /// Trail closed it.
    case closedByTrail
}

/// The socket closed with a WebSocket close frame (code and reason as the peer sent them).
public struct CDPTransportClosed: Error, Hashable, Sendable {
    public let code: Int
    public let reason: String

    public init(code: Int, reason: String) {
        self.code = code
        self.reason = reason
    }
}

/// A CDP event as the target pushed it; `params` stays raw JSON for the consumer to decode.
public struct CDPEvent: Sendable {
    public let method: String
    public let params: Data
    /// Position among this session's events, from 1. Compare with ``CDPConnection/callMarkingEvents(_:)``
    /// to tell events a domain replayed while enabling from the ones that came after.
    public let sequence: Int

    public init(method: String, params: Data, sequence: Int = 0) {
        self.method = method
        self.params = params
        self.sequence = sequence
    }
}

private struct CDPRequest<Params: Encodable>: Encodable {
    let id: Int
    let method: String
    let params: Params
}

public struct CDPNoParams: Encodable, Sendable {
    public init() {}
}

/// A debugger session on one React Native target, through Metro's inspector proxy.
///
/// Requests are matched to answers by `id`; everything else is an event. When the socket ends,
/// pending calls fail with `closed` and the event stream finishes, so owners can reconnect.
public actor CDPConnection {
    private let transport: any CDPTransport
    private let callTimeout: Duration
    private let clock: any RuntimeClock
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<Data, any Error>] = [:]
    private var receiveTask: Task<Void, Never>?
    private var closedReason: String?
    private var eventCount = 0
    private var eventsBeforeAnswer: [Int: Int] = [:]
    private var subscribers: [UInt64: AsyncStream<CDPEvent>.Continuation] = [:]
    private var nextSubscriberID: UInt64 = 0
    /// Why the session ended, once it has.
    public private(set) var closeCause: CDPCloseCause?

    public init(
        transport: any CDPTransport,
        callTimeout: Duration = .seconds(5),
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        self.transport = transport
        self.callTimeout = callTimeout
        self.clock = clock
    }

    /// The events pushed from now on, for one reader; several readers each get every event (Logs,
    /// Network and Components share one session). The stream finishes when the session ends.
    public func subscribe(bufferingNewest limit: Int = 4_096) -> AsyncStream<CDPEvent> {
        let (stream, continuation) = AsyncStream<CDPEvent>.makeStream(bufferingPolicy: .bufferingNewest(limit))
        guard closedReason == nil else {
            continuation.finish()
            return stream
        }
        nextSubscriberID += 1
        let id = nextSubscriberID
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        return stream
    }

    /// ``subscribe(bufferingNewest:)`` plus how many events the connection had counted at that
    /// instant, atomically: the stream carries exactly the events numbered above that count.
    func subscribeCountingEvents(bufferingNewest limit: Int) -> (stream: AsyncStream<CDPEvent>, baseline: Int) {
        (subscribe(bufferingNewest: limit), eventCount)
    }

    private func unsubscribe(_ id: UInt64) {
        subscribers.removeValue(forKey: id)
    }

    /// Opens a session on `target` with the `Origin` Metro expects.
    public static func open(target: MetroTarget, origin: String) throws -> CDPConnection {
        guard let url = URL(string: target.webSocketDebuggerURL) else {
            throw CDPError.malformed("webSocketDebuggerUrl")
        }
        return CDPConnection(transport: URLSessionCDPTransport(url: url, origin: origin))
    }

    public func start() {
        guard receiveTask == nil else { return }
        receiveTask = Task { [weak self] in await self?.receiveLoop() }
    }

    /// Calls `method` and returns the raw `result` object.
    @discardableResult
    public func call(_ method: String, params: some Encodable & Sendable = CDPNoParams()) async throws -> Data {
        try await callMarkingEvents(method, params: params).result
    }

    /// Like ``call(_:params:)``, plus how many events this session had received when the answer
    /// came. A domain that replays its buffer on `enable` (Runtime's console) sends the replay
    /// before answering, so events numbered up to `eventsBefore` are the replay.
    public func callMarkingEvents(
        _ method: String,
        params: some Encodable & Sendable = CDPNoParams()
    ) async throws -> (result: Data, eventsBefore: Int) {
        let (id, result) = try await send(method, params: params)
        return (result, eventsBeforeAnswer.removeValue(forKey: id) ?? eventCount)
    }

    private func send(_ method: String, params: some Encodable & Sendable) async throws -> (Int, Data) {
        if let closedReason { throw CDPError.closed(closedReason) }
        start()
        nextID += 1
        let id = nextID
        let message = try JSONEncoder().encode(CDPRequest(id: id, method: method, params: params))
        let clock = clock
        let timeout = callTimeout
        let timer = Task { [weak self] in
            do {
                try await clock.sleep(for: timeout)
            } catch is CancellationError {
                // The call was answered (or failed) first: nothing to time out.
                return
            } catch {
                ReactNativeLog.inspector.debug(
                    "Timeout of \(method, privacy: .private) fired early: the clock sleep failed: \(String(describing: error), privacy: .private)"
                )
            }
            await self?.fail(id: id, with: CDPError.timedOut(method: method))
        }
        defer { timer.cancel() }
        let result: Data = try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            Task {
                do {
                    try await transport.send(String(decoding: message, as: UTF8.self))
                } catch {
                    fail(id: id, with: CDPError.closed("send failed: \(error)"))
                }
            }
        }
        return (id, result)
    }

    public func close() async {
        await transport.close()
        finish(reason: "closed by Trail", cause: .closedByTrail)
        receiveTask?.cancel()
    }

    public var isClosed: Bool { closedReason != nil }

    private func receiveLoop() async {
        while !Task.isCancelled {
            let text: String
            do {
                text = try await transport.receive()
            } catch let closed as CDPTransportClosed {
                let reason = "socket closed \(closed.code): \(closed.reason)"
                finish(reason: reason, cause: closed.reason.contains("NEW_DEBUGGER_OPENED")
                    ? .displaced(closed.reason) : .ended(reason))
                return
            } catch {
                let reason = "socket ended: \(error)"
                finish(reason: reason, cause: .ended(reason))
                return
            }
            handle(text)
        }
    }

    private func handle(_ text: String) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            ReactNativeLog.inspector.debug("Dropped a CDP frame that is not a JSON object")
            return
        }
        if let id = object["id"] as? Int {
            guard let continuation = pending.removeValue(forKey: id) else { return }
            if let error = object["error"] as? [String: Any] {
                continuation.resume(throwing: CDPError.remote(
                    code: error["code"] as? Int ?? 0, message: error["message"] as? String ?? ""
                ))
            } else {
                eventsBeforeAnswer[id] = eventCount
                let result = object["result"] ?? [String: Any]()
                let data = (try? JSONSerialization.data(withJSONObject: result)) ?? Data("{}".utf8)
                continuation.resume(returning: data)
            }
        } else if let method = object["method"] as? String {
            let params = object["params"].flatMap { try? JSONSerialization.data(withJSONObject: $0) } ?? Data("{}".utf8)
            eventCount += 1
            let event = CDPEvent(method: method, params: params, sequence: eventCount)
            for subscriber in subscribers.values { subscriber.yield(event) }
        }
    }

    private func fail(id: Int, with error: CDPError) {
        eventsBeforeAnswer.removeValue(forKey: id)
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func finish(reason: String, cause: CDPCloseCause) {
        guard closedReason == nil else { return }
        closedReason = reason
        closeCause = cause
        ReactNativeLog.inspector.debug("CDP session finished: \(reason, privacy: .private)")
        for continuation in pending.values { continuation.resume(throwing: CDPError.closed(reason)) }
        pending.removeAll()
        for subscriber in subscribers.values { subscriber.finish() }
        subscribers.removeAll()
    }
}

/// `URLSessionWebSocketTask` with the `Origin` header Metro checks and no system proxy.
public final class URLSessionCDPTransport: CDPTransport, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    public init(url: URL, origin: String) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        var request = URLRequest(url: url)
        request.setValue(origin, forHTTPHeaderField: "Origin")
        task = session.webSocketTask(with: request)
        // Heap snapshots and bodies arrive as large frames.
        task.maximumMessageSize = 64 * 1_024 * 1_024
        task.resume()
    }

    public func send(_ text: String) async throws {
        try await task.send(.string(text))
    }

    public func receive() async throws -> String {
        let message: URLSessionWebSocketTask.Message
        do {
            message = try await task.receive()
        } catch {
            // A close frame from the peer carries why (React Native names the debugger that took over).
            guard task.closeCode != .invalid else { throw error }
            throw CDPTransportClosed(
                code: task.closeCode.rawValue,
                reason: task.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
            )
        }
        switch message {
        case let .string(text): return text
        case let .data(data): return String(decoding: data, as: UTF8.self)
        @unknown default: return ""
        }
    }

    public func close() async {
        task.cancel(with: .normalClosure, reason: nil)
    }
}
