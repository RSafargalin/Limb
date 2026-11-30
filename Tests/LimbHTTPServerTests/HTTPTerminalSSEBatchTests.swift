import Foundation
import LimbCore
@testable import LimbHTTPServer
import LimbServer
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

private let terminalText = String(repeating: "terminal", count: 75)

private enum ResponsePart: String, CaseIterable, Sendable {
    case head, body, end
}

private enum WriteAction: Sendable {
    case fail
    case failAfter(TimeAmount)
    case acknowledgeAfter(TimeAmount)
    case stall
}

private enum BatchGateEvent: Equatable, Sendable {
    case write(ResponsePart)
    case flush
    case acknowledged(ResponsePart)
    case closed
}

private final class TerminalBatchGate: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = HTTPServerResponsePart

    let events: Observation<[BatchGateEvent]>
    let actions: [ResponsePart: WriteAction]
    private var blocked: [ResponsePart: EventLoopPromise<Void>] = [:]
    private var discardSuffix = false

    init(events: Observation<[BatchGateEvent]>, actions: [ResponsePart: WriteAction]) {
        self.events = events
        self.actions = actions
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let part: ResponsePart
        switch unwrapOutboundIn(data) {
        case .head: part = .head
        case .body: part = .body
        case .end: part = .end
        }
        events.update { $0.append(.write(part)) }
        if discardSuffix {
            blocked[part] = promise
            return
        }
        guard let action = actions[part] else {
            context.write(data, promise: promise)
            return
        }
        let injected = PeerFailure("injected \(part.rawValue) write failure")
        switch action {
        case .fail:
            discardSuffix = true
            promise?.fail(injected)
        case .failAfter(let delay):
            discardSuffix = true
            blocked[part] = promise
            let gate = NIOLoopBound(self, eventLoop: context.eventLoop)
            context.eventLoop.scheduleTask(in: delay) {
                gate.value.blocked.removeValue(forKey: part)?.fail(injected)
            }
        case .acknowledgeAfter(let delay):
            // Pass the bytes through immediately and defer only the write acknowledgement.
            blocked[part] = promise
            context.write(data, promise: nil)
            let gate = NIOLoopBound(self, eventLoop: context.eventLoop)
            context.eventLoop.scheduleTask(in: delay) {
                guard let promise = gate.value.blocked.removeValue(forKey: part) else { return }
                gate.value.events.update { $0.append(.acknowledged(part)) }
                promise.succeed(())
            }
        case .stall:
            discardSuffix = true
            blocked[part] = promise
        }
    }

    func flush(context: ChannelHandlerContext) {
        events.update { $0.append(.flush) }
        context.flush()
    }

    func channelInactive(context: ChannelHandlerContext) {
        events.update { $0.append(.closed) }
        let abandoned = blocked
        blocked.removeAll()
        context.fireChannelInactive()
        for promise in abandoned.values {
            promise.fail(ChannelError.ioOnClosedChannel)
        }
    }
}

private struct TerminalBatchFixture: Sendable {
    let port: UInt16
    let events: Observation<[BatchGateEvent]>

    func send(to peer: StreamingHTTPPeer) async throws {
        let request = ModernHTTPPost(method: "tools/call", params: ["name": "terminal"], meta: ["progressToken": 0])
        try await peer.write(request.wire(port: port))
    }

    func checkRecovery() async throws {
        let peer = try StreamingHTTPPeer(port: port)
        try await send(to: peer)
        let head = try await peer.head()
        try #require(head.status == 200)
        let terminal = try #require(await peer.next())
        #expect(try wireText(wireResult(terminal)) == terminalText)
        try await peer.checkEnd()
    }
}

