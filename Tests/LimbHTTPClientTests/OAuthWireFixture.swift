import Foundation
import NIOCore
import NIOPosix
import Synchronization

struct OAuthWireRequest: Sendable {
    let method: String
    let target: String
    let headers: [String: String]
    let body: String

    var form: [URLQueryItem] {
        var components = URLComponents()
        components.percentEncodedQuery = body.replacingOccurrences(of: "+", with: "%20")
        return components.queryItems ?? []
    }
}

final class OAuthWirePeer: Sendable {
    private let observations = Mutex<[OAuthWireRequest]>([])
    private let route: @Sendable (OAuthWireRequest) async -> RawReply

    init(_ route: @escaping @Sendable (OAuthWireRequest) async -> RawReply) {
        self.route = route
    }

    var requests: [OAuthWireRequest] { observations.withLock { $0 } }

    func listen() async throws -> any Channel {
        try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(OAuthWireHandler(peer: self))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
    }

    func respond(_ request: OAuthWireRequest, channel: any Channel) {
        observations.withLock { $0.append(request) }
        Task {
            let reply = await route(request)
            if !reply.bytes.isEmpty {
                var bytes = Data(reply.bytes)
                if let statusLineEnd = bytes.range(of: Data("\r\n".utf8)) {
                    bytes.insert(contentsOf: "Connection: close\r\n".utf8, at: statusLineEnd.upperBound)
                }
                var buffer = channel.allocator.buffer(capacity: bytes.count)
                buffer.writeBytes(bytes)
                try? await channel.writeAndFlush(buffer).get()
            }
            try? await channel.close().get()
        }
    }
}

private final class OAuthWireHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    let peer: OAuthWirePeer
    var pending = Data()
    var dispatched = false

    init(peer: OAuthWirePeer) { self.peer = peer }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !dispatched else { return }
        pending.append(contentsOf: unwrapInboundIn(data).readableBytesView)
        guard let end = pending.range(of: Data("\r\n\r\n".utf8)) else { return }
        let lines = String(decoding: pending[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count == 3 else {
            context.close(promise: nil)
            return
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else {
                context.close(promise: nil)
                return
            }
            headers[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces)
        }
        let length = headers["content-length"].flatMap(Int.init) ?? 0
        guard (0...1_048_576).contains(length) else {
            context.close(promise: nil)
            return
        }
        let bodyEnd = end.upperBound + length
        guard pending.count >= bodyEnd else { return }
        dispatched = true
        peer.respond(.init(
            method: String(first[0]), target: String(first[1]), headers: headers,
            body: String(decoding: pending[end.upperBound..<bodyEnd], as: UTF8.self)
        ), channel: context.channel)
    }
}
