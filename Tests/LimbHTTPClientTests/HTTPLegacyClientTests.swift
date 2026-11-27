import Foundation
import LimbClient
import LimbCore
@testable import LimbHTTPClient
import LimbHTTPServer
import LimbServer
import NIOCore
import Synchronization
import Testing

private let version = "2025-11-25"
private let legacy = HTTPClientOptions(timeout: .seconds(3), legacyVersion: .v2025_11_25)
private let legacyTools: JSONValue = ["tools": []]
private let accepted = RawReply.fixed(status: 202)

private func bootstrap(
    _ post: RecordedPost,
    session: String? = nil,
    name: String = "legacy-fixture",
    capabilities: JSONValue = ["tools": [:]],
    negotiated: String = version,
    id: JSONValue? = nil,
    fields: [String] = []
) -> RawReply {
    let result: JSONValue = [
        "protocolVersion": .string(negotiated), "capabilities": capabilities,
        "serverInfo": ["name": .string(name), "version": "1"],
    ]
    let sessionFields = session.map { ["Mcp-Session-Id: " + $0] } ?? []
    return .fixed(post.result(result, id: id), fields: sessionFields + fields)
}

private func requireConnectFailure(_ url: URL, options: HTTPClientOptions = legacy) async {
    do {
        let client = try await Client.connect(http: .init(url), options: options)
        await client.close()
        Issue.record("Client was published despite a failed bootstrap")
    } catch {}
}

