import LimbClient
import LimbCore
import LimbHTTPClient
import NIOCore
import Synchronization
import Testing

private let revision = "2025-11-25"
private let toolResult: JSONValue = ["content": [["type": "text", "text": "done"]]]
private let formParams: JSONValue = [
    "mode": "form", "message": "Name?",
    "requestedSchema": ["type": "object", "properties": ["name": ["type": "string"]], "required": ["name"]],
]
private let urlParams: JSONValue = [
    "mode": "url", "message": "Sign in", "url": "https://example.test/", "elicitationId": "account-42",
]
private let samplingParams: JSONValue = [
    "maxTokens": 20, "messages": [["role": "user", "content": ["type": "text", "text": "What is 2+2?"]]],
]

private extension RecordedPost {
    var reverseAnswer: Bool { requestLine.hasPrefix("POST ") && body["method"] == nil }
    var reverseGET: Bool { requestLine.hasPrefix("GET ") }
}

private func reverseOptions(_ handlers: ClientInputHandlers, maxPending: Int = 1) -> HTTPClientOptions {
    .init(timeout: .seconds(5), maxPending: maxPending, inputHandlers: handlers, legacyVersion: .v2025_11_25)
}

private func reverseReply(_ post: RecordedPost, session: String = "reverse-peer") -> RawReply {
    if post.method == "initialize" {
        return .fixed(post.result([
            "protocolVersion": .string(revision), "capabilities": ["tools": [:]],
            "serverInfo": ["name": "reverse-peer", "version": "1"],
        ]), fields: ["Mcp-Session-Id: \(session)"])
    }
    if post.method == "notifications/initialized" || post.reverseAnswer {
        return .fixed(status: 202)
    }
    return .fixed(status: 204)
}

private func reverseFrame(_ json: String, cursor: String? = nil) -> String {
    (cursor.map { "id: \($0)\n" } ?? "") + "data: \(json)\n\n"
}

private func reverseRequest(
    _ id: JSONValue, _ method: String, params: JSONValue? = nil, cursor: String? = nil
) -> String {
    var fields: JSONObject = ["jsonrpc": "2.0", "id": id, "method": .string(method)]
    fields["params"] = params
    return reverseFrame(JSONValue.object(fields).description, cursor: cursor)
}

private func reverseNotice(_ method: String, _ params: JSONValue) -> String {
    let message: JSONValue = ["jsonrpc": "2.0", "method": .string(method), "params": params]
    return reverseFrame(message.description)
}

private func reverseChunk(_ body: String, end: Bool = false) -> RawReply {
    RawReply("\(String(body.utf8.count, radix: 16))\r\n\(body)\r\n" + (end ? "0\r\n\r\n" : ""))
}

private func requirePost(
    _ peer: RawHTTPPeer, where matches: @escaping @Sendable (RecordedPost) -> Bool
) async throws -> RecordedPost {
    try await waitForPeer { peer.posts.contains(where: matches) }
    let matched = peer.posts.first(where: matches)
    return try #require(matched)
}

private func requireReverseAnswer(_ peer: RawHTTPPeer, _ id: JSONValue, source: RecordedPost) async throws -> RecordedPost {
    let answer = try await requirePost(peer) { $0.reverseAnswer && $0.id == id }
    #expect(answer.requestLine == "POST /mcp?route=fixture HTTP/1.1")
    #expect(answer.connection != source.connection)
    #expect(answer.headers["mcp-session-id"] == source.headers["mcp-session-id"])
    #expect(answer.headers["mcp-protocol-version"] == revision)
    #expect(answer.body["jsonrpc"] == "2.0")
    #expect(answer.body["params"] == nil)
    return answer
}

private func checkCallback(_ context: ClientInputContext, id: RequestID, method: String) {
    #expect(context.protocolVersion.rawValue == revision)
    #expect(context.serverInfo?.name == "reverse-peer")
    #expect(context.legacyRequestID == id)
    #expect(context.method == method)
    #expect(context.deadline > ContinuousClock.now)
}

