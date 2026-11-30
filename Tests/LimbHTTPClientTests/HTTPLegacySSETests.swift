import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient
import NIOCore
import Synchronization
import Testing

private let revision = "2025-11-25"
private let options = HTTPClientOptions(
    timeout: .seconds(4), maxPending: 1, bearerToken: "sse-fixture", legacyVersion: .v2025_11_25
)
private let initialized = RawReply.fixed(status: 202)
private let tools: JSONValue = ["tools": []]

private func initResult(name: String = "sse-peer") -> JSONValue {
    [
        "protocolVersion": .string(revision),
        "capabilities": ["tools": [:], "logging": [:]],
        "serverInfo": ["name": .string(name), "version": "1"],
    ]
}

private func event(_ json: String) -> String { "data: " + json + "\n\n" }

private func notification(_ method: String, _ params: JSONValue) -> String {
    let message: JSONValue = ["jsonrpc": "2.0", "method": .string(method), "params": params]
    return event(message.description)
}

private func assertResume(_ request: RecordedPost, cursor: String, session: String?) {
    #expect(request.requestLine == "GET /mcp?route=fixture HTTP/1.1")
    #expect(request.headers["last-event-id"] == cursor)
    #expect(request.headers["mcp-protocol-version"] == revision)
    #expect(request.headers["mcp-session-id"] == session)
    #expect(request.headers["accept"] == "text/event-stream")
    #expect(request.headers["content-type"] == nil)
    #expect(request.headers["authorization"] == "Bearer sse-fixture")
    #expect(request.body == .null)
}

struct HTTPLegacySSETests {
    @Test func bootstrapResumesBeforeACKAndCompletesBeforeStreamEnds() async throws {
        let initial = Mutex<JSONValue>(.null)
        try await withRawPeer(route: { request, _ in
            if request.requestLine.hasPrefix("GET ") {
                return .fragmentedSSE(
                    event(request.result(initResult(), id: initial.withLock { $0 })),
                    fields: ["Mcp-Session-Id: ignored"]
                )
            }
            switch request.method {
            case "initialize":
                initial.withLock { $0 = request.id }
                return .fragmentedSSE("\u{FEFF}: comment\rid: init.cursor\rretry: 0\rdata:\r\r",
                                      fields: ["Mcp-Session-Id: original"], end: true)
            case "notifications/initialized": return initialized
            case "tools/list": return .fixed(request.result(tools))
            default: return .fixed(status: 204)
            }
        }) { peer, url in
            try await withClient(url, options: options) { client in
                #expect(client.serverInfo?.name == "sse-peer")
                #expect(client.protocolVersion.rawValue == revision)
                let reply = try await client.listTools()
                #expect(reply.value.items.isEmpty)
            }
            let requests = peer.posts
            try #require(requests.count == 5)
            #expect(requests.map(\.method) == ["initialize", "", "notifications/initialized", "tools/list", ""])
            assertResume(requests[1], cursor: "init.cursor", session: "original")
            #expect(requests[0].headers["mcp-session-id"] == nil)
            #expect(requests[2].body["id"] == nil)
            #expect(requests.dropFirst().allSatisfy { $0.headers["mcp-session-id"] == "original" })
            #expect(requests[4].requestLine == "DELETE /mcp?route=fixture HTTP/1.1")
            try await waitForPeer { peer.openConnections.isEmpty }
        }
    }