private func listAfterRecovery(_ client: Client) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while true {
        do {
            let tools = try await client.listTools()
            #expect(tools.value.items.isEmpty)
            return
        } catch ClientError.recovering where ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

struct HTTPLegacyClientTests {
    @Test(arguments: [false, true])
    func unaryWireAndSessionLifetime(_ stateful: Bool) async throws {
        let session = stateful ? "generation.!~" : nil
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "initialize": return bootstrap(post, session: session)
            case "notifications/initialized": return accepted
            case "tools/list":
                return .fixed(post.result(legacyTools), fields: ["Mcp-Session-Id: unrelated"])
            case "tools/call":
                return .fixed(post.result(["content": [["type": "text", "text": "echo"]]]))
            default: return .fixed(status: 405)
            }
        }) { peer, url in
            try await withClient(url, options: .init(
                timeout: .seconds(3), bearerToken: "fixture/+credential=", legacyVersion: .v2025_11_25
            )) { client in
                #expect(client.protocolVersion.rawValue == version)
                #expect(client.serverInfo?.name == "legacy-fixture")
                let listed = try await client.listTools()
                #expect(listed.value.items.isEmpty)
                let echo = try await client.callTool("echo", arguments: ["text": "fixture"])
                #expect(echo.value.content == [.text("echo")])
                await client.close()
                await client.close()
            }
            let posts = peer.posts
            let requests = posts.filter { $0.requestLine.hasPrefix("POST ") }
            #expect(requests.map(\.method) == ["initialize", "notifications/initialized", "tools/list", "tools/call"])
            let initialize = try #require(requests.first)
            #expect(initialize.params["protocolVersion"] == .string(version))
            #expect(initialize.params["capabilities"] == [:])
            #expect(initialize.params["clientInfo"]?["name"]?.stringValue?.isEmpty == false)
            #expect(initialize.params["clientInfo"]?["version"]?.stringValue?.isEmpty == false)
            #expect(initialize.headers["mcp-session-id"] == nil)
            #expect(initialize.headers["mcp-protocol-version"] == nil)
            let ack = try #require(requests.dropFirst().first)
            #expect(ack.body["id"] == nil)
            for request in requests {
                #expect(request.requestLine == "POST /mcp?route=fixture HTTP/1.1")
                #expect(request.headers["content-type"] == "application/json")
                let types = request.headers["accept"]?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                #expect(Set(types ?? []) == ["application/json", "text/event-stream"])
                #expect(request.headers["mcp-method"] == nil)
                #expect(request.headers["mcp-name"] == nil)
                #expect(request.headers.keys.contains { $0.hasPrefix("mcp-param-") } == false)
                #expect(request.params["_meta"] == nil)
            }
            for request in requests.dropFirst(2) {
                #expect(request.id != .null)
                #expect(request.id != initialize.id)
            }
            let call = try #require(requests.last)
            #expect(call.params["name"] == "echo")
            #expect(call.params["arguments"] == ["text": "fixture"])
            for request in posts {
                #expect(request.headers["authorization"] == "Bearer fixture/+credential=")
            }
            for request in posts.dropFirst() {
                #expect(request.headers["mcp-protocol-version"] == version)
                #expect(request.headers["mcp-session-id"] == session)
            }
            let deletes = posts.filter { $0.requestLine.hasPrefix("DELETE ") }
            #expect(deletes.count == (stateful ? 1 : 0))
            for delete in deletes {
                #expect(delete.requestLine == "DELETE /mcp?route=fixture HTTP/1.1")
                #expect(delete.body == .null)
            }
            try await waitForPeer { peer.openConnections.isEmpty }
        }
    }

    @Test func incompatibleLegacyOptionsFailBeforeNetworkIO() async throws {
        try await withRawPeer(route: { _, _ in .lost }) { peer, url in
            await #expect(throws: HTTPClientConnectionError.invalidOptions) {
                try await Client.connect(http: .init(url), options: .init(legacyVersion: .v2026_07_28))
            }
            #expect(peer.posts.isEmpty)
            #expect(peer.openConnections.isEmpty)
        }
    }

    @Test(arguments: ["duplicate", "empty", "space", "unicode", "wrong-id", "null-id", "capabilities", "info", "json", "media"])
    func invalidInitializeNeverAcknowledgesOrDeletes(_ fault: String) async throws {
        try await withRawPeer(route: { post, _ in
            switch fault {
            case "duplicate": bootstrap(post, session: "same", fields: ["Mcp-Session-Id: same"])
            case "empty": bootstrap(post, session: "   ")
            case "space": bootstrap(post, session: "within id")
            case "unicode": bootstrap(post, session: "é")
            case "wrong-id": bootstrap(post, session: "untrusted", id: "different")
            case "null-id": bootstrap(post, session: "untrusted", id: .null)
            case "capabilities": bootstrap(post, session: "untrusted", capabilities: [])
            case "info": .fixed(post.result([
                "protocolVersion": .string(version), "capabilities": [:], "serverInfo": ["name": "missing-version"],
            ]), fields: ["Mcp-Session-Id: untrusted"])
            case "json": .fixed("{", fields: ["Mcp-Session-Id: untrusted"])
            default: .fixed("{}", media: "text/plain", fields: ["Mcp-Session-Id: untrusted"])
            }
        }) { peer, url in
            await #expect(throws: ClientError.protocolViolation(.unknown)) {
                try await Client.connect(http: .init(url), options: legacy)
            }
            #expect(peer.posts.map(\.method) == ["initialize"])
            try await waitForPeer { peer.openConnections.isEmpty }
        }
    }

    @Test func incompatibleNegotiatedVersionRemainsVisible() async throws {
        try await withRawPeer(route: { post, _ in
            bootstrap(post, session: "untrusted", negotiated: "2025-03-26")
        }) { peer, url in
            await #expect(throws: HTTPClientConnectionError.unsupportedVersions(["2025-03-26"])) {
                try await Client.connect(http: .init(url), options: legacy)
            }
            #expect(peer.posts.map(\.method) == ["initialize"])
        }
    }

    @Test(arguments: ["body", "wrong-status", "cancel"])
    func interruptedACKDeletesOnlyTheTrustedSession(_ fault: String) async throws {
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "initialize": return bootstrap(post, session: "cleanup")
            case "notifications/initialized":
                if fault == "body" { return .fixed("{}", status: 202) }
                if fault == "wrong-status" { return .fixed(status: 200) }
                return .init("")
            default: return .fixed(status: 405)
            }
        }) { peer, url in
            let opening = Task { await requireConnectFailure(url) }
            defer { opening.cancel() }
            try await waitForPeer { peer.posts.contains { $0.method == "notifications/initialized" } }
            if fault == "cancel" { opening.cancel() }
            await opening.value
            #expect(peer.posts.map(\.requestLine) == [
                "POST /mcp?route=fixture HTTP/1.1", "POST /mcp?route=fixture HTTP/1.1",
                "DELETE /mcp?route=fixture HTTP/1.1",
            ])
            #expect(peer.posts.last?.headers["mcp-session-id"] == "cleanup")
            #expect(peer.posts.last?.headers["mcp-protocol-version"] == version)
            try await waitForPeer { peer.openConnections.isEmpty }
        }
    }

    @Test(arguments: [false, true])
    func initialACK404RetriesOnlyOnceAndDropsTheExpiredID(_ second404: Bool) async throws {
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "initialize": bootstrap(post, session: "session-\(count)", name: "peer-\(count)")
            case "notifications/initialized": count == 1 || second404 ? .fixed(status: 404) : accepted
            default: .fixed(status: 405)
            }
        }) { peer, url in
            if second404 {
                await requireConnectFailure(url)
            } else {
                try await withClient(url, options: legacy) { client in
                    #expect(client.serverInfo?.name == "peer-2")
                }
            }
            #expect(peer.posts.map(\.method) == (second404
                ? ["initialize", "notifications/initialized", "initialize", "notifications/initialized"]
                : ["initialize", "notifications/initialized", "initialize", "notifications/initialized", ""]))
            #expect(peer.posts.map { $0.headers["mcp-session-id"] } == (second404
                ? [nil, "session-1", nil, "session-2"]
                : [nil, "session-1", nil, "session-2", "session-2"]))
            try await waitForPeer { peer.openConnections.isEmpty }
        }
    }
}

