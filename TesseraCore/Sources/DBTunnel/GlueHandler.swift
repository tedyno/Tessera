import Darwin
import NIOCore
import NIOPosix

/// Forwards inbound `ByteBuffer`s to a peer channel. Holds only a `Channel`
/// reference (not a handler context), and `Channel.writeAndFlush`/`close` are
/// thread-safe, so this works even when the two channels live on different event
/// loops (the local TCP channel vs. the SSH direct-tcpip channel).
///
/// The channel it sits on must have `autoRead` off: the next read is asked for only once
/// the peer has taken the last one. Reading on regardless would pile a large result up in
/// memory whenever its consumer is slower than the network.
final class ForwardHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let peer: Channel
    private var lastWrite: EventLoopFuture<Void>?

    init(peer: Channel) {
        self.peer = peer
    }

    func channelActive(context: ChannelHandlerContext) {
        context.read()
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        lastWrite = peer.writeAndFlush(unwrapInboundIn(data))
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        let channel = context.channel
        if let lastWrite {
            self.lastWrite = nil
            lastWrite.whenComplete { _ in channel.read() }
        } else {
            context.read()
        }
        context.fireChannelReadComplete()
    }

    func channelInactive(context: ChannelHandlerContext) {
        peer.close(promise: nil)
    }

    /// The far side has nothing more to say; a tunnel between a client and a database has
    /// no use for the half that is left.
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed? = event as? ChannelEvent { peer.close(promise: nil) }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
        peer.close(promise: nil)
    }
}

/// Keeps an idle tunnel open through routers that forget quiet connections, and lets a
/// dead one (the laptop slept, the network changed) be noticed in a minute rather than in
/// the hours TCP would take.
final class KeepAliveHandler: ChannelInboundHandler {
    typealias InboundIn = NIOAny

    func channelActive(context: ChannelHandlerContext) {
        let options: [(ChannelOptions.Types.SocketOption, Int32)] = [
            (.init(level: .socket, name: .so_keepalive), 1),
            (.init(level: .tcp, name: .init(rawValue: TCP_KEEPALIVE)), 30),
            (.init(level: .tcp, name: .init(rawValue: TCP_KEEPINTVL)), 10),
            (.init(level: .tcp, name: .init(rawValue: TCP_KEEPCNT)), 3),
            // Applies while something sent is still unanswered, when keepalive doesn't.
            (.init(level: .tcp, name: .init(rawValue: TCP_RXT_CONNDROPTIME)), 30),
        ]
        for (option, value) in options { context.channel.setOption(option, value: value).whenFailure { _ in } }
        context.fireChannelActive()
    }
}