@Suite(.timeLimit(.minutes(1)))
struct HTTPLegacyReverseRPCContractTests {
    @Test(arguments: [false, true])
    func typedCallbacksUseSeparateSessionPOSTs(standaloneGET: Bool) async throws {
        let handlers = ClientInputHandlers(
            elicitForm: { request, context in
                checkCallback(context, id: RequestID(91), method: "elicitation/create")
                #expect(request.message == "Name?")
                return .init(action: .accept, content: ["name": "Ada"])
            },
            elicitURL: { request, context in
                checkCallback(context, id: RequestID("91"), method: "elicitation/create")
                #expect(request.elicitationID == "account-42")
                return .init(action: .accept)
            },
            sample: { request, context in
                checkCallback(context, id: RequestID("73"), method: "sampling/createMessage")
                #expect(request.params["maxTokens"] == 20)
                return .init(role: .assistant, content: ["type": "text", "text": "Four"], model: "fixture")
            },
            roots: { context in
                checkCallback(context, id: RequestID(73), method: "roots/list")
                return [.init(uri: "file:///workspace")]
            }
        )
        let exchanges: [(JSONValue, String, JSONValue)] = [
            (73, reverseRequest(73, "roots/list"), ["roots": [["uri": "file:///workspace"]]]),
            ("73", reverseRequest("73", "sampling/createMessage", params: samplingParams),
             ["role": "assistant", "model": "fixture", "content": ["type": "text", "text": "Four"]]),
            (91, reverseRequest(91, "elicitation/create", params: formParams), ["action": "accept", "content": ["name": "Ada"]]),
            ("91", reverseRequest("91", "elicitation/create", params: urlParams), ["action": "accept"]),
        ]
        try await withRawPeer(route: { post, _ in
            if post.reverseGET || post.method == "tools/call" { return .stream(": ready\n\n") }
            return reverseReply(post)
        }) { peer, url in
            try await withClient(url, options: reverseOptions(handlers, maxPending: 4)) { client in
                let initializePost = peer.posts.first { $0.method == "initialize" }
                let initialize = try #require(initializePost)
                #expect(initialize.params["protocolVersion"] == .string(revision))
                #expect(initialize.params["capabilities"] == [
                    "roots": [:], "sampling": [:], "elicitation": ["form": [:], "url": [:]],
                ])
                if standaloneGET {
                    let handle = try await client.backgroundEvents()
                    let get = try await requirePost(peer) { $0.reverseGET }
                    try await exercise(exchanges, peer: peer, source: get)
                    await handle.cancel()
                } else {
                    let call = Task { try await client.callTool("typed") }
                    defer { call.cancel() }
                    let post = try await requirePost(peer) { $0.method == "tools/call" }
                    try await exercise(exchanges, peer: peer, source: post)
                    try await peer.send(reverseChunk(reverseFrame(post.result(toolResult)), end: true), on: post)
                    #expect(try await call.value.value.content == [.text("done")])
                }
                #expect(peer.posts.filter(\.reverseAnswer).count == exchanges.count)
            }
        }
    }

    private func exercise(
        _ exchanges: [(JSONValue, String, JSONValue)], peer: RawHTTPPeer, source: RecordedPost
    ) async throws {
        for (id, request, result) in exchanges {
            try await peer.send(reverseChunk(request), on: source)
            let answer = try await requireReverseAnswer(peer, id, source: source)
            #expect(answer.body == ["jsonrpc": "2.0", "id": id, "result": result])
        }
    }
}

private final class ReverseTestState<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>

    init(_ value: Value) {
        storage = Mutex(value)
    }

    func withLock<Result: Sendable>(_ body: (inout Value) -> Result) -> Result {
        storage.withLock { body(&$0) }
    }
}

private final class HeldReverseCallback: Sendable {
    private let state = Mutex((calls: 0, released: false, cancelled: false, returning: false))

    var calls: Int { state.withLock { $0.calls } }
    var cancelled: Bool { state.withLock { $0.cancelled } }
    var returning: Bool { state.withLock { $0.returning } }

    func release() { state.withLock { $0.released = true } }

    func hold() async {
        state.withLock { $0.calls += 1 }
        await withTaskCancellationHandler {
            // Keep running after cancellation to exercise the late-return path.
            await Task.detached {
                let deadline = ContinuousClock.now + .seconds(8)
                while !self.state.withLock({ $0.released }), ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }.value
        } onCancel: {
            self.state.withLock { $0.cancelled = true }
        }
        state.withLock { $0.returning = true }
    }
}