extension HTTPLegacyClientTests {
    @Test(arguments: [307, 401, 403, 404, 429, 503])
    func statusErrorsDoNotRedirectReplayOrRecoverWithoutSessionID(_ status: Int) async throws {
        let challenges = [#"Bearer realm="first""#, #"Basic realm="second""#]
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "initialize": bootstrap(post)
            case "notifications/initialized": accepted
            case "tools/list" where count == 1:
                .fixed(status: status, fields: ["Location: /redirect", "Retry-After: 0"]
                    + challenges.map { "WWW-Authenticate: " + $0 })
            default: .fixed(post.result(legacyTools))
            }
        }) { peer, url in
            try await withClient(url, options: legacy) { client in
                let error: ClientError = (status == 401 || status == 403)
                    ? .httpAuthorizationRejected(status: status, challenges: challenges, delivery: .unknown)
                    : .httpRejected(status: status, delivery: .unknown)
                await #expect(throws: error) { try await client.listTools() }
                let healthy = try await client.listTools()
                #expect(healthy.value.items.isEmpty)
            }
            #expect(peer.posts.map(\.method) == ["initialize", "notifications/initialized", "tools/list", "tools/list"])
        }
    }

    @Test func terminalResponsesKeepRPCIdentityAndHTTPStatusSeparate() async throws {
        let data: JSONValue = ["flag": true]
        let rpcError = MCPError(code: -32602, message: "fixture", data: data)
        let noID = #"{"jsonrpc":"2.0","error":{"code":-32602,"message":"fixture","data":{"flag":true}}}"#
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "initialize": return bootstrap(post, session: "live")
            case "notifications/initialized": return accepted
            case "tools/list":
                switch count {
                case 1: return .fixed(post.error(-32602, "fixture", data: data))
                case 2: return .fixed(noID)
                case 3: return .fixed(noID, status: 400)
                case 4: return .fixed(noID, status: 503)
                case 5: return .fixed(post.result(legacyTools, id: "different"))
                case 6: return .stream("data: " + post.result(legacyTools) + "\n\n", end: true)
                default: return .fixed(post.result(legacyTools))
                }
            default: return .fixed(status: 204)
            }
        }) { peer, url in
            try await withClient(url, options: legacy) { client in
                await #expect(throws: rpcError) { try await client.listTools() }
                await #expect(throws: ClientError.protocolViolation(.unknown)) { try await client.listTools() }
                await #expect(throws: rpcError) { try await client.listTools() }
                await #expect(throws: ClientError.httpRejected(status: 503, delivery: .unknown)) {
                    try await client.listTools()
                }
                await #expect(throws: ClientError.protocolViolation(.unknown)) { try await client.listTools() }
                let streamed = try await client.listTools()
                #expect(streamed.value.items.isEmpty)
                let healthy = try await client.listTools()
                #expect(healthy.value.items.isEmpty)
            }
            #expect(peer.posts.filter { $0.method == "tools/list" }.count == 7)
            #expect(peer.posts.filter { $0.method == "initialize" }.count == 1)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func onlyAnOnWireRequestSendsCancellationWithTheOriginalID(_ stateful: Bool, _ timedOut: Bool) async throws {
        let session = stateful ? "cancel-target" : nil
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "initialize": bootstrap(post, session: session)
            case "notifications/initialized", "notifications/cancelled": accepted
            case "tools/list": .fixed(post.result(legacyTools))
            case "tools/call": .init("")
            default: .fixed(status: 204)
            }
        }) { peer, url in
            try await withClient(url, options: legacy) { client in
                let preCancelled = Task {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return try await client.callTool("never-sent")
                }
                await #expect(throws: ClientError.cancelled(.notSent)) { try await preCancelled.value }
                let call = Task {
                    try await client.callTool("held", options: .init(timeout: timedOut ? .milliseconds(300) : .seconds(3)))
                }
                defer { call.cancel() }
                try await waitForPeer { peer.posts.contains { $0.method == "tools/call" } }
                if !timedOut { call.cancel() }
                let error: ClientError = timedOut ? .timedOut(.unknown) : .cancelled(.unknown)
                await #expect(throws: error) { try await call.value }
                try await waitForPeer { peer.posts.contains { $0.method == "notifications/cancelled" } }
                let healthy = try await client.listTools()
                #expect(healthy.value.items.isEmpty)
            }
            let calls = peer.posts.filter { $0.method == "tools/call" }
            let controls = peer.posts.filter { $0.method == "notifications/cancelled" }
            try #require(calls.count == 1)
            try #require(controls.count == 1)
            #expect(calls[0].params["name"] == "held")
            #expect(controls[0].body["id"] == nil)
            #expect(controls[0].params["requestId"] == calls[0].id)
            #expect(controls[0].headers["mcp-session-id"] == session)
            #expect(controls[0].headers["mcp-protocol-version"] == version)
            #expect(controls[0].headers["mcp-method"] == nil)
        }
    }

    @Test(arguments: ["success", "exhausted", "close"])
    func recoveryRetiresAnOnWireSiblingAndNeverReplaysTheTrigger(_ outcome: String) async throws {
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "initialize":
                return bootstrap(post, session: "session-\(count)", name: "peer-\(count)")
            case "notifications/initialized":
                if count == 2 && outcome == "close" { return .init("") }
                if count == 2 || (count == 3 && outcome == "exhausted") { return .fixed(status: 404) }
                return accepted
            case "tools/call":
                return post.params["name"] == "held" ? .init("") : .fixed(status: 404)
            case "tools/list": return .fixed(post.result(legacyTools))
            default: return .fixed(status: 204)
            }
        }) { peer, url in
            try await withClient(url, options: legacy) { client in
                let held = Task { try await client.callTool("held", options: .init(timeout: .seconds(10))) }
                defer { held.cancel() }
                try await waitForPeer {
                    peer.posts.contains { $0.params["name"] == "held" }
                }
                let old = try #require(peer.posts.first { $0.params["name"] == "held" })
                await #expect(throws: ClientError.httpRejected(status: 404, delivery: .unknown)) {
                    try await client.callTool("side-effect")
                }
                await #expect(throws: ClientError.connectionLost(.unknown)) { try await held.value }
                try await waitForPeer { !peer.openConnections.contains(old.connection) }
                let expectedACKs = outcome == "close" ? 2 : 3
                try await waitForPeer {
                    peer.posts.filter { $0.method == "notifications/initialized" }.count == expectedACKs
                }
                switch outcome {
                case "success":
                    try await listAfterRecovery(client)
                    #expect(client.serverInfo?.name == "peer-3")
                case "exhausted":
                    await #expect(throws: ClientError.connectionLost(.notSent)) {
                        try await listAfterRecovery(client)
                    }
                default:
                    await #expect(throws: ClientError.recovering) { try await client.listTools() }
                    await client.close()
                }
            }
            let posts = peer.posts
            let bootstraps = posts.filter { $0.method == "initialize" }
            #expect(bootstraps.count == (outcome == "close" ? 2 : 3))
            #expect(bootstraps.allSatisfy { $0.headers["mcp-session-id"] == nil })
            #expect(bootstraps.allSatisfy { $0.headers["mcp-protocol-version"] == nil })
            #expect(posts.filter { $0.method == "tools/call" }.compactMap {
                $0.params["name"]?.stringValue
            } == ["held", "side-effect"])
            #expect(posts.filter { $0.method == "notifications/cancelled" }.isEmpty)
            let deletes = posts.filter { $0.requestLine.hasPrefix("DELETE ") }
            #expect(deletes.compactMap { $0.headers["mcp-session-id"] } == (outcome == "success"
                ? ["session-3"] : outcome == "close" ? ["session-2"] : []))
            let lists = posts.filter { $0.method == "tools/list" }
            #expect(lists.compactMap { $0.headers["mcp-session-id"] } == (outcome == "success" ? ["session-3"] : []))
            try await waitForPeer { peer.openConnections.isEmpty }
        }
    }

    @Test func explicitLegacyClientExchangesWithALegacyOnlyLimbServer() async throws {
        let core = Server(name: "legacy-only", version: "1") {
            $0.supportedVersions = [.v2025_11_25]
            $0.diagnostics = { _ in }
        }
        try core.register(tool: ToolDefinition(name: "echo", inputSchema: [
            "type": "object", "properties": ["value": ["type": "string"]],
        ])) { arguments, _ in
            .text(arguments["value"]?.stringValue ?? "missing")
        }
        let server = try HTTPServer(server: core, configuration: .init(limits: .init(maxLegacySessions: 1)))
        do {
            let port = try await server.start(port: 0)
            let url = try #require(URL(string: "http://127.0.0.1:\(port)/mcp"))
            // The second connect also checks that close released the sole legacy session slot.
            for _ in 0..<2 {
                try await withClient(url, options: legacy) { client in
                    #expect(client.protocolVersion.rawValue == version)
                    #expect(client.serverInfo?.name == "legacy-only")
                    let list = try await client.listTools()
                    #expect(list.value.items.map(\.name) == ["echo"])
                    let result = try await client.callTool("echo", arguments: ["value": "legacy unary exchange"])
                    #expect(result.value.content == [.text("legacy unary exchange")])
                }
            }
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }
}

