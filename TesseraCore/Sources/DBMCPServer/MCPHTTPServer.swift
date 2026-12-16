import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1

/// A minimal HTTP transport for the MCP server. It binds to **127.0.0.1 only**, so
/// nothing outside this Mac can reach it, and every request must carry the bearer
/// token. Requests that look like they came from a web page are refused outright.
public actor MCPHTTPServer {
    /// Handles one JSON-RPC body and returns the reply (nil for notifications).
    public typealias Handler = @Sendable (Data) async -> Data?

    private var channel: Channel?
    /// The connections accepted by `channel`. Closing the listener leaves them open, and
    /// each would keep answering to the token it was accepted under.
    private var clients = ClientChannels()
    private var configuration: (port: Int, token: String)?
    /// Counts starts and stops, so a start overtaken while binding steps back.
    private var attempt = 0
    private let group: MultiThreadedEventLoopGroup = .singleton

    public private(set) var isRunning = false
    public private(set) var port: Int = 0

    public init() {}

    /// Does nothing when already running on this port with this token: restarting would
    /// cut off requests in progress. Throws `CancellationError` when a later `start` or
    /// `stop` overtook it.
    public func start(port: Int, token: String, handler: @escaping Handler) async throws {
        if isRunning, let configuration, configuration == (port, token) { return }
        await stop()
        let mine = attempt
        let clients = ClientChannels()
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 16)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                clients.add(channel)
                // NIO's own pipelining help stops reading while a request is answered,
                // and with that stops noticing a client that hung up.
                return channel.pipeline.configureHTTPServerPipeline(withPipeliningAssistance: false).flatMap {
                    channel.pipeline.addHandler(MCPRequestHandler(token: token, handler: handler))
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)

        // Loopback only — never 0.0.0.0.
        let bound = try await bootstrap.bind(host: "127.0.0.1", port: port).get()
        guard mine == attempt else {
            try? await bound.close()
            clients.closeAll()
            throw CancellationError()
        }
        channel = bound
        self.clients = clients
        configuration = (port, token)
        // Port 0 means "pick one" — report what we actually got.
        self.port = bound.localAddress?.port ?? port
        isRunning = true
    }

    public func stop() async {
        attempt += 1
        let (listener, accepted) = (channel, clients)
        channel = nil
        clients = ClientChannels()
        configuration = nil
        isRunning = false
        if let listener { try? await listener.close() }
        accepted.closeAll()
    }
}

/// The open connections of one listener.
private final class ClientChannels: @unchecked Sendable {
    private let lock = NSLock()
    private var channels: [ObjectIdentifier: Channel] = [:]
    private var isClosed = false

    func add(_ channel: Channel) {
        let id = ObjectIdentifier(channel)
        let accepted = lock.withLock {
            if !isClosed { channels[id] = channel }
            return !isClosed
        }
        guard accepted else { return channel.close(promise: nil) }
        channel.closeFuture.whenComplete { [self] _ in lock.withLock { channels[id] = nil } }
    }

    func closeAll() {
        let open = lock.withLock {
            isClosed = true
            return Array(channels.values)
        }
        for channel in open { channel.close(promise: nil) }
    }
}

