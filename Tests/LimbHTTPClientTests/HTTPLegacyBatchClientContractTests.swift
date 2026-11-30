import LimbClient
import LimbCore
import LimbHTTPClient
import Synchronization
import Testing

private let batchClientRevision = "2025-03-26"
private let batchToolResult: JSONValue = ["content": [["type": "text", "text": "done"]]]
private let batchRootsResult: JSONValue = ["roots": [["uri": "file:///workspace"]]]

private final class BatchProgressMessages: Sendable {
    let values = Mutex<[String]>([])
}

private func arrayFrame(_ members: String...) -> String {
    "data: [" + members.joined(separator: ",") + "]\n\n"
}

private func batchChunk(_ body: String, end: Bool = false) -> RawReply {
    RawReply("\(String(body.utf8.count, radix: 16))\r\n\(body)\r\n" + (end ? "0\r\n\r\n" : ""))
}

private func batchRoots(_ id: JSONValue) -> String {
    let request: JSONValue = ["jsonrpc": "2.0", "id": id, "method": "roots/list"]
    return request.description
}

private func batchNotice(_ method: String, _ params: JSONValue) -> String {
    let notice: JSONValue = ["jsonrpc": "2.0", "method": .string(method), "params": params]
    return notice.description
}

private extension RecordedPost {
    var batchGET: Bool { requestLine.hasPrefix("GET ") }
    var batchAnswer: Bool { requestLine.hasPrefix("POST ") && body["method"] == nil }
}

private func batchPeerReply(_ post: RecordedPost, revision: String = batchClientRevision) -> RawReply {
    switch post.method {
    case "initialize":
        return .fixed(post.result([
            "protocolVersion": .string(revision), "capabilities": ["tools": [:]],
            "serverInfo": ["name": "batch-peer", "version": "1"],
        ]), fields: ["Mcp-Session-Id: batch-peer"])
    case "notifications/initialized": return .fixed(status: 202)
    case "tools/list": return .fixed(post.result(["tools": []]))
    default: return .fixed(status: post.batchAnswer ? 202 : 204)
    }
}

private func batchPost(
    _ peer: RawHTTPPeer, _ predicate: @escaping @Sendable (RecordedPost) -> Bool
) async throws -> RecordedPost {
    try await waitForPeer { peer.posts.contains(where: predicate) }
    let matched = peer.posts.first(where: predicate)
    return try #require(matched)
}

private func checkBatchCallback(_ peer: RawHTTPPeer, source: RecordedPost, id: JSONValue) async throws {
    let answer = try await batchPost(peer) { $0.batchAnswer && $0.id == id }
    #expect(answer.connection != source.connection)
    #expect(answer.requestLine == "POST /mcp?route=fixture HTTP/1.1")
    #expect(answer.headers["mcp-session-id"] == "batch-peer")
    #expect(answer.headers["mcp-protocol-version"] == nil)
    #expect(answer.body == ["jsonrpc": "2.0", "id": id, "result": batchRootsResult])
}

@Suite(.timeLimit(.minutes(1)))
struct HTTPLegacyBatchClientContractTests {
    @Test func standaloneGETDispatchesTypedRequestAndPublishesNotification() async throws {
        let calls = Mutex(0)
        let handlers = ClientInputHandlers(roots: { context in
            #expect(context.protocolVersion.rawValue == batchClientRevision)
            #expect(context.legacyRequestID == RequestID("background-roots"))
            calls.withLock { $0 += 1 }
            return [.init(uri: "file:///workspace")]
        })
        try await withRawPeer(route: { post, _ in
            if post.batchGET {
                return .fragmentedSSE(arrayFrame(
                    batchRoots("background-roots"),
                    batchNotice("notifications/fixture", ["value": "café"])
                ))
            }
            return batchPeerReply(post)
        }) { peer, url in
            try await withClient(url, options: .init(timeout: .seconds(5), inputHandlers: handlers, legacyVersion: .v2025_03_26)) { client in
                let handle = try await client.backgroundEvents()
                var events = handle.makeAsyncIterator()
                let get = try await batchPost(peer) { $0.batchGET }
                let notice = try await events.next()
                #expect(notice?.method == "notifications/fixture")
                #expect(notice?.params == ["value": "café"])
                try await checkBatchCallback(peer, source: get, id: "background-roots")
                #expect(calls.withLock { $0 } == 1)
                #expect(peer.posts.filter(\.batchAnswer).count == 1)
                await handle.cancel()
            }
        }
    }

