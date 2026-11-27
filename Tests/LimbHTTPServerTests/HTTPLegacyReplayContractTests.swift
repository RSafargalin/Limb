import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

private struct ReplayEvent {
    let id: String
    let data: String
    let retry: String?

    func json() throws -> Any {
        try JSONSerialization.jsonObject(with: Data(data.utf8))
    }

    func object() throws -> [String: Any] {
        let object = try #require(json() as? [String: Any])
        #expect(object["jsonrpc"] as? String == "2.0")
        return object
    }
}

/// Uses the real TCP peer. Preserve blank data frames and explicit event IDs,
/// which the shared JSON-only streaming fixture intentionally doesn't expose.
private final class ReplayPeer {
    private let tcp: HTTPPeer
    private var wire = Data()
    private var body = ""
    private var bytesRead = 0
    private var response: StreamingHTTPHead?
    private var eof = false
    private var chunkEnd = false
    private static let crlf = Data("\r\n".utf8)
    private static let headEnd = Data("\r\n\r\n".utf8)

    init(_ port: UInt16) throws { tcp = try HTTPPeer(port: port) }

    func write(_ request: String) async throws { try await tcp.write(request) }
    func reset() throws { try tcp.resetConnection() }

    func awaitSocketClose() async throws {
        _ = try await tcp.readToClose(within: .seconds(4))
    }

    func head() async throws -> StreamingHTTPHead {
        let deadline = ContinuousClock.now + .seconds(4)
        while response == nil, !eof { try await read(deadline) }
        return try #require(response)
    }

    func next(within timeout: Duration = .seconds(4)) async throws -> ReplayEvent? {
        let deadline = ContinuousClock.now + timeout
        while true {
            while let boundary = body.range(of: "\n\n") {
                let lines = body[..<boundary.lowerBound].split(separator: "\n")
                body.removeSubrange(..<boundary.upperBound)
                var id: String?
                var retry: String?
                var data: [String] = []
                for line in lines where !line.hasPrefix(":") {
                    let fields = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                    let raw = fields.count == 2 ? fields[1] : ""
                    let value = String(raw.first == " " ? raw.dropFirst() : raw)
                    switch fields[0] {
                    case "id":
                        try #require(id == nil)
                        id = value
                    case "data": data.append(value)
                    case "retry": retry = value
                    default: continue
                    }
                }
                if data.isEmpty, id == nil { continue }
                let cursor = try #require(id)
                try #require(!cursor.isEmpty && cursor.utf8.allSatisfy { (0x21...0x7e).contains($0) })
                try #require(!data.isEmpty, "an ID must accompany a data field")
                return ReplayEvent(id: cursor, data: data.joined(separator: "\n"), retry: retry)
            }
            if eof || chunkEnd {
                try #require(body.isEmpty && wire.isEmpty, "incomplete HTTP or SSE framing")
                return nil
            }
            try await read(deadline)
        }
    }

    func prime() async throws -> String {
        let event = try #require(await next())
        #expect(event.data.isEmpty)
        let retry = try #require(event.retry.flatMap(Int.init))
        #expect(retry >= 0)
        return event.id
    }

    private func read(_ deadline: ContinuousClock.Instant) async throws {
        guard let bytes = try await tcp.readSlice(until: deadline) else {
            eof = true
            if response?.headers["transfer-encoding"]?.lowercased() == "chunked" {
                try #require(chunkEnd, "EOF before terminal HTTP chunk")
            }
            return
        }
        bytesRead += bytes.count
        try #require(bytesRead <= (256 << 10))
        wire.append(bytes)
        if response == nil {
            guard let boundary = wire.range(of: Self.headEnd) else { return }
            response = try StreamingHTTPHead(Data(wire[..<boundary.lowerBound]))
            wire.removeSubrange(..<boundary.upperBound)
        }
        guard response?.status == 200 else { return }
        if response?.headers["transfer-encoding"]?.lowercased() == "chunked" {
            while let boundary = wire.range(of: Self.crlf) {
                let line = String(decoding: wire[..<boundary.lowerBound], as: UTF8.self)
                let size = try #require(Int(line, radix: 16))
                try #require((0...(256 << 10)).contains(size))
                let start = boundary.upperBound
                guard wire.endIndex - start >= size + 2 else { return }
                let end = start + size
                let separatorEnd = end + Self.crlf.count
                try #require(wire[end..<separatorEnd] == Self.crlf)
                appendBody(wire[start..<end])
                wire.removeSubrange(..<separatorEnd)
                if size == 0 {
                    chunkEnd = true
                    return
                }
            }
        } else {
            appendBody(wire)
            wire.removeAll()
        }
    }

