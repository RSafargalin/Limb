import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

private let reverseVersion = "2025-11-25"
private let reverseCapabilities = #"{"roots":{},"sampling":{},"elicitation":{"form":{},"url":{}}}"#

private enum ReverseKind: String, CaseIterable, Sendable {
    case roots, sampling, form, url

    var method: String {
        switch self {
        case .roots: "roots/list"
        case .sampling: "sampling/createMessage"
        case .form, .url: "elicitation/create"
        }
    }

    var payload: String {
        switch self {
        case .roots: #"{"roots":[{"uri":"file:///fixture"}]}"#
        case .sampling: #"{"role":"assistant","content":{"type":"text","text":"sampled"},"model":"fixture"}"#
        case .form: #"{"action":"accept","content":{"name":"planted"}}"#
        case .url: #"{"action":"decline"}"#
        }
    }

    var expected: String {
        switch self {
        case .roots: "file:///fixture"
        case .sampling: "sampled"
        case .form: "planted"
        case .url: "decline"
        }
    }

    func ask(_ context: RequestContext) async throws -> String {
        switch self {
        case .roots:
            return try await context.roots("workspace").map(\.uri).joined(separator: ",")
        case .sampling:
            return try await context.sample("sample", SamplingRequest(prompt: "Choose a plant", maxTokens: 8)).text ?? ""
        case .form:
            let reply = try await context.elicit("form", message: "Choose a plant", schema: [
                "type": "object", "properties": ["name": ["type": "string"]], "required": ["name"],
            ])
            return reply.content?["name"]?.stringValue ?? ""
        case .url:
            let reply = try await context.elicit("url", message: "Open the page", url: "https://example.com/fixture", elicitationID: "fixture")
            return reply.action == .decline ? "decline" : "unexpected action"
        }
    }
}

private struct ReverseFixture {
    let server: Server
    let outcomes = Observation<[String]>([])

    init(timeout: Double = 15) throws {
        server = modernServer {
            $0.supportedVersions = [.v2025_11_25]
            $0.clientRequestTimeoutSeconds = timeout
        }
        try server.register(tool: ToolDefinition(name: "ask", inputSchema: ["type": "object"])) { [outcomes] arguments, context in
            let kind = try #require(arguments["kind"]?.stringValue.flatMap(ReverseKind.init(rawValue:)))
            let outcome: String
            do {
                outcome = try await kind.ask(context)
            } catch let error as MCPError where error.code == 1234 {
                outcome = "peer error: \(error.message)"
            } catch let error as MCPError where error.code == -31003 {
                outcome = "deadline"
            } catch {
                outcome = "input failed"
            }
            outcomes.update { $0.append(outcome) }
            return .text(outcome)
        }
    }
}

private func reverseSession(
    _ port: UInt16, capabilities: String = reverseCapabilities, initializeID: Int? = nil
) async throws -> String {
    let wireID = initializeID.map(String.init) ?? #""initialize""#
    let expectedID = initializeID.map { $0 as Any } ?? "initialize"
    let body = #"{"jsonrpc":"2.0","id":\#(wireID),"method":"initialize","params":{"protocolVersion":"\#(reverseVersion)","capabilities":\#(capabilities),"clientInfo":{"name":"reverse-fixture","version":"1"}}}"#
    let reply = try await legacyExchange(port, body)
    try #require(reply.status == 200)
    let result = try wireResult(reply.json(), id: expectedID)
    #expect(result["protocolVersion"] as? String == reverseVersion)
    let session = try #require(reply.headers["mcp-session-id"])
    let initialized = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
    try await reverseControl(port, session: session, body: initialized)
    return session
}

private func reverseControl(_ port: UInt16, session: String, body: String) async throws {
    let reply = try await legacyExchange(port, body, session: session, version: reverseVersion)
    try #require(reply.status == 202)
    #expect(reply.body.isEmpty)
}

