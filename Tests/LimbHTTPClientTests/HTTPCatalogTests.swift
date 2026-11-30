import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient
import Testing

private let request = ClientRequestOptions(timeout: .seconds(3))
private let completeCall: JSONValue = ["resultType": "complete", "content": [["type": "text", "text": "accepted"]]]

private func catalog(
    _ tools: [JSONValue], cursor: JSONValue? = nil, ttlMilliseconds: Int64 = 0, scope: String = "private"
) -> JSONValue {
    var payload: JSONObject = [
        "resultType": "complete", "ttlMs": .number(JSONNumber(ttlMilliseconds)), "cacheScope": .string(scope),
        "tools": .array(tools), "fixture": "preserved",
    ]
    if let cursor { payload["nextCursor"] = cursor }
    return .object(payload)
}

private func tool(_ name: String, properties: JSONObject) -> JSONValue {
    ["name": .string(name), "inputSchema": ["type": "object", "properties": .object(properties)]]
}

private let nestedTool = tool("café", properties: [
    "top": ["type": "object", "properties": [
        "value": ["type": "string", "x-mcp-header": "Label"],
        "flag": ["type": "boolean", "x-mcp-header": "Flag"],
        "count": ["type": "integer", "x-mcp-header": "Count"],
        "absent": ["type": "string", "x-mcp-header": "Absent"],
    ]],
])

