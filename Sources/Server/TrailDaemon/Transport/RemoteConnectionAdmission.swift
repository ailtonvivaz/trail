#if !os(Windows)
import Foundation
import HummingbirdCore
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOSSL
import NIOTLS
import TrailRemotePairing

/// How many connections the remote listener keeps and how long a new one may stay silent. The
/// listener answers devices nobody paired yet (pairing), so anything on the network can open a
/// connection: these keep one of them from holding the listener.
struct RemoteConnectionLimits: Sendable, Equatable {
    /// Open connections, all sources together.
    var maximumConnections = 96
    /// Open connections from one address. A paired device holds a handful (REST, the mirror
    /// stream and the observation channel of each device it shows).
    var maximumConnectionsPerSource = 24
    /// A connection that has not finished the TLS handshake after this long is closed.
    var handshakeDeadline: TimeAmount = .seconds(10)
    /// After the handshake, the HTTP layer must have decoded the first request and read its body
    /// within this long (`RemoteRequestReceived`). Bytes alone never extend it, so trickling a
    /// request, or sending only blank lines, does not keep the connection.
    var firstRequestDeadline: TimeAmount = .seconds(15)
    /// Reading any request's body may take at most this long (`RemoteCallerMiddleware`).
    var bodyReadDeadline: Duration = .seconds(15)
    /// A kept-alive HTTP connection with no request in flight is closed after this long.
    /// WebSocket connections are not affected: they leave HTTP when they upgrade.
    var idleTimeout: TimeAmount = .seconds(60)
}

/// The open connections of the remote listener, by source address, across every address it
/// listens on.
final class RemoteConnectionLimiter: Sendable {
    private struct State {
        var total = 0
        var bySource: [String: Int] = [:]
    }

    private let limits: RemoteConnectionLimits
    private let state = NIOLockedValueBox(State())

    init(limits: RemoteConnectionLimits) {
        self.limits = limits
    }

    /// Counts a new connection in; false when the listener or that source is at its limit.
    func admit(source: String) -> Bool {
        state.withLockedValue { state in
            guard state.total < limits.maximumConnections,
                  state.bySource[source, default: 0] < limits.maximumConnectionsPerSource
            else { return false }
            state.total += 1
            state.bySource[source, default: 0] += 1
            return true
        }
    }

    func release(source: String) {
        state.withLockedValue { state in
            guard let count = state.bySource[source], count > 0 else { return }
            state.total -= 1
            if count == 1 { state.bySource.removeValue(forKey: source) } else { state.bySource[source] = count - 1 }
        }
    }

    var openConnectionCount: Int { state.withLockedValue { $0.total } }
}

/// Sent down a remote connection once the HTTP layer has decoded a request and read its body
/// (or accepted a WebSocket upgrade): the connection is a real client, not a stalled one.
struct RemoteRequestReceived: Sendable {
    static func mark(_ channel: any Channel) {
        channel.pipeline.fireUserInboundEventTriggered(RemoteRequestReceived())
    }
}

/// Sits right after the TLS handler of an admitted connection: closes it when the handshake or
/// the first request does not arrive in time, and gives its place back when it closes.
final class RemoteConnectionAdmissionHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    private let limiter: RemoteConnectionLimiter
    private let limits: RemoteConnectionLimits
    private let source: String
    private var deadline: Scheduled<Void>?
    private var released = false

    init(limiter: RemoteConnectionLimiter, limits: RemoteConnectionLimits, source: String) {
        self.limiter = limiter
        self.limits = limits
        self.source = source
    }

    func handlerAdded(context: ChannelHandlerContext) {
        schedule(limits.handshakeDeadline, context: context)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        deadline?.cancel()
        deadline = nil
        guard !released else { return }
        released = true
        limiter.release(source: source)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case .handshakeCompleted = event as? TLSUserEvent {
            schedule(limits.firstRequestDeadline, context: context)
        } else if event is RemoteRequestReceived {
            // The HTTP layer decoded a whole request: from here its idle timeout and the body
            // deadline bound the connection.
            deadline?.cancel()
            deadline = nil
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    private func schedule(_ amount: TimeAmount, context: ChannelHandlerContext) {
        deadline?.cancel()
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
        deadline = context.eventLoop.assumeIsolated().scheduleTask(in: amount) {
            bound.value.close(promise: nil)
        }
    }
}

/// Wraps the remote listener's HTTP channel so every accepted connection is checked against the
/// address's allowed sources, counted and timed (`RemoteConnectionAdmissionHandler`) before
/// anything else reads it. Inside the TLS channel:
/// the handler must come after the TLS one to see the handshake finish.
struct RemoteAdmissionChannel<Base: ServerChildChannel>: ServerChildChannel {
    typealias Value = Base.Value

    let base: Base
    let limiter: RemoteConnectionLimiter
    let limits: RemoteConnectionLimits
    /// Peers this address takes; `nil` takes any (a private address).
    var allowedSources: TrailRemoteLocalNetwork.Subnet?

    func setup(channel: any Channel, logger: Logging.Logger) -> EventLoopFuture<Value> {
        let source = channel.remoteAddress?.ipAddress ?? "unknown"
        // Off the subnet of an address from a public range: refused before it counts or is read.
        let onSubnet = allowedSources.map { $0.contains(source) } ?? true
        if !onSubnet {
            logger.debug("Remote connection refused: source outside the listener's subnet")
        }
        let admitted = onSubnet && limiter.admit(source: source)
        return channel.eventLoop.makeCompletedFuture {
            guard admitted else { return }
            do {
                try channel.pipeline.syncOperations.addHandler(
                    RemoteConnectionAdmissionHandler(limiter: limiter, limits: limits, source: source)
                )
            } catch {
                limiter.release(source: source)
                throw error
            }
        }.flatMap {
            base.setup(channel: channel, logger: logger)
        }.map { value in
            // Over the limit: closed before a byte is read. The setup itself still succeeds; a
            // failed setup would end the server's accept loop, not just this connection.
            if !admitted { channel.close(promise: nil) }
            return value
        }
    }

    func handle(value: Value, logger: Logging.Logger) async {
        await base.handle(value: value, logger: logger)
    }
}
#endif
