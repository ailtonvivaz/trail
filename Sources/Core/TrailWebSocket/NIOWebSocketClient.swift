import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import TrailLogging

/// A message from the peer.
public enum WebSocketClientMessage: Sendable, Equatable {
    case text(String)
    case binary(Data)
}

/// Why a WebSocket client call failed.
public enum WebSocketClientFailure: Error, Sendable, Equatable {
    /// Not a `ws` URL with a host (TLS is not served here).
    case invalidURL
    case cancelled
    /// The peer could not be reached in time, or the connection dropped.
    case unreachable
    /// The peer answered the upgrade with an HTTP status instead (nil when it could not be read).
    case refused(status: Int?)
    /// The peer closed the connection: its close code and reason, when it sent them.
    case closed(code: Int?, reason: String)
    case unsupportedFrame
}

/// A text/binary WebSocket client over SwiftNIO, for hosts without `URLSessionWebSocketTask`
/// (Linux): HTTP/1.1 upgrade, then frames through `NIOWebSocketFrameAggregator` (fragmented messages
/// arrive whole, up to `maximumMessageBytes`). A reader task owns the channel (`executeThenClose`)
/// and answers pings; `receive()` takes the next message. One client for every caller: the daemon's
/// channels (`TrailClient`) and React Native's debugger (`TrailTools`).
public actor NIOWebSocketClient {
    private static let logger = TrailLogger(.client, "websocket")
    /// Messages read ahead of `receive()`. A consumer that stops reading fails the connection when
    /// this fills, instead of the client holding every frame the peer pushes.
    public static let bufferedMessages = 512

    private enum Upgrade {
        case websocket(NIOAsyncChannel<WebSocketFrame, WebSocketFrame>)
        case refused(NIOAsyncChannel<HTTPClientResponsePart, HTTPClientRequestPart>)
    }

    private var iterator: AsyncThrowingStream<WebSocketClientMessage, any Error>.AsyncIterator
    private let writer: NIOAsyncChannelOutboundWriter<WebSocketFrame>
    private let reader: Task<Void, Never>

    private init(
        messages: AsyncThrowingStream<WebSocketClientMessage, any Error>,
        writer: NIOAsyncChannelOutboundWriter<WebSocketFrame>,
        reader: Task<Void, Never>
    ) {
        iterator = messages.makeAsyncIterator()
        self.writer = writer
        self.reader = reader
    }

    /// Connects and upgrades. `timeout` bounds both the TCP connect and the upgrade answer.
    public static func connect(
        url: URL,
        headers extraHeaders: [String: String],
        timeout: TimeInterval,
        maximumMessageBytes: Int
    ) async throws -> NIOWebSocketClient {
        guard url.scheme == "ws", let host = url.host else { throw WebSocketClientFailure.invalidURL }
        let port = url.port ?? 80
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: "\(host):\(port)")
        for (name, value) in extraHeaders {
            headers.add(name: name, value: value)
        }
        headers.add(name: "Content-Length", value: "0")
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let path = components?.percentEncodedPath.isEmpty == false ? components!.percentEncodedPath : "/"
        let uri = components?.percentEncodedQuery.map { "\(path)?\($0)" } ?? path
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: uri, headers: headers)

        let limit = TimeAmount.milliseconds(max(1, Int64((timeout * 1_000).rounded(.up))))
        let deadline = NIODeadline.now() + limit
        let upgrade: Upgrade
        do {
            let negotiated: EventLoopFuture<Upgrade> = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connectTimeout(limit)
                .connect(host: host, port: port) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        // A peer that accepts the socket but never answers the upgrade: closing the
                        // channel at the deadline fails the upgrade.
                        let expiry = channel.eventLoop.scheduleTask(deadline: deadline) {
                            channel.close(promise: nil)
                        }
                        let upgrader = NIOTypedWebSocketClientUpgrader<Upgrade>(
                            maxFrameSize: maximumMessageBytes,
                            upgradePipelineHandler: { channel, _ in
                                expiry.cancel()
                                return channel.eventLoop.makeCompletedFuture {
                                    try channel.pipeline.syncOperations.addHandler(
                                        NIOWebSocketFrameAggregator(
                                            minNonFinalFragmentSize: 0,
                                            maxAccumulatedFrameCount: .max,
                                            maxAccumulatedFrameSize: maximumMessageBytes))
                                    return .websocket(
                                        try NIOAsyncChannel<WebSocketFrame, WebSocketFrame>(
                                            wrappingChannelSynchronously: channel))
                                }
                            }
                        )
                        let configuration = NIOTypedHTTPClientUpgradeConfiguration<Upgrade>(
                            upgradeRequestHead: head,
                            upgraders: [upgrader],
                            notUpgradingCompletionHandler: { channel in
                                expiry.cancel()
                                // The answer that refused the upgrade reaches this channel next.
                                return channel.eventLoop.makeCompletedFuture {
                                    .refused(
                                        try NIOAsyncChannel<HTTPClientResponsePart, HTTPClientRequestPart>(
                                            wrappingChannelSynchronously: channel))
                                }
                            }
                        )
                        return try channel.pipeline.syncOperations.configureUpgradableHTTPClientPipeline(
                            configuration: .init(upgradeConfiguration: configuration))
                    }
                }
            upgrade = try await negotiated.get()
        } catch is CancellationError {
            throw WebSocketClientFailure.cancelled
        } catch {
            logger.debug("WebSocket did not connect", ["path": .private(path), "error": .error(error)])
            throw WebSocketClientFailure.unreachable
        }

        switch upgrade {
        case let .refused(http):
            throw WebSocketClientFailure.refused(status: await refusalStatus(of: http))
        case let .websocket(socket):
            return try await start(socket)
        }
    }

    private static func start(_ socket: NIOAsyncChannel<WebSocketFrame, WebSocketFrame>) async throws -> NIOWebSocketClient {
        let (messages, continuation) = AsyncThrowingStream<WebSocketClientMessage, any Error>.makeStream(
            bufferingPolicy: .bufferingOldest(bufferedMessages)
        )
        // False when the buffer is full: the consumer fell behind and the connection ends.
        @Sendable func deliver(_ message: WebSocketClientMessage) -> Bool {
            if case .dropped = continuation.yield(message) {
                logger.debug("WebSocket reader fell behind; closing", ["buffered": .public(bufferedMessages)])
                continuation.finish(throwing: WebSocketClientFailure.unreachable)
                return false
            }
            return true
        }
        let (writers, writerContinuation) = AsyncStream<NIOAsyncChannelOutboundWriter<WebSocketFrame>>.makeStream()
        let reader = Task {
            do {
                try await socket.executeThenClose { inbound, outbound in
                    writerContinuation.yield(outbound)
                    writerContinuation.finish()
                    for try await frame in inbound {
                        switch frame.opcode {
                        case .text:
                            guard deliver(.text(String(buffer: frame.unmaskedData))) else { return }
                        case .binary:
                            guard deliver(.binary(Data(frame.unmaskedData.readableBytesView))) else { return }
                        case .ping:
                            try await outbound.write(
                                WebSocketFrame(fin: true, opcode: .pong, maskKey: .random(), data: frame.unmaskedData))
                        case .connectionClose:
                            continuation.finish(throwing: closeFailure(frame.unmaskedData))
                            return
                        case .pong:
                            break
                        default:
                            continuation.finish(throwing: WebSocketClientFailure.unsupportedFrame)
                            return
                        }
                    }
                    continuation.finish(throwing: WebSocketClientFailure.unreachable)
                }
            } catch is CancellationError {
                continuation.finish(throwing: WebSocketClientFailure.cancelled)
            } catch {
                logger.debug("WebSocket dropped", ["error": .error(error)])
                continuation.finish(throwing: WebSocketClientFailure.unreachable)
            }
            writerContinuation.finish()
        }
        var writerIterator = writers.makeAsyncIterator()
        guard let writer = await writerIterator.next() else {
            reader.cancel()
            throw WebSocketClientFailure.unreachable
        }
        return NIOWebSocketClient(messages: messages, writer: writer, reader: reader)
    }

    /// RFC 6455 §5.5.1: a close frame's body is an optional 2-byte code, then a UTF-8 reason.
    private static func closeFailure(_ body: ByteBuffer) -> WebSocketClientFailure {
        var body = body
        guard let code = body.readInteger(as: UInt16.self) else { return .closed(code: nil, reason: "") }
        return .closed(code: Int(code), reason: body.readString(length: body.readableBytes) ?? "")
    }

    /// The status of the HTTP answer that refused the upgrade.
    private static func refusalStatus(
        of http: NIOAsyncChannel<HTTPClientResponsePart, HTTPClientRequestPart>
    ) async -> Int? {
        do {
            return try await http.executeThenClose { inbound, _ in
                for try await part in inbound {
                    if case let .head(response) = part { return Int(response.status.code) }
                }
                return nil
            }
        } catch {
            logger.debug("Refused upgrade answer unreadable", ["error": .error(error)])
            return nil
        }
    }

    public func send(text: String) async throws {
        do {
            try await writer.write(
                WebSocketFrame(fin: true, opcode: .text, maskKey: .random(), data: ByteBuffer(string: text)))
        } catch is CancellationError {
            throw WebSocketClientFailure.cancelled
        } catch {
            Self.logger.debug("WebSocket send failed", ["error": .error(error)])
            throw WebSocketClientFailure.unreachable
        }
    }

    public func receive() async throws -> WebSocketClientMessage {
        // One reader at a time, like URLSessionWebSocketTask.receive(); the iterator is copied out and
        // back because `next()` suspends.
        var iterator = self.iterator
        defer { self.iterator = iterator }
        guard let message = try await iterator.next(isolation: self) else { throw WebSocketClientFailure.unreachable }
        return message
    }

    public func close() async {
        do {
            try await writer.write(
                WebSocketFrame(fin: true, opcode: .connectionClose, maskKey: .random(), data: ByteBuffer()))
        } catch {
            // Closing a connection the peer already dropped: nothing left to tell it.
            Self.logger.debug("Close frame not sent; the peer already dropped the connection", ["error": .error(error)])
        }
        writer.finish()
        reader.cancel()
    }
}