extension HTTPLegacyReverseRPCContractTests {
    @Test func activeCallbackSurvivesResumeAndReplayWithOppositeDirectionID() async throws {
        let held = HeldReverseCallback()
        let original = Mutex<RecordedPost?>(nil)
        let progress = ReverseTestState<[String]>([])
        let handlers = ClientInputHandlers(roots: { _ in
            await held.hold()
            return [.init(uri: "file:///workspace")]
        })
        try await withRawPeer(route: { post, _ in
            if post.method == "tools/call" {
                original.withLock { $0 = post }
                return .stream("retry: 0\n" + reverseRequest(post.id, "roots/list", cursor: "accepted"))
            }
            if post.reverseGET, let call = original.withLock({ $0 }) {
                let token = call.params["_meta"]?["progressToken"] ?? .null
                return .stream(
                    reverseRequest(call.id, "roots/list", cursor: "replayed")
                    + reverseNotice("notifications/progress", ["progressToken": token, "progress": 2, "message": "resumed"])
                )
            }
            return reverseReply(post)
        }) { peer, url in
            try await withClient(url, options: reverseOptions(handlers)) { client in
                let call = Task {
                    try await client.callTool("resume", options: .init(timeout: .seconds(5), onProgress: { event in
                        progress.withLock { $0.append(event.message ?? "") }
                    }))
                }
                defer {
                    call.cancel()
                    held.release()
                }
                let post = try await requirePost(peer) { $0.method == "tools/call" }
                try await waitForPeer { held.calls == 1 }
                let token = try #require(post.params["_meta"]?["progressToken"])
                try await peer.send(reverseChunk(
                    reverseNotice("notifications/progress", ["progressToken": token, "progress": 1, "message": "before EOF"]),
                    end: true
                ), on: post)
                let resumed = try await requirePost(peer) { $0.reverseGET }
                #expect(resumed.headers["last-event-id"] == "accepted")
                #expect(resumed.headers["mcp-session-id"] == post.headers["mcp-session-id"])
                try await waitForPeer { progress.withLock { $0.contains("resumed") } }
                #expect(held.calls == 1)
                #expect(!held.cancelled)
                #expect(peer.posts.filter(\.reverseAnswer).isEmpty)

                held.release()
                let answer = try await requireReverseAnswer(peer, post.id, source: resumed)
                #expect(answer.body["result"] == ["roots": [["uri": "file:///workspace"]]])
                try await peer.send(reverseChunk(reverseFrame(post.result(toolResult)), end: true), on: resumed)
                #expect(try await call.value.value.content == [.text("done")])
                #expect(held.calls == 1)
                #expect(peer.posts.filter(\.reverseAnswer).count == 1)
            }
        }
    }

    @Test func reverseCancellationLeavesOppositeDirectionCallAndProgressAlive() async throws {
        let held = HeldReverseCallback()
        let progress = ReverseTestState(false)
        let handlers = ClientInputHandlers(roots: { _ in
            await held.hold()
            return [.init(uri: "file:///late")]
        })
        try await withRawPeer(route: { post, _ in
            if post.method == "tools/call" { return .stream(reverseRequest(post.id, "roots/list")) }
            return reverseReply(post)
        }) { peer, url in
            try await withClient(url, options: reverseOptions(handlers)) { client in
                let call = Task {
                    try await client.callTool("cancel", options: .init(timeout: .seconds(5), onProgress: { event in
                        progress.withLock { $0 = event.message == "while cancelled" }
                    }))
                }
                defer {
                    call.cancel()
                    held.release()
                }
                let source = try await requirePost(peer) { $0.method == "tools/call" }
                try await waitForPeer { held.calls == 1 }
                let token = try #require(source.params["_meta"]?["progressToken"])
                try await peer.send(reverseChunk(
                    reverseNotice("notifications/cancelled", ["requestId": source.id, "reason": "fixture"])
                    + reverseNotice("notifications/progress", [
                        "progressToken": token, "progress": 1, "message": "while cancelled",
                    ])
                ), on: source)
                try await waitForPeer { held.cancelled && progress.withLock { $0 } }
                held.release()
                try await waitForPeer { held.returning }
                // Give the worker a window to attempt a late response while its SSE remains open.
                try await Task.sleep(for: .milliseconds(100))
                #expect(peer.posts.filter(\.reverseAnswer).isEmpty)
                try await peer.send(reverseChunk(reverseFrame(source.result(toolResult)), end: true), on: source)
                #expect(try await call.value.value.content == [.text("done")])
                #expect(peer.posts.filter(\.reverseAnswer).isEmpty)
            }
        }
    }
}