    @Test func replayBoundaryDeliversRepeatedLogsAndIncreasingProgress() async throws {
        let original = Mutex<(request: RecordedPost, frame: String)?>(nil)
        let progress = Mutex<[String]>([])
        try await withRawPeer(route: { request, _ in
            if request.requestLine.hasPrefix("GET "), let accepted = original.withLock({ $0 }) {
                let call = accepted.request
                let token = call.params["_meta"]?["progressToken"] ?? "absent"
                let resumed = notification("notifications/progress", [
                    "progressToken": token, "progress": 2, "message": "resumed",
                ])
                let wrong = notification("notifications/progress", [
                    "progressToken": "foreign", "progress": 8, "message": "wrong",
                ])
                let log = notification("notifications/message", [
                    "level": "warning", "logger": "fixture", "data": "café",
                ])
                let terminal = call.result(["content": [["type": "text", "text": "résumé"]]])
                return .fragmentedSSE(accepted.frame
                    + "event: unknown\ndata: ignored\n\n" + resumed + wrong + log + event(terminal))
            }
            switch request.method {
            case "initialize": return .fixed(request.result(initResult()), fields: ["Mcp-Session-Id: original"])
            case "notifications/initialized": return initialized
            case "tools/call":
                let token = request.params["_meta"]?["progressToken"] ?? "absent"
                let progress = notification("notifications/progress", [
                    "progressToken": token, "progress": 1, "message": "original",
                ])
                let log = notification("notifications/message", [
                    "level": "warning", "logger": "fixture", "data": "cursor log",
                ])
                let frame = "id: cursor\n" + log
                original.withLock { $0 = (request, frame) }
                return .fragmentedSSE("retry: 0\r\n" + progress + frame + "id: uncommitted\n", closes: true)
            default: return .fixed(status: 204)
            }
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let logs = await client.logMessages(bufferSize: 4)
                let response = try await client.callTool("progress", options: .init(timeout: .seconds(3), onProgress: { update in
                    progress.withLock { $0.append(update.message ?? "") }
                }))
                #expect(response.value.content == [.text("résumé")])
                try await waitForPeer { progress.withLock { $0.count >= 2 } }
                await client.close()
                var iterator = logs.makeAsyncIterator()
                var payloads: [JSONValue] = []
                while let log = await iterator.next() {
                    #expect(log.logger == "fixture")
                    payloads.append(log.data)
                }
                #expect(payloads == ["cursor log", "cursor log", "café"])
                #expect(progress.withLock { $0 } == ["original", "resumed"])
            }
            let posts = peer.posts
            let call = try #require(posts.first { $0.method == "tools/call" })
            #expect(call.params["_meta"]?["progressToken"] != nil)
            #expect(posts.filter { $0.method == "tools/call" }.count == 1)
            #expect(posts.filter { $0.method == "notifications/cancelled" }.isEmpty)
            let resumes = posts.filter { $0.requestLine.hasPrefix("GET ") }
            try #require(resumes.count == 1)
            assertResume(resumes[0], cursor: "cursor", session: "original")
        }
    }

    @Test func firstResumedTerminalWithoutExplicitIDIsNotReplay() async throws {
        let original = Mutex<JSONValue>(.null)
        try await withRawPeer(route: { request, _ in
            if request.requestLine.hasPrefix("GET ") {
                return .fragmentedSSE(event(request.result(tools, id: original.withLock { $0 })))
            }
            switch request.method {
            case "initialize": return .fixed(request.result(initResult()))
            case "notifications/initialized": return initialized
            default:
                original.withLock { $0 = request.id }
                return .fragmentedSSE("retry: 0\nid: cursor-only\n\n", end: true)
            }
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let response = try await client.listTools()
                #expect(response.value.items.isEmpty)
            }
            try #require(peer.posts.count == 4)
            #expect(peer.posts[2].params["_meta"] == nil)
            assertResume(peer.posts[3], cursor: "cursor-only", session: nil)
        }
    }
}