@Suite(.timeLimit(.minutes(1)))
struct HTTPCatalogTests {
    @Test func catalogProjectionAndDirectLookupUseSameSchemaRules() async throws {
        let invalid = tool("bad", properties: [
            "one": ["type": "string", "x-mcp-header": "Label"],
            "two": ["type": "string", "x-mcp-header": "lABEL"],
        ])
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list":
                let page = post.params["cursor"] == "opaque&next" ? catalog([nestedTool]) : catalog([invalid], cursor: "opaque&next")
                return .fixed(post.result(page))
            default: return .fixed(post.result(completeCall))
            }
        }) { peer, url in
            try await withClient(url, options: .init(bearerToken: "fixture")) { client in
                let exact: JSONObject = ["top": ["value": " café ", "flag": false, "count": 0, "absent": nil]]
                let call = try await client.callTool("café", arguments: exact, options: request)
                #expect(call.value.content == [.text("accepted")])
                let post = try #require(peer.posts.last)
                let sentinel = "=?base64?\(Data("café".utf8).base64EncodedString())?="
                let label = "=?base64?\(Data(" café ".utf8).base64EncodedString())?="
                #expect(post.method == "tools/call")
                #expect(post.headers["mcp-name"] == sentinel)
                #expect(post.headers["mcp-param-label"] == label)
                #expect(post.headers["mcp-param-flag"] == "false")
                #expect(post.headers["mcp-param-count"] == "0")
                #expect(post.headers["mcp-param-absent"] == nil)
                #expect(post.params["arguments"] == .object(exact))
                #expect(peer.posts.map(\.method) == ["server/discover", "tools/list", "tools/list", "tools/call"])
                #expect(peer.posts[2].params["cursor"] == "opaque&next")

                let page = try await client.listTools(options: request)
                #expect(page.value.items.isEmpty)
                #expect(page.value.nextCursor == "opaque&next")
                #expect(page.raw["tools"] == [])
                #expect(page.raw["fixture"] == "preserved")

                for invalidArguments: JSONObject in [
                    ["top": ["count": 9_007_199_254_740_992]],
                    ["top": ["count": 4.5]],
                    ["top": ["flag": "false"]],
                ] {
                    await #expect(throws: ClientError.httpPreparationFailed(reason: .invalidHeaderValue, delivery: .notSent)) {
                        try await client.callTool("café", arguments: invalidArguments, options: request)
                    }
                }
                await #expect(throws: ClientError.httpPreparationFailed(reason: .unavailableTool, delivery: .notSent)) {
                    try await client.callTool("bad", options: request)
                }
            }
            #expect(peer.posts.filter { $0.method == "tools/call" }.count == 1)
            #expect(peer.posts.allSatisfy { $0.headers["authorization"] == "Bearer fixture" })
        }
    }

    @Test func negativeCatalogTTLIsZeroAndToolRoutingStillUsesTheListing() async throws {
        let routedTool = tool("ttl-tool", properties: ["place": ["type": "string", "x-mcp-header": "Region"]])
        var listing = try #require(catalog([routedTool]).objectValue)
        listing["ttlMs"] = -1
        let catalogResult = JSONValue.object(listing)
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list": return .fixed(post.result(catalogResult))
            default: return .fixed(post.result(completeCall))
            }
        }) { peer, url in
            try await withClient(url) { client in
                let tools = try await client.listTools(options: request)
                #expect(tools.value.items.map(\.name) == ["ttl-tool"])
                #expect(tools.cache?.ttlMilliseconds == 0)
                #expect(tools.raw["ttlMs"] == -1)
                let call = try await client.callTool("ttl-tool", arguments: ["place": "west"], options: request)
                #expect(call.value.content == [.text("accepted")])
            }
            #expect(peer.posts.map(\.method) == ["server/discover", "tools/list", "tools/list", "tools/call"])
            #expect(peer.posts.last?.headers["mcp-param-region"] == "west")
        }
    }

    @Test func catalogRejectsAggregateBytesAcrossIndividuallyAffordablePages() async throws {
        let padding = String(repeating: "x", count: 6 * 1024 * 1024)
        let options = ClientRequestOptions(timeout: .seconds(40))
        try await withRawPeer(route: { post, count in
            if post.method == "server/discover" { return .fixed(post.result(modernDiscovery)) }
            if post.method == "tools/call" { return .fixed(post.result(completeCall)) }
            let page: JSONValue = [
                "resultType": "complete", "ttlMs": 0, "cacheScope": "private", "tools": [],
                "nextCursor": .string("page-\(count)"), "fixturePadding": .string(padding),
            ]
            return .fixed(post.result(page))
        }) { peer, url in
            try await withClient(url, options: .init(maxFrameBytes: 8 * 1024 * 1024)) { client in
                await #expect(throws: ClientError.httpPreparationFailed(reason: .catalogLimit, delivery: .notSent)) {
                    try await client.callTool("missing", options: options)
                }
            }
            let posts = peer.posts
            #expect(posts.map(\.method) == ["server/discover"] + Array(repeating: "tools/list", count: 6))
            #expect(posts.dropFirst(2).map { $0.params["cursor"]?.stringValue } == (1...5).map { "page-\($0)" })
        }
    }

    @Test(arguments: [false, true])
    func inboundCursorThatCannotFitTheNextPostReportsDelivery(_ refreshing: Bool) async throws {
        let frameLimit = 500
        let longCursor = String(repeating: "x", count: 300)
        let pageWithCursor = catalog([], cursor: .string(longCursor))
        let initial = catalog([tool("retry", properties: ["place": ["type": "string", "x-mcp-header": "Region"]])])
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list":
                if refreshing && count == 1 { return .fixed(post.result(initial)) }
                let body = post.result(pageWithCursor)
                #expect(body.utf8.count <= frameLimit)
                return .fixed(body)
            default:
                return .fixed(post.error(-32020, "stale header", data: ["fixture": true]), status: 400)
            }
        }) { peer, url in
            try await withClient(url, options: .init(maxFrameBytes: frameLimit)) { client in
                let expected = ClientError.httpPreparationFailed(
                    reason: .catalogLimit, delivery: refreshing ? .unknown : .notSent
                )
                await #expect(throws: expected) {
                    try await client.callTool("retry", arguments: ["place": "west"], options: request)
                }
            }
            let posts = peer.posts
            let methods = refreshing
                ? ["server/discover", "tools/list", "tools/call", "tools/list"]
                : ["server/discover", "tools/list"]
            #expect(posts.map(\.method) == methods)
            #expect(posts.filter { $0.method == "tools/list" }.allSatisfy { $0.params["cursor"] == nil })
        }
    }

    @Test func repeatedCursorTerminatesLookupBeforeUserPost() async throws {
        try await withRawPeer(route: { post, _ in
            if post.method == "server/discover" { return .fixed(post.result(modernDiscovery)) }
            return .fixed(post.result(catalog([], cursor: "loop")))
        }) { peer, url in
            try await withClient(url) { client in
                await #expect(throws: ClientError.httpPreparationFailed(reason: .catalogLimit, delivery: .notSent)) {
                    try await client.callTool("missing", options: request)
                }
            }
            #expect(peer.posts.map(\.method) == ["server/discover", "tools/list", "tools/list"])
        }
    }

    @Test(arguments: ["changed", "same", "uncorrelated", "second-mismatch"])
    func onlyCorrelatedRejectionWithChangedHeadersCanRetryOnce(_ scenario: String) async throws {
        let errorData: JSONValue = ["fixture": "try changed headers"]
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list":
                let header = scenario == "same" || count == 1 ? "Region" : "Location"
                return .fixed(post.result(catalog([tool("retry", properties: [
                    "place": ["type": "string", "x-mcp-header": .string(header)],
                ])])))
            default:
                if count == 1 || scenario == "second-mismatch" {
                    let id: JSONValue? = scenario == "uncorrelated" ? "unrelated" : nil
                    return .fixed(post.error(-32020, "opaque", data: errorData, id: id), status: 400)
                }
                return .fixed(post.result(completeCall))
            }
        }) { peer, url in
            try await withClient(url) { client in
                switch scenario {
                case "changed":
                    let result = try await client.callTool("retry", arguments: ["place": "west"], options: request)
                    #expect(result.value.content == [.text("accepted")])
                case "uncorrelated":
                    await #expect(throws: ClientError.httpRejected(status: 400, delivery: .unknown)) {
                        try await client.callTool("retry", arguments: ["place": "west"], options: request)
                    }
                default:
                    await #expect(throws: MCPError(code: -32020, message: "opaque", data: errorData)) {
                        try await client.callTool("retry", arguments: ["place": "west"], options: request)
                    }
                }
            }
            let calls = peer.posts.filter { $0.method == "tools/call" }
            let retries = scenario == "changed" || scenario == "second-mismatch"
            #expect(calls.count == (retries ? 2 : 1))
            #expect(peer.posts.filter { $0.method == "tools/list" }.count == (scenario == "uncorrelated" ? 1 : 2))
            #expect(calls.first?.headers["mcp-param-region"] == "west")
            if retries {
                let first = try #require(calls.first)
                let second = try #require(calls.last)
                #expect(second.headers["mcp-param-region"] == nil)
                #expect(second.headers["mcp-param-location"] == "west")
                #expect(second.id.stringValue != nil)
                #expect(first.id != second.id)
                #expect(first.params == second.params)
            }
        }
    }

    @Test(arguments: [
        "application/json; charset=utf-8, text/event-stream",
        "application/json; charset",
        #"application/json; profile="x"junk"#,
    ])
    func invalidErrorContentTypeCannotTriggerCatalogRefreshOrRetry(_ media: String) async throws {
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list":
                let header = count == 1 ? "Region" : "Location"
                return .fixed(post.result(catalog([tool("retry", properties: [
                    "place": ["type": "string", "x-mcp-header": .string(header)],
                ])])))
            default:
                if count == 1 {
                    return .fixed(
                        post.error(-32020, "stale header", data: ["fixture": true]), status: 400,
                        media: media
                    )
                }
                return .fixed(post.result(completeCall))
            }
        }) { peer, url in
            try await withClient(url) { client in
                await #expect(throws: ClientError.httpRejected(status: 400, delivery: .unknown)) {
                    try await client.callTool("retry", arguments: ["place": "west"], options: request)
                }
            }
            #expect(peer.posts.map(\.method) == ["server/discover", "tools/list", "tools/call"])
            #expect(peer.posts.last?.headers["mcp-param-region"] == "west")
        }
    }

    @Test(arguments: [false, true]) func cancellationDuringLookupReportsDeliveryOfTheUserPost(_ refresh: Bool) async throws {
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list":
                if !refresh || count == 2 { return .stream(":blocked\n\n") }
                return .fixed(post.result(catalog([tool("held", properties: [:])])))
            default: return .fixed(post.error(-32020, "stale headers", data: .null), status: 400)
            }
        }) { peer, url in
            try await withClient(url) { client in
                let call = Task { try await client.callTool("held", options: request) }
                try await waitForPeer { peer.posts.filter { $0.method == "tools/list" }.count == (refresh ? 2 : 1) }
                let blocked = try #require(peer.posts.last)
                call.cancel()
                await #expect(throws: ClientError.cancelled(refresh ? .unknown : .notSent)) { try await call.value }
                try await waitForPeer { !peer.openConnections.contains(blocked.connection) }
            }
            #expect(peer.posts.filter { $0.method == "tools/call" }.count == (refresh ? 1 : 0))
        }
    }
}