extension HTTPLegacyReverseRPCContractTests {
    @Test(arguments: [true, false])
    func earlyURLCompletionRequiresWholeEmpty202(empty: Bool) async throws {
        let observed = ReverseTestState<[String]>([])
        let handlers = ClientInputHandlers(elicitURL: { _, _ in .init(action: .accept) })
        try await withRawPeer(route: { post, _ in
            if post.reverseGET { return .stream(reverseRequest("url", "elicitation/create", params: urlParams)) }
            if post.reverseAnswer {
                return RawReply("HTTP/1.1 202 Accepted\r\nTransfer-Encoding: chunked\r\n\r\n")
            }
            return reverseReply(post)
        }) { peer, url in
            try await withClient(url, options: reverseOptions(handlers)) { client in
                let completions = await client.elicitationCompletions()
                let read = Task {
                    for await id in completions { observed.withLock { $0.append(id) } }
                }
                defer { read.cancel() }
                let handle = try await client.backgroundEvents()
                var events = handle.makeAsyncIterator()
                let source = try await requirePost(peer) { $0.reverseGET }
                let answer = try await requireReverseAnswer(peer, "url", source: source)
                #expect(answer.body["result"] == ["action": "accept"])
                try await waitForPeer { peer.hasWritten("url") }
                try await peer.send(reverseChunk(
                    reverseNotice("notifications/elicitation/complete", ["elicitationId": "account-42"])
                        + reverseNotice("notifications/fixture-fence", [:])
                ), on: source)
                #expect(try await events.next()?.method == "notifications/fixture-fence")
                try await Task.sleep(for: .milliseconds(50))
                #expect(observed.withLock { $0 }.isEmpty)

                let tail = RawReply(empty ? "0\r\n\r\n" : "1\r\nx\r\n0\r\n\r\n")
                try await peer.send(tail, on: answer)
                if empty {
                    try await waitForPeer { observed.withLock { $0 } == ["account-42"] }
                    try await peer.send(reverseChunk(
                        reverseNotice("notifications/elicitation/complete", ["elicitationId": "account-42"])
                            + reverseNotice("notifications/fixture-fence", [:])
                    ), on: source)
                    #expect(try await events.next()?.method == "notifications/fixture-fence")
                    #expect(observed.withLock { $0 } == ["account-42"])
                } else {
                    // A nonempty acknowledgement invalidates the provisional URL registration.
                    await #expect(throws: (any Error).self) { try await events.next() }
                    #expect(observed.withLock { $0 }.isEmpty)
                }
                await handle.cancel()
                await client.close()
                await read.value
                #expect(observed.withLock { $0 } == (empty ? ["account-42"] : []))
            }
        }
    }

    @Test func invalidParametersAndUnadvertisedMethodsDoNotInvokeHandlers() async throws {
        let calls = Mutex(0)
        let handlers = ClientInputHandlers(
            elicitForm: { _, _ in
                calls.withLock { $0 += 1 }
                return .init(action: .decline)
            },
            sample: { _, _ in
                calls.withLock { $0 += 1 }
                return .init(role: .assistant, content: ["type": "text", "text": "unexpected"], model: "fixture")
            }
        )
        let refused: [(JSONValue, String, JSONValue)] = [
            (101, reverseRequest(101, "roots/list"), -32601),
            (102, reverseRequest(102, "sampling/createMessage", params: ["maxTokens": "invalid"]), -32602),
            (103, reverseRequest(103, "elicitation/create", params: ["mode": "form", "message": "Missing schema"]), -32602),
        ]
        try await withRawPeer(route: { post, _ in
            if post.method == "tools/call" { return .stream(": ready\n\n") }
            return reverseReply(post)
        }) { peer, url in
            try await withClient(url, options: reverseOptions(handlers)) { client in
                let initializePost = peer.posts.first { $0.method == "initialize" }
                let initialize = try #require(initializePost)
                #expect(initialize.params["capabilities"] == ["sampling": [:], "elicitation": ["form": [:]]])
                let call = Task { try await client.callTool("invalid") }
                defer { call.cancel() }
                let source = try await requirePost(peer) { $0.method == "tools/call" }
                for (id, request, code) in refused {
                    try await peer.send(reverseChunk(request), on: source)
                    let response = try await requireReverseAnswer(peer, id, source: source)
                    #expect(response.body["error"]?["code"] == code)
                    #expect(response.body["result"] == nil)
                }
                try await peer.send(reverseChunk(reverseFrame(source.result(toolResult)), end: true), on: source)
                #expect(try await call.value.value.content == [.text("done")])
                #expect(calls.withLock { $0 } == 0)
            }
        }
    }
}