    @Test func originatingPOSTAllowsAnIndependentCallbackWithItsOwnIDAndOneTerminalArray() async throws {
        let calls = Mutex(0)
        let progress = BatchProgressMessages()
        let handlers = ClientInputHandlers(roots: { _ in
            calls.withLock { $0 += 1 }
            return [.init(uri: "file:///workspace")]
        })
        try await withRawPeer(route: { post, _ in
            if post.method == "tools/call" { return .stream(": ready\n\n") }
            return batchPeerReply(post)
        }) { peer, url in
            try await withClient(url, options: .init(timeout: .seconds(5), inputHandlers: handlers, legacyVersion: .v2025_03_26)) { client in
                let call = Task {
                    try await client.callTool("batch", options: .init(onProgress: { event in
                        progress.values.withLock { $0.append(event.message ?? "") }
                    }))
                }
                defer { call.cancel() }
                let post = try await batchPost(peer) { $0.method == "tools/call" }
                let token = try #require(post.params["_meta"]?["progressToken"])
                let notice = batchNotice("notifications/progress", [
                    "progressToken": token, "progress": 1, "message": "batched progress",
                ])
                try await peer.send(batchChunk(arrayFrame(batchRoots(post.id), notice)), on: post)
                try await checkBatchCallback(peer, source: post, id: post.id)
                try await peer.send(batchChunk(arrayFrame(post.result(batchToolResult)), end: true), on: post)
                let result = try await call.value
                #expect(result.value.content == [.text("done")])
                try await waitForPeer { progress.values.withLock { !$0.isEmpty } }
                #expect(progress.values.withLock { $0 } == ["batched progress"])
                #expect(calls.withLock { $0 } == 1)
                #expect(peer.posts.filter(\.batchAnswer).count == 1)
            }
        }
    }

    @Test(arguments: ["mixed", "invalid", "foreign", "duplicate", "empty"])
    func invalidOriginatingArrayHasNoCallbackOrTerminalSideEffect(_ fault: String) async throws {
        let calls = Mutex(0)
        let handlers = ClientInputHandlers(roots: { _ in
            calls.withLock { $0 += 1 }
            return [.init(uri: "file:///workspace")]
        })
        try await withRawPeer(route: { post, _ in
            guard post.method == "tools/call" else { return batchPeerReply(post) }
            let own = post.result(batchToolResult)
            let callback = batchRoots("must-not-run")
            let malformed = #"{"jsonrpc":"2.0","method":false}"#
            let frames: String
            switch fault {
            case "mixed": frames = arrayFrame(callback, own)
            case "invalid": frames = arrayFrame(callback, malformed)
            case "foreign":
                // A superficially valid first reply must not win before whole-array validation.
                frames = arrayFrame(own, post.result(batchToolResult, id: "foreign"))
            case "duplicate": frames = arrayFrame(own, own)
            default: frames = arrayFrame()
            }
            return .fragmentedSSE(frames, end: true)
        }) { peer, url in
            try await withClient(url, options: .init(timeout: .seconds(5), inputHandlers: handlers, legacyVersion: .v2025_03_26)) { client in
                await #expect(throws: ClientError.protocolViolation(.unknown)) { try await client.callTool("invalid-array") }
                let list = try await client.listTools()
                #expect(list.value.items.isEmpty)
                #expect(calls.withLock { $0 } == 0)
                #expect(peer.posts.filter(\.batchAnswer).isEmpty)
            }
        }
    }

    @Test func marchJSONAcceptsMatchingSingletonResponseArray() async throws {
        try await withRawPeer(route: { post, _ in
            guard post.method == "tools/call" else { return batchPeerReply(post) }
            return .fixed("[" + post.result(batchToolResult) + "]")
        }) { peer, url in
            try await withClient(url, options: .init(timeout: .seconds(5), legacyVersion: .v2025_03_26)) { client in
                let result = try await client.callTool("json-array")
                #expect(result.value.content == [.text("done")])
                #expect(peer.posts.filter { $0.method == "tools/call" }.count == 1)
            }
        }
    }