extension HTTPLegacySSETests {
    @Test(arguments: [
        "missing", "reset", "unsafe", "oversized", "partial", "wrong-id", "null-id", "malformed", "batch", "rpc-error",
    ])
    func streamFailureDoesNotResumeOrPoisonNextRequest(_ fault: String) async throws {
        try await withRawPeer(route: { request, count in
            switch request.method {
            case "initialize": return .fixed(request.result(initResult()))
            case "notifications/initialized": return initialized
            case "tools/list" where count > 1: return .fixed(request.result(tools))
            case "tools/list":
                let prefix = "retry: 0\nid: previous\n\n"
                let response = request.result(tools)
                let body: String
                switch fault {
                case "missing": body = ": no cursor\n\n"
                case "reset": body = prefix + "id:\n\n"
                case "unsafe": body = prefix + "id:  invalid leading space\n\n"
                case "oversized": body = prefix + "id: " + String(repeating: "x", count: 4097) + "\n\n"
                case "partial": body = "id: incomplete\ndata: " + response + "\n"
                case "wrong-id": body = prefix + event(request.result(tools, id: "other"))
                case "null-id": body = prefix + event(request.result(tools, id: .null))
                case "malformed": body = prefix + event("{")
                case "batch": body = prefix + event("[" + response + "]")
                default: body = prefix + event(request.error(-32602, "bad", data: ["flag": true]))
                }
                return fault == "oversized"
                    ? .stream(body, end: true)
                    : .fragmentedSSE(body, end: true)
            default: return .fixed(status: 500)
            }
        }) { peer, url in
            try await withClient(url, options: options) { client in
                if fault == "rpc-error" {
                    await #expect(throws: MCPError(code: -32602, message: "bad", data: ["flag": true])) {
                        try await client.listTools()
                    }
                } else {
                    let lost = ["missing", "reset", "unsafe", "oversized", "partial"].contains(fault)
                    let expected: ClientError = lost ? .exchangeLost(.unknown) : .protocolViolation(.unknown)
                    await #expect(throws: expected) { try await client.listTools() }
                }
                let admissionDeadline = ContinuousClock.now + .seconds(3)
                while true {
                    do {
                        let response = try await client.listTools()
                        #expect(response.value.items.isEmpty)
                        break
                    } catch ClientError.overloaded where ContinuousClock.now < admissionDeadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
            }
            #expect(peer.posts.map(\.method) == ["initialize", "notifications/initialized", "tools/list", "tools/list"])
        }
    }

    @Test(arguments: [200, 204, 302, 401, 403, 404, 405, 429, 503])
    func resumeStatusEndsExchangeWithoutRetry(_ status: Int) async throws {
        let challenge = "Bearer realm=\"fixture\""
        try await withRawPeer(route: { request, _ in
            switch request.method {
            case "initialize": return .fixed(request.result(initResult()))
            case "notifications/initialized": return initialized
            case "tools/list": return .fragmentedSSE("id: cursor\nretry: 0\n\n", end: true)
            default:
                return .fixed(status: status, fields: [
                    "WWW-Authenticate: \(challenge)", "Location: /must-not-follow",
                ])
            }
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let error: ClientError
                switch status {
                case 200: error = .protocolViolation(.unknown)
                case 204, 405: error = .exchangeLost(.unknown)
                case 401, 403: error = .httpAuthorizationRejected(status: status, challenges: [challenge], delivery: .unknown)
                default: error = .httpRejected(status: status, delivery: .unknown)
                }
                await #expect(throws: error) { try await client.listTools() }
            }
            try #require(peer.posts.count == 4)
            assertResume(peer.posts[3], cursor: "cursor", session: nil)
        }
    }

    @Test func resumesAcrossHeaderLossBodyLossAndEOFFourTimes() async throws {
        try await withRawPeer(route: { request, count in
            switch request.method {
            case "initialize": return .fixed(request.result(initResult()))
            case "notifications/initialized": return initialized
            case "tools/list":
                return .fragmentedSSE("id: cursor-1\nretry: 0\n\n", end: true)
            default:
                switch count {
                case 1: return .lost
                case 2: return .fragmentedSSE("event: ignored\nid: cursor-2\n\n", closes: true)
                case 3: return .fragmentedSSE("id: cursor-3\n\n", end: true)
                default: return .fragmentedSSE("", end: true)
                }
            }
        }) { peer, url in
            try await withClient(url, options: options) { client in
                await #expect(throws: ClientError.exchangeLost(.unknown)) { try await client.listTools() }
            }
            let requests = peer.posts
            try #require(requests.count == 7)
            for (request, cursor) in zip(requests.dropFirst(3), ["cursor-1", "cursor-1", "cursor-2", "cursor-3"]) {
                assertResume(request, cursor: cursor, session: nil)
            }
        }
    }