extension HTTPLegacyReverseRPCContractTests {
    @Test func expiryPreventsOldURLCompletionInTheNewGeneration() async throws {
        let observed = ReverseTestState<[String]>([])
        let handlers = ClientInputHandlers(elicitURL: { _, _ in .init(action: .accept) })
        try await withRawPeer(route: { post, count in
            if post.method == "initialize" { return reverseReply(post, session: "generation-\(count)") }
            if post.reverseGET {
                if post.headers["mcp-session-id"] == "generation-1" {
                    if post.headers["last-event-id"] == "expire" { return .fixed(status: 404) }
                    return .stream(reverseRequest("old-url", "elicitation/create", params: urlParams))
                }
                return .stream(
                    reverseNotice("notifications/elicitation/complete", ["elicitationId": "account-42"])
                    + reverseNotice("notifications/fixture-fence", [:])
                )
            }
            if post.method == "tools/list" { return .fixed(post.result(["tools": []])) }
            return reverseReply(post)
        }) { peer, url in
            try await withClient(url, options: reverseOptions(handlers)) { client in
                let completions = await client.elicitationCompletions()
                let read = Task {
                    for await id in completions { observed.withLock { $0.append(id) } }
                }
                defer { read.cancel() }
                let oldHandle = try await client.backgroundEvents()
                var oldEvents = oldHandle.makeAsyncIterator()
                let oldSource = try await requirePost(peer) { $0.reverseGET }
                let oldAnswer = try await requireReverseAnswer(peer, "old-url", source: oldSource)
                #expect(oldAnswer.body["result"] == ["action": "accept"])
                try await waitForPeer { peer.hasWritten("old-url") }
                try await peer.send(reverseChunk(
                    "retry: 0\nid: expire\n" + reverseNotice("notifications/fixture-fence", [:]),
                    end: true
                ), on: oldSource)
                #expect(try await oldEvents.next()?.method == "notifications/fixture-fence")
                await #expect(throws: HTTPBackgroundEventsError.sessionExpired) { try await oldEvents.next() }

                let deadline = ContinuousClock.now + .seconds(3)
                while true {
                    do {
                        #expect(try await client.listTools().value.items.isEmpty)
                        break
                    } catch ClientError.recovering where ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
                let currentHandle = try await client.backgroundEvents()
                var currentEvents = currentHandle.makeAsyncIterator()
                #expect(try await currentEvents.next()?.method == "notifications/fixture-fence")
                #expect(peer.posts.filter(\.reverseGET).map { $0.headers["mcp-session-id"] } == [
                    "generation-1", "generation-1", "generation-2",
                ])
                #expect(peer.posts.filter(\.reverseAnswer).count == 1)
                await currentHandle.cancel()
                await client.close()
                await read.value
                #expect(observed.withLock { $0 }.isEmpty)
            }
        }
    }
}