private func cachedTool(_ name: String = "cached", header: String = "Region") -> JSONValue {
    tool(name, properties: ["place": ["type": "string", "x-mcp-header": .string(header)]])
}

extension HTTPCatalogTests {
    @Test(arguments: [false, true])
    func freshMappingReusesCatalogButEncodesEachCallAndKeepsListToolsIndependent(_ streamed: Bool) async throws {
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list":
                let header = count == 1 ? "Region" : "Location"
                let body = post.result(catalog([cachedTool("café", header: header)], ttlMilliseconds: 60_000,
                                               scope: streamed ? "public" : "private"))
                return streamed ? .stream("data: " + body + "\n\n", end: true) : .fixed(body)
            default: return .fixed(post.result(completeCall))
            }
        }) { peer, url in
            try await withClient(url) { client in
                for place in ["west", " café "] {
                    _ = try await client.callTool("café", arguments: ["place": .string(place)], options: request)
                }
                #expect(peer.posts.map(\.method) == ["server/discover", "tools/list", "tools/call", "tools/call"])
                let calls = peer.posts.filter { $0.method == "tools/call" }
                #expect(calls.map { $0.headers["mcp-param-region"] } == [
                    "west", "=?base64?\(Data(" café ".utf8).base64EncodedString())?=",
                ])
                #expect(calls.allSatisfy { $0.headers["mcp-param-location"] == nil })
                #expect(calls.map { $0.params["arguments"] } == [["place": "west"], ["place": " café "]])
                let explicit = try await client.listTools(options: request)
                #expect(explicit.raw["tools"] == [cachedTool("café", header: "Location")])
            }
            #expect(peer.posts.map(\.method) == ["server/discover", "tools/list", "tools/call", "tools/call", "tools/list"])
        }
    }

    @Test(arguments: [Int64(-1), 0, 100])
    func nonpositiveAndExpiredTTLRequireFreshMappings(_ ttl: Int64) async throws {
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list":
                let header = count == 1 ? "Region" : "Location"
                return .fixed(post.result(catalog([cachedTool(header: header)], ttlMilliseconds: ttl)))
            default: return .fixed(post.result(completeCall))
            }
        }) { peer, url in
            try await withClient(url) { client in
                _ = try await client.callTool("cached", arguments: ["place": "west"], options: request)
                if ttl > 0 { try await Task.sleep(for: .milliseconds(200)) }
                _ = try await client.callTool("cached", arguments: ["place": "east"], options: request)
            }
            #expect(peer.posts.map(\.method) == ["server/discover", "tools/list", "tools/call", "tools/list", "tools/call"])
            #expect(peer.posts.last?.headers["mcp-param-region"] == nil)
            #expect(peer.posts.last?.headers["mcp-param-location"] == "east")
        }
    }

    @Test(arguments: ["private", "public"])
    func cacheIsLocalToEachClientEvenForPublicListings(_ scope: String) async throws {
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list":
                let header = post.headers["authorization"] == "Bearer one" ? "Region" : "Location"
                return .fixed(post.result(catalog([cachedTool(header: header)], ttlMilliseconds: 60_000, scope: scope)))
            default: return .fixed(post.result(completeCall))
            }
        }) { peer, url in
            try await withClient(url, options: .init(bearerToken: "one")) { one in
                _ = try await one.callTool("cached", arguments: ["place": "west"], options: request)
                try await withClient(url, options: .init(bearerToken: "two")) { two in
                    _ = try await two.callTool("cached", arguments: ["place": "east"], options: request)
                    _ = try await one.callTool("cached", arguments: ["place": "north"], options: request)
                }
            }
            let lists = peer.posts.filter { $0.method == "tools/list" }
            let calls = peer.posts.filter { $0.method == "tools/call" }
            #expect(lists.map { $0.headers["authorization"] } == ["Bearer one", "Bearer two"])
            #expect(calls.map { $0.headers["mcp-param-region"] } == ["west", nil, "north"])
            #expect(calls.map { $0.headers["mcp-param-location"] } == [nil, "east", nil])
        }
    }

    @Test func laterPagePositiveTTLIsNotReusable() async throws {
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list":
                let page = post.params["cursor"] == "later"
                    ? catalog([cachedTool(header: count == 2 ? "Region" : "Location")], ttlMilliseconds: 60_000)
                    : catalog([], cursor: "later", ttlMilliseconds: 60_000)
                return .fixed(post.result(page))
            default: return .fixed(post.result(completeCall))
            }
        }) { peer, url in
            try await withClient(url) { client in
                _ = try await client.callTool("cached", arguments: ["place": "west"], options: request)
                _ = try await client.callTool("cached", arguments: ["place": "east"], options: request)
            }
            let lists = peer.posts.filter { $0.method == "tools/list" }
            #expect(lists.map { $0.params["cursor"] } == [nil, "later", nil, "later"])
            #expect(peer.posts.last?.headers["mcp-param-region"] == nil)
            #expect(peer.posts.last?.headers["mcp-param-location"] == "east")
        }
    }
}