    @Test(arguments: [false, true])
    func resumesRespectRetryAndIgnoreInvalidReplacement(_ explicit: Bool) async throws {
        let original = Mutex<RecordedPost?>(nil)
        let minimum = explicit ? Duration.milliseconds(450) : .milliseconds(220)
        try await withRawPeer(route: { request, _ in
            switch request.method {
            case "initialize": return .fixed(request.result(initResult()))
            case "notifications/initialized": return initialized
            case "tools/list":
                original.withLock { $0 = request }
                let retry = explicit ? "retry: 500\nretry: 0.1\n" : ""
                var reply = RawReply.fragmentedSSE("id: cursor\n" + retry + "\n", end: true)
                reply.delay = .milliseconds(100)
                return reply
            default: return .fragmentedSSE(event(request.result(tools, id: original.withLock { $0?.id })))
            }
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let response = try await client.listTools()
                #expect(response.value.items.isEmpty)
            }
            let posts = peer.posts
            try #require(posts.count == 4)
            assertResume(posts[3], cursor: "cursor", session: nil)
            #expect(posts[2].receivedAt.duration(to: posts[3].receivedAt) >= .milliseconds(100) + minimum)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func localTerminationDuringBackoffOrGETSendsOneCancellation(_ timedOut: Bool, _ duringGET: Bool) async throws {
        try await withRawPeer(route: { request, _ in
            switch request.method {
            case "initialize": return .fixed(request.result(initResult()), fields: ["Mcp-Session-Id: live"])
            case "notifications/initialized", "notifications/cancelled": return initialized
            case "tools/list":
                let retry = duringGET ? "0" : "99999999999999999999999999999999"
                return .fragmentedSSE("id: cursor\nretry: \(retry)\n\n", closes: true)
            default:
                return request.requestLine.hasPrefix("GET ") ? .init("") : .fixed(status: 204)
            }
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let task = Task {
                    try await client.listTools(options: .init(timeout: timedOut ? .seconds(1) : .seconds(3)))
                }
                defer { task.cancel() }
                try await waitForPeer {
                    if duringGET { return peer.posts.contains { $0.requestLine.hasPrefix("GET ") } }
                    return peer.posts.contains { $0.method == "tools/list" && !peer.openConnections.contains($0.connection) }
                }
                if !timedOut { task.cancel() }
                let error: ClientError = timedOut ? .timedOut(.unknown) : .cancelled(.unknown)
                await #expect(throws: error) { try await task.value }
                try await waitForPeer { peer.posts.contains { $0.method == "notifications/cancelled" } }
            }
            let posts = peer.posts
            let call = try #require(posts.first { $0.method == "tools/list" })
            let cancellations = posts.filter { $0.method == "notifications/cancelled" }
            try #require(cancellations.count == 1)
            #expect(cancellations[0].params["requestId"] == call.id)
            #expect(cancellations[0].headers["mcp-session-id"] == "live")
            #expect(posts.filter { $0.requestLine.hasPrefix("GET ") }.count == (duringGET ? 1 : 0))
            #expect(posts.filter { $0.method == "tools/list" }.count == 1)
            try await waitForPeer { peer.openConnections.isEmpty }
        }
    }
}

extension HTTPLegacySSETests {
    @Test(arguments: ["get", "control"])
    func provisionalSession404RetriesBootstrapWithoutAcknowledgingExpiredID(_ failure: String) async throws {
        try await withRawPeer(route: { request, count in
            if request.requestLine.hasPrefix("GET ") { return .fixed(status: 404) }
            if request.requestLine.hasPrefix("POST "), request.body["result"] != nil {
                return request.headers["mcp-session-id"] == "session-1" ? .fixed(status: 404) : initialized
            }
            switch request.method {
            case "initialize":
                let result = request.result(initResult(name: "peer-\(count)"))
                let headers = ["Mcp-Session-Id: session-\(count)"]
                if count == 1 && failure == "get" {
                    return .fragmentedSSE("retry: 0\nid: expired\n\n", fields: headers, end: true)
                }
                let ping = event(#"{"jsonrpc":"2.0","id":"server-ping","method":"ping"}"#)
                if count == 1 {
                    // A result already buffered behind a rejected control must be discarded.
                    return .fragmentedSSE(ping + event(result), fields: headers)
                }
                return .fragmentedSSE(ping + event(result), fields: headers)
            case "notifications/initialized": return initialized
            default: return .fixed(status: 204)
            }
        }) { peer, url in
            try await withClient(url, options: options) { client in
                #expect(client.serverInfo?.name == "peer-2")
            }
            let requests = peer.posts
            try #require(requests.count == 6)
            #expect(requests.map(\.method) == ["initialize", "", "initialize", "", "notifications/initialized", ""])
            #expect(requests.map { $0.headers["mcp-session-id"] } == [nil, "session-1", nil, "session-2", "session-2", "session-2"])
            if failure == "get" {
                assertResume(requests[1], cursor: "expired", session: "session-1")
            } else {
                #expect(requests[1].body == ["jsonrpc": "2.0", "id": "server-ping", "result": [:]])
            }
            #expect(requests[3].body == ["jsonrpc": "2.0", "id": "server-ping", "result": [:]])
            #expect(requests[3].requestLine == "POST /mcp?route=fixture HTTP/1.1")
            #expect(requests[3].headers["mcp-protocol-version"] == revision)
            #expect(requests[3].headers["authorization"] == "Bearer sse-fixture")
            #expect(requests[5].requestLine == "DELETE /mcp?route=fixture HTTP/1.1")
        }
    }

    @Test(arguments: [202, 429])
    func unknownReverseRequestUsesReservedPOSTAndRequiresAcceptance(_ status: Int) async throws {
        try await withRawPeer(route: { request, _ in
            switch request.method {
            case "initialize": return .fixed(request.result(initResult()), fields: ["Mcp-Session-Id: session"])
            case "notifications/initialized": return initialized
            case "tools/list":
                let reverse = event(#"{"jsonrpc":"2.0","id":11,"method":"roots/list"}"#)
                return .fragmentedSSE(reverse + event(request.result(tools)))
            default:
                return request.requestLine.hasPrefix("POST ") ? .fixed(status: status) : .fixed(status: 204)
            }
        }) { peer, url in
            try await withClient(url, options: options) { client in
                if status == 202 {
                    let response = try await client.listTools()
                    #expect(response.value.items.isEmpty)
                } else {
                    await #expect(throws: ClientError.httpRejected(status: status, delivery: .unknown)) {
                        try await client.listTools()
                    }
                }
            }
            let requests = peer.posts
            try #require(requests.count == 5)
            let control = requests[3]
            #expect(control.requestLine == "POST /mcp?route=fixture HTTP/1.1")
            #expect(control.headers["mcp-session-id"] == "session")
            #expect(control.headers["mcp-protocol-version"] == revision)
            #expect(control.body["jsonrpc"] == "2.0")
            #expect(control.body["id"] == 11)
            #expect(control.body["error"]?["code"] == -32601)
            #expect(control.body["result"] == nil)
            #expect(control.body["method"] == nil)
        }
    }

    @Test func concurrentPOSTsResumeIndependentlyWithTheirOwnIDs() async throws {
        let originals = Mutex<[String: RecordedPost]>([:])
        try await withRawPeer(route: { request, _ in
            if request.requestLine.hasPrefix("GET "), let cursor = request.headers["last-event-id"],
               let call = originals.withLock({ $0[cursor] }) {
                let result: JSONValue = ["content": [["type": "text", "text": .string(cursor)]]]
                return .fragmentedSSE(event(call.result(result)))
            }
            switch request.method {
            case "initialize": return .fixed(request.result(initResult()), fields: ["Mcp-Session-Id: live"])
            case "notifications/initialized": return initialized
            case "tools/call":
                let cursor = request.params["name"]?.stringValue ?? "missing"
                originals.withLock { $0[cursor] = request }
                return .fragmentedSSE("id: \(cursor)\nretry: 200\n\n", end: true)
            default: return .fixed(status: 204)
            }
        }) { peer, url in
            try await withClient(url, options: .init(
                timeout: .seconds(4), maxPending: 2, bearerToken: "sse-fixture", legacyVersion: .v2025_11_25
            )) { client in
                async let left = client.callTool("left")
                async let right = client.callTool("right")
                let (leftResponse, rightResponse) = try await (left, right)
                #expect(leftResponse.value.content == [.text("left")])
                #expect(rightResponse.value.content == [.text("right")])
            }
            let requests = peer.posts
            let calls = requests.filter { $0.method == "tools/call" }
            let resumes = requests.filter { $0.requestLine.hasPrefix("GET ") }
            try #require(calls.count == 2 && resumes.count == 2)
            #expect(calls[0].id != calls[1].id)
            #expect(Set(resumes.compactMap { $0.headers["last-event-id"] }) == ["left", "right"])
            for request in resumes {
                let cursor = try #require(request.headers["last-event-id"])
                assertResume(request, cursor: cursor, session: "live")
            }
        }
    }
}

extension HTTPLegacySSETests {
    @Test func provisionalGETAndACKShareOneBootstrapRetry() async throws {
        try await withRawPeer(route: { request, count in
            if request.requestLine.hasPrefix("GET ") { return .fixed(status: 404) }
            switch request.method {
            case "initialize" where count == 1:
                return .fragmentedSSE("id: expired\nretry: 0\n\n", fields: ["Mcp-Session-Id: first"], end: true)
            case "initialize":
                return .fragmentedSSE(event(request.result(initResult())), fields: ["Mcp-Session-Id: second"])
            case "notifications/initialized": return .fixed(status: 404)
            default: return .fixed(status: 500)
            }
        }) { peer, url in
            do {
                let client = try await Client.connect(http: .init(url), options: options)
                await client.close()
                Issue.record("Bootstrap succeeded after two expired sessions")
            } catch {
                #expect(String(describing: error).contains("404"))
            }
            let requests = peer.posts
            try #require(requests.count == 4)
            #expect(requests.map(\.method) == ["initialize", "", "initialize", "notifications/initialized"])
            assertResume(requests[1], cursor: "expired", session: "first")
            #expect(requests.map { $0.headers["mcp-session-id"] } == [nil, "first", nil, "second"])
            try await waitForPeer { peer.openConnections.isEmpty }
        }
    }

