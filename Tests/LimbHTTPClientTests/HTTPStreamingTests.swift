import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient
import LimbHTTPServer
import LimbServer
import Synchronization
import Testing

private let request = ClientRequestOptions(timeout: .seconds(3))
private let subscriptionKey = "io.modelcontextprotocol/subscriptionId"

private func event(_ method: String, params: JSONObject) -> String {
    let frame: JSONValue = ["jsonrpc": "2.0", "method": .string(method), "params": .object(params)]
    return "data: " + frame.description + "\n\n"
}

@Suite(.timeLimit(.minutes(1)))
struct HTTPStreamingTests {
    @Test func subscriptionHasIndependentSlotAndCancelClosesOnlyItsSocket() async throws {
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "subscriptions/listen":
                let ack = event("notifications/subscriptions/acknowledged", params: [
                    "_meta": [subscriptionKey: post.id], "notifications": ["toolsListChanged": true],
                ])
                let foreign = event("notifications/tools/list_changed", params: ["_meta": [subscriptionKey: "other"]])
                let own = event("notifications/tools/list_changed", params: ["_meta": [subscriptionKey: post.id]])
                return .stream(ack + foreign + own)
            default: return .fixed(post.result(emptyTools))
            }
        }) { peer, url in
            try await withClient(url, options: .init(maxPending: 1)) { client in
                let subscription = try await client.subscribe(filter: .init(toolsListChanged: true), timeout: .seconds(3))
                let listen = try #require(peer.posts.last)
                var iterator = subscription.makeAsyncIterator()
                let notification = try await iterator.next()
                guard case .toolsListChanged? = notification else {
                    Issue.record("Expected the subscription's tool notification")
                    return
                }
                let duringSubscription = try await client.listTools(options: request)
                #expect(duringSubscription.value.items.isEmpty)
                #expect(peer.openConnections.contains(listen.connection))
                #expect(peer.posts.last?.connection != listen.connection)
                await subscription.cancel()
                try await waitForPeer { !peer.openConnections.contains(listen.connection) }
                let afterCancellation = try await client.listTools(options: request)
                #expect(afterCancellation.value.items.isEmpty)
            }
            #expect(peer.posts.map(\.method) == ["server/discover", "subscriptions/listen", "tools/list", "tools/list"])
        }
    }

    @Test func headerRetryDuringMRTRKeepsStateAndAnswersWithNewWireToken() async throws {
        let handlerCalls = Mutex(0)
        let handlers = ClientInputHandlers(roots: { context in
            #expect(context.requestKey == "workspace")
            handlerCalls.withLock { $0 += 1 }
            return [.init(uri: "file:///workspace", name: "Workspace")]
        })
        let callOptions = ClientRequestOptions(timeout: .seconds(3), onProgress: { _ in })
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list":
                let header = count < 3 ? "Old" : "New"
                let listing: JSONValue = ["resultType": "complete", "ttlMs": 0, "cacheScope": "private", "tools": [
                    ["name": "rounds", "inputSchema": ["type": "object", "properties": [
                        "place": ["type": "string", "x-mcp-header": .string(header)],
                    ]]],
                ]]
                return .fixed(post.result(listing))
            default:
                if count == 1 {
                    return .fixed(post.result([
                        "resultType": "input_required", "requestState": "opaque\nstate",
                        "inputRequests": ["workspace": ["method": "roots/list"]],
                    ]))
                }
                if count == 2 {
                    return .fixed(post.error(-32020, "stale header", data: ["round": 2]), status: 400)
                }
                return .fixed(post.result(["resultType": "complete", "content": [["type": "text", "text": "finished"]]]))
            }
        }) { peer, url in
            try await withClient(url, options: .init(inputHandlers: handlers, bearerToken: "fixture")) { client in
                let result = try await client.callTool("rounds", arguments: ["place": "west"], options: callOptions)
                #expect(result.value.content == [.text("finished")])
            }
            #expect(handlerCalls.withLock { $0 } == 1)
            let posts = peer.posts
            #expect(posts.allSatisfy { $0.headers["authorization"] == "Bearer fixture" })
            let calls = posts.filter { $0.method == "tools/call" }
            try #require(calls.count == 3)
            #expect(Set(calls.map(\.id)).count == 3)
            let tokens = try calls.map { try #require($0.params["_meta"]?["progressToken"]) }
            #expect(Set(tokens).count == 3)
            #expect(calls[0].params["requestState"] == nil)
            #expect(calls[0].params["inputResponses"] == nil)
            for call in calls.dropFirst() {
                #expect(call.params["arguments"] == ["place": "west"])
                #expect(call.params["requestState"] == "opaque\nstate")
                #expect(call.params["inputResponses"] == ["workspace": ["roots": [["uri": "file:///workspace", "name": "Workspace"]]]])
            }
            #expect(calls[1].headers["mcp-param-old"] == "west")
            #expect(calls[2].headers["mcp-param-new"] == "west")
            #expect(calls[2].headers["mcp-param-old"] == nil)
        }
    }

    @Test func realHTTPServerHandlesDiscoveryHeadersProgressListenAndMRTR() async throws {
        let progress = Mutex<[String]>([])
        let handlers = ClientInputHandlers(roots: { _ in [.init(uri: "file:///workspace")] })
        let callOptions = ClientRequestOptions(timeout: .seconds(3), onProgress: { update in
            progress.withLock { $0.append(update.message ?? "") }
        })
        let core = Server(name: "s2-interop", version: "1") {
            $0.supportedVersions = [.v2026_07_28]
            $0.diagnostics = { _ in }
        }
        let schema: JSONObject = [
            "type": "object", "properties": ["label": ["type": "string", "x-mcp-header": "Label"]],
        ]
        try core.register(tool: ToolDefinition(name: "mirror", inputSchema: schema)) { arguments, context in
            context.progress(1, message: "seen")
            return .text(arguments["label"]?.stringValue ?? "missing")
        }
        try core.register(tool: ToolDefinition(name: "roots")) { _, context in
            let roots = try await context.roots("workspace")
            return .text(roots.first?.uri ?? "missing")
        }
        let server = try HTTPServer(server: core)
        do {
            let port = try await server.start(port: 0)
            let url = try #require(URL(string: "http://127.0.0.1:\(port)/mcp"))
            try await withClient(url, options: .init(maxPending: 1, inputHandlers: handlers)) { client in
                #expect(client.serverInfo?.name == "s2-interop")
                let listen = try await client.subscribe(filter: .init(toolsListChanged: true), timeout: .seconds(3))
                let mirror = try await client.callTool("mirror", arguments: ["label": " café "], options: callOptions)
                #expect(mirror.value.content == [.text(" café ")])
                try await waitForPeer { progress.withLock { $0 } == ["seen"] }
                let roots = try await client.callTool("roots", options: request)
                #expect(roots.value.content == [.text("file:///workspace")])
                try core.register(tool: ToolDefinition(name: "another")) { _, _ in .text("new") }
                var iterator = listen.makeAsyncIterator()
                let notification = try await iterator.next()
                if case .toolsListChanged? = notification {} else { Issue.record("Expected tools-list change from real server") }
                await listen.cancel()
            }
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }
}
