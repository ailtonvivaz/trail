import Foundation
import Synchronization
import TrailLogging

enum RemoteAXError: Error, Equatable, Sendable {
    /// The phone did not answer in time. The client is poisoned: answers carry no request id, so a late answer
    /// could be taken for the next request's.
    case timeout(requestType: Int64)
    case closed(String)
    case handshakeFailed(String)
    /// A request was sent after a timeout or a close.
    case poisoned
    case transport(String)
}

/// Client of `com.apple.accessibility.axAuditDaemon.remoteAXService`: DTX over a byte channel, with
/// archived `AXPTranslatorRequest`s sent by `processDataFromHost:` and the phone's answers (and unrequested
/// pushes) coming back by `processDataFromRemoteDevice:`.
///
/// Requests are serial: answers have no id, they are matched by request type. `treeDump` pushes and
/// notifications are only a "something changed" signal (their content is wrong).
///
/// Logging never carries labels, values or identifiers: only counts, types and times.
actor RemoteAXClient {
    static let hostAPIVersion: UInt64 = 7
    static let defaultRequestTimeout: Duration = .seconds(3)
    static let handshakeTimeout: Duration = .seconds(5)
    private static let logger = TrailLogger(.ios, "device-ax")

    private let transport: any IOSDeviceByteTransport
    private let requestTimeout: Duration
    private var decoder = DTXStreamDecoder()
    private var nextMessageID: UInt32 = 1
    private var readerTask: Task<Void, Never>?

    private var closedReason: String?
    private var poisoned = false
    private(set) var deviceAPIVersion: Int64?

    private var replyWaiter: (id: UInt32, continuation: CheckedContinuation<KeyedArchiveValue, Error>)?
    private var pending: (token: Int, type: Int64, continuation: CheckedContinuation<AXPTranslatorResponse, Error>)?
    /// Replies that arrived before anyone waited for them (the handshake sends, then waits).
    private var earlyReplies: [UInt32: KeyedArchiveValue] = [:]
    private var nextToken = 0
    private var gate: [CheckedContinuation<Void, Never>] = []
    private var gateBusy = false

    /// One value per push, with no content.
    nonisolated let pushes: AsyncStream<Void>
    private let pushContinuation: AsyncStream<Void>.Continuation

    private init(transport: any IOSDeviceByteTransport, requestTimeout: Duration) {
        self.transport = transport
        self.requestTimeout = requestTimeout
        (pushes, pushContinuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    /// Opens the session: capabilities, `deviceAPIVersion`, `clientNeedsAccessibility: YES`.
    static func open(
        transport: any IOSDeviceByteTransport,
        requestTimeout: Duration = defaultRequestTimeout,
        handshakeTimeout: Duration = handshakeTimeout
    ) async throws -> RemoteAXClient {
        let client = RemoteAXClient(transport: transport, requestTimeout: requestTimeout)
        await client.startReading()
        do {
            try await client.handshake(timeout: handshakeTimeout)
        } catch {
            await client.close(notify: false)
            throw error
        }
        return client
    }

    var isUsable: Bool { closedReason == nil && !poisoned }

    // MARK: Requests

    /// Sends one request and waits for its answer (3 s by default). Never call it for a process that is not on
    /// screen, nor for type 11 (not in the API).
    func request(_ request: AXPTranslatorRequest) async throws -> AXPTranslatorResponse {
        await acquireGate()
        defer { releaseGate() }
        if let closedReason { throw RemoteAXError.closed(closedReason) }
        if poisoned { throw RemoteAXError.poisoned }
        let started = ContinuousClock.now
        let token = nextToken
        nextToken += 1
        let type = request.type.rawValue
        let timer = Task { [requestTimeout] in
            try? await Task.sleep(for: requestTimeout)
            guard !Task.isCancelled else { return }
            self.expire(token: token)
        }
        defer { timer.cancel() }
        do {
            let response: AXPTranslatorResponse = try await withCheckedThrowingContinuation { continuation in
                pending = (token, type, continuation)
                Task {
                    do { try await self.send(AXPCodec.encodeHostPayload(request)) } catch {
                        self.failPending(token: token, error)
                    }
                }
            }
            Self.logger.debug(
                "remote AX request answered",
                ["type": .public(type), "ms": .public(Self.milliseconds(since: started))])
            return response
        } catch {
            Self.logger.debug(
                "remote AX request failed",
                ["type": .public(type), "ms": .public(Self.milliseconds(since: started))])
            throw error
        }
    }

    /// Tells the phone this client is gone (`clientNeedsAccessibility: NO`) and closes. Idempotent.
    func close() async { await close(notify: true) }

    // MARK: Handshake

    private func handshake(timeout: Duration) async throws {
        let capabilities = KeyedArchive.encode(
            .dictionary([
                KeyedArchiveEntry(key: .string("com.apple.private.DTXBlockCompression"), value: .integer(2)),
                KeyedArchiveEntry(key: .string("com.apple.private.DTXConnection"), value: .integer(1)),
            ]))
        try await sendInvoke("_notifyOfPublishedCapabilities:", arguments: [capabilities], expectsReply: false)
        let id = nextMessageID
        let reply = try await withThrowingTaskGroup(of: KeyedArchiveValue.self) { group in
            group.addTask { [self] in
                try await withCheckedThrowingContinuation { continuation in
                    Task { await self.awaitReply(id: id, continuation: continuation) }
                }
            }
            group.addTask { [self] in
                try await Task.sleep(for: timeout)
                await self.failReplyWaiter(RemoteAXError.handshakeFailed("deviceAPIVersion did not answer"))
                throw RemoteAXError.handshakeFailed("deviceAPIVersion did not answer")
            }
            try await sendInvoke("deviceAPIVersion", arguments: [], expectsReply: true)
            guard let first = try await group.next() else {
                throw RemoteAXError.handshakeFailed("no answer")
            }
            group.cancelAll()
            return first
        }
        deviceAPIVersion = reply.integerValue
        try await sendInvoke(
            "clientNeedsAccessibility:", arguments: [KeyedArchive.encode(.bool(true))], expectsReply: false)
    }

    private func awaitReply(id: UInt32, continuation: CheckedContinuation<KeyedArchiveValue, Error>) {
        if let early = earlyReplies.removeValue(forKey: id) {
            continuation.resume(returning: early)
            return
        }
        if let closedReason {
            continuation.resume(throwing: RemoteAXError.closed(closedReason))
            return
        }
        replyWaiter = (id, continuation)
    }

    private func failReplyWaiter(_ error: Error) {
        guard let waiter = replyWaiter else { return }
        replyWaiter = nil
        waiter.continuation.resume(throwing: error)
    }

    // MARK: Sending

    private func sendInvoke(_ selector: String, arguments: [Data], expectsReply: Bool) async throws {
        let id = nextMessageID
        nextMessageID += 1
        let wire = DTXCodec.invoke(identifier: id, selector: selector, arguments: arguments, expectsReply: expectsReply)
        try await write(wire)
    }

    /// Sends an AXP request: `processDataFromHost:` with the archived request as its argument.
    private func send(_ hostPayload: Data) async throws {
        try await sendInvoke(
            "processDataFromHost:", arguments: [hostPayload], expectsReply: false)
    }

    private func write(_ data: Data) async throws {
        do { try await transport.write(data) } catch {
            throw RemoteAXError.transport(String(describing: error))
        }
    }

    // MARK: Reading

    private func startReading() {
        let stream = transport.incoming
        readerTask = Task { [weak self] in
            do {
                for try await chunk in stream {
                    guard let self else { return }
                    await self.receive(chunk)
                }
                await self?.readerEnded(reason: "peer closed")
            } catch {
                await self?.readerEnded(reason: "link error")
            }
        }
    }

    private func receive(_ chunk: Data) async {
        let messages: [DTXMessage]
        do { messages = try decoder.feed(chunk) } catch {
            Self.logger.debug("remote AX stream could not be decoded")
            await readerEndedAndClose(reason: "decode error")
            return
        }
        for message in messages { await handle(message) }
    }

    private func handle(_ message: DTXMessage) async {
        if message.kind == DTXMessage.blockCompressed {
            Self.logger.debug("remote AX message is compressed and was not decoded", ["bytes": .public(message.wireBytes)])
            return
        }
        if message.conversationIndex != 0 {
            let value: KeyedArchiveValue
            if message.payload.isEmpty {
                value = .null
            } else {
                do { value = try KeyedArchive.decode(message.payload) } catch {
                    // An unreadable reply stands for no value; the waiter decides what that means.
                    Self.logger.debug(
                        "remote AX reply archive not decoded",
                        ["bytes": .public(message.payload.count), "error.type": .type(of: error), "error": .error(error)]
                    )
                    value = .null
                }
            }
            if let waiter = replyWaiter, waiter.id == message.identifier {
                replyWaiter = nil
                waiter.continuation.resume(returning: value)
            } else if earlyReplies.count < 8 {
                earlyReplies[message.identifier] = value
            }
            return
        }
        let selector = message.selector ?? ""
        if message.expectsReply {
            let reply: DTXMessage
            if selector == "hostAPIVersion" {
                reply = DTXMessage(
                    identifier: message.identifier, conversationIndex: message.conversationIndex &+ 1,
                    channel: message.channel, kind: DTXMessage.result,
                    payload: KeyedArchive.encode(.integer(Int64(Self.hostAPIVersion))))
            } else {
                reply = DTXMessage(
                    identifier: message.identifier, conversationIndex: message.conversationIndex &+ 1,
                    channel: message.channel, kind: DTXMessage.acknowledgement)
            }
            do { try await write(DTXCodec.encode(reply)) } catch {
                await readerEndedAndClose(reason: "write failed")
                return
            }
        }
        guard selector == "processDataFromRemoteDevice:", let argument = message.arguments.first else { return }
        guard let response = AXPCodec.decodeRemotePayload(argument) else {
            Self.logger.debug("remote AX payload is not an AXP response", ["bytes": .public(argument.count)])
            return
        }
        if response.result.value(forStringKey: "treeDump") != nil || response.notification != 0 {
            pushContinuation.yield()
            return
        }
        if let waiting = pending, waiting.type == response.requestType {
            pending = nil
            waiting.continuation.resume(returning: response)
        }
    }

    // MARK: Failure

    private func expire(token: Int) {
        guard let waiting = pending, waiting.token == token else { return }
        pending = nil
        poisoned = true
        waiting.continuation.resume(throwing: RemoteAXError.timeout(requestType: waiting.type))
        Task { await self.close(notify: false) }
    }

    private func failPending(token: Int, _ error: Error) {
        guard let waiting = pending, waiting.token == token else { return }
        pending = nil
        waiting.continuation.resume(throwing: error)
    }

    private func readerEnded(reason: String) async {
        await readerEndedAndClose(reason: reason)
    }

    private func readerEndedAndClose(reason: String) async {
        guard closedReason == nil else { return }
        closedReason = reason
        let error = RemoteAXError.closed(reason)
        if let waiting = pending {
            pending = nil
            waiting.continuation.resume(throwing: error)
        }
        failReplyWaiter(error)
        pushContinuation.finish()
        await transport.close()
    }

    func close(notify: Bool) async {
        if closedReason == nil {
            if notify {
                do {
                    try await sendInvoke(
                        "clientNeedsAccessibility:", arguments: [KeyedArchive.encode(.bool(false))],
                        expectsReply: false)
                } catch {
                    Self.logger.debug("remote AX could not tell the phone the client is gone")
                }
            }
            closedReason = "closed"
        }
        if let waiting = pending {
            pending = nil
            waiting.continuation.resume(throwing: RemoteAXError.closed("closed"))
        }
        failReplyWaiter(RemoteAXError.closed("closed"))
        pushContinuation.finish()
        readerTask?.cancel()
        await transport.close()
    }

    // MARK: Serial gate

    private func acquireGate() async {
        if !gateBusy {
            gateBusy = true
            return
        }
        await withCheckedContinuation { gate.append($0) }
    }

    private func releaseGate() {
        if gate.isEmpty {
            gateBusy = false
        } else {
            gate.removeFirst().resume()
        }
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let parts = (ContinuousClock.now - start).components
        return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
    }
}