private struct CatalogAuthorizationProvider: HTTPAuthorizationProvider {
    func initialCredential(for request: CredentialRequest) async throws -> BearerCredential? {
        try BearerCredential("coordinated")
    }

    func recover(
        _ context: AuthorizationRecoveryContext, action: AuthorizationAction, deadline: ContinuousClock.Instant
    ) async throws -> AuthorizationCandidate {
        throw HTTPFixtureError("Unexpected credential recovery")
    }

    func close() async {}
}

extension HTTPCatalogTests {
    @Test func coordinatorReadsEvenFreshMappingsFromTheWire() async throws {
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list":
                let header = count == 1 ? "Region" : "Location"
                return .fixed(post.result(catalog([cachedTool(header: header)], ttlMilliseconds: 60_000)))
            default: return .fixed(post.result(completeCall))
            }
        }) { peer, url in
            let coordinator = try HTTPAuthorizationCoordinator(
                binding: .init(endpoint: url.absoluteString, resourceIdentifier: url.absoluteString, profile: .r2026_07_28),
                provider: CatalogAuthorizationProvider(), timeout: .seconds(3)
            )
            var options = HTTPClientOptions(timeout: .seconds(3))
            options.authorizationCoordinator = coordinator
            options.authorizationProfile = .r2026_07_28
            try await withClient(url, options: options) { client in
                _ = try await client.callTool("cached", arguments: ["place": "west"], options: request)
                _ = try await client.callTool("cached", arguments: ["place": "east"], options: request)
            }
            let lists = peer.posts.filter { $0.method == "tools/list" }
            #expect(lists.map { $0.headers["authorization"] } == ["Bearer coordinated", "Bearer coordinated"])
            #expect(peer.posts.last?.headers["mcp-param-region"] == nil)
            #expect(peer.posts.last?.headers["mcp-param-location"] == "east")
        }
    }

    @Test func acceptedToolsChangeInvalidatesCachedAndInFlightMappings() async throws {
        let subscriptionKey = "io.modelcontextprotocol/subscriptionId"
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "subscriptions/listen":
                let ack: JSONValue = [
                    "jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
                    "params": ["_meta": [subscriptionKey: post.id], "notifications": ["toolsListChanged": true]],
                ]
                return .stream("data: \(ack)\n\n")
            case "tools/list":
                if count == 2 { return RawReply("") }
                let header = count == 1 ? "Region" : "Location"
                return .fixed(post.result(catalog([cachedTool(header: header), cachedTool("held", header: header)],
                                                  ttlMilliseconds: 60_000)))
            default: return .fixed(post.result(completeCall))
            }
        }) { peer, url in
            try await withClient(url) { client in
                let subscription = try await client.subscribe(filter: .init(toolsListChanged: true), timeout: .seconds(3))
                let listen = try #require(peer.posts.last)
                var iterator = subscription.makeAsyncIterator()
                _ = try await client.callTool("cached", arguments: ["place": "west"], options: request)

                async let held = client.callTool("held", arguments: ["place": "east"], options: request)
                try await waitForPeer { peer.posts.filter { $0.method == "tools/list" }.count == 2 }
                let blocked = try #require(peer.posts.last)
                let notice: JSONValue = [
                    "jsonrpc": "2.0", "method": "notifications/tools/list_changed",
                    "params": ["_meta": [subscriptionKey: listen.id]],
                ]
                let event = "data: \(notice)\n\n"
                let chunk = "\(String(event.utf8.count, radix: 16))\r\n\(event)\r\n"
                try await peer.send(RawReply(chunk), on: listen)
                guard case .toolsListChanged? = try await iterator.next() else {
                    Issue.record("Expected the subscribed tools-list notification")
                    return
                }

                _ = try await client.callTool("cached", arguments: ["place": "north"], options: request)
                let fresh = try #require(peer.posts.last)
                #expect(fresh.headers["mcp-param-location"] == "north")

                let stale = catalog([cachedTool("held")], ttlMilliseconds: 60_000)
                try await peer.send(.fixed(blocked.result(stale)), on: blocked)
                _ = try await held
                _ = try await client.callTool("held", arguments: ["place": "south"], options: request)
                #expect(peer.posts.last?.headers["mcp-param-location"] == "south")
                await subscription.cancel()
            }
            #expect(peer.posts.filter { $0.method == "tools/list" }.count == 4)
        }
    }

    @Test func secondCorrelatedMismatchClearsTheFreshRetryMapping() async throws {
        let errorData: JSONValue = ["fixture": "stale mapping"]
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list":
                let header = count == 1 ? "Region" : count == 2 ? "Location" : "Destination"
                return .fixed(post.result(catalog([cachedTool(header: header)], ttlMilliseconds: 60_000)))
            default:
                if count == 2 || count == 3 {
                    return .fixed(post.error(-32020, "stale header", data: errorData), status: 400)
                }
                return .fixed(post.result(completeCall))
            }
        }) { peer, url in
            try await withClient(url) { client in
                _ = try await client.callTool("cached", arguments: ["place": "west"], options: request)
                await #expect(throws: MCPError(code: -32020, message: "stale header", data: errorData)) {
                    try await client.callTool("cached", arguments: ["place": "east"], options: request)
                }
                _ = try await client.callTool("cached", arguments: ["place": "north"], options: request)
            }
            #expect(peer.posts.map(\.method) == [
                "server/discover", "tools/list", "tools/call", "tools/call", "tools/list", "tools/call",
                "tools/list", "tools/call",
            ])
            let calls = peer.posts.filter { $0.method == "tools/call" }
            #expect(calls.map { $0.headers["mcp-param-region"] } == ["west", "east", nil, nil])
            #expect(calls.map { $0.headers["mcp-param-location"] } == [nil, nil, "east", nil])
            #expect(calls.map { $0.headers["mcp-param-destination"] } == [nil, nil, nil, "north"])
        }
    }
}