private func reverseCall(_ kind: ReverseKind, id: String) -> String {
    #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"ask","arguments":{"kind":"\#(kind.rawValue)"}}}"#
}

private func reverseStream(_ port: UInt16, session: String, body: String) async throws -> StreamingHTTPPeer {
    let stream = try StreamingHTTPPeer(port: port)
    try await stream.write(legacyWire(port, body, session: session, version: reverseVersion))
    try await stream.head().checkSSE()
    return stream
}

private struct ReverseID {
    let value: Any
    let wire: String

    init(_ value: Any?) throws {
        let id = try #require(value)
        try #require(id is String || id is Int)
        self.value = id
        wire = String(decoding: try JSONSerialization.data(withJSONObject: id, options: .fragmentsAllowed), as: UTF8.self)
    }

    func response(_ member: String) -> String {
        #"{"jsonrpc":"2.0","id":\#(wire),\#(member)}"#
    }
}

private func reverseRequest(_ stream: StreamingHTTPPeer, kind: ReverseKind) async throws -> ReverseID {
    let frame = try #require(await stream.next())
    try #require(frame["method"] as? String == kind.method)
    #expect(frame["jsonrpc"] as? String == "2.0")
    #expect(frame["result"] == nil && frame["error"] == nil)
    switch kind {
    case .roots:
        break
    case .sampling:
        let params = try #require(frame["params"] as? [String: Any])
        #expect(params["maxTokens"] as? Int == 8)
    case .form:
        let params = try #require(frame["params"] as? [String: Any])
        #expect(params["message"] as? String == "Choose a plant")
        #expect(params["requestedSchema"] is [String: Any])
    case .url:
        let params = try #require(frame["params"] as? [String: Any])
        #expect(params["mode"] as? String == "url")
        #expect(params["url"] as? String == "https://example.com/fixture")
        #expect(params["elicitationId"] as? String == "fixture")
    }
    return try ReverseID(frame["id"])
}

private func reverseTerminal(_ stream: StreamingHTTPPeer, id: Any, text: String) async throws {
    let frame = try #require(await stream.next())
    let result = try wireResult(frame, id: id)
    #expect(try wireText(result) == text)
    try await stream.checkEnd()
}