extension HTTPLegacyClientTests {
    @Test(arguments: [false, true])
    func openingDeadlineIsSharedAcrossACKAndThe404Retry(_ retry: Bool) async throws {
        try await withRawPeer(route: { post, count in
            var reply: RawReply
            switch post.method {
            case "initialize":
                reply = bootstrap(post, session: "session-\(count)")
                if count == 1 { reply.delay = .milliseconds(400) }
            case "notifications/initialized":
                if retry && count == 1 {
                    reply = .fixed(status: 404)
                } else {
                    reply = accepted
                    reply.delay = .milliseconds(400)
                }
            default:
                reply = .fixed(status: 204)
            }
            return reply
        }) { peer, url in
            await requireConnectFailure(url, options: .init(timeout: .milliseconds(650), legacyVersion: .v2025_11_25))
            let lifecycle = peer.posts.filter { !$0.requestLine.hasPrefix("DELETE ") }
            #expect(lifecycle.map(\.method) == (retry
                ? ["initialize", "notifications/initialized", "initialize", "notifications/initialized"]
                : ["initialize", "notifications/initialized"]))
            let deletes = peer.posts.filter { $0.requestLine.hasPrefix("DELETE ") }
            #expect(deletes.map { $0.headers["mcp-session-id"] } == [retry ? "session-2" : "session-1"])
            try await waitForPeer { peer.openConnections.isEmpty }
        }
    }

    @Test func concurrent404ResponsesOpenOnlyOneReplacementGeneration() async throws {
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "initialize": return bootstrap(post, session: "session-\(count)")
            case "notifications/initialized": return accepted
            case "tools/call":
                var reply = RawReply.fixed(status: 404)
                if count == 1 { reply.delay = .milliseconds(500) }
                return reply
            case "tools/list": return .fixed(post.result(legacyTools))
            default: return .fixed(status: 204)
            }
        }) { peer, url in
            try await withClient(url, options: legacy) { client in
                let first = Task { try await client.callTool("first") }
                defer { first.cancel() }
                try await waitForPeer { peer.posts.contains { $0.params["name"] == "first" } }
                await #expect(throws: ClientError.httpRejected(status: 404, delivery: .unknown)) {
                    try await client.callTool("second")
                }
                await #expect(throws: ClientError.connectionLost(.unknown)) { try await first.value }
                try await listAfterRecovery(client)
            }
            #expect(peer.posts.filter { $0.method == "initialize" }.count == 2)
            #expect(peer.posts.filter { $0.method == "tools/call" }.compactMap {
                $0.params["name"]?.stringValue
            } == ["first", "second"])
        }
    }

    @Test func cancellationACK404RetiresTheSessionWithoutReplacingTheCancelledOutcome() async throws {
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "initialize": bootstrap(post, session: "session-\(count)")
            case "notifications/initialized": accepted
            case "tools/call": .init("")
            case "notifications/cancelled": .fixed(status: 404)
            case "tools/list": .fixed(post.result(legacyTools))
            default: .fixed(status: 204)
            }
        }) { peer, url in
            try await withClient(url, options: legacy) { client in
                let call = Task { try await client.callTool("held", options: .init(timeout: .seconds(10))) }
                defer { call.cancel() }
                try await waitForPeer { peer.posts.contains { $0.method == "tools/call" } }
                call.cancel()
                await #expect(throws: ClientError.cancelled(.unknown)) { try await call.value }
                try await waitForPeer { peer.posts.filter { $0.method == "notifications/initialized" }.count == 2 }
                try await listAfterRecovery(client)
            }
            #expect(peer.posts.map(\.method) == [
                "initialize", "notifications/initialized", "tools/call", "notifications/cancelled",
                "initialize", "notifications/initialized", "tools/list", "",
            ])
            #expect(peer.posts.map { $0.headers["mcp-session-id"] } == [
                nil, "session-1", "session-1", "session-1", nil, "session-2", "session-2", "session-2",
            ])
        }
    }
}