    private func appendBody(_ bytes: Data) {
        // All replay fixtures deliberately use ASCII data, including JSON strings.
        body += String(decoding: bytes, as: UTF8.self)
        body = body.replacingOccurrences(of: "\r\n", with: "\n")
    }
}

private struct ReplaySession {
    let port: UInt16
    let id: String
    let version: String
    let path: String

    static func open(_ port: UInt16, _ version: String, path: String = "/mcp") async throws -> Self {
        let initWire = request(port, path, legacyInitialize(offer: version))
        let reply = try await HTTPReply(exchange(port, initWire))
        let result = try legacyResult(reply, id: 1)
        try #require(result["protocolVersion"] as? String == version)
        let id = try #require(reply.headers["mcp-session-id"])
        let session = Self(port: port, id: id, version: version, path: path)
        let ack = try await session.exchangeRequest(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        try #require(ack.status == 202 && ack.body.isEmpty)
        return session
    }

    func wire(_ body: String = "", method: String = "POST", cursor: String? = nil, on path: String? = nil) -> String {
        var fields: [(String, String)] = []
        if method == "GET" { fields.append(("Accept", "text/event-stream")) }
        if let cursor { fields.append(("Last-Event-ID", cursor)) }
        return Self.request(port, path ?? self.path, body, method: method, id: id, version: version, fields: fields)
    }

    func exchangeRequest(_ body: String = "", method: String = "POST", cursor: String? = nil) async throws -> HTTPReply {
        try await HTTPReply(exchange(port, wire(body, method: method, cursor: cursor)))
    }

    func openSSE(_ body: String = "", method: String = "POST", cursor: String? = nil) async throws -> ReplayPeer {
        let peer = try ReplayPeer(port)
        try await peer.write(wire(body, method: method, cursor: cursor))
        let head = try await peer.head()
        try #require(head.status == 200)
        try #require(head.headers["content-type"]?.hasPrefix("text/event-stream") == true)
        #expect(head.headers["mcp-session-id"] == nil)
        return peer
    }

    func requireNoDuplicate(after cursor: String) async throws {
        let peer = try ReplayPeer(port)
        try await peer.write(wire(method: "GET", cursor: cursor))
        let head = try await peer.head()
        if head.status == 204 {
            #expect(head.headers["content-length"].flatMap(Int.init) ?? 0 == 0)
        } else {
            try #require(head.status == 200)
            #expect(head.headers["content-type"]?.hasPrefix("text/event-stream") == true)
            try #expect(await peer.next() == nil)
        }
    }

    private static func request(
        _ port: UInt16, _ path: String, _ body: String, method: String = "POST",
        id: String? = nil, version: String? = nil, fields: [(String, String)] = []
    ) -> String {
        legacyWire(port, body, verb: method, session: id, version: version, fields: fields)
            .replacingOccurrences(of: "\(method) /mcp HTTP/1.1\r\n", with: "\(method) \(path) HTTP/1.1\r\n", range: nil)
    }
}

private func replayServer() -> Server {
    modernServer {
        $0.supportedVersions = [.v2025_03_26, .v2025_06_18, .v2025_11_25, .v2026_07_28]
    }
}

private func replayConfiguration(
    path: String = "/mcp", limits: HTTPServerLimits = .init(), post: Bool = true, background: Bool = false
) -> HTTPServerConfiguration {
    var configuration = HTTPServerConfiguration(path: path, limits: limits, enableLegacyPostSSE: post)
    configuration.enableLegacyBackgroundSSE = background
    configuration.enableLegacyReplay = true
    return configuration
}

private func replayCall(_ id: Int, marker: String = "held") -> String {
    legacyRequest("tools/call", id: id, params:
        #"{"name":"replay-fixture","arguments":{"marker":"\#(marker)"},"_meta":{"progressToken":"\#(marker)"}}"#)
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct HTTPLegacyReplayContractTests {
    @Test(arguments: ["2025-03-26", "2025-06-18", "2025-11-25"])
    func reconnectReplaysOnlyTheSelectedPostAndDoesNotInvokeTheToolAgain(_ version: String) async throws {
        let core = replayServer()
        let releases = Observation<Set<String>>([])
        let calls = Observation<[String: Int]>([:])
        try core.register(tool: ToolDefinition(name: "replay-fixture")) { arguments, context in
            let marker = arguments["marker"]?.stringValue ?? "missing"
            calls.update { $0[marker, default: 0] += 1 }
            guard await observe(within: .seconds(12), { releases.current.contains(marker) }) else {
                throw PeerFailure("POST result gate expired")
            }
            try Task.checkCancellation()
            context.progress(1)
            context.progress(2)
            return .text(marker)
        }
        let path = "/replay-endpoint"
        try await withHTTPServer(core, configuration: replayConfiguration(path: path)) { port, _ in
            defer { releases.update { $0.formUnion(["held", "sibling"]) } }
            let session = try await ReplaySession.open(port, version, path: path)
            let foreign = try await ReplaySession.open(port, version, path: path)
            let first = try await session.openSSE(replayCall(2))
            let initial = try await first.prime()
            let sibling = try await session.openSSE(replayCall(3, marker: "sibling"))
            let siblingInitial = try await sibling.prime()
            #expect(initial != siblingInitial)
            try #require(await observe { calls.current == ["held": 1, "sibling": 1] })
            try first.reset()

            let foreignCursor = try await foreign.exchangeRequest(method: "GET", cursor: initial)
            #expect(foreignCursor.status == 400)
            let wrongPath = try await HTTPReply(exchange(port, session.wire(method: "GET", cursor: initial, on: "/mcp")))
            #expect(wrongPath.status == 404)
            let otherVersion = version == "2025-11-25" ? "2025-06-18" : "2025-11-25"
            let versionMismatch = session.wire(method: "GET", cursor: initial)
                .replacingOccurrences(of: "MCP-Protocol-Version: \(version)", with: "MCP-Protocol-Version: \(otherVersion)")
            let invalidVersion = try await HTTPReply(exchange(port, versionMismatch))
            #expect(invalidVersion.status == 400)
            let malformed = try await session.exchangeRequest(method: "GET", cursor: "malformed?!")
            #expect(malformed.status == 400)
            let ordinaryGET = try await session.exchangeRequest(method: "GET")
            #expect(ordinaryGET.status == 405)

            // Finish the other stream while the selected stream has no writer.
            releases.update { _ = $0.insert("sibling") }
            let siblingIDs = try await checkReply(sibling, initial: siblingInitial, id: 3, marker: "sibling")
            releases.update { _ = $0.insert("held") }
            let resumed = try await session.openSSE(method: "GET", cursor: initial)
            let selectedIDs = try await checkReply(resumed, initial: initial, id: 2, marker: "held")
            #expect(Set(siblingIDs).isDisjoint(with: selectedIDs))
            let terminalID = try #require(selectedIDs.last)
            try await session.requireNoDuplicate(after: terminalID)
            let retained = try await session.openSSE(method: "GET", cursor: initial)
            let retainedIDs = try await checkReply(retained, initial: initial, id: 2, marker: "held")
            #expect(retainedIDs == selectedIDs)
            #expect(calls.current == ["held": 1, "sibling": 1])

            let deleted = try await session.exchangeRequest(method: "DELETE")
            #expect(deleted.status == 204)
            let retired = try await session.exchangeRequest(method: "GET", cursor: initial)
            #expect(retired.status == 404)
        }
    }

    private func checkReply(_ peer: ReplayPeer, initial: String, id: Int, marker: String) async throws -> [String] {
        var ids = [initial]
        for number in [1, 2] {
            let event = try #require(await peer.next())
            let object = try event.object()
            #expect(object["method"] as? String == "notifications/progress")
            let params = try #require(object["params"] as? [String: Any])
            #expect(params["progressToken"] as? String == marker)
            #expect(params["progress"] as? Int == number)
            ids.append(event.id)
        }
        let event = try #require(await peer.next())
        let result = try wireResult(event.object(), id: id)
        #expect(try wireText(result) == marker)
        ids.append(event.id)
        try #expect(await peer.next() == nil)
        #expect(Set(ids).count == ids.count)
        return ids
    }
}

extension HTTPLegacyReplayContractTests {
    @Test func disablesReplayByDefaultAndLeavesUnaryAndModernRequestsUnchanged() async throws {
        let defaultConfiguration = HTTPServerConfiguration(enableLegacyPostSSE: true)
        #expect(!defaultConfiguration.enableLegacyReplay)
        #expect(defaultConfiguration.limits.maxLegacyReplayFramesPerStream == 256)
        #expect(defaultConfiguration.limits.legacyReplayRetention == .seconds(60))
        try await withHTTPServer(replayServer(), configuration: defaultConfiguration) { port, _ in
            let session = try await readySession(port)
            let ordinary = try StreamingHTTPPeer(port: port)
            try await ordinary.write(legacyWire(port, legacyRequest("ping", id: 2), session: session))
            try #require(await ordinary.head().status == 200)
            _ = try wireResult(#require(await ordinary.next()), id: 2)
            try await ordinary.checkEnd()
        }
        try await withHTTPServer(replayServer(), configuration: replayConfiguration(post: false)) { port, _ in
            let session = try await ReplaySession.open(port, "2025-11-25")
            let unary = try await session.exchangeRequest(legacyRequest("ping", id: 2))
            _ = try legacyResult(unary, id: 2)
            let modern = try await post(port, MCPPost(method: "server/discover"))
            _ = try legacyResult(modern, id: 17)
            let get = try await session.exchangeRequest(method: "GET")
            #expect(get.status == 405)
        }
    }

    @Test func forcedMarchBatchRetainsTheTerminalArrayAndDoesNotReplaceCancellationWithAnEmptyArray() async throws {
        let core = replayServer()
        let entered = Observation<Set<String>>([])
        let finished = Observation(false)
        let released = Observation(false)
        try core.register(tool: ToolDefinition(name: "replay-fixture")) { arguments, _ in
            let marker = arguments["marker"]?.stringValue ?? "missing"
            entered.update { _ = $0.insert(marker) }
            if marker == "cancelled" {
                defer { finished.update { $0 = true } }
                try await Task.sleep(for: .seconds(20))
            } else {
                guard await observe(within: .seconds(12), { released.current }) else {
                    throw PeerFailure("batch completion gate expired")
                }
            }
            try Task.checkCancellation()
            return .text(marker)
        }
        try await withHTTPServer(core, configuration: replayConfiguration(post: false)) { port, _ in
            defer { released.update { $0 = true } }
            let session = try await ReplaySession.open(port, "2025-03-26")
            let original = try await session.openSSE("[\(replayCall(2)),\(legacyRequest("ping", id: 3))]")
            let cursor = try await original.prime()
            try #require(await observe { entered.current.contains("held") })
            try original.reset()
            let resumed = try await session.openSSE(method: "GET", cursor: cursor)
            released.update { $0 = true }
            let terminal = try #require(await resumed.next())
            let replies = try #require(terminal.json() as? [[String: Any]])
            try #require(replies.count == 2)
            let tool = try #require(replies.first { $0["id"] as? Int == 2 })
            let pong = try #require(replies.first { $0["id"] as? Int == 3 })
            #expect(try wireText(wireResult(tool, id: 2)) == "held")
            _ = try wireResult(pong, id: 3)
            try #expect(await resumed.next() == nil)
            try await session.requireNoDuplicate(after: terminal.id)

            let cancellation = try await session.openSSE("[\(replayCall(4, marker: "cancelled"))]")
            let cancelCursor = try await cancellation.prime()
            try #require(await observe { entered.current.contains("cancelled") })
            try cancellation.reset()
            let resumedCancellation = try await session.openSSE(method: "GET", cursor: cancelCursor)
            #expect(!finished.current)
            let ack = try await session.exchangeRequest(
                #"[{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":4}}]"#
            )
            #expect(ack.status == 202 && ack.body.isEmpty)
            try #expect(await resumedCancellation.next() == nil)
            try #require(await observe { finished.current })
            try await session.requireNoDuplicate(after: cancelCursor)
        }
    }

    @Test func predecessorCursorCanReplayButEarlierCursorCannotCrossAnEvictedFrame() async throws {
        let core = replayServer()
        let finish = Observation(false)
        try core.register(tool: ToolDefinition(name: "replay-fixture")) { _, context in
            context.progress(1)
            guard await observe(within: .seconds(10), { finish.current }) else {
                throw PeerFailure("eviction result gate expired")
            }
            context.progress(2)
            return .text("bounded")
        }
        var limits = HTTPServerLimits()
        limits.maxLegacyReplayFramesPerStream = 2
        try await withHTTPServer(core, configuration: replayConfiguration(limits: limits)) { port, _ in
            defer { finish.update { $0 = true } }
            let session = try await ReplaySession.open(port, "2025-11-25")
            let peer = try await session.openSSE(replayCall(2))
            let initial = try await peer.prime()
            let firstProgress = try #require(await peer.next())
            finish.update { $0 = true }
            let secondProgress = try #require(await peer.next())
            let terminal = try #require(await peer.next())
            _ = try wireResult(terminal.object(), id: 2)
            try #expect(await peer.next() == nil)

            let expiredCursor = try await session.exchangeRequest(method: "GET", cursor: initial)
            #expect(expiredCursor.status == 400)
            let predecessor = try await session.openSSE(method: "GET", cursor: firstProgress.id)
            let replayedProgress = try #require(await predecessor.next())
            let replayedTerminal = try #require(await predecessor.next())
            #expect(replayedProgress.id == secondProgress.id)
            #expect(replayedProgress.data == secondProgress.data)
            #expect(replayedTerminal.id == terminal.id)
            #expect(replayedTerminal.data == terminal.data)
            try #expect(await predecessor.next() == nil)
        }
    }

    @Test func terminalReplayExpiresWhileTheSessionRemainsReady() async throws {
        var limits = HTTPServerLimits()
        limits.legacyReplayRetention = .seconds(1)
        try await withHTTPServer(replayServer(), configuration: replayConfiguration(limits: limits)) { port, _ in
            let session = try await ReplaySession.open(port, "2025-11-25")
            let original = try await session.openSSE(legacyRequest("ping", id: 2))
            let initial = try await original.prime()
            let final = try #require(await original.next())
            _ = try wireResult(final.object(), id: 2)
            try #expect(await original.next() == nil)

            let recent = try await session.openSSE(method: "GET", cursor: initial)
            let replayed = try #require(await recent.next())
            #expect(replayed.id == final.id)
            try #expect(await recent.next() == nil)

            let deadline = ContinuousClock.now + .seconds(4)
            var expired = false
            repeat {
                let reply = try await session.exchangeRequest(method: "GET", cursor: initial)
                if reply.status == 400 {
                    expired = true
                    break
                }
                try #require(reply.status == 200)
                try await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline
            try #require(expired)
            let later = try await session.openSSE(legacyRequest("ping", id: 3))
            _ = try await later.prime()
            _ = try wireResult(#require(await later.next()).object(), id: 3)
            try #expect(await later.next() == nil)
        }
    }

    @Test func backgroundMayReplayRetainedListChangeThenContinueWithLiveNotifications() async throws {
        let core = replayServer()
        try core.register(tool: ToolDefinition(name: "seed-tool")) { _, _ in .text("seed") }
        try core.register(prompt: PromptDefinition(name: "seed-prompt")) { _, _ in
            PromptResult(messages: [.user("seed")])
        }
        try await withHTTPServer(core, configuration: replayConfiguration(post: false, background: true)) { port, _ in
            let session = try await ReplaySession.open(port, "2025-11-25")
            let other = try await ReplaySession.open(port, "2025-11-25")
            let original = try await session.openSSE(method: "GET")
            let initial = try await original.prime()
            try core.register(tool: ToolDefinition(name: "replay-list-change")) { _, _ in .text("change") }
            let first = try #require(await original.next())
            #expect(try first.object()["method"] as? String == "notifications/tools/list_changed")
            try original.reset()

            let rejected = try await other.exchangeRequest(method: "GET", cursor: initial)
            #expect(rejected.status == 400)
            let resumed = try await session.openSSE(method: "GET", cursor: initial)
            let replayed = try #require(await resumed.next())
            #expect(replayed.id == first.id && replayed.data == first.data)

            try core.register(prompt: PromptDefinition(name: "replay-live-prompt")) { _, _ in
                PromptResult(messages: [.user("live")])
            }
            let live = try #require(await resumed.next())
            #expect(try live.object()["method"] as? String == "notifications/prompts/list_changed")
            #expect(![initial, first.id].contains(live.id))
            let deleted = try await session.exchangeRequest(method: "DELETE")
            #expect(deleted.status == 204)
        }
    }

    @Test func resumingADetachedRequestDoesNotExtendItsOriginalDeadline() async throws {
        let core = replayServer()
        let entered = Observation(false)
        let cancelledAt = Observation<ContinuousClock.Instant?>(nil)
        try core.register(tool: ToolDefinition(name: "replay-fixture")) { _, _ in
            try await withTaskCancellationHandler {
                entered.update { $0 = true }
                try await Task.sleep(for: .seconds(20))
            } onCancel: {
                cancelledAt.update { $0 = .now }
            }
            return .text("unexpected")
        }
        let limits = HTTPServerLimits(requestTimeout: .seconds(3))
        try await withHTTPServer(core, configuration: replayConfiguration(limits: limits)) { port, _ in
            let session = try await ReplaySession.open(port, "2025-11-25")
            let original = try await session.openSSE(replayCall(2))
            let cursor = try await original.prime()
            try #require(await observe { entered.current })
            try original.reset()
            try await Task.sleep(for: .milliseconds(1500))
            try #require(cancelledAt.current == nil)
            let reattachedAt = ContinuousClock.now
            let resumed = try await session.openSSE(method: "GET", cursor: cursor)
            defer { try? resumed.reset() }
            try #require(await observe(within: .milliseconds(2400)) { cancelledAt.current != nil })
            let termination = try #require(cancelledAt.current)
            #expect(termination < reattachedAt + .seconds(3))
        }
    }
}

extension HTTPLegacyReplayContractTests {
    @Test(arguments: [false, true])
    func replayStreamSlotPressureEvictsTerminalHistoryAndPreservesActiveStreams(_ listenerWide: Bool) async throws {
        let core = replayServer()
        let entered = Observation(false)
        let release = Observation(false)
        try core.register(tool: ToolDefinition(name: "replay-fixture")) { _, _ in
            entered.update { $0 = true }
            guard await observe(within: .seconds(15), { release.current }) else {
                throw PeerFailure("replay slot pressure gate expired")
            }
            try Task.checkCancellation()
            return .text("retained")
        }

        var limits = HTTPServerLimits()
        limits.maxLegacyReplayStreamsPerSession = 1
        if listenerWide { limits.maxLegacyReplayStreams = 1 }
        limits.legacyReplayRetention = .seconds(120)
        let configuration = replayConfiguration(limits: limits, background: true)
        try await withHTTPServer(core, configuration: configuration) { port, _ in
            defer { release.update { $0 = true } }
            let session = try await ReplaySession.open(port, "2025-11-25")
            let other = try await ReplaySession.open(port, "2025-11-25")
            let first = try await session.openSSE(replayCall(2))
            let firstCursor = try await first.prime()
            try #require(await observe { entered.current })

            let activeSlot = try await session.exchangeRequest(legacyRequest("ping", id: 3))
            try #require(activeSlot.status == 503)
            #expect(activeSlot.headers["content-type"]?.hasPrefix("text/event-stream") != true)
            let otherCursor: String?
            let otherFinalID: String?
            if listenerWide {
                let full = try await other.exchangeRequest(legacyRequest("ping", id: 2))
                try #require(full.status == 503)
                #expect(full.headers["content-type"]?.hasPrefix("text/event-stream") != true)
                otherCursor = nil
                otherFinalID = nil
            } else {
                let independent = try await other.openSSE(legacyRequest("ping", id: 2))
                otherCursor = try await independent.prime()
                let final = try #require(await independent.next())
                _ = try wireResult(final.object(), id: 2)
                otherFinalID = final.id
                try await independent.requireDrained()
            }

            release.update { $0 = true }
            let originalFinal = try #require(await first.next())
            #expect(try wireText(wireResult(originalFinal.object(), id: 2)) == "retained")
            try await first.requireDrained()

            // Prove the old cursor resolves after completion and before slot pressure.
            let oldHistory = try await session.openSSE(method: "GET", cursor: firstCursor)
            let recent = try #require(await oldHistory.next())
            #expect(recent.id == originalFinal.id && recent.data == originalFinal.data)
            try await oldHistory.requireDrained()

            let second = try await session.openSSE(legacyRequest("ping", id: 4))
            let secondCursor = try await second.prime()
            let newFinal = try #require(await second.next())
            _ = try wireResult(newFinal.object(), id: 4)
            try await second.requireDrained()

            let evicted = try await session.exchangeRequest(method: "GET", cursor: firstCursor)
            #expect(evicted.status == 400)
            #expect(evicted.headers["content-type"]?.hasPrefix("text/event-stream") != true)
            let current = try await session.openSSE(method: "GET", cursor: secondCursor)
            let replayed = try #require(await current.next())
            #expect(replayed.id == newFinal.id && replayed.data == newFinal.data)
            try await current.requireDrained()

            if let otherCursor, let otherFinalID {
                let independent = try await other.openSSE(method: "GET", cursor: otherCursor)
                let replayed = try #require(await independent.next())
                #expect(replayed.id == otherFinalID)
                _ = try wireResult(replayed.object(), id: 2)
                try await independent.requireDrained()
            }
        }
    }
}

private extension ReplayPeer {
    func requireDrained() async throws {
        try #require(await next() == nil)
        guard !eof else { return }
        let trailingBytes = try await tcp.readSlice(until: ContinuousClock.now + .seconds(4))
        try #require(trailingBytes == nil, "expected TCP EOF after the last response chunk")
    }
}

extension HTTPLegacyReplayContractTests {
    @Test func duplicatePostCannotEvictCompletedHistoryBeforeAdmission() async throws {
        var limits = HTTPServerLimits()
        limits.maxLegacyReplayStreams = 1
        limits.maxLegacyReplayStreamsPerSession = 1
        limits.legacyReplayRetention = .seconds(120)
        try await withHTTPServer(replayServer(), configuration: replayConfiguration(limits: limits)) { port, _ in
            let session = try await ReplaySession.open(port, "2025-11-25")
            let request = legacyRequest("ping", id: 2)
            let original = try await session.openSSE(request)
            let cursor = try await original.prime()
            let terminal = try #require(await original.next())
            _ = try wireResult(terminal.object(), id: 2)
            try await original.requireDrained()

            let rejected = try await session.exchangeRequest(request)
            try #require(rejected.status == 400)
            #expect(rejected.headers["content-type"]?.hasPrefix("text/event-stream") != true)
            try await Self.requireRetainedPost(session, cursor: cursor, terminal: terminal)

            let fresh = try await session.openSSE(legacyRequest("ping", id: 3))
            _ = try await fresh.prime()
            _ = try wireResult(#require(await fresh.next()).object(), id: 3)
            try await fresh.requireDrained()
            let evicted = try await session.exchangeRequest(method: "GET", cursor: cursor)
            #expect(evicted.status == 400)
        }
    }

    @Test func subscriptionQuotaRejectionCannotEvictCompletedPostHistory() async throws {
        var limits = HTTPServerLimits(maxSubscriptions: 1)
        limits.maxLegacyReplayStreams = 2
        limits.maxLegacyReplayStreamsPerSession = 2
        limits.legacyReplayRetention = .seconds(120)
        let configuration = replayConfiguration(limits: limits, background: true)
        try await withHTTPServer(replayServer(), configuration: configuration) { port, _ in
            let session = try await ReplaySession.open(port, "2025-11-25")
            let other = try await ReplaySession.open(port, "2025-11-25")
            let background = try await other.openSSE(method: "GET")
            _ = try await background.prime()

            let original = try await session.openSSE(legacyRequest("ping", id: 2))
            let cursor = try await original.prime()
            let terminal = try #require(await original.next())
            _ = try wireResult(terminal.object(), id: 2)
            try await original.requireDrained()

            let extra = try HTTPPeer(port: port)
            try await extra.write(session.wire(method: "GET"))
            try extra.finishSending()
            let rejected = try await HTTPReply(extra.readToClose())
            try #require(rejected.status == 503)
            #expect(rejected.headers["content-type"]?.hasPrefix("text/event-stream") != true)
            try await Self.requireRetainedPost(session, cursor: cursor, terminal: terminal)

            let deleted = try await other.exchangeRequest(method: "DELETE")
            #expect(deleted.status == 204)
            try await background.awaitSocketClose()
        }
    }

    private static func requireRetainedPost(
        _ session: ReplaySession, cursor: String, terminal: ReplayEvent
    ) async throws {
        let resumed = try await session.openSSE(method: "GET", cursor: cursor)
        let replayed = try #require(await resumed.next())
        #expect(replayed.id == terminal.id && replayed.data == terminal.data)
        try await resumed.requireDrained()
    }
}

extension HTTPLegacyReplayContractTests {
    @Test(arguments: [false, true])
    func validResumeTakesOverAnOpenPostWriter(_ progressBeforeTakeover: Bool) async throws {
        let core = replayServer()
        let calls = Observation(0)
        let allowFirstProgress = Observation(false)
        let finishTool = Observation(false)
        try core.register(tool: ToolDefinition(name: "replay-fixture")) { _, context in
            calls.update { $0 += 1 }
            guard await observe(within: .seconds(12), { allowFirstProgress.current }) else {
                throw PeerFailure("first progress gate expired")
            }
            context.progress(1)
            guard await observe(within: .seconds(12), { finishTool.current }) else {
                throw PeerFailure("tool completion gate expired")
            }
            try Task.checkCancellation()
            context.progress(2)
            return .text("takeover")
        }
        try await withHTTPServer(core, configuration: replayConfiguration()) { port, _ in
            defer {
                allowFirstProgress.update { $0 = true }
                finishTool.update { $0 = true }
            }
            let session = try await ReplaySession.open(port, "2025-11-25")
            let original = try await session.openSSE(replayCall(2, marker: "takeover"))
            let cursor = try await original.prime()
            try #require(await observe { calls.current == 1 })

            let firstOnOriginal: ReplayEvent?
            if progressBeforeTakeover {
                allowFirstProgress.update { $0 = true }
                let event = try #require(await original.next())
                let object = try event.object()
                #expect(object["method"] as? String == "notifications/progress")
                #expect((object["params"] as? [String: Any])?["progress"] as? Int == 1)
                firstOnOriginal = event
            } else {
                firstOnOriginal = nil
            }

            // Leave the POST socket untouched and use the observed priming ID on a new connection.
            let replacement = try await session.openSSE(method: "GET", cursor: cursor)
            allowFirstProgress.update { $0 = true }
            finishTool.update { $0 = true }
            let ids = try await checkReply(replacement, initial: cursor, id: 2, marker: "takeover")
            try await replacement.requireDrained()
            if let firstOnOriginal {
                #expect(ids.dropFirst().first == firstOnOriginal.id)
            }
            try await original.requireRevokedWithoutFurtherEvents()
            #expect(calls.current == 1)
        }
    }
}

private extension ReplayPeer {
    func requireRevokedWithoutFurtherEvents() async throws {
        try #require(body.isEmpty && wire.isEmpty)
        let tail = try await tcp.readToClose(within: .seconds(4))
        #expect(tail.isEmpty || tail == Data("0\r\n\r\n".utf8))
    }
}