    @Test func resume404RetiresSiblingAndPublishesFreshSessionWithoutReplayingPOSTs() async throws {
        try await withRawPeer(route: { request, count in
            if request.requestLine.hasPrefix("GET ") { return .fixed(status: 404) }
            switch request.method {
            case "initialize":
                return .fixed(request.result(initResult(name: "peer-\(count)")), fields: ["Mcp-Session-Id: session-\(count)"])
            case "notifications/initialized": return initialized
            case "tools/call":
                return request.params["name"] == "sibling"
                    ? .fragmentedSSE(": held\n\n")
                    : .fragmentedSSE("id: expiring\nretry: 0\n\n", end: true)
            case "tools/list": return .fixed(request.result(tools))
            default: return .fixed(status: 204)
            }
        }) { peer, url in
            try await withClient(url, options: .init(
                timeout: .seconds(4), maxPending: 2, bearerToken: "sse-fixture", legacyVersion: .v2025_11_25
            )) { client in
                let sibling = Task { try await client.callTool("sibling") }
                defer { sibling.cancel() }
                try await waitForPeer { peer.posts.contains { $0.params["name"] == "sibling" } }
                await #expect(throws: ClientError.httpRejected(status: 404, delivery: .unknown)) {
                    try await client.callTool("expiring")
                }
                await #expect(throws: ClientError.connectionLost(.unknown)) { try await sibling.value }
                let deadline = ContinuousClock.now + .seconds(3)
                while true {
                    do {
                        let response = try await client.listTools()
                        #expect(response.value.items.isEmpty)
                        break
                    } catch ClientError.recovering where ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
                #expect(client.serverInfo?.name == "peer-2")
            }
            let requests = peer.posts
            try #require(requests.count == 9)
            #expect(requests.map(\.method) == [
                "initialize", "notifications/initialized", "tools/call", "tools/call", "",
                "initialize", "notifications/initialized", "tools/list", "",
            ])
            assertResume(requests[4], cursor: "expiring", session: "session-1")
            #expect(requests.map { $0.headers["mcp-session-id"] } == [
                nil, "session-1", "session-1", "session-1", "session-1", nil, "session-2", "session-2", "session-2",
            ])
            #expect(requests.last?.requestLine == "DELETE /mcp?route=fixture HTTP/1.1")
        }
    }
}

