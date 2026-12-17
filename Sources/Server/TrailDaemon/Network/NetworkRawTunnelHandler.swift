import TrailLogging
import NIOCore

struct NetworkRawTunnelStart: Sendable {}

/// A zero-queue, one-write-at-a-time relay used after an HTTP protocol upgrade.
/// Both peer channels have `autoRead` disabled; the next read is requested only
/// after the prior peer write completes, bounding memory by NIO's socket buffers.
final class NetworkRawTunnelHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let peer: Channel
    private let logger: TrailLogger
    private var started = false
    private var relayInFlight = false

    init(peer: Channel, logger: TrailLogger) {
        self.peer = peer
        self.logger = logger
    }

    func userInboundEventTriggered(
        context: ChannelHandlerContext,
        event: Any
    ) {
        if event is NetworkRawTunnelStart {
            guard !started else { return }
            started = true
            if !relayInFlight { context.read() }
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        relayInFlight = true
        peer.writeAndFlush(buffer).whenComplete { result in
            context.eventLoop.execute {
                switch result {
                case .success:
                    self.relayInFlight = false
                    if self.started { context.read() }
                case .failure(let error):
                    self.closeBoth(context: context, error: error)
                }
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        peer.close(promise: nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        closeBoth(context: context, error: error)
    }

    private func closeBoth(context: ChannelHandlerContext, error: any Error) {
        logger.debug(
            "Raw network proxy tunnel closed after relay failure",
            NetworkPOSIXErrno.fields(for: error)
        )
        peer.close(promise: nil)
        context.close(promise: nil)
    }
}
