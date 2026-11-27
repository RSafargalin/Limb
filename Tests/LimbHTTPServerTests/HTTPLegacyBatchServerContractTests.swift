import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

private let batchRevision = "2025-03-26"

private struct BatchSession: Sendable {
    let port: UInt16
    let id: String
    let version: String

    static func open(
        _ port: UInt16, version: String = batchRevision, capabilities: String = "{}"
    ) async throws -> Self {
        let initialize = legacyRequest("initialize", id: 1, params:
            #"{"protocolVersion":"\#(version)","capabilities":\#(capabilities),"clientInfo":{"name":"batch-fixture","version":"1"}}"#
        )
        let reply = try await legacyExchange(port, initialize)
        let result = try legacyResult(reply, id: 1)
        try #require(result["protocolVersion"] as? String == version)
        let id = try #require(reply.headers["mcp-session-id"])
        let session = Self(port: port, id: id, version: version)
        try await session.ack(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        return session
    }

    func post(_ body: String) async throws -> HTTPReply {
        try await legacyExchange(port, body, session: id, version: version)
    }

    func ack(_ body: String) async throws {
        let reply = try await post(body)
        try #require(reply.status == 202)
        #expect(reply.body.isEmpty)
    }

    func start(_ body: String) async throws -> HTTPPeer {
        let peer = try HTTPPeer(port: port)
        try await peer.write(legacyWire(port, body, session: id, version: version))
        return peer
    }

    func frames(_ body: String) async throws -> [Any] {
        let peer = try await start(body)
        let wire = try await peer.readToClose()
        return try batchSSE(wire)
    }
}

private func batchSSE(_ wire: Data) throws -> [Any] {
    let reply = try HTTPReply(wire)
    try #require(reply.status == 200)
    try #require(reply.headers["content-type"]?.lowercased().hasPrefix("text/event-stream") == true)
    var body = reply.body
    if reply.headers["transfer-encoding"]?.lowercased() == "chunked" {
        let crlf = Data("\r\n".utf8)
        var decoded = Data()
        while true {
            let line = try #require(body.range(of: crlf))
            let size = String(decoding: body[..<line.lowerBound], as: UTF8.self).split(separator: ";").first
            let length = try #require(size.flatMap { Int($0, radix: 16) })
            try #require(length >= 0)
            body.removeSubrange(..<line.upperBound)
            if length == 0 {
                try #require(body == crlf)
                break
            }
            try #require(length <= body.count && body.count - length >= 2)
            decoded.append(body.prefix(length))
            body.removeFirst(length)
            try #require(body.prefix(2) == crlf)
            body.removeFirst(2)
        }
        body = decoded
    }
    let events = String(decoding: body, as: UTF8.self)
        .replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
    return try events.compactMap { event in
        let lines = event.split(separator: "\n").filter { $0.hasPrefix("data:") }
        guard !lines.isEmpty else { return nil }
        let data = lines.map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
        return try JSONSerialization.jsonObject(with: Data(data.utf8))
    }
}

private func rpcBatch(_ members: String...) -> String {
    "[" + members.joined(separator: ",") + "]"
}

private func invalidBatch(_ reply: HTTPReply) throws {
    try #require(reply.status == 400)
    let envelope = try reply.json()
    #expect(envelope["id"] is NSNull)
    #expect(envelope["result"] == nil)
    #expect((envelope["error"] as? [String: Any])?["code"] as? Int == -32600)
}

private func rejectedResponseBatch(_ reply: HTTPReply) throws {
    try #require(reply.status == 400)
    let json = try? JSONSerialization.jsonObject(with: reply.body)
    let envelopes = json as? [[String: Any]] ?? (json as? [String: Any]).map { [$0] } ?? []
    #expect(envelopes.allSatisfy { $0["jsonrpc"] == nil })
}

private func batchTerminal(_ frames: [Any]) throws -> [[String: Any]] {
    let last = try #require(frames.last as? [[String: Any]])
    #expect(frames.dropLast().allSatisfy { ($0 as? [String: Any])?["method"] != nil })
    #expect(last.allSatisfy { $0["jsonrpc"] as? String == "2.0" && $0["method"] == nil })
    return last
}

private func testBatchServer(limit: Int = 16) -> Server {
    modernServer {
        $0.supportedVersions = [.v2025_03_26, .v2025_06_18, .v2025_11_25]
        $0.budgets.maxBatchItems = limit
    }
}

private func batchTool(id: Int, name: String, tag: String = "") -> String {
    legacyRequest("tools/call", id: id, params: #"{"name":"\#(name)","arguments":{"tag":"\#(tag)"}}"#)
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct HTTPLegacyBatchServerContractTests {
    @Test func requestBatchesGetOneTerminalArrayWithoutOrdinaryPostSSEOptIn() async throws {
        let server = testBatchServer(limit: 4)
        try await withHTTPServer(server, configuration: .init(enableLegacyPostSSE: false)) { port, _ in
            let session = try await BatchSession.open(port)
            let frames = try await session.frames(rpcBatch(
                legacyRequest("ping", id: 11),
                #"{"jsonrpc":"2.0","method":"notifications/unknown-fixture"}"#,
                #"{"jsonrpc":"2.0","id":"11","method":"ping"}"#,
                #"{"jsonrpc":"2.0","id":12,"method":false}"#
            ))
            try #require(frames.count == 1)
            let terminal = try batchTerminal(frames)
            try #require(terminal.count == 3)
            let numeric = try #require(terminal.first { $0["id"] as? Int == 11 })
            let string = try #require(terminal.first { $0["id"] as? String == "11" })
            _ = try wireResult(numeric, id: 11)
            _ = try wireResult(string, id: "11")
            let invalid = try #require(terminal.first { $0["id"] is NSNull })
            #expect((invalid["error"] as? [String: Any])?["code"] as? Int == -32600)
            #expect(invalid["result"] == nil)
        }
    }

    @Test func sizeAndLifecycleFailuresHaveSingleUncorrelatedJSONErrors() async throws {
        let server = testBatchServer(limit: 2)
        try await withHTTPServer(server) { port, _ in
            let badInitialize = try await legacyExchange(port, rpcBatch(legacyInitialize(offer: batchRevision)))
            try invalidBatch(badInitialize)
            #expect(badInitialize.headers["mcp-session-id"] == nil)
            let session = try await BatchSession.open(port)
            for body in ["[]", rpcBatch(
                legacyRequest("ping", id: 11), legacyRequest("ping", id: 12), legacyRequest("ping", id: 13)
            )] {
                let rejected = try await session.post(body)
                try invalidBatch(rejected)
            }
            let valid = try await session.frames(rpcBatch(legacyRequest("ping", id: 11), legacyRequest("ping", id: 12)))
            let terminal = try batchTerminal(valid)
            #expect(Set(terminal.compactMap { $0["id"] as? Int }) == [11, 12])
        }
    }

    @Test func pureNotificationsAreAcknowledgedAndLaterRevisionsRejectArrays() async throws {
        let notices = rpcBatch(
            #"{"jsonrpc":"2.0","method":"notifications/unknown-one"}"#,
            #"{"jsonrpc":"2.0","method":"notifications/unknown-two"}"#
        )
        let server = testBatchServer()
        try await withHTTPServer(server) { port, _ in
            let session = try await BatchSession.open(port)
            try await session.ack(notices)
            for version in ["2025-06-18", "2025-11-25"] {
                let later = try await BatchSession.open(port, version: version)
                let rejected = try await later.post(rpcBatch(legacyRequest("ping", id: 11)))
                try invalidBatch(rejected)
                let ordinary = try await later.post(legacyRequest("ping", id: 11))
                _ = try legacyResult(ordinary, id: 11)
            }
        }
    }

    @Test(arguments: [
        #"{}"#,
        #"{"requestId":false}"#,
        #"{"requestId":91,"reason":false}"#,
    ])
    func invalidCancellationNotificationsHaveNoReplyOrDispatchEffect(_ params: String) async throws {
        let server = testBatchServer()
        try server.register(tool: ToolDefinition(name: "record")) { _, _ in
            .text("recorded")
        }
        let notice = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":\#(params)}"#
        try await withHTTPServer(server, configuration: .init(enableLegacyPostSSE: false)) { port, _ in
            let session = try await BatchSession.open(port)
            try await session.ack(rpcBatch(notice))

            let frames = try await session.frames(rpcBatch(batchTool(id: 91, name: "record"), notice))
            try #require(frames.count == 1)
            let terminal = try batchTerminal(frames)
            try #require(terminal.count == 1)
            #expect(try wireText(wireResult(terminal[0], id: 91)) == "recorded")
        }
    }

    @Test(arguments: [
        #"{"jsonrpc":"1.0","method":"notifications/unknown-fixture"}"#,
        #"{"jsonrpc":"2.0","method":false}"#,
    ])
    func malformedNotificationEnvelopesHaveNoBatchReply(_ notice: String) async throws {
        let server = testBatchServer()
        try await withHTTPServer(server, configuration: .init(enableLegacyPostSSE: false)) { port, _ in
            let session = try await BatchSession.open(port)
            try await session.ack(rpcBatch(notice))

            let frames = try await session.frames(rpcBatch(notice, legacyRequest("ping", id: 92)))
            try #require(frames.count == 1)
            let terminal = try batchTerminal(frames)
            try #require(terminal.count == 1)
            _ = try wireResult(terminal[0], id: 92)
        }
    }

    @Test func duplicateAndResponseShapedMembersCannotDispatchAnyRequest() async throws {
        let calls = Observation(0)
        let server = testBatchServer()
        try server.register(tool: ToolDefinition(name: "record")) { _, _ in
            calls.update { $0 += 1 }
            return .text("recorded")
        }
        try await withHTTPServer(server) { port, _ in
            let session = try await BatchSession.open(port)
            let duplicate = try await session.post(rpcBatch(
                batchTool(id: 21, name: "record"), legacyRequest("ping", id: 21)
            ))
            try invalidBatch(duplicate)
            #expect(calls.current == 0)
            for member in [
                #"{"jsonrpc":"2.0","id":81,"result":{}}"#,
                #"{"jsonrpc":"2.0","id":81,"error":{"code":-32000}}"#,
            ] {
                let rejected = try await session.post(rpcBatch(batchTool(id: 21, name: "record"), member))
                try rejectedResponseBatch(rejected)
                #expect(calls.current == 0)
            }
            let frames = try await session.frames(rpcBatch(batchTool(id: 21, name: "record")))
            let terminal = try batchTerminal(frames)
            let recordedReply = try #require(terminal.first)
            let result = try wireResult(recordedReply, id: 21)
            let recorded = try wireText(result)
            #expect(recorded == "recorded")
            #expect(calls.current == 1)
        }
    }
}

extension HTTPLegacyBatchServerContractTests {
    @Test func responseArrayResolvesTwoLiveTypedCallbacksOnlyAfterValidation() async throws {
        let server = testBatchServer()
        try server.register(tool: ToolDefinition(name: "gather")) { _, context in
            let answers = try await context.input([
                "workspace": .roots,
                "sample": .sample(SamplingRequest(prompt: "Choose a plant", maxTokens: 8)),
            ])
            guard case .roots(let roots) = answers["workspace"],
                  case .sample(let sample) = answers["sample"]
            else { return .error("incomplete") }
            return .text("\(roots.map(\.uri).joined(separator: ","))|\(sample.text ?? "")")
        }
        try await withHTTPServer(server, configuration: .init(enableLegacyPostSSE: true)) { port, _ in
            let session = try await BatchSession.open(port, capabilities: #"{"roots":{},"sampling":{}}"#)
            let stream = try StreamingHTTPPeer(port: port)
            try await stream.write(legacyWire(
                port, batchTool(id: 31, name: "gather"), session: session.id, version: session.version
            ))
            try await stream.head().checkSSE()
            var answers: [String: String] = [:]
            var wireIDs: [String] = []
            for _ in 0..<2 {
                let frame = try #require(await stream.next())
                let method = try #require(frame["method"] as? String)
                let id = try #require(frame["id"])
                let encoded = try JSONSerialization.data(withJSONObject: id, options: .fragmentsAllowed)
                let wireID = String(decoding: encoded, as: UTF8.self)
                wireIDs.append(wireID)
                let payload: String
                switch method {
                case "roots/list": payload = #"{"roots":[{"uri":"file:///fixture"}]}"#
                case "sampling/createMessage":
                    payload = #"{"role":"assistant","content":{"type":"text","text":"sampled"},"model":"fixture"}"#
                default: throw PeerFailure("unexpected callback \(method)")
                }
                answers[method] = #"{"jsonrpc":"2.0","id":\#(wireID),"result":\#(payload)}"#
            }
            try #require(Set(wireIDs).count == 2)
            let reverseID = try #require(wireIDs.first { $0 != "1" && $0 != "31" })
            let sameID = #"{"jsonrpc":"2.0","id":\#(reverseID),"method":"ping"}"#
            let pingFrames = try await session.frames(rpcBatch(sameID))
            let pingTerminal = try batchTerminal(pingFrames)
            try #require(pingTerminal.count == 1)
            let pingID = try JSONSerialization.jsonObject(with: Data(reverseID.utf8), options: .fragmentsAllowed)
            _ = try wireResult(pingTerminal[0], id: pingID)
            let roots = try #require(answers["roots/list"])
            let sampling = try #require(answers["sampling/createMessage"])
            let malformed = #"{"jsonrpc":"2.0","id":99,"result":{},"error":{"code":-32000,"message":"ambiguous"}}"#
            // Using a distinguishable value exposes accidental dispatch of the first member.
            let badRoots = roots.replacingOccurrences(of: "file:///fixture", with: "file:///invalid")
            let rejected = try await session.post(rpcBatch(badRoots, malformed))
            try rejectedResponseBatch(rejected)
            let notice = #"{"jsonrpc":"2.0","method":"notifications/unknown-fixture"}"#
            let mixed = try await session.post(rpcBatch(badRoots, notice))
            try rejectedResponseBatch(mixed)
            try await session.ack(rpcBatch(sampling, roots))
            let reply = try #require(await stream.next())
            let result = try wireResult(reply, id: 31)
            let summary = try wireText(result)
            #expect(summary == "file:///fixture|sampled")
            try await stream.checkEnd()
        }
    }

    @Test(arguments: [false, true])
    func reusedRequestIDsRejectTheWholeBatchAndAreScopedToSession(oldIsBatch: Bool) async throws {
        let entered = Observation<[String]>([])
        let release = Observation(false)
        let server = testBatchServer()
        try server.register(tool: ToolDefinition(name: "hold")) { arguments, _ in
            let tag = arguments["tag"]?.stringValue ?? ""
            entered.update { $0.append(tag) }
            if tag == "old" {
                let available = await observe { release.current }
                guard available else { throw PeerFailure("fixture release not signaled") }
            }
            return .text(tag)
        }
        try await withHTTPServer(server, configuration: .init(enableLegacyPostSSE: false)) { port, _ in
            defer { release.update { $0 = true } }
            let session = try await BatchSession.open(port)
            let independent = try await BatchSession.open(port)
            let original = batchTool(id: 41, name: "hold", tag: "old")
            let old = try await session.start(oldIsBatch ? rpcBatch(original) : original)
            try #require(await observe { entered.current == ["old"] })
            let collision = try await session.post(rpcBatch(
                batchTool(id: 42, name: "hold", tag: "new"), legacyRequest("ping", id: 41)
            ))
            try invalidBatch(collision)
            #expect(entered.current == ["old"])
            let unrelated = try await independent.frames(rpcBatch(legacyRequest("ping", id: 41)))
            let unrelatedBatch = try batchTerminal(unrelated)
            let independentPing = try #require(unrelatedBatch.first)
            _ = try wireResult(independentPing, id: 41)
            release.update { $0 = true }
            let wire = try await old.readToClose()
            let originalReply: [String: Any]
            if oldIsBatch {
                let originalBatch = try batchTerminal(batchSSE(wire))
                originalReply = try #require(originalBatch.first)
            } else {
                originalReply = try HTTPReply(wire).json()
            }
            let result = try wireResult(originalReply, id: 41)
            let tag = try wireText(result)
            #expect(tag == "old")
            let reuse = try await session.post(rpcBatch(
                legacyRequest("ping", id: 41), batchTool(id: 42, name: "hold", tag: "new")
            ))
            try invalidBatch(reuse)
            #expect(entered.current == ["old"])
            let next = try await session.frames(rpcBatch(
                legacyRequest("ping", id: 42), legacyRequest("ping", id: 43)
            ))
            let followingBatch = try batchTerminal(next)
            try #require(followingBatch.count == 2)
            for id in [42, 43] {
                let ping = try #require(followingBatch.first { $0["id"] as? Int == id })
                _ = try wireResult(ping, id: id)
            }
            #expect(entered.current == ["old"])
        }
    }

    @Test(arguments: [false, true])
    func cancellationTargetsOneMemberAndDisconnectAloneDoesNotCancel(reset: Bool) async throws {
        let entered = Observation<Set<String>>([])
        let finished = Observation<Set<String>>([])
        let cancelled = Observation<Set<String>>([])
        let release = Observation(false)
        let server = testBatchServer()
        try server.register(tool: ToolDefinition(name: "hold")) { arguments, _ in
            let tag = arguments["tag"]?.stringValue ?? ""
            entered.update { $0.insert(tag) }
            return try await withTaskCancellationHandler {
                let available = await observe { release.current }
                try Task.checkCancellation()
                guard available else { throw PeerFailure("fixture release not signaled") }
                finished.update { $0.insert(tag) }
                return .text(tag)
            } onCancel: {
                cancelled.update { $0.insert(tag) }
            }
        }
        try await withHTTPServer(server, configuration: .init(enableLegacyPostSSE: false)) { port, _ in
            defer { release.update { $0 = true } }
            let session = try await BatchSession.open(port)
            let peer = try await session.start(rpcBatch(
                batchTool(id: 51, name: "hold", tag: "first"),
                batchTool(id: 52, name: "hold", tag: "second")
            ))
            try #require(await observe { entered.current == ["first", "second"] })
            if reset {
                try peer.resetConnection()
                let collision = try await session.post(rpcBatch(legacyRequest("ping", id: 51)))
                try invalidBatch(collision)
            } else {
                let cancellation = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":51}}"#
                try await session.ack(rpcBatch(cancellation))
                try #require(await observe { cancelled.current.contains("first") })
            }

            release.update { $0 = true }
            if reset {
                try #require(await observe { finished.current == ["first", "second"] })
                #expect(cancelled.current.isEmpty)
            } else {
                let wire = try await peer.readToClose()
                let terminal = try batchTerminal(batchSSE(wire))
                try #require(terminal.count == 1)
                #expect(terminal.allSatisfy { $0["id"] as? Int != 51 })
                let second = try #require(terminal.first { $0["id"] as? Int == 52 })
                let result = try wireResult(second, id: 52)
                let tag = try wireText(result)
                #expect(tag == "second")
                #expect(cancelled.current == ["first"])
                #expect(finished.current == ["second"])
            }
        }
    }
}

extension HTTPLegacyBatchServerContractTests {
    @Test func batchFrameKeepsLongIDPingWhenOnlyReplacingToolResultSavesSpace() async throws {
        let frameLimit = 330
        let longID = String(repeating: "p", count: 150)
        let payload = String(repeating: "x", count: 83)
        let body = rpcBatch(
            #"{"jsonrpc":"2.0","id":"\#(longID)","method":"ping"}"#,
            batchTool(id: 61, name: "bounded")
        )

        for bounded in [false, true] {
            let server = modernServer {
                $0.supportedVersions = [.v2025_03_26]
                $0.budgets.maxRequestIDBytes = 192
            }
            try server.register(tool: ToolDefinition(name: "bounded")) { _, _ in
                .text(payload)
            }
            let limits = bounded ? HTTPServerLimits(maxSSEEventBytes: frameLimit) : HTTPServerLimits()
            try await withHTTPServer(server, configuration: .init(limits: limits, enableLegacyPostSSE: false)) { port, _ in
                let session = try await BatchSession.open(port)
                let frames = try await session.frames(body)
                try #require(frames.count == 1)
                let terminal = try batchTerminal(frames)
                try #require(terminal.count == 2)
                let ping = try #require(terminal.first { $0["id"] as? String == longID })
                let tool = try #require(terminal.first { $0["id"] as? Int == 61 })
                #expect(try wireResult(ping, id: longID).isEmpty)

                if bounded {
                    #expect(tool["result"] == nil)
                    let error = try #require(tool["error"] as? [String: Any])
                    #expect(error["code"] as? Int == MCPError.Code.responseTooLarge)
                    #expect(error["message"] is String)
                    let bodyBytes = try JSONSerialization.data(withJSONObject: terminal).count
                    #expect(bodyBytes + "data: \n\n".utf8.count <= frameLimit)
                } else {
                    #expect(try wireText(wireResult(tool, id: 61)) == payload)
                    let pingBytes = try JSONSerialization.data(withJSONObject: ping).count
                    let toolBytes = try JSONSerialization.data(withJSONObject: tool).count
                    // The largest member is already a compact success. An error with the
                    // same ID adds fields, so that member cannot shrink.
                    try #require(pingBytes > toolBytes)
                    try #require(pingBytes + toolBytes + 3 > frameLimit)
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func duplicateOversizedIDsRejectBatchBeforeDispatch(bothInvalid: Bool) async throws {
        let calls = Observation(0)
        let server = modernServer {
            $0.supportedVersions = [.v2025_03_26]
            $0.budgets.maxRequestIDBytes = 32
        }
        try server.register(tool: ToolDefinition(name: "record")) { _, _ in
            calls.update { $0 += 1 }
            return .text("recorded")
        }
        let oversizedID = String(repeating: "d", count: 64)
        let invalidParams = #"{"jsonrpc":"2.0","id":"\#(oversizedID)","method":"ping","params":false}"#
        let validParams = #"{"jsonrpc":"2.0","id":"\#(oversizedID)","method":"ping","params":{}}"#
        try await withHTTPServer(server, configuration: .init(enableLegacyPostSSE: false)) { port, _ in
            let session = try await BatchSession.open(port)
            let legitimate = batchTool(id: 81, name: "record")
            let reply = try await session.post(rpcBatch(
                legitimate, invalidParams, bothInvalid ? invalidParams : validParams
            ))
            try invalidBatch(reply)
            #expect(calls.current == 0)

            let frames = try await session.frames(rpcBatch(legitimate))
            let terminal = try batchTerminal(frames)
            try #require(terminal.count == 1)
            #expect(try wireText(wireResult(terminal[0], id: 81)) == "recorded")
            #expect(calls.current == 1)
        }
    }

    @Test func cancellingEveryMemberClosesBatchStreamAndReleasesTheOnlyOrdinarySlot() async throws {
        let entered = Observation<Set<String>>([])
        let cancelled = Observation<Set<String>>([])
        let server = testBatchServer()
        try server.register(tool: ToolDefinition(name: "hold")) { arguments, _ in
            let tag = arguments["tag"]?.stringValue ?? ""
            return try await withTaskCancellationHandler {
                entered.update { $0.insert(tag) }
                try await Task.sleep(for: .seconds(15))
                throw PeerFailure("fixture handler was not cancelled")
            } onCancel: {
                cancelled.update { $0.insert(tag) }
            }
        }
        let limits = HTTPServerLimits(maxActiveRequests: 1, requestTimeout: .seconds(12))
        try await withHTTPServer(server, configuration: .init(limits: limits, enableLegacyPostSSE: false)) { port, _ in
            let session = try await BatchSession.open(port)
            let peer = try await session.start(rpcBatch(
                batchTool(id: 71, name: "hold", tag: "first"),
                batchTool(id: 72, name: "hold", tag: "second")
            ))
            try #require(await observe { entered.current == ["first", "second"] })
            let busy = try await session.post(legacyRequest("ping", id: 73))
            try #require(busy.status == 503)

            try await session.ack(rpcBatch(
                #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":71}}"#,
                #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":72}}"#
            ))
            try #require(await observe { cancelled.current == ["first", "second"] })
            let wire = try await peer.readToClose()
            #expect(try batchSSE(wire).isEmpty)

            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                let probe = try await session.post(legacyRequest("ping", id: 73))
                if probe.status == 200 {
                    _ = try legacyResult(probe, id: 73)
                    return
                }
                try #require(probe.status == 503)
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            throw PeerFailure("ordinary POST slot did not recover")
        }
    }
}