#if canImport(Darwin)
private final class TCPResetProgress: Sendable {
    private let messages = Mutex<[String]>([])

    func append(_ message: String) {
        messages.withLock { $0.append(message) }
    }

    var values: [String] { messages.withLock { $0 } }
}

extension HTTPLegacySSETests {
    @Test func establishedPOSTStreamResumesAfterTCPReset() async throws {
        let original = Mutex<RecordedPost?>(nil)
        let progress = TCPResetProgress()
        try await withRawPeer(route: { request, _ in
            if request.requestLine.hasPrefix("GET "), let call = original.withLock({ $0 }) {
                let result: JSONValue = ["content": [["type": "text", "text": "after reset"]]]
                return .fragmentedSSE(event(call.result(result)))
            }
            switch request.method {
            case "initialize": return .fixed(request.result(initResult()), fields: ["Mcp-Session-Id: live"])
            case "notifications/initialized": return initialized
            case "tools/call":
                original.withLock { $0 = request }
                let token = request.params["_meta"]?["progressToken"] ?? "missing"
                return .fragmentedSSE("retry: 0\nid: established\n" + notification("notifications/progress", [
                    "progressToken": token, "progress": 1, "message": "before reset",
                ]))
            default: return .fixed(status: 204)
            }
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let call = Task {
                    try await client.callTool("reset", options: .init(timeout: .seconds(4), onProgress: { update in
                        progress.append(update.message ?? "")
                    }))
                }
                defer { call.cancel() }
                try await waitForPeer { progress.values.contains("before reset") }
                let post = try #require(original.withLock { $0 })
                try await peer.resetConnection(post.connection)
                let response = try await call.value
                #expect(response.value.content == [.text("after reset")])
                #expect(progress.values == ["before reset"])
            }
            let posts = peer.posts
            #expect(posts.filter { $0.method == "tools/call" }.count == 1)
            #expect(posts.filter { $0.method == "notifications/cancelled" }.isEmpty)
            let resumes = posts.filter { $0.requestLine.hasPrefix("GET ") }
            try #require(resumes.count == 1)
            assertResume(resumes[0], cursor: "established", session: "live")
        }
    }
}
#endif

