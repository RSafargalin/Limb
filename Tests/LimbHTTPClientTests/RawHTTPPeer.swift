import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient
import NIOCore
import NIOPosix
import Synchronization
import Testing

struct HTTPFixtureError: Error {
    let detail: String
    init(_ detail: String) { self.detail = detail }
}

struct RecordedPost: Sendable {
    let connection: Int
    let requestLine: String
    let headers: [String: String]
    let body: JSONValue
    let receivedAt: ContinuousClock.Instant

    var id: JSONValue { body["id"] ?? .null }
    var method: String { body["method"]?.stringValue ?? "" }
    var params: JSONValue { body["params"] ?? .null }

    func result(_ value: JSONValue, id override: JSONValue? = nil) -> String {
        let body: JSONValue = ["jsonrpc": "2.0", "id": override ?? id, "result": value]
        return body.description
    }

    func error(_ code: Int, _ message: String, data: JSONValue, id override: JSONValue? = nil) -> String {
        let body: JSONValue = [
            "jsonrpc": "2.0", "id": override ?? id,
            "error": ["code": .number(JSONNumber(Int64(code))), "message": .string(message), "data": data],
        ]
        return body.description
    }
}

struct RawReply: Sendable {
    let bytes: [UInt8]
    var closes = false
    var delay: TimeAmount?

    init(_ wire: String, closes: Bool = false) {
        bytes = Array(wire.utf8)
        self.closes = closes
    }

    init(bytes: [UInt8], closes: Bool) {
        self.bytes = bytes
        self.closes = closes
    }

    static func fixed(
        _ body: String = "", status: Int = 200,
        media: String = "application/json", fields: [String] = []
    ) -> Self {
        let head = [
            "HTTP/1.1 \(status) fixture", "Content-Type: \(media)", "Content-Length: \(body.utf8.count)",
        ] + fields
        return Self(head.joined(separator: "\r\n") + "\r\n\r\n" + body)
    }

    static func stream(_ body: String = "", end: Bool = false) -> Self {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: Text/Event-Stream; charset=utf-8\r\nTransfer-Encoding: chunked\r\n\r\n"
        let chunk = body.isEmpty ? "" : "\(String(body.utf8.count, radix: 16))\r\n\(body)\r\n"
        return Self(head + chunk + (end ? "0\r\n\r\n" : ""), closes: false)
    }