extension HTTPLegacyClientTests {
    @Test(arguments: [1, 8])
    func closingLiveStatefulSessionDoesNotCancelDeliveredRequestsOnWire(_ pending: Int) async throws {
        for _ in 0..<6 {
            try await withRawPeer(route: { post, _ in
                switch post.method {
                case "initialize": return bootstrap(post, session: "closing")
                case "notifications/initialized", "notifications/cancelled": return accepted
                case "tools/call": return .init("")
                default: return .fixed(status: 204)
                }
            }) { peer, url in
                try await withClient(url, options: .init(
                    timeout: .seconds(3), maxPending: pending, legacyVersion: .v2025_11_25
                )) { client in
                    let names = (0..<pending).map { "held-\($0)" }
                    let calls = names.map { name in
                        Task { try await client.callTool(name, options: .init(timeout: .seconds(10))) }
                    }
                    defer { for call in calls { call.cancel() } }
                    try await waitForPeer { peer.posts.filter { $0.method == "tools/call" }.count == pending }

                    async let firstClose: Void = client.close()
                    async let secondClose: Void = client.close()
                    for call in calls {
                        await #expect(throws: ClientError.closedDuringRequest(.unknown)) { try await call.value }
                    }
                    _ = await (firstClose, secondClose)

                    let posts = peer.posts
                    #expect(posts.filter { $0.method == "initialize" }.count == 1)
                    #expect(posts.filter { $0.method == "notifications/initialized" }.count == 1)
                    #expect(posts.filter { $0.method == "notifications/cancelled" }.isEmpty)
                    #expect(posts.filter { $0.method == "tools/call" }.compactMap {
                        $0.params["name"]?.stringValue
                    }.sorted() == names.sorted())
                    let delete = try #require(posts.last)
                    #expect(posts.filter { $0.requestLine.hasPrefix("DELETE ") }.count == 1)
                    #expect(delete.requestLine == "DELETE /mcp?route=fixture HTTP/1.1")
                    #expect(delete.headers["mcp-session-id"] == "closing")
                    #expect(delete.headers["mcp-protocol-version"] == version)
                    #expect(delete.body == .null)
                }
                try await waitForPeer { peer.openConnections.isEmpty }
            }
        }
    }

    @Test func nextGenerationCanExpireImmediatelyAfterItsFirstSuccessfulACK() async throws {
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "initialize": return bootstrap(post, session: "session-\(count)", name: "peer-\(count)")
            case "notifications/initialized": return accepted
            case "tools/call": return .fixed(status: 404)
            case "tools/list": return .fixed(post.result(legacyTools))
            default: return .fixed(status: 204)
            }
        }) { peer, url in
            try await withClient(url, options: legacy) { client in
                let rejection = ClientError.httpRejected(status: 404, delivery: .unknown)
                await #expect(throws: rejection) { try await client.callTool("first-expiration") }
                try await waitForPeer {
                    peer.posts.contains {
                        $0.method == "notifications/initialized" && $0.headers["mcp-session-id"] == "session-2"
                    }
                }

                // Submit as soon as the second ACK reaches the peer. A local recovering
                // response can precede publication and does not cause another wire call.
                let deadline = ContinuousClock.now + .seconds(3)
                while true {
                    do {
                        _ = try await client.callTool("second-expiration")
                        Issue.record("The first application POST on session-2 unexpectedly succeeded")
                        break
                    } catch ClientError.recovering where ContinuousClock.now < deadline {
                        await Task.yield()
                    } catch let error as ClientError {
                        #expect(error == rejection)
                        break
                    }
                }

                try await waitForPeer {
                    peer.posts.contains {
                        $0.method == "notifications/initialized" && $0.headers["mcp-session-id"] == "session-3"
                    }
                }
                try await listAfterRecovery(client)
                #expect(client.serverInfo?.name == "peer-3")
            }
            let posts = peer.posts
            #expect(posts.map(\.method) == [
                "initialize", "notifications/initialized", "tools/call",
                "initialize", "notifications/initialized", "tools/call",
                "initialize", "notifications/initialized", "tools/list", "",
            ])
            #expect(posts.map { $0.headers["mcp-session-id"] } == [
                nil, "session-1", "session-1", nil, "session-2", "session-2",
                nil, "session-3", "session-3", "session-3",
            ])
            #expect(posts.filter { $0.method == "tools/call" }.compactMap {
                $0.params["name"]?.stringValue
            } == ["first-expiration", "second-expiration"])
            #expect(posts.last?.requestLine == "DELETE /mcp?route=fixture HTTP/1.1")
            try await waitForPeer { peer.openConnections.isEmpty }
        }
    }
}

