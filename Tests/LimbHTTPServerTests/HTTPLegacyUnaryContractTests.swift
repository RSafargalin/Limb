import Dispatch
import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

private let legacyVersion = "2025-11-25"
private let modernVersion = "2026-07-28"
private let initialized = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#

func legacyServer(dual: Bool = false) -> Server {
    modernServer {
        $0.supportedVersions = dual ? [.v2025_11_25, .v2026_07_28] : [.v2025_11_25]
    }
}

func legacyInitialize(offer: String = legacyVersion) -> String {
    legacyRequest("initialize", id: 1, params: #"{"protocolVersion":"\#(offer)","capabilities":{},"clientInfo":{"name":"legacy-fixture","version":"1"}}"#)
}

func legacyRequest(_ method: String, id: Int, params: String = "{}") -> String {
    #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":\#(params)}"#
}

func legacyWire(
    _ port: UInt16, _ body: String = "", verb: String = "POST", session: String? = nil,
    version: String? = nil, accept: String = "application/json, text/event-stream",
    contentType: String = "application/json", fields: [(String, String)] = []
) -> String {
    var headers = [("Host", "127.0.0.1:\(port)")]
    if verb == "POST" {
        headers += [("Content-Type", contentType), ("Accept", accept), ("Content-Length", String(body.utf8.count))]
    }
    if let session { headers.append(("Mcp-Session-Id", session)) }
    if let version { headers.append(("MCP-Protocol-Version", version)) }
    headers += fields
    return "\(verb) /mcp HTTP/1.1\r\n" + headers.map { "\($0): \($1)\r\n" }.joined() + "\r\n" + body
}

func legacyExchange(
    _ port: UInt16, _ body: String = "", verb: String = "POST", session: String? = nil, version: String? = nil
) async throws -> HTTPReply {
    try await HTTPReply(exchange(port, legacyWire(port, body, verb: verb, session: session, version: version)))
}

func legacyResult(_ reply: HTTPReply, id: Int) throws -> [String: Any] {
    #expect(reply.status == 200)
    let envelope = try reply.json()
    #expect(envelope["id"] as? Int == id)
    #expect(envelope["error"] == nil)
    return try #require(envelope["result"] as? [String: Any])
}

func sessionID(_ reply: HTTPReply) throws -> String {
    let result = try legacyResult(reply, id: 1)
    #expect(result["protocolVersion"] as? String == legacyVersion)
    let session = try #require(reply.headers["mcp-session-id"])
    #expect(!session.isEmpty && session.utf8.allSatisfy { (0x21...0x7e).contains($0) })
    return session
}

private func checkEmpty(_ reply: HTTPReply, status: Int) {
    #expect(reply.status == status)
    #expect(reply.body.isEmpty)
}

func readySession(_ port: UInt16) async throws -> String {
    let session = try await sessionID(legacyExchange(port, legacyInitialize()))
    let ack = try await legacyExchange(port, initialized, session: session)
    try #require(ack.status == 202)
    #expect(ack.body.isEmpty)
    return session
}

@Suite(.serialized) struct HTTPLegacyUnaryContractTests {
    @Test func negotiationLifecycleAndUnaryCapabilities() async throws {
        let core = legacyServer()
        try core.register(tool: ToolDefinition(name: "legacy-echo", inputSchema: [
            "type": "object", "properties": ["value": ["type": "string", "x-mcp-header": "not a field name"]],
        ])) { arguments, _ in
            .text(arguments["value"]?.stringValue ?? "missing")
        }
        try core.register(resource: ResourceDefinition(uri: "fixture://legacy", name: "resource")) { _, _ in [] }
        try core.register(
            prompt: PromptDefinition(name: "guide", arguments: [PromptArgument(name: "topic")]),
            complete: { _, _ in CompletionResult(values: ["garden"]) }
        ) { _, _ in PromptResult(messages: [.user("guide")]) }
        try await withHTTPServer(core, configuration: .init(limits: .init(maxLegacySessions: 1))) { port, _ in
            for params in [#"{}"#, #"{"protocolVersion":"","capabilities":{},"clientInfo":{"name":"fixture","version":"1"}}"#,
                           #"{"protocolVersion":"2025-11-25","capabilities":[],"clientInfo":{"name":"fixture","version":"1"}}"#,
                           #"{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"fixture"}}"#] {
                let invalid = try await legacyExchange(port, legacyRequest("initialize", id: 1, params: params))
                #expect(invalid.status == 400)
                #expect(invalid.headers["mcp-session-id"] == nil)
                try invalid.checkError(-32602, id: 1)
            }
            let modernOffer = try await legacyExchange(port, legacyInitialize(offer: modernVersion))
            #expect(modernOffer.status == 400)
            #expect(modernOffer.headers["mcp-session-id"] == nil)
            try modernOffer.checkError(-32602, id: 1)

            let offer = legacyInitialize(offer: "2025-03-26")
            let mismatchedHeader = try await legacyExchange(port, offer, version: legacyVersion)
            #expect(mismatchedHeader.status == 400)
            #expect(mismatchedHeader.headers["mcp-session-id"] == nil)
            let handshake = try await legacyExchange(port, offer)
            let session = try sessionID(handshake)
            let payload = try legacyResult(handshake, id: 1)
            let caps = try #require(payload["capabilities"] as? [String: Any])
            for name in ["tools", "resources", "prompts", "completions"] {
                let feature = try #require(caps[name] as? [String: Any], Comment(rawValue: name))
                #expect(feature["listChanged"] as? Bool != true)
                #expect(feature["subscribe"] as? Bool != true)
            }
            #expect(caps["logging"] == nil)
            let duplicateHandshake = try await legacyExchange(port, legacyInitialize(), session: session)
            #expect(duplicateHandshake.status == 400)
            #expect(duplicateHandshake.headers["mcp-session-id"] == nil)
            let early = try await legacyExchange(port, legacyRequest("tools/list", id: 2), session: session)
            #expect(early.status == 400)
            try early.checkError(-32600)
            _ = try await legacyResult(legacyExchange(port, legacyRequest("ping", id: 3), session: session), id: 3)
            for _ in 0..<2 {
                try await checkEmpty(legacyExchange(port, initialized, session: session, version: legacyVersion), status: 202)
            }
            let list = try await legacyResult(legacyExchange(port, legacyRequest("tools/list", id: 4), session: session), id: 4)
            let tools = try #require(list["tools"] as? [[String: Any]])
            #expect(tools.compactMap { $0["name"] as? String } == ["legacy-echo"])
            let call = legacyRequest("tools/call", id: 5, params: #"{"name":"legacy-echo","arguments":{"value":"legacy argument"}}"#)
            let echo = try await firstText(legacyExchange(port, call, session: session), id: 5)
            #expect(echo == "legacy argument")
            for (index, method) in ["unknown/rpc", "resources/subscribe", "resources/unsubscribe", "logging/setLevel"].enumerated() {
                let reply = try await legacyExchange(port, legacyRequest(method, id: 6 + index), session: session)
                #expect(reply.status == 200, Comment(rawValue: method))
                try reply.checkError(-32601, id: 6 + index)
            }
            try await checkEmpty(legacyExchange(port, verb: "DELETE", session: session), status: 204)
            let repeatedDelete = try await legacyExchange(port, verb: "DELETE", session: session)
            #expect(repeatedDelete.status == 404)
            let dead = try await legacyExchange(port, legacyRequest("ping", id: 99), session: session)
            #expect(dead.status == 404)
            let replacement = try await readySession(port)
            #expect(replacement != session)
        }
    }

    @Test func headerPrecedenceAndInvalidMessages() async throws {
        try await withHTTPServer(legacyServer()) { port, _ in
            let session = try await readySession(port)
            let ping = legacyRequest("ping", id: 2)
            let unknown = "unknown-session"
            for (verb, value, version, fields, expected) in [
                ("GET", nil, nil, [], 405),
                ("DELETE", nil, nil, [], 400),
                ("GET", nil, "", [], 400),
                ("GET", nil, "unsupported", [], 400),
                ("DELETE", unknown, modernVersion, [], 400),
                ("GET", unknown, legacyVersion, [("mcp-protocol-version", legacyVersion)], 400),
                ("GET", unknown, nil, [("mcp-session-id", session)], 400),
                ("DELETE", "bad session", nil, [], 400),
                ("GET", unknown, legacyVersion, [], 404),
                ("DELETE", unknown, legacyVersion, [], 404),
                ("GET", session, nil, [], 405),
            ] as [(String, String?, String?, [(String, String)], Int)] {
                let wire = legacyWire(port, verb: verb, session: value, version: version, fields: fields)
                let reply = try await HTTPReply(exchange(port, wire))
                #expect(reply.status == expected, "verb \(verb), expected \(expected), got \(reply.status)")
            }
            for (wire, code) in [
                (legacyWire(port, ping), 400),
                (legacyWire(port, "{", session: unknown), 404),
                (legacyWire(port, "{", session: unknown, version: modernVersion), 400),
                (legacyWire(port, ping, session: "bad session"), 400),
                (legacyWire(port, ping, session: session, fields: [("MCP-Session-ID", session)]), 400),
                (legacyWire(port, ping, session: session, version: legacyVersion, fields: [("mcp-protocol-version", legacyVersion)]), 400),
                (legacyWire(port, ping, session: session, accept: "application/json"), 406),
                (legacyWire(port, ping, session: session, contentType: "text/plain"), 415),
            ] {
                let reply = try await HTTPReply(exchange(port, wire))
                #expect(reply.status == code)
            }
            for (body, code) in [("{", -32700), ("[\(ping)]", -32600), (#"{"jsonrpc":"2.0","id":2,"method":false}"#, -32600)] {
                let reply = try await legacyExchange(port, body, session: session)
                #expect(reply.status == 400)
                try reply.checkError(code)
            }
            let clientReply = try await legacyExchange(port, #"{"jsonrpc":"2.0","id":2,"result":{}}"#, session: session)
            #expect(clientReply.status == 400)
            _ = try await legacyResult(legacyExchange(port, ping, session: session), id: 2)
            for id in [1, 2] {
                let reused = try await legacyExchange(port, legacyRequest("ping", id: id), session: session)
                #expect(reused.status == 400)
                try reused.checkError(-32600)
            }
        }
    }

    @Test func dualRoutingKeepsModernCallsOutsideLegacySessions() async throws {
        try await withHTTPServer(legacyServer(dual: true)) { port, _ in
            let session = try await readySession(port)
            let modern = MCPPost(method: "server/discover")
            for sessionHeader in [session, "unknown-session"] {
                let fields = [("Mcp-Session-Id", sessionHeader)]
                let reply = try await HTTPReply(exchange(port, modern.wire(port: port, fields: fields)))
                let payload = try legacyResult(reply, id: 17)
                let caps = try #require(payload["capabilities"] as? [String: Any])
                #expect(caps["logging"] != nil)
                #expect(reply.headers["mcp-session-id"] == nil)
                let omittedVersion = modern.metadata.filter { $0.0 != "MCP-Protocol-Version" }
                let invalid = try await HTTPReply(exchange(port, modern.wire(port: port, fields: fields, metadata: omittedVersion)))
                #expect(invalid.status == 400)
            }
            let unsupported = try await legacyExchange(port, legacyRequest("ping", id: 17), session: session, version: modernVersion)
            #expect(unsupported.status == 400)
            for verb in ["GET", "DELETE"] {
                let reply = try await legacyExchange(port, verb: verb, session: "unknown-session", version: modernVersion)
                #expect(reply.status == 405)
            }
            _ = try await legacyResult(legacyExchange(port, legacyRequest("ping", id: 17), session: session), id: 17)
        }
    }
}

private func heldCall(_ value: String, id: Int = 2) -> String {
    legacyRequest("tools/call", id: id, params: #"{"name":"hold","arguments":{"value":"\#(value)"}}"#)
}

extension HTTPLegacyUnaryContractTests {
    @Test func parallelPostsCorrelateBySessionAndExchange() async throws {
        let core = legacyServer()
        let entered = Observation(Set<String>())
        let released = Observation(Set<String>())
        let cancelled = Observation(Set<String>())
        try core.register(tool: ToolDefinition(name: "hold")) { arguments, _ in
            let value = arguments["value"]?.stringValue ?? "missing"
            return try await withTaskCancellationHandler {
                entered.update { $0.insert(value) }
                guard await observe(within: .seconds(12), { released.current.contains(value) }) else {
                    throw PeerFailure("handler barrier expired or was cancelled")
                }
                return .text(value)
            } onCancel: {
                cancelled.update { $0.insert(value) }
            }
        }
        try await withHTTPServer(core) { port, _ in
            defer { released.update { $0.formUnion(["first", "second", "third", "duplicate"]) } }
            let a = try await readySession(port)
            let b = try await readySession(port)
            #expect(a != b)
            let first = try HTTPPeer(port: port)
            let second = try HTTPPeer(port: port)
            let third = try HTTPPeer(port: port)
            try await first.write(legacyWire(port, heldCall("first"), session: a))
            try await second.write(legacyWire(port, heldCall("second"), session: b))
            try await third.write(legacyWire(port, heldCall("third", id: 3), session: a))
            try #require(await observe { entered.current == ["first", "second", "third"] })
            let duplicate = try await legacyExchange(port, heldCall("duplicate"), session: a)
            #expect(duplicate.status == 400)
            try duplicate.checkError(-32600)
            let unknownCancel = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":999}}"#
            let cancel = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2}}"#
            try await checkEmpty(legacyExchange(port, unknownCancel, session: a), status: 202)
            try await checkEmpty(legacyExchange(port, cancel, session: a), status: 202)
            let cancelledWire = try await first.readToClose()
            #expect(cancelledWire.isEmpty)
            try #require(await observe { cancelled.current.contains("first") })
            released.update { $0.formUnion(["second", "third"]) }
            let bReply = try await HTTPReply(second.readToClose())
            let aReply = try await HTTPReply(third.readToClose())
            #expect(try firstText(bReply, id: 2) == "second")
            #expect(try firstText(aReply, id: 3) == "third")
            #expect(entered.current == ["first", "second", "third"])
            #expect(cancelled.current == ["first"])
            _ = try await legacyResult(legacyExchange(port, legacyRequest("ping", id: 4), session: a), id: 4)
        }
    }

    @Test(arguments: [false, true]) func disconnectOrDeadlineCancelsOnlyItsPost(_ deadline: Bool) async throws {
        let core = legacyServer()
        let started = Observation(false)
        let cancelled = Observation(false)
        try core.register(tool: ToolDefinition(name: "hold")) { _, _ in
            started.update { $0 = true }
            do {
                try await Task.sleep(for: .seconds(12))
            } catch is CancellationError {
                cancelled.update { $0 = true }
                throw CancellationError()
            }
            return .text("late")
        }
        let limits = HTTPServerLimits(maxActiveRequests: 1, requestTimeout: deadline ? .seconds(2) : .seconds(10))
        try await withHTTPServer(core, configuration: .init(limits: limits)) { port, _ in
            let session = try await readySession(port)
            let peer = try HTTPPeer(port: port)
            try await peer.write(legacyWire(port, heldCall("first"), session: session))
            try #require(await observe { started.current })
            if deadline {
                _ = try await peer.readToClose()
            } else {
                peer.disconnect()
            }
            try #require(await observe { cancelled.current })
            let cutoff = ContinuousClock.now + .seconds(3)
            var recovered = false
            while !recovered && ContinuousClock.now < cutoff {
                let reply = try await legacyExchange(port, legacyRequest("ping", id: 3), session: session)
                if reply.status == 200 {
                    _ = try legacyResult(reply, id: 3)
                    recovered = true
                } else {
                    try #require(reply.status == 503)
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
            #expect(recovered)
        }
    }

    @Test func sessionAndRequestCountLimitsReturnCapacity() async throws {
        let core = legacyServer()
        let configuration = HTTPServerConfiguration(limits: .init(maxLegacySessions: 1, maxLegacyRequestIDsPerSession: 2))
        try await withHTTPServer(core, configuration: configuration) { port, server in
            let session = try await readySession(port)
            let refused = try await legacyExchange(port, legacyInitialize())
            #expect(refused.status == 503)
            #expect(refused.headers["mcp-session-id"] == nil)
            _ = try await legacyResult(legacyExchange(port, legacyRequest("ping", id: 2), session: session), id: 2)
            let duplicateAtLimit = try await legacyExchange(port, legacyRequest("ping", id: 2), session: session)
            #expect(duplicateAtLimit.status == 400)
            try duplicateAtLimit.checkError(-32600)
            let exhausted = try await legacyExchange(port, legacyRequest("ping", id: 3), session: session)
            #expect(exhausted.status == 404)
            let dead = try await legacyExchange(port, verb: "GET", session: session)
            #expect(dead.status == 404)
            let replacement = try await readySession(port)
            #expect(replacement != session)
            try #require(await boundedStop(server))
            try await withHTTPServer(core, configuration: configuration) { newPort, _ in
                let another = try await readySession(newPort)
                #expect(another != replacement)
                let prior = try await legacyExchange(newPort, verb: "GET", session: replacement)
                #expect(prior.status == 404)
                _ = try await legacyResult(legacyExchange(newPort, legacyRequest("ping", id: 2), session: another), id: 2)
            }
        }
    }

    @Test func retainedIDBytesAreSharedAndRefusalDoesNotConsumeID() async throws {
        let core = modernServer {
            $0.supportedVersions = [.v2025_11_25]
            $0.budgets.maxRequestIDBytes = 128
        }
        let limits = HTTPServerLimits(maxBufferedLegacyRequestIDBytes: 192)
        try await withHTTPServer(core, configuration: .init(limits: limits)) { port, _ in
            let a = try await readySession(port)
            let b = try await readySession(port)
            let allowed = String(repeating: "z", count: 128)
            let oversized = allowed + "z"
            func ping(_ id: String) -> String {
                #"{"jsonrpc":"2.0","id":"\#(id)","method":"ping"}"#
            }
            let invalid = try await legacyExchange(port, ping(oversized), session: a)
            #expect(invalid.status == 400)
            try invalid.checkError(-32600)
            let first = try await legacyExchange(port, ping(allowed), session: a)
            #expect(first.status == 200)
            #expect(try first.json()["id"] as? String == allowed)
            let refused = try await legacyExchange(port, ping(allowed), session: b)
            #expect(refused.status == 503)
            try await checkEmpty(legacyExchange(port, verb: "DELETE", session: a), status: 204)
            let retried = try await legacyExchange(port, ping(allowed), session: b)
            #expect(retried.status == 200)
            let envelope = try retried.json()
            #expect(envelope["id"] as? String == allowed)
            #expect(envelope["result"] is [String: Any])
        }
    }

    @Test func expiryReclaimsUnacknowledgedSessionButPreservesActiveExchange() async throws {
        let core = legacyServer()
        let started = Observation(false)
        let release = Observation(false)
        let cancelled = Observation(false)
        try core.register(tool: ToolDefinition(name: "hold")) { _, _ in
            try await withTaskCancellationHandler {
                started.update { $0 = true }
                guard await observe(within: .seconds(14), { release.current }) else {
                    throw PeerFailure("handler barrier expired or was cancelled")
                }
            } onCancel: {
                cancelled.update { $0 = true }
            }
            return .text("finished")
        }
        let idle = Duration.seconds(3)
        let limits = HTTPServerLimits(requestTimeout: .seconds(12), maxLegacySessions: 2, legacySessionIdleTimeout: idle)
        try await withHTTPServer(core, configuration: .init(limits: limits)) { port, _ in
            defer { release.update { $0 = true } }
            let active = try await readySession(port)
            let work = try HTTPPeer(port: port)
            try await work.write(legacyWire(port, heldCall("first"), session: active))
            try #require(await observe { started.current })
            let tentative = try await sessionID(legacyExchange(port, legacyInitialize()))
            let atLimit = try await legacyExchange(port, legacyInitialize())
            #expect(atLimit.status == 503)
            try await Task.sleep(for: idle + .milliseconds(400))
            // No operation on the tentative session precedes the attempt to allocate its slot.
            let replacement = try await readySession(port)
            #expect(replacement != tentative)
            let expired = try await legacyExchange(port, verb: "GET", session: tentative)
            #expect(expired.status == 404)
            let stillActive = try await legacyExchange(port, verb: "GET", session: active)
            #expect(stillActive.status == 405)
            #expect(!cancelled.current)
            release.update { $0 = true }
            let reply = try await HTTPReply(work.readToClose())
            #expect(try firstText(reply, id: 2) == "finished")
            _ = try await legacyResult(legacyExchange(port, legacyRequest("ping", id: 3), session: active), id: 3)
        }
    }
}

extension HTTPLegacyUnaryContractTests {
    @Test func deleteClosesActiveExchangeAndReturnsOnlyItsSessionSlot() async throws {
        let core = legacyServer()
        let entered = Observation(false)
        let cancelled = Observation(false)
        let release = Observation(false)
        try core.register(tool: ToolDefinition(name: "hold")) { _, _ in
            try await withTaskCancellationHandler {
                entered.update { $0 = true }
                // Keep the handler alive until the test has observed the replacement session.
                let cutoff = ContinuousClock.now + .seconds(12)
                while !release.current {
                    guard ContinuousClock.now < cutoff else { throw PeerFailure("handler barrier expired") }
                    await withCheckedContinuation { continuation in
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) {
                            continuation.resume()
                        }
                    }
                }
            } onCancel: {
                cancelled.update { $0 = true }
            }
            return .text("late")
        }
        let limits = HTTPServerLimits(requestTimeout: .seconds(15), maxLegacySessions: 2)
        try await withHTTPServer(core, configuration: .init(limits: limits)) { port, _ in
            defer { release.update { $0 = true } }
            let a = try await readySession(port)
            let b = try await readySession(port)
            let peer = try HTTPPeer(port: port)
            try await peer.write(legacyWire(port, heldCall("deleted"), session: a))
            try #require(await observe { entered.current })
            try await checkEmpty(legacyExchange(port, verb: "DELETE", session: a), status: 204)
            let closed = try await peer.readToClose()
            #expect(closed.isEmpty)
            try #require(await observe { cancelled.current })

            let dead = try await legacyExchange(port, legacyRequest("ping", id: 3), session: a)
            #expect(dead.status == 404)
            let replacement = try await readySession(port)
            #expect(replacement != a && replacement != b)
            _ = try await legacyResult(legacyExchange(port, legacyRequest("ping", id: 2), session: b), id: 2)
            _ = try await legacyResult(legacyExchange(port, legacyRequest("ping", id: 2), session: replacement), id: 2)
        }
    }
}