    @Test(arguments: ["duplicate", "mismatching", "matching-then-mismatching"])
    func marchJSONRejectsInvalidTerminalResponseArrays(_ fault: String) async throws {
        try await withRawPeer(route: { post, _ in
            guard post.method == "tools/call" else { return batchPeerReply(post) }
            let own = post.result(batchToolResult)
            let foreign = post.result(batchToolResult, id: "foreign")
            let members: [String]
            switch fault {
            case "duplicate": members = [own, own]
            case "mismatching": members = [foreign]
            default: members = [own, foreign]
            }
            return .fixed("[" + members.joined(separator: ",") + "]")
        }) { _, url in
            try await withClient(url, options: .init(timeout: .seconds(5), legacyVersion: .v2025_03_26)) { client in
                await #expect(throws: ClientError.protocolViolation(.unknown)) { try await client.callTool("invalid-json-array") }
                let list = try await client.listTools()
                #expect(list.value.items.isEmpty)
            }
        }
    }

    @Test func standaloneGETCannotCompleteAnActivePOSTViaAResponseArray() async throws {
        try await withRawPeer(route: { post, _ in
            if post.batchGET { return .stream(": ready\n\n") }
            if post.method == "tools/call" { return RawReply("") }
            return batchPeerReply(post)
        }) { peer, url in
            try await withClient(url, options: .init(timeout: .seconds(5), legacyVersion: .v2025_03_26)) { client in
                let handle = try await client.backgroundEvents()
                var events = handle.makeAsyncIterator()
                let get = try await batchPost(peer) { $0.batchGET }
                let call = Task { try await client.callTool("separate") }
                defer { call.cancel() }
                let post = try await batchPost(peer) { $0.method == "tools/call" }
                let fake: JSONValue = ["content": [["type": "text", "text": "spoofed"]]]
                try await peer.send(batchChunk(arrayFrame(post.result(fake)), end: true), on: get)
                await #expect(throws: HTTPBackgroundEventsError.protocolViolation) { try await events.next() }
                try await peer.send(.fixed(post.result(batchToolResult)), on: post)
                let result = try await call.value
                #expect(result.value.content == [.text("done")])
                await handle.cancel()
            }
        }
    }

    @Test func resumedOriginatingPOSTAcceptsItsResponseArrayOnGET() async throws {
        let call = Mutex<RecordedPost?>(nil)
        try await withRawPeer(route: { post, _ in
            if post.batchGET {
                guard let original = call.withLock({ $0 }) else { return .fixed(status: 500) }
                return .fragmentedSSE("id: finished\n" + arrayFrame(original.result(batchToolResult)), end: true)
            }
            if post.method == "tools/call" {
                call.withLock { $0 = post }
                let token = post.params["_meta"]?["progressToken"] ?? .null
                let notice = batchNotice("notifications/progress", ["progressToken": token, "progress": 1])
                return .fragmentedSSE("retry: 0\nid: resume-cursor\n" + arrayFrame(notice), closes: true)
            }
            return batchPeerReply(post)
        }) { peer, url in
            try await withClient(url, options: .init(timeout: .seconds(5), legacyVersion: .v2025_03_26)) { client in
                let result = try await client.callTool("resumed", options: .init(onProgress: { _ in }))
                #expect(result.value.content == [.text("done")])
                let resume = try await batchPost(peer) { $0.batchGET }
                #expect(resume.headers["last-event-id"] == "resume-cursor")
                #expect(resume.headers["mcp-session-id"] == "batch-peer")
                #expect(peer.posts.filter { $0.method == "tools/call" }.count == 1)
            }
        }
    }

    @Test(arguments: [false, true])
    func laterProfilesRejectArrayBeforeDispatch(standaloneGET: Bool) async throws {
        let later = "2025-11-25"
        let calls = Mutex(0)
        let handlers = ClientInputHandlers(roots: { _ in
            calls.withLock { $0 += 1 }
            return [.init(uri: "file:///workspace")]
        })
        try await withRawPeer(route: { post, _ in
            if post.batchGET || post.method == "tools/call" {
                return .fragmentedSSE(arrayFrame(batchRoots("must-not-run")), end: true)
            }
            return batchPeerReply(post, revision: later)
        }) { peer, url in
            try await withClient(url, options: .init(timeout: .seconds(5), inputHandlers: handlers, legacyVersion: .v2025_11_25)) { client in
                if standaloneGET {
                    let handle = try await client.backgroundEvents()
                    var events = handle.makeAsyncIterator()
                    await #expect(throws: HTTPBackgroundEventsError.protocolViolation) { try await events.next() }
                    await handle.cancel()
                } else {
                    await #expect(throws: ClientError.protocolViolation(.unknown)) { try await client.callTool("reject-later") }
                }
                #expect(calls.withLock { $0 } == 0)
                #expect(peer.posts.filter(\.batchAnswer).isEmpty)
            }
        }
    }
}