extension HTTPLegacyReverseRPCContractTests {
    @Test func nestedOperationUsesForegroundQuotaAndTimeoutRevokesCallback() async throws {
        let activeClient = Mutex<Client?>(nil)
        let nestedRejected = Mutex(false)
        let held = HeldReverseCallback()
        let handlers = ClientInputHandlers(roots: { _ in
            let connectedClient = activeClient.withLock { $0 }
            let client = try #require(connectedClient)
            do {
                _ = try await client.listTools(options: .init(timeout: .seconds(2)))
                Issue.record("Nested operation used the callback's reserved HTTP capacity")
            } catch ClientError.workOverloaded(.notSent) {
                nestedRejected.withLock { $0 = true }
            }
            await held.hold()
            return [.init(uri: "file:///late")]
        })
        try await withRawPeer(route: { post, _ in
            if post.method == "tools/call" { return .stream(reverseRequest("held-roots", "roots/list")) }
            if post.method == "tools/list" { return .fixed(post.result(["tools": []])) }
            return reverseReply(post)
        }) { peer, url in
            try await withClient(url, options: reverseOptions(handlers)) { client in
                activeClient.withLock { $0 = client }
                defer {
                    activeClient.withLock { $0 = nil }
                    held.release()
                }
                let call = Task {
                    try await client.callTool("timeout", options: .init(timeout: .seconds(2)))
                }
                defer { call.cancel() }
                try await waitForPeer { held.calls == 1 }
                #expect(nestedRejected.withLock { $0 })
                await #expect(throws: ClientError.timedOut(.unknown)) { try await call.value }
                try await waitForPeer { held.cancelled }
                held.release()
                try await waitForPeer { held.returning }
                #expect(try await client.listTools().value.items.isEmpty)
                #expect(peer.posts.filter { $0.method == "tools/list" }.count == 1)
                #expect(peer.posts.filter(\.reverseAnswer).isEmpty)
            }
        }
    }
}

extension HTTPLegacyReverseRPCContractTests {
    @Test func timedOutCallbackRetainsIncomingQuotaUntilItReturns() async throws {
        let held = HeldReverseCallback()
        let progress = ReverseTestState(false)
        let finished = ReverseTestState(false)
        let handlers = ClientInputHandlers(roots: { _ in
            await held.hold()
            return [.init(uri: "file:///late")]
        })
        try await withRawPeer(route: { post, _ in
            if post.method == "tools/call" {
                return .stream(reverseRequest("deadline", "roots/list"))
            }
            return reverseReply(post)
        }) { peer, url in
            try await withClient(url, options: .init(
                timeout: .seconds(2), maxPending: 1, inputHandlers: handlers, legacyVersion: .v2025_11_25
            )) { client in
                let call = Task {
                    defer { finished.withLock { $0 = true } }
                    return try await client.callTool("incoming-limit", options: .init(
                        timeout: .seconds(8), onProgress: { event in
                            progress.withLock { $0 = event.message == "after overload" }
                        }
                    ))
                }
                defer {
                    call.cancel()
                    held.release()
                }
                let source = try await requirePost(peer) { $0.method == "tools/call" }
                try await waitForPeer { held.calls == 1 }
                let timeout = try await requireReverseAnswer(peer, "deadline", source: source)
                #expect(timeout.body["error"]?["code"] == -31003)
                #expect(timeout.body["result"] == nil)
                #expect(!held.returning)
                let token = try #require(source.params["_meta"]?["progressToken"])
                try await peer.send(reverseChunk(
                    reverseRequest("over-limit", "roots/list")
                    + reverseNotice("notifications/progress", [
                        "progressToken": token, "progress": 1, "message": "after overload",
                    ])
                ), on: source)
                try await waitForPeer {
                    finished.withLock { $0 } || peer.posts.contains { $0.reverseAnswer && $0.id == "over-limit" }
                }
                #expect(held.calls == 1)
                if let answer = peer.posts.first(where: { $0.reverseAnswer && $0.id == "over-limit" }) {
                    #expect(answer.body["error"] != nil)
                    #expect(answer.body["result"] == nil)
                    try await waitForPeer { progress.withLock { $0 } }
                    held.release()
                    try await waitForPeer { held.returning }
                    try await peer.send(reverseChunk(reverseFrame(source.result(toolResult)), end: true), on: source)
                    #expect(try await call.value.value.content == [.text("done")])
                } else {
                    await #expect(throws: (any Error).self) { try await call.value }
                    held.release()
                    try await waitForPeer { held.returning }
                }
                #expect(peer.posts.filter { $0.reverseAnswer && $0.id == "deadline" }.count == 1)
                #expect(held.calls == 1)
            }
        }
    }
}