/// Parses one request, checks the token, and writes the JSON-RPC reply.
///
/// State is only ever touched on the channel's event loop, which is why the
/// `@unchecked Sendable` conformance is safe.
private final class MCPRequestHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    /// A JSON-RPC call is small; anything larger is a mistake or an attack. The cap
    /// matters because an unauthenticated caller reaches this buffer.
    private static let maxBodyBytes = 8 * 1024 * 1024

    private let token: String
    private let handler: MCPHTTPServer.Handler

    /// The request being answered.
    private var work: Task<Void, Never>?
    /// Requests sent before the previous one was answered; answered in order.
    private var waiting: [(payload: Data, keepAlive: Bool, rejection: Rejection?)] = []
    private static let maxWaiting = 16
    private typealias Rejection = (status: HTTPResponseStatus, message: String)
    private var body: ByteBuffer?
    private var keepAlive = true
    /// Set as soon as the request is known to be refusable. The body is then
    /// discarded rather than buffered, so a caller without a token can never make
    /// this process hold their payload in memory.
    private var rejection: Rejection?

    init(token: String, handler: @escaping MCPHTTPServer.Handler) {
        self.token = token
        self.handler = handler
    }

    /// Nobody is left to read the answer, so the query stops and a prompt still waiting
    /// for approval goes away — approved later, it would run behind the client's back.
    func channelInactive(context: ChannelHandlerContext) {
        work?.cancel()
        work = nil
        waiting = []
        context.fireChannelInactive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            body = nil
            keepAlive = head.isKeepAlive
            rejection = refusal(for: head)
        case .body(var chunk):
            // Refused requests are drained, never accumulated.
            guard rejection == nil else { return }
            if body == nil { body = chunk } else { body!.writeBuffer(&chunk) }
            if body!.readableBytes > Self.maxBodyBytes {
                body = nil
                rejection = (.payloadTooLarge, "Request body is too large.")
            }
        case .end:
            let payload = body.map { Data($0.readableBytesView) } ?? Data()
            body = nil
            guard waiting.count < Self.maxWaiting else { return context.close(promise: nil) }
            waiting.append((payload, keepAlive, rejection))
            rejection = nil
            answerNext(channel: context.channel)
        }
    }

    private func answerNext(channel: Channel) {
        guard work == nil, !waiting.isEmpty else { return }
        let request = waiting.removeFirst()
        if let rejection = request.rejection {
            waiting = []
            // Never keep a refused connection alive.
            write(channel: channel, status: rejection.status,
                  body: Data(#"{"error":"\#(rejection.message)"}"#.utf8), close: true)
        } else {
            dispatch(channel: channel, payload: request.payload, keepAlive: request.keepAlive)
        }
    }

    /// Everything that can be judged from the request head alone.
    private func refusal(for head: HTTPRequestHead) -> (HTTPResponseStatus, String)? {
        // A browser always sends Origin on cross-origin fetches; a real MCP client
        // never does. Refusing it stops a malicious page from driving this server.
        if head.headers.contains(name: "Origin") {
            return (.forbidden, "Browser requests are not accepted.")
        }
        guard head.headers.first(name: "Authorization") == "Bearer \(token)" else {
            return (.unauthorized, "Missing or invalid bearer token.")
        }
        guard head.method == .POST else {
            return (.methodNotAllowed, "Use POST with a JSON-RPC body.")
        }
        return nil
    }

    private func dispatch(channel: Channel, payload: Data, keepAlive: Bool) {
        let handler = self.handler
        // A query can run for a while and the client may hang up meanwhile, so the
        // reply is written to the channel — a context is not valid across the hop.
        work = Task {
            let reply = await handler(payload)
            channel.eventLoop.execute {
                self.work = nil
                // A notification has no reply; acknowledge it with 202.
                self.write(channel: channel, status: reply == nil ? .accepted : .ok,
                           body: reply ?? Data(), close: !keepAlive)
                if keepAlive { self.answerNext(channel: channel) }
            }
        }
    }

    private func write(channel: Channel, status: HTTPResponseStatus, body: Data, close: Bool) {
        guard channel.isActive else { return }   // client hung up
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "application/json")
        headers.add(name: "Content-Length", value: String(body.count))
        if close { headers.add(name: "Connection", value: "close") }
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        channel.write(HTTPServerResponsePart.head(head), promise: nil)
        var buffer = channel.allocator.buffer(capacity: body.count)
        buffer.writeBytes(body)
        channel.write(HTTPServerResponsePart.body(.byteBuffer(buffer)), promise: nil)
        let done = channel.writeAndFlush(HTTPServerResponsePart.end(nil))
        if close { done.whenComplete { _ in channel.close(promise: nil) } }
    }
}