extension HTTPLegacySSETests {
    @Test(arguments: [ProtocolVersion.v2025_03_26, .v2025_06_18, .v2025_11_25], [false, true])
    func initializeReplayAcceptsOnlyTheIdenticalPingOnTheSameStream(
        _ version: ProtocolVersion, _ changedPing: Bool
    ) async throws {
        let cursor = "initialize-prime"
        let session = "bootstrap-replay-session"
        let pingID: JSONValue = "bootstrap-ping"
        let initializeID = Mutex<JSONValue>(.null)
        let ping: JSONValue = [
            "jsonrpc": "2.0", "id": pingID, "method": "ping",
            "params": ["_meta": ["fixture": "original"]],
        ]
        let changed: JSONValue = [
            "jsonrpc": "2.0", "id": pingID, "method": "ping",
            "params": ["_meta": ["fixture": "changed"]],
        ]
        let result: JSONValue = [
            "protocolVersion": .string(version.rawValue),
            "capabilities": ["tools": [:]],
            "serverInfo": ["name": "bootstrap-replay-peer", "version": "1"],
        ]
        let policy = HTTPClientOptions(
            timeout: .seconds(4), bearerToken: "sse-fixture", legacyVersion: version
        )

        try await withRawPeer(route: { request, _ in
            if request.requestLine.hasPrefix("GET ") {
                if request.headers["last-event-id"] == cursor {
                    let resumed = changedPing ? changed : ping
                    let terminal = request.result(result, id: initializeID.withLock { $0 })
                    return .stream(event(resumed.description) + event(terminal), end: true)
                }
                return .stream(event(ping.description)
                    + notification("notifications/unexpected_admission", [:]), end: true)
            }
            if request.requestLine.hasPrefix("POST "), request.id == pingID { return initialized }
            switch request.method {
            case "initialize":
                initializeID.withLock { $0 = request.id }
                return .fragmentedSSE("retry: 0\nid: \(cursor)\ndata:\n\n" + event(ping.description),
                                      fields: ["Mcp-Session-Id: \(session)"])
            case "notifications/initialized": return initialized
            default: return .fixed(status: 204)
            }
        }) { peer, url in
            let connecting = Task { try await Client.connect(http: .init(url), options: policy) }
            defer { connecting.cancel() }
            try await waitForPeer { peer.hasWritten(pingID) }
            let original = try #require(peer.posts.first { $0.method == "initialize" })
            let control = try #require(peer.posts.first { $0.requestLine.hasPrefix("POST ") && $0.id == pingID })
            #expect(original.params["protocolVersion"] == .string(version.rawValue))
            #expect(control.body == ["jsonrpc": "2.0", "id": pingID, "result": [:]])
            #expect(control.connection != original.connection)
            #expect(peer.posts.filter { $0.method == "notifications/initialized" }.isEmpty)
            try await peer.send(RawReply("", closes: true), on: original)

            if changedPing {
                await #expect(throws: (any Error).self) {
                    let client = try await connecting.value
                    await client.close()
                }
            } else {
                let client = try await connecting.value
                do {
                    #expect(client.protocolVersion == version)
                    #expect(client.serverInfo?.name == "bootstrap-replay-peer")
                    let handle = try await client.backgroundEvents()
                    var events = handle.makeAsyncIterator()
                    await #expect(throws: HTTPBackgroundEventsError.protocolViolation) { try await events.next() }
                    #expect(try await events.next() == nil)
                } catch {
                    await client.close()
                    throw error
                }
                await client.close()
            }

            let requests = peer.posts
            let gets = requests.filter { $0.requestLine.hasPrefix("GET ") }
            try #require(gets.count == (changedPing ? 1 : 2))
            #expect(gets.map { $0.headers["last-event-id"] } == (changedPing ? [cursor] : [cursor, nil]))
            #expect(gets[0].connection != original.connection)
            #expect(gets[0].receivedAt > control.receivedAt)
            #expect(requests.filter { $0.method == "initialize" }.count == 1)
            #expect(requests.filter { $0.requestLine.hasPrefix("POST ") && $0.id == pingID }.count == 1)
            let acks = requests.filter { $0.method == "notifications/initialized" }
            #expect(acks.count == (changedPing ? 0 : 1))
            if !changedPing, let ack = acks.first {
                #expect(ack.receivedAt > gets[0].receivedAt)
                #expect(ack.receivedAt < gets[1].receivedAt)
            }
            for request in gets + [control] + acks {
                #expect(request.headers["mcp-session-id"] == session)
                #expect(request.headers["authorization"] == "Bearer sse-fixture")
                let versionHeader = request.headers["mcp-protocol-version"]
                if version == .v2025_03_26 {
                    #expect(versionHeader == nil || versionHeader == version.rawValue)
                } else {
                    #expect(versionHeader == version.rawValue)
                }
            }
        }
    }
}