    static func fragmentedSSE(
        _ body: String, fields: [String] = [], end: Bool = false, closes: Bool = false
    ) -> Self {
        let head = [
            "HTTP/1.1 200 OK", "Content-Type: text/event-stream", "Transfer-Encoding: chunked",
        ] + fields
        var bytes = Array((head.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        for byte in body.utf8 {
            bytes += [49, 13, 10, byte, 13, 10]
        }
        if end { bytes += Array("0\r\n\r\n".utf8) }
        return Self(bytes: bytes, closes: closes)
    }

    static var lost: Self { Self(bytes: [], closes: true) }
}

final class RawHTTPPeer: Sendable {
    private struct State {
        var posts: [RecordedPost] = []
        var live: [Int: any Channel] = [:]
        var written: Set<JSONValue> = []
        var next = 0
        var receivedByteCount = 0
    }

    private let state = Mutex(State())
    private let route: @Sendable (RecordedPost, Int) -> RawReply

    init(route: @escaping @Sendable (RecordedPost, Int) -> RawReply) { self.route = route }

    var posts: [RecordedPost] { state.withLock { $0.posts } }
    var openConnections: Set<Int> { state.withLock { Set($0.live.keys) } }
    var acceptedConnectionCount: Int { state.withLock { $0.next } }
    var receivedByteCount: Int { state.withLock { $0.receivedByteCount } }

    fileprivate func receivedBytes(_ count: Int) {
        state.withLock { $0.receivedByteCount += count }
    }

    #if canImport(Darwin)
    func resetConnection(_ id: Int) async throws {
        guard let channel = state.withLock({ $0.live[id] }),
              let socket = channel as? any SocketOptionProvider else {
            throw HTTPFixtureError("No active socket for connection \(id)")
        }
        try await socket.setSoLinger(NIOLinger(l_onoff: 1, l_linger: 0)).get()
        try await channel.close().get()
    }
    #endif

    func wrote(_ id: JSONValue) { state.withLock { _ = $0.written.insert(id) } }
    func hasWritten(_ id: JSONValue) -> Bool { state.withLock { $0.written.contains(id) } }

    func send(_ reply: RawReply, on request: RecordedPost) async throws {
        guard let channel = state.withLock({ $0.live[request.connection] }) else {
            throw HTTPFixtureError("No active socket for connection \(request.connection)")
        }
        var buffer = channel.allocator.buffer(capacity: reply.bytes.count)
        buffer.writeBytes(reply.bytes)
        try await channel.writeAndFlush(buffer).get()
        if reply.closes {
            do {
                try await channel.close().get()
            } catch ChannelError.alreadyClosed {
                // The remote endpoint closed after the successful flush.
            }
        }
    }

    func opened(_ channel: any Channel) -> Int {
        state.withLock {
            let id = $0.next
            $0.next += 1
            $0.live[id] = channel
            return id
        }
    }

    func closed(_ id: Int) { state.withLock { _ = $0.live.removeValue(forKey: id) } }

    func answer(_ request: RecordedPost) -> RawReply {
        let number = state.withLock {
            $0.posts.append(request)
            return $0.posts.lazy.filter { $0.method == request.method }.count
        }
        return route(request, number)
    }

    func listen() async throws -> any Channel {
        try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(RawPeerHandler(peer: self))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
    }
}

private final class RawPeerHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let peer: RawHTTPPeer
    private var bytes = Data()
    private var connection: Int?

    init(peer: RawHTTPPeer) { self.peer = peer }

    func channelActive(context: ChannelHandlerContext) {
        connection = peer.opened(context.channel)
        context.fireChannelActive()
    }

    func channelInactive(context: ChannelHandlerContext) {
        if let connection { peer.closed(connection) }
        context.fireChannelInactive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let incoming = unwrapInboundIn(data)
        peer.receivedBytes(incoming.readableBytes)
        bytes.append(contentsOf: incoming.readableBytesView)
        do {
            while let post = try readPost() {
                let reply = peer.answer(post)
                if reply.bytes.isEmpty {
                    if reply.closes { context.close(promise: nil) }
                } else {
                    var buffer = context.channel.allocator.buffer(capacity: reply.bytes.count)
                    buffer.writeBytes(reply.bytes)
                    let channel = context.channel
                    let flushed = channel.eventLoop.makePromise(of: Void.self)
                    let id = post.id
                    flushed.futureResult.whenSuccess { [peer] in peer.wrote(id) }
                    if reply.closes {
                        flushed.futureResult.whenComplete { _ in channel.close(promise: nil) }
                    }
                    if let delay = reply.delay {
                        let response = buffer
                        channel.eventLoop.scheduleTask(in: delay) {
                            channel.writeAndFlush(response, promise: flushed)
                        }
                    } else {
                        channel.writeAndFlush(buffer, promise: flushed)
                    }
                }
            }
        } catch {
            Issue.record("Invalid request from HTTP client: \(error)")
            context.close(promise: nil)
        }
    }

    private func readPost() throws -> RecordedPost? {
        guard let end = bytes.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: bytes[..<end.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, let connection else {
            throw HTTPFixtureError("No request line or active connection")
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw HTTPFixtureError("Malformed header") }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = headers["content-length"].flatMap(Int.init) ?? 0
        guard length >= 0 else { throw HTTPFixtureError("Negative content length") }
        let bodyEnd = end.upperBound + length
        guard bytes.count >= bodyEnd else { return nil }
        let body = length == 0 ? JSONValue.null : try JSON.parse(String(decoding: bytes[end.upperBound..<bodyEnd], as: UTF8.self))
        bytes = Data(bytes.dropFirst(bodyEnd))
        return RecordedPost(connection: connection, requestLine: requestLine, headers: headers, body: body, receivedAt: .now)
    }
}

let modernDiscovery: JSONValue = [
    "resultType": "complete", "supportedVersions": ["2026-07-28"],
    "ttlMs": 0, "cacheScope": "private", "capabilities": ["tools": [:], "resources": [:], "prompts": [:]],
    "_meta": ["io.modelcontextprotocol/serverInfo": ["name": "raw-s3-peer", "version": "1"]],
]

let emptyTools: JSONValue = ["resultType": "complete", "ttlMs": 0, "cacheScope": "private", "tools": []]

func withRawPeer(
    route: @escaping @Sendable (RecordedPost, Int) -> RawReply,
    run: (RawHTTPPeer, URL) async throws -> Void
) async throws {
    let peer = RawHTTPPeer(route: route)
    let channel = try await peer.listen()
    do {
        let port = try #require(channel.localAddress?.port)
        let endpoint = try #require(URL(string: "http://127.0.0.1:\(port)/mcp?route=fixture"))
        try await run(peer, endpoint)
    } catch {
        try? await channel.close().get()
        throw error
    }
    try await channel.close().get()
}

func withClient(
    _ url: URL, options: HTTPClientOptions = .init(timeout: .seconds(3)),
    run: (Client) async throws -> Void
) async throws {
    let client = try await Client.connect(http: .init(url), options: options)
    do { try await run(client) }
    catch {
        await client.close()
        throw error
    }
    await client.close()
}

func waitForPeer(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !predicate() {
        guard ContinuousClock.now < deadline else { throw HTTPFixtureError("Expected peer observation did not occur") }
        try await Task.sleep(for: .milliseconds(5))
    }
}
