import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

private func waitForLegacySocket(
    _ port: UInt16, _ wire: String, until deadline: ContinuousClock.Instant
) async throws -> HTTPReply {
    while ContinuousClock.now < deadline {
        do {
            let raw = try await exchange(port, wire)
            if !raw.isEmpty { return try HTTPReply(raw) }
        } catch let failure as PeerFailure where failure.description.hasPrefix("send:") { }
        try await Task.sleep(for: .milliseconds(25))
    }
    throw PeerFailure("the single-connection listener did not admit a new peer")
}

@Suite struct HTTPLegacyPostSSEWriteTimeoutTests {
    @Test func slowReaderWriteTimeoutDetachesWhileHandlerRemainsAddressable() async throws {
        let core = modernServer {
            $0.supportedVersions = [.v2025_11_25]
            $0.budgets.maxResponseBytes = 12 << 20
            $0.budgets.maxOutboundBytes = 16 << 20
        }
        let emit = Observation(false)
        let cancelled = Observation(false)
        let returned = Observation(false)
        let payload = String(repeating: "x", count: 8 << 20)
        try core.register(tool: ToolDefinition(name: "slow-reader")) { _, context in
            guard await observe(within: .seconds(5), { emit.current }) else {
                throw PeerFailure("large log was never released")
            }
            context.log(.error, .string(payload))
            do {
                try await Task.sleep(for: .seconds(20))
            } catch is CancellationError {
                cancelled.update { $0 = true }
                throw CancellationError()
            }
            returned.update { $0 = true }
            return .text("late response")
        }
        let limits = HTTPServerLimits(
            maxConnections: 1, maxActiveRequests: 2, responseWriteTimeout: .seconds(2),
            requestTimeout: .seconds(12), maxSSEEventBytes: 10 << 20,
            maxQueuedSSEBytes: 11 << 20, maxBufferedSSEBytes: 12 << 20
        )
        try await withHTTPServer(core, configuration: .init(limits: limits, enableLegacyPostSSE: true)) { port, _ in
            let session = try await readySession(port)
            let slow = try HTTPPeer(port: port, smallReceiveBuffer: true)
            defer { slow.disconnect() }
            let call = legacyRequest("tools/call", id: 2, params: #"{"name":"slow-reader","arguments":{}}"#)
            try await slow.write(legacyWire(port, call, session: session))

            let headEnd = Data("\r\n\r\n".utf8)
            let headDeadline = ContinuousClock.now + .seconds(3)
            var wire = Data()
            while wire.range(of: headEnd) == nil {
                wire.append(try #require(await slow.readSlice(until: headDeadline)))
                try #require(wire.count <= 16 << 10)
            }
            let boundary = try #require(wire.range(of: headEnd))
            let head = try StreamingHTTPHead(Data(wire[..<boundary.lowerBound]))
            try #require(head.status == 200)
            try #require(head.headers["content-type"]?.lowercased().hasPrefix("text/event-stream") == true)

            wire.removeSubrange(..<boundary.upperBound)
            let released = ContinuousClock.now
            emit.update { $0 = true }

            // Observe the beginning of the large SSE frame on real TCP, then stop draining its bytes.
            let framePrefix = Data("data:".utf8)
            let firstBytesDeadline = released + .seconds(4)
            while wire.range(of: framePrefix) == nil {
                wire.append(try #require(await slow.readSlice(until: firstBytesDeadline)))
                try #require(wire.count <= 16 << 10)
            }
            try #require(wire.count < payload.utf8.count)

            let ping = legacyWire(port, legacyRequest("ping", id: 3), session: session)
            let recovered = try await waitForLegacySocket(port, ping, until: released + .seconds(7))
            try #require(recovered.status == 200)
            #expect(recovered.headers["content-type"]?.lowercased().hasPrefix("text/event-stream") == true)
            #expect(released.duration(to: .now) >= .seconds(1))
            try #require(!cancelled.current)
            #expect(!returned.current)

            let cancel = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2}}"#
            let control = try await waitForLegacySocket(
                port, legacyWire(port, cancel, session: session), until: released + .seconds(9)
            )
            try #require(control.status == 202)
            #expect(control.body.isEmpty)
            try #require(await observe(within: .seconds(1)) { cancelled.current })
            #expect(!returned.current)
        }
    }
}