extension HTTPLegacyReverseRPCContractTests {
    @Test func committedIDLessReverseWorkRestartsBackgroundRetryBudget() async throws {
        let segments = Mutex(0)
        try await withRawPeer(route: { post, _ in
            guard post.reverseGET else { return reverseReply(post) }
            let segment = segments.withLock {
                $0 += 1
                return $0
            }
            if segment <= 4 {
                let id = JSONValue.string("ping-\(segment)")
                return .stream("retry: 0\n" + reverseRequest(id, "ping"))
            }
            return .stream(reverseNotice("notifications/fifth-segment", [:]))
        }) { peer, url in
            try await withClient(url, options: .init(timeout: .seconds(5), legacyVersion: .v2025_11_25)) { client in
                let handle = try await client.backgroundEvents()
                var events = handle.makeAsyncIterator()
                for segment in 1...4 {
                    let id = JSONValue.string("ping-\(segment)")
                    try await waitForPeer { peer.posts.filter(\.reverseGET).count >= segment }
                    let gets = peer.posts.filter(\.reverseGET)
                    try #require(gets.count == segment)
                    let get = gets[segment - 1]
                    #expect(get.headers["last-event-id"] == nil)
                    let answer = try await requireReverseAnswer(peer, id, source: get)
                    #expect(answer.body == ["jsonrpc": "2.0", "id": id, "result": [:]])
                    try await waitForPeer { peer.hasWritten(id) }
                    // Close without the terminating HTTP chunk, after the 202 has been written.
                    try await peer.send(RawReply("", closes: true), on: get)
                }
                #expect(try await events.next()?.method == "notifications/fifth-segment")
                let gets = peer.posts.filter(\.reverseGET)
                #expect(gets.count == 5)
                #expect(gets.allSatisfy { $0.headers["last-event-id"] == nil })
                #expect(peer.posts.filter(\.reverseAnswer).map(\.id) == ["ping-1", "ping-2", "ping-3", "ping-4"])
                await handle.cancel()
            }
        }
    }
}

extension HTTPLegacyReverseRPCContractTests {
    @Test func repeatedIDLessReverseFrameFailsBeforeItCanRestartBackgroundRetryBudget() async throws {
        let callbackCount = Mutex(0)
        let getCount = Mutex(0)
        let id: JSONValue = "repeated-roots"
        let request = reverseRequest(id, "roots/list")
        let handlers = ClientInputHandlers(roots: { _ in
            callbackCount.withLock { $0 += 1 }
            return [.init(uri: "file:///fixture")]
        })
        try await withRawPeer(route: { post, _ in
            guard post.reverseGET else { return reverseReply(post) }
            let ordinal = getCount.withLock { count in
                count += 1
                return count
            }
            if ordinal == 1 {
                return .stream("retry: 0\n" + request + reverseNotice("notifications/first-get-ready", [:]))
            }
            if ordinal == 2 {
                return .fragmentedSSE(
                    request + reverseNotice("notifications/unexpected-admission", [:]), end: true
                )
            }
            return .fixed(status: 204)
        }) { peer, url in
            try await withClient(url, options: reverseOptions(handlers)) { client in
                let handle = try await client.backgroundEvents()
                var events = handle.makeAsyncIterator()
                let first = try await requirePost(peer) { $0.reverseGET }
                let answer = try await requireReverseAnswer(peer, id, source: first)
                #expect(answer.body == [
                    "jsonrpc": "2.0", "id": id, "result": ["roots": [["uri": "file:///fixture"]]],
                ])
                #expect(try await events.next()?.method == "notifications/first-get-ready")
                try await peer.send(RawReply("", closes: true), on: first)

                await #expect(throws: HTTPBackgroundEventsError.protocolViolation) { try await events.next() }
                #expect(try await events.next() == nil)
                await handle.cancel()
            }
            let gets = peer.posts.filter(\.reverseGET)
            #expect(gets.count == 2)
            #expect(gets.allSatisfy { $0.headers["last-event-id"] == nil })
            #expect(callbackCount.withLock { $0 } == 1)
            #expect(peer.posts.filter(\.reverseAnswer).map(\.id) == [id])
        }
    }
}