final class NextHTTPConnectionGate: Sendable {
    private enum State {
        case unarmed
        case armed
        case held(EventLoopPromise<Void>)
        case released
    }

    private let state = Mutex<State>(.unarmed)

    func arm() {
        state.withLock { $0 = .armed }
    }

    var hasHeldConnection: Bool {
        state.withLock {
            if case .held = $0 { return true }
            return false
        }
    }

    func initialize(_ channel: any Channel) -> EventLoopFuture<Void> {
        let loop = channel.eventLoop
        return state.withLock {
            guard case .armed = $0 else { return loop.makeSucceededFuture(()) }
            let gate = loop.makePromise(of: Void.self)
            $0 = .held(gate)
            return gate.futureResult
        }
    }

    func release() {
        let gate = state.withLock { state -> EventLoopPromise<Void>? in
            defer { state = .released }
            if case .held(let gate) = state { return gate }
            return nil
        }
        gate?.succeed(())
    }
}

extension HTTPLegacyClientTests {
    @Test(arguments: [false, true])
    func cancellationBeforeHTTPConnectionAcquisitionSendsNoCancellationPOST(_ timedOut: Bool) async throws {
        let gate = NextHTTPConnectionGate()
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "initialize":
                return bootstrap(post, session: "gated", fields: ["Connection: close"])
            case "notifications/initialized":
                return .fixed(status: 202, fields: ["Connection: close"])
            case "tools/list": return .fixed(post.result(legacyTools))
            case "notifications/cancelled": return accepted
            default: return .fixed(status: 204)
            }
        }) { peer, url in
            let client = try await Client.connectHTTP(.init(url), options: legacy, http1ConnectionInitializer: { channel in
                gate.initialize(channel)
            })
            do {
                gate.arm()
                let call = Task {
                    try await client.callTool("never-on-wire", options: .init(
                        timeout: timedOut ? .seconds(1) : .seconds(5)
                    ))
                }
                defer { call.cancel() }
                try await waitForPeer { gate.hasHeldConnection }
                #expect(peer.posts.map(\.method) == ["initialize", "notifications/initialized"])

                if !timedOut { call.cancel() }
                do {
                    _ = try await call.value
                    Issue.record("A request completed before it acquired its HTTP connection")
                } catch let error as ClientError {
                    if timedOut {
                        #expect(error == .timedOut(.notSent) || error == .timedOut(.unknown))
                    } else {
                        #expect(error == .cancelled(.notSent) || error == .cancelled(.unknown))
                    }
                }

                // Compete for another connection while the original is still starting.
                // If both this request and an unexpected control need a connection, the
                // pool has enough queued work to start another one.
                let controlDeadline = ContinuousClock.now + .seconds(2)
                do {
                    let driver = try await client.listTools(
                        cursor: "while-gated", options: .init(timeout: .milliseconds(600))
                    )
                    #expect(driver.value.items.isEmpty)
                } catch let error as ClientError {
                    #expect(error == .timedOut(.notSent) || error == .timedOut(.unknown))
                }
                while ContinuousClock.now < controlDeadline,
                      !peer.posts.contains(where: { $0.method == "notifications/cancelled" }) {
                    try await Task.sleep(for: .milliseconds(5))
                }
                gate.release()
                let tools = try await client.listTools(cursor: "after-release")
                #expect(tools.value.items.isEmpty)
            } catch {
                gate.release()
                await client.close()
                throw error
            }
            await client.close()
            let posts = peer.posts
            let drivers = posts.filter { $0.method == "tools/list" && $0.params["cursor"] == "while-gated" }
            #expect(drivers.count <= 1)
            let otherPosts = posts.filter { !($0.method == "tools/list" && $0.params["cursor"] == "while-gated") }
            #expect(otherPosts.map(\.method) == ["initialize", "notifications/initialized", "tools/list", ""])
            #expect(otherPosts.first { $0.method == "tools/list" }?.params["cursor"] == "after-release")
            #expect(posts.last?.requestLine == "DELETE /mcp?route=fixture HTTP/1.1")
            try await waitForPeer { peer.openConnections.isEmpty }
        }
    }
}