@Suite(.serialized) struct HTTPLegacyReverseRPCContractTests {
    @Test func aServerIssuedResponseIDMayExceedThePeerRequestIDBudget() async throws {
        let server = modernServer {
            $0.supportedVersions = [.v2025_11_25]
            $0.budgets.maxRequestIDBytes = 1
        }
        let callbackCount = 11
        try server.register(tool: ToolDefinition(name: "repeated-roots")) { _, context in
            var uris: [String] = []
            for index in 0..<callbackCount {
                let roots = try await context.roots("workspace-\(index)")
                uris.append(contentsOf: roots.map(\.uri))
            }
            return .text(uris.joined(separator: ","))
        }
        try await withHTTPServer(server, configuration: .init(enableLegacyPostSSE: true)) { port, _ in
            let session = try await reverseSession(port, capabilities: #"{"roots":{}}"#, initializeID: 1)
            let call = legacyRequest("tools/call", id: 2, params: #"{"name":"repeated-roots","arguments":{}}"#)
            let stream = try await reverseStream(port, session: session, body: call)
            var sawIDOutsidePeerBudget = false
            var expected: [String] = []
            for index in 0..<callbackCount {
                let id = try await reverseRequest(stream, kind: .roots)
                let spelling = (id.value as? String) ?? id.wire
                sawIDOutsidePeerBudget = sawIDOutsidePeerBudget || spelling.utf8.count > 1
                let uri = "file:///fixture-\(index)"
                let body = id.response(#""result":{"roots":[{"uri":"\#(uri)"}]}"#)
                let reply = try await legacyExchange(port, body, session: session, version: reverseVersion)
                try #require(reply.status == 202, "callback \(index) used server-issued ID \(id.wire)")
                #expect(reply.body.isEmpty)
                expected.append(uri)
            }
            #expect(sawIDOutsidePeerBudget)
            try await reverseTerminal(stream, id: 2, text: expected.joined(separator: ","))
        }
    }

    @Test(arguments: ReverseKind.allCases)
    fileprivate func callbackResponseCrossesTheControlReserveWhileTheCallHoldsTheOrdinarySlot(_ kind: ReverseKind) async throws {
        let fixture = try ReverseFixture()
        let limits = HTTPServerLimits(maxActiveRequests: 1)
        try await withHTTPServer(fixture.server, configuration: .init(limits: limits, enableLegacyPostSSE: true)) { port, _ in
            let session = try await reverseSession(port)
            let stream = try await reverseStream(port, session: session, body: reverseCall(kind, id: "501"))
            let callback = try await reverseRequest(stream, kind: kind)

            // The handler is waiting on this callback and still occupies HTTP admission.
            let blocked = try await legacyExchange(port, legacyRequest("ping", id: 502), session: session, version: reverseVersion)
            try #require(blocked.status == 503)
            try await reverseControl(port, session: session, body: callback.response(#""result":\#(kind.payload)"#))
            try await reverseTerminal(stream, id: 501, text: kind.expected)
        }
    }

    @Test func malformedEnvelopesLeaveTheWaiterLiveYetTypedPayloadAndPeerErrorFinishTheirOwnWaiters() async throws {
        let fixture = try ReverseFixture()
        try await withHTTPServer(fixture.server, configuration: .init(enableLegacyPostSSE: true)) { port, _ in
            let session = try await reverseSession(port)
            let first = try await reverseStream(port, session: session, body: reverseCall(.roots, id: "601"))
            let firstID = try await reverseRequest(first, kind: .roots)
            let second = try await reverseStream(port, session: session, body: reverseCall(.roots, id: "602"))
            let secondID = try await reverseRequest(second, kind: .roots)
            try #require(firstID.wire != secondID.wire)

            for malformed in [
                firstID.response(#""result":[]"#),
                firstID.response(#""error":{"code":1234}"#),
                firstID.response(#""error":{"code":1234.5,"message":"fractional"}"#),
                firstID.response(#""result":{},"error":{"code":1234,"message":"ambiguous"}"#),
                #"{"jsonrpc":"2.0","result":{"roots":[]}}"#,
            ] {
                let rejected = try await legacyExchange(port, malformed, session: session, version: reverseVersion)
                try #require(rejected.status == 400)
            }
            try await reverseControl(port, session: session, body: secondID.response(#""result":{"roots":"invalid"}"#))
            try await reverseTerminal(second, id: 602, text: "input failed")
            try await reverseControl(port, session: session, body: firstID.response(#""error":{"code":1234,"message":"declined by peer"}"#))
            try await reverseTerminal(first, id: 601, text: "peer error: declined by peer")
        }
    }

    @Test func oneHandlerCanCollectSeveralRepliesInReverseOrder() async throws {
        let server = legacyServer()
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
            let session = try await reverseSession(port)
            let call = legacyRequest("tools/call", id: 651, params: #"{"name":"gather","arguments":{}}"#)
            let stream = try await reverseStream(port, session: session, body: call)
            let first = try #require(await stream.next())
            let second = try #require(await stream.next())
            let firstMethod = try #require(first["method"] as? String)
            let secondMethod = try #require(second["method"] as? String)
            try #require(Set([firstMethod, secondMethod]) == Set([ReverseKind.roots.method, ReverseKind.sampling.method]))
            let firstID = try ReverseID(first["id"])
            let secondID = try ReverseID(second["id"])
            try #require(firstID.wire != secondID.wire)
            for (id, method) in [(secondID, secondMethod), (firstID, firstMethod)] {
                let payload = method == ReverseKind.roots.method ? ReverseKind.roots.payload : ReverseKind.sampling.payload
                try await reverseControl(port, session: session, body: id.response(#""result":\#(payload)"#))
            }
            try await reverseTerminal(stream, id: 651, text: "file:///fixture|sampled")
        }
    }

    @Test func liveSessionsAndOppositeDirectionsOwnTheirIDsIndependently() async throws {
        let fixture = try ReverseFixture()
        try await withHTTPServer(fixture.server, configuration: .init(enableLegacyPostSSE: true)) { port, _ in
            let firstSession = try await reverseSession(port)
            let secondSession = try await reverseSession(port)
            let first = try await reverseStream(port, session: firstSession, body: reverseCall(.roots, id: "701"))
            let firstID = try await reverseRequest(first, kind: .roots)
            let second = try await reverseStream(port, session: secondSession, body: reverseCall(.roots, id: "701"))
            let secondID = try await reverseRequest(second, kind: .roots)

            if firstID.wire != "701" && firstID.wire != #""initialize""# {
                // Reuse the server-issued ID in this session's client direction while its callback is pending.
                let ping = #"{"jsonrpc":"2.0","id":\#(firstID.wire),"method":"ping"}"#
                let peer = try await reverseStream(port, session: firstSession, body: ping)
                _ = try wireResult(#require(await peer.next()), id: firstID.value)
                try await peer.checkEnd()
            }
            let unknown = #"{"jsonrpc":"2.0","id":"unissued-reverse-id","result":{"roots":[]}}"#
            try await reverseControl(port, session: secondSession, body: unknown)
            if firstID.wire != secondID.wire {
                try await reverseControl(port, session: secondSession, body: firstID.response(#""result":{"roots":[]}"#))
            }
            try await reverseControl(port, session: secondSession, body: secondID.response(#""result":{"roots":[{"uri":"file:///second"}]}"#))
            try await reverseTerminal(second, id: 701, text: "file:///second")
            try await reverseControl(port, session: firstSession, body: firstID.response(#""result":{"roots":[{"uri":"file:///first"}]}"#))
            try await reverseTerminal(first, id: 701, text: "file:///first")
        }
    }

    @Test func aDeadlineWithdrawsOnTheOriginalWriterAndLateRepliesAreAcknowledged() async throws {
        let fixture = try ReverseFixture(timeout: 1)
        try await withHTTPServer(fixture.server, configuration: .init(enableLegacyPostSSE: true)) { port, _ in
            let session = try await reverseSession(port)
            let stream = try await reverseStream(port, session: session, body: reverseCall(.roots, id: "801"))
            let callback = try await reverseRequest(stream, kind: .roots)
            let withdrawal = try #require(await stream.next())
            #expect(withdrawal["method"] as? String == "notifications/cancelled")
            let params = try #require(withdrawal["params"] as? [String: Any])
            checkWireID(params["requestId"], callback.value)
            try await reverseTerminal(stream, id: 801, text: "deadline")
            try await reverseControl(port, session: session, body: callback.response(#""result":\#(ReverseKind.roots.payload)"#))

            let next = try await reverseStream(port, session: session, body: reverseCall(.roots, id: "802"))
            let nextID = try await reverseRequest(next, kind: .roots)
            #expect(nextID.wire != callback.wire)
            try await reverseControl(port, session: session, body: nextID.response(#""result":\#(ReverseKind.roots.payload)"#))
            try await reverseTerminal(next, id: 802, text: ReverseKind.roots.expected)
        }
    }

    @Test func cancellingTheOriginReleasesItsWaiterBeforeALateReply() async throws {
        let fixture = try ReverseFixture()
        try await withHTTPServer(fixture.server, configuration: .init(enableLegacyPostSSE: true)) { port, _ in
            let session = try await reverseSession(port)
            let stream = try await reverseStream(port, session: session, body: reverseCall(.roots, id: "851"))
            let callback = try await reverseRequest(stream, kind: .roots)
            let cancellation = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":851}}"#
            try await reverseControl(port, session: session, body: cancellation)
            try #require(await observe { fixture.outcomes.current == ["input failed"] })
            try await reverseControl(port, session: session, body: callback.response(#""result":\#(ReverseKind.roots.payload)"#))

            let next = try await reverseStream(port, session: session, body: reverseCall(.roots, id: "852"))
            let nextID = try await reverseRequest(next, kind: .roots)
            #expect(nextID.wire != callback.wire)
            try await reverseControl(port, session: session, body: nextID.response(#""result":\#(ReverseKind.roots.payload)"#))
            try await reverseTerminal(next, id: 852, text: ReverseKind.roots.expected)
        }
    }

    @Test func anIssuedCallbackCanFinishAfterItsForegroundSocketResets() async throws {
        let fixture = try ReverseFixture()
        try await withHTTPServer(fixture.server, configuration: .init(enableLegacyPostSSE: true)) { port, _ in
            let session = try await reverseSession(port)
            let stream = try await reverseStream(port, session: session, body: reverseCall(.roots, id: "901"))
            let callback = try await reverseRequest(stream, kind: .roots)
            try stream.resetConnection()
            try await reverseControl(port, session: session, body: callback.response(#""result":\#(ReverseKind.roots.payload)"#))
            try #require(await observe { fixture.outcomes.current == [ReverseKind.roots.expected] })
        }
    }

    @Test func deletingTheSessionBeforeItsCallbackReplyRejectsThatReply() async throws {
        let fixture = try ReverseFixture()
        try await withHTTPServer(fixture.server, configuration: .init(enableLegacyPostSSE: true)) { port, _ in
            let session = try await reverseSession(port)
            let stream = try await reverseStream(port, session: session, body: reverseCall(.roots, id: "951"))
            let callback = try await reverseRequest(stream, kind: .roots)

            let deletion = try await legacyExchange(port, verb: "DELETE", session: session, version: reverseVersion)
            try #require(deletion.status == 204)
            #expect(deletion.body.isEmpty)
            let late = callback.response(#""result":\#(ReverseKind.roots.payload)"#)
            let rejected = try await legacyExchange(port, late, session: session, version: reverseVersion)
            #expect(rejected.status == 404)
            try #require(await observe { fixture.outcomes.current == ["input failed"] })

            let replacement = try await reverseSession(port)
            let fresh = try await reverseStream(port, session: replacement, body: reverseCall(.roots, id: "951"))
            let freshID = try await reverseRequest(fresh, kind: .roots)
            let rejectedAgain = try await legacyExchange(port, late, session: session, version: reverseVersion)
            #expect(rejectedAgain.status == 404)
            let current = freshID.response(#""result":{"roots":[{"uri":"file:///replacement"}]}"#)
            try await reverseControl(port, session: replacement, body: current)
            try await reverseTerminal(fresh, id: 951, text: "file:///replacement")
            #expect(fixture.outcomes.current == ["input failed", "file:///replacement"])
        }
    }

    @Test(arguments: ReverseKind.allCases)
    fileprivate func noCapabilityRejectsBeforeIssuingACallback(_ kind: ReverseKind) async throws {
        let fixture = try ReverseFixture()
        try await withHTTPServer(fixture.server, configuration: .init(enableLegacyPostSSE: true)) { port, _ in
            let session = try await reverseSession(port, capabilities: "{}")
            let stream = try await reverseStream(port, session: session, body: reverseCall(kind, id: "1001"))
            try await reverseTerminal(stream, id: 1001, text: "input failed")
        }
    }

    @Test func unaryDoesNotDispatchAReverseRequestEvenWithCapability() async throws {
        let fixture = try ReverseFixture()
        try await withHTTPServer(fixture.server) { port, _ in
            let session = try await reverseSession(port)
            let reply = try await legacyExchange(port, reverseCall(.roots, id: "1101"), session: session, version: reverseVersion)
            let result = try legacyResult(reply, id: 1101)
            #expect(try wireText(result) == "input failed")
        }
    }
}