extension HTTPLegacyReverseRPCContractTests {
    @Test func invalidReverseParametersHoldAdjacentTerminalUntilEmpty202Completes() async throws {
        let callbacks = Mutex(0)
        let handlers = ClientInputHandlers(elicitForm: { _, _ in
            callbacks.withLock { $0 += 1 }
            return .init(action: .decline)
        })
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "tools/call":
                return .stream(
                    reverseRequest("invalid-form", "elicitation/create", params: [
                        "mode": "form", "message": "No requested schema",
                    ]) + reverseFrame(post.result(toolResult)),
                    end: true
                )
            case "tools/list":
                return .fixed(post.result(["tools": []]))
            default:
                if post.reverseAnswer {
                    return RawReply("HTTP/1.1 202 Accepted\r\nTransfer-Encoding: chunked\r\n\r\n")
                }
                return reverseReply(post)
            }
        }) { peer, url in
            try await withClient(url, options: reverseOptions(handlers)) { client in
                let finished = ReverseTestState(false)
                let call = Task {
                    defer { finished.withLock { $0 = true } }
                    return try await client.callTool("pending-invalid-reverse")
                }
                defer { call.cancel() }
                let source = try await requirePost(peer) { $0.method == "tools/call" }
                let id: JSONValue = "invalid-form"
                try await waitForPeer {
                    finished.withLock { $0 } || peer.posts.contains { $0.reverseAnswer && $0.id == id }
                }
                let completedBeforeAcknowledgement = finished.withLock { $0 }
                try #require(!completedBeforeAcknowledgement, "Foreground completed before the error response was acknowledged")
                let answer = try await requireReverseAnswer(peer, id, source: source)
                #expect(answer.body["error"]?["code"] == -32602)
                #expect(answer.body["result"] == nil)
                try await waitForPeer { peer.hasWritten(id) }
                await #expect(throws: ClientError.workOverloaded(.notSent)) {
                    try await client.listTools()
                }
                #expect(!finished.withLock { $0 })
                #expect(callbacks.withLock { $0 } == 0)
                try await peer.send(RawReply("0\r\n\r\n"), on: answer)
                #expect(try await call.value.value.content == [.text("done")])
                #expect(try await client.listTools().value.items.isEmpty)
                #expect(peer.posts.filter(\.reverseAnswer).map(\.id) == [id])
                #expect(callbacks.withLock { $0 } == 0)
            }
        }
    }
}

extension HTTPLegacyReverseRPCContractTests {
    @Test(arguments: [false, true])
    func reverseResponseFailureAndForegroundTerminalHonorTheFirstCompletion(terminalFirst: Bool) async throws {
        let handlers = ClientInputHandlers(roots: { _ in [.init(uri: "file:///workspace")] })
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "tools/call":
                return .fragmentedSSE(
                    reverseRequest("contender", "roots/list"), fields: ["Connection: close"]
                )
            case "tools/list": return .fixed(post.result(["tools": []]))
            default:
                if post.reverseAnswer { return RawReply("") }
                return reverseReply(post)
            }
        }) { peer, url in
            try await withClient(url, options: reverseOptions(handlers)) { client in
                let call = Task { try await client.callTool("competing-outcomes") }
                defer { call.cancel() }
                let source = try await requirePost(peer) { $0.method == "tools/call" }
                let answer = try await requireReverseAnswer(peer, "contender", source: source)
                #expect(answer.body["result"] == ["roots": [["uri": "file:///workspace"]]])
                #expect(peer.openConnections.contains(source.connection))
                #expect(peer.openConnections.contains(answer.connection))

                if terminalFirst {
                    // Leave the control response outstanding until the public foreground outcome is visible.
                    try await peer.send(reverseChunk(reverseFrame(source.result(toolResult)), end: true), on: source)
                    #expect(try await call.value.value.content == [.text("done")])
                } else {
                    // Leave the foreground SSE open and withhold its terminal throughout the failure.
                    var rejected = RawReply.fixed(status: 429, fields: ["Connection: close"])
                    rejected.closes = true
                    try await peer.send(rejected, on: answer)
                    await #expect(throws: ClientError.httpRejected(status: 429, delivery: .unknown)) {
                        try await call.value
                    }
                }

                try await waitForPeer {
                    !peer.openConnections.contains(source.connection) && !peer.openConnections.contains(answer.connection)
                }
                #expect(try await client.listTools().value.items.isEmpty)
                #expect(peer.posts.filter(\.reverseAnswer).map(\.id) == ["contender"])
            }
        }
    }
}