private func withTerminalBatchFixture(
    limits: HTTPServerLimits = .init(
        maxActiveRequests: 1, maxSSEEventBytes: 1024, maxQueuedSSEBytes: 1024, maxBufferedSSEBytes: 1024
    ),
    actions: [ResponsePart: WriteAction] = [:],
    acceptedAgo: TimeAmount = .nanoseconds(0),
    largeResponseBytes: Int? = nil,
    _ run: (TerminalBatchFixture) async throws -> Void
) async throws {
    let core = modernServer {
        if let largeResponseBytes {
            $0.budgets.maxResponseBytes = largeResponseBytes + (4 << 20)
            $0.budgets.maxOutboundBytes = largeResponseBytes + (8 << 20)
        }
    }
    try core.register(tool: ToolDefinition(name: "terminal")) { _, _ in .text(terminalText) }
    if let largeResponseBytes {
        try core.register(tool: ToolDefinition(name: "terminal-large")) { _, _ in
            .text(String(repeating: "x", count: largeResponseBytes))
        }
    }
    let configuration = HTTPServerConfiguration(limits: limits)
    let resources = HTTPResources(limits: limits)
    let events = Observation<[BatchGateEvent]>([])
    let connected = Observation(false)
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    defer { group.shutdownGracefully { _ in } }
    let bootstrap = ServerBootstrap(group: group)
    if largeResponseBytes != nil {
        bootstrap.childChannelOption(ChannelOptions.socketOption(.so_sndbuf), value: 32 << 10)
    }
    let listener = try await bootstrap
        .childChannelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                let headerGate = HTTPHeaderGate(limits: limits)
                var first = false
                connected.update {
                    first = !$0
                    $0 = true
                }
                let gate = TerminalBatchGate(events: first ? events : Observation([]), actions: first ? actions : [:])
                try channel.pipeline.syncOperations.addHandlers(
                    HTTPResponseEncoder(), gate, headerGate, ByteToMessageHandler(HTTPRequestDecoder()),
                    HTTPExchangeHandler(
                        server: core, configuration: configuration, resources: resources,
                        acceptedAt: .now() - (first ? acceptedAgo : .nanoseconds(0)), headerGate: headerGate
                    )
                )
            }
        }
        .bind(host: "127.0.0.1", port: 0).get()
    defer { listener.close(promise: nil) }
    let port = try #require(listener.localAddress?.port.flatMap(UInt16.init(exactly:)))
    try await run(TerminalBatchFixture(port: port, events: events))
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct HTTPTerminalSSEBatchTests {
    @Test func terminalOnlySSEUsesOneFlush() async throws {
        try await withTerminalBatchFixture { fixture in
            let peer = try StreamingHTTPPeer(port: fixture.port)
            try await fixture.send(to: peer)
            let head = try await peer.head()
            head.checkSSE()
            #expect(head.headers["transfer-encoding"]?.lowercased() == "chunked")
            let terminal = try #require(await peer.next())
            #expect(try wireText(wireResult(terminal)) == terminalText)
            try await peer.checkEnd()
            try #require(await observe { fixture.events.current.contains(.closed) })
            #expect(fixture.events.current == [.write(.head), .write(.body), .write(.end), .flush, .closed])
        }
    }

    @Test(arguments: ResponsePart.allCases)
    fileprivate func synchronousWriteFailureStopsFurtherSubmissions(_ failed: ResponsePart) async throws {
        try await withTerminalBatchFixture(actions: [failed: .fail]) { fixture in
            let peer = try StreamingHTTPPeer(port: fixture.port)
            try await fixture.send(to: peer)
            try #require(await observe { fixture.events.current.contains(.closed) })
            let writes = fixture.events.current.filter { $0 != .flush && $0 != .closed }
            let attempted = ResponsePart.allCases.prefix(through: try #require(ResponsePart.allCases.firstIndex(of: failed)))
            #expect(writes == attempted.map(BatchGateEvent.write))
            try await fixture.checkRecovery()
        }
    }

    @Test(arguments: [false, true])
    func delayedBodyFailureOrDisconnectLeavesOnlyHeadAndReleasesQuota(_ disconnect: Bool) async throws {
        let action: WriteAction = disconnect ? .stall : .failAfter(.milliseconds(300))
        try await withTerminalBatchFixture(actions: [.body: action]) { fixture in
            let peer = try StreamingHTTPPeer(port: fixture.port)
            try await fixture.send(to: peer)
            try await peer.head().checkSSE()
            try #require(await observe { fixture.events.current.contains(.write(.body)) })
            if disconnect { peer.disconnect() }
            try #require(await observe { fixture.events.current.contains(.closed) })
            if !disconnect {
                try await peer.checkForcedSSEEnd()
                await #expect(throws: PeerFailure.self) { try await peer.checkEnd() }
            }
            try await fixture.checkRecovery()
        }
    }

    @Test(arguments: [false, true])
    func failedOrStalledEndLeavesTerminalEventAndReleasesQuota(_ stall: Bool) async throws {
        let action: WriteAction = stall ? .stall : .failAfter(.milliseconds(250))
        let limits = HTTPServerLimits(
            maxActiveRequests: 1, responseWriteTimeout: .milliseconds(800), requestTimeout: .seconds(6),
            maxSSEEventBytes: 1024, maxQueuedSSEBytes: 1024, maxBufferedSSEBytes: 1024
        )
        try await withTerminalBatchFixture(limits: limits, actions: [.end: action]) { fixture in
            let peer = try StreamingHTTPPeer(port: fixture.port)
            try await fixture.send(to: peer)
            try await peer.head().checkSSE()
            let terminal = try #require(await peer.next())
            #expect(try wireText(wireResult(terminal)) == terminalText)
            try #require(await observe(within: .seconds(2)) { fixture.events.current.contains(.closed) })
            #expect(fixture.events.current.contains(.write(.end)))
            try await peer.checkForcedSSEEnd()
            await #expect(throws: PeerFailure.self) { try await peer.checkEnd() }
            try await fixture.checkRecovery()
        }
    }

    @Test func partialTerminalBodyTimesOutWithRealTCPBackpressure() async throws {
        let responseBytes = 8 << 20
        // The 600-byte recovery result fits only after the large event releases its reservation.
        let sseBudget = responseBytes + 512
        let limits = HTTPServerLimits(
            maxActiveRequests: 1, responseWriteTimeout: .seconds(2), requestTimeout: .seconds(18),
            maxSSEEventBytes: sseBudget, maxQueuedSSEBytes: sseBudget, maxBufferedSSEBytes: sseBudget
        )
        try await withTerminalBatchFixture(limits: limits, largeResponseBytes: responseBytes) { fixture in
            let slow = try HTTPPeer(port: fixture.port, smallReceiveBuffer: true)
            let request = ModernHTTPPost(
                method: "tools/call", params: ["name": "terminal-large"], meta: ["progressToken": 0]
            )
            try await slow.write(request.wire(port: fixture.port))

            let prefixDeadline = ContinuousClock.now + .seconds(10)
            let headEnd = Data("\r\n\r\n".utf8)
            let framePrefix = Data("data: ".utf8)
            var prefix = Data()
            while prefix.range(of: framePrefix) == nil {
                prefix.append(try #require(await slow.readSlice(until: prefixDeadline)))
                try #require(prefix.count <= 16 << 10)
            }
            let boundary = try #require(prefix.range(of: headEnd))
            let head = try StreamingHTTPHead(Data(prefix[..<boundary.lowerBound]))
            head.checkSSE()
            #expect(head.headers["transfer-encoding"]?.lowercased() == "chunked")

            // Keep the socket open without draining the body until the server closes its side.
            try #require(await observe(within: .seconds(6)) { fixture.events.current.contains(.closed) })
            try await fixture.checkRecovery()

            let bodyPrefixBytes = prefix.distance(from: boundary.upperBound, to: prefix.endIndex)
            let remainder = try await slow.readToClose(within: .seconds(6), limit: responseBytes)
            #expect(bodyPrefixBytes + remainder.count < responseBytes)
        }
    }

    @Test func successfulPartsRestartTheNextWriteTimeout() async throws {
        let limits = HTTPServerLimits(maxActiveRequests: 1, responseWriteTimeout: .milliseconds(550), requestTimeout: .seconds(5))
        try await withTerminalBatchFixture(limits: limits, actions: [
            .head: .acknowledgeAfter(.milliseconds(350)),
            .body: .acknowledgeAfter(.milliseconds(700)),
            .end: .acknowledgeAfter(.milliseconds(1050)),
        ]) { fixture in
            let peer = try StreamingHTTPPeer(port: fixture.port)
            try await fixture.send(to: peer)
            try await peer.head().checkSSE()
            let terminal = try #require(await peer.next())
            #expect(try wireText(wireResult(terminal)) == terminalText)
            try await peer.checkEnd()
            try #require(await observe { fixture.events.current.contains(.closed) })
            let acknowledgements = fixture.events.current.filter {
                if case .acknowledged = $0 { return true }
                return false
            }
            #expect(acknowledgements == ResponsePart.allCases.map(BatchGateEvent.acknowledged))
            try await fixture.checkRecovery()
        }
    }

    @Test func earlyEndAcknowledgementWaitsForThePrecedingParts() async throws {
        let limits = HTTPServerLimits(maxActiveRequests: 1, responseWriteTimeout: .milliseconds(400), requestTimeout: .seconds(5))
        try await withTerminalBatchFixture(limits: limits, actions: [
            .head: .acknowledgeAfter(.milliseconds(200)),
            .body: .acknowledgeAfter(.milliseconds(450)),
            .end: .acknowledgeAfter(.milliseconds(75)),
        ]) { fixture in
            let peer = try StreamingHTTPPeer(port: fixture.port)
            try await fixture.send(to: peer)
            let head = try await peer.head()
            try #require(head.status == 200)
            let terminal = try #require(await peer.next())
            #expect(try wireText(wireResult(terminal)) == terminalText)
            try await peer.checkEnd()
            try #require(await observe { fixture.events.current.contains(.closed) })
            #expect(fixture.events.current.suffix(4) == [
                .acknowledged(.end), .acknowledged(.head), .acknowledged(.body), .closed,
            ])
            try await fixture.checkRecovery()
        }
    }

    @Test func earlyAcknowledgementsDoNotRenewTheOutstandingHeadTimeout() async throws {
        let limits = HTTPServerLimits(maxActiveRequests: 1, responseWriteTimeout: .milliseconds(700), requestTimeout: .seconds(5))
        try await withTerminalBatchFixture(limits: limits, actions: [
            .head: .acknowledgeAfter(.milliseconds(950)),
            .body: .acknowledgeAfter(.milliseconds(100)),
            .end: .acknowledgeAfter(.milliseconds(450)),
        ]) { fixture in
            let peer = try StreamingHTTPPeer(port: fixture.port)
            try await fixture.send(to: peer)
            try #require(await observe { fixture.events.current.contains(.closed) })
            #expect(fixture.events.current.suffix(3) == [.acknowledged(.body), .acknowledged(.end), .closed])
            #expect(!fixture.events.current.contains(.acknowledged(.head)))
            try await fixture.checkRecovery()
        }
    }

    @Test func acceptedAtCapsTheBodyWriteTimeout() async throws {
        let limits = HTTPServerLimits(maxActiveRequests: 1, responseWriteTimeout: .seconds(2), requestTimeout: .seconds(3))
        try await withTerminalBatchFixture(limits: limits, actions: [
            .head: .acknowledgeAfter(.milliseconds(500)), .body: .stall,
        ], acceptedAgo: .milliseconds(1900)) { fixture in
            let peer = try StreamingHTTPPeer(port: fixture.port)
            try await fixture.send(to: peer)
            try await peer.head().checkSSE()
            try #require(await observe(within: .milliseconds(1600)) { fixture.events.current.contains(.closed) })
            try await peer.checkForcedSSEEnd()
            await #expect(throws: PeerFailure.self) { try await peer.checkEnd() }
            try await fixture.checkRecovery()
        }
    }
}
