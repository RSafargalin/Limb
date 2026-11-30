import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient
import Testing

private let request = ClientRequestOptions(timeout: .seconds(3))

@Suite(.timeLimit(.minutes(1)))
struct HTTPTransportTests {
    @Test func unsuitableEndpointsAndOptionsFailBeforeAnyRequest() async throws {
        try await withRawPeer(route: { post, _ in .fixed(post.result(modernDiscovery)) }) { peer, url in
            let badURLs = ["/mcp", "ftp://127.0.0.1/mcp", "http://user@127.0.0.1/mcp", url.absoluteString + "#fragment"]
            for address in badURLs {
                let endpoint = HTTPServerEndpoint(try #require(URL(string: address)))
                await #expect(throws: HTTPClientConnectionError.invalidEndpoint) {
                    try await Client.connect(http: endpoint)
                }
            }
            let badOptions: [HTTPClientOptions] = [
                .init(timeout: .zero), .init(maxPending: 0), .init(maxPending: Int.max),
                .init(maxFrameBytes: 0), .init(maxBufferedBytes: 0), .init(bearerToken: "bad\r\ntoken"),
            ]
            for options in badOptions {
                await #expect(throws: HTTPClientConnectionError.invalidOptions) {
                    try await Client.connect(http: .init(url), options: options)
                }
            }
            #expect(peer.posts.isEmpty)
            #expect(peer.openConnections.isEmpty)
        }
    }

    @Test func modernHeadersBearerDiscoveryAndIndependentRequests() async throws {
        try await withRawPeer(route: { post, _ in
            .fixed(post.result(post.method == "server/discover" ? modernDiscovery : emptyTools), media: "Application/JSON; charset=UTF-8")
        }) { peer, url in
            try await withClient(url, options: .init(bearerToken: "fixture/+credential=")) { client in
                #expect(client.protocolVersion.rawValue == "2026-07-28")
                #expect(client.serverInfo?.name == "raw-s3-peer")
                _ = try await client.listTools(options: request)
                _ = try await client.listTools(options: request)
            }
            let posts = peer.posts
            #expect(posts.map(\.method) == ["server/discover", "tools/list", "tools/list"])
            #expect(posts.first?.id.stringValue != nil)
            #expect(posts.dropFirst().allSatisfy { $0.id.intValue != nil })
            #expect(Set(posts.map(\.id)).count == 3)
            for post in posts {
                #expect(post.requestLine == "POST /mcp?route=fixture HTTP/1.1")
                #expect(post.headers["authorization"] == "Bearer fixture/+credential=")
                #expect(post.headers["mcp-protocol-version"] == "2026-07-28")
                #expect(post.headers["mcp-method"] == post.method)
                #expect(post.headers["mcp-name"] == nil)
                #expect(post.headers["last-event-id"] == nil)
                #expect(post.headers["content-type"] == "application/json")
                let accepted = post.headers["accept"]?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
                #expect(Set(accepted) == ["application/json", "text/event-stream"])
                let metadata = post.params["_meta"]
                #expect(metadata?["io.modelcontextprotocol/protocolVersion"] == "2026-07-28")
                #expect(metadata?["io.modelcontextprotocol/clientInfo"]?["name"]?.stringValue?.isEmpty == false)
                #expect(metadata?["io.modelcontextprotocol/clientCapabilities"]?.objectValue != nil)
            }
            try await waitForPeer { peer.openConnections.isEmpty }
        }
    }

    @Test func discoveryAcceptsNegativeTTLAndStillUsesTheNegotiatedConnection() async throws {
        var discovery = try #require(modernDiscovery.objectValue)
        discovery["ttlMs"] = -1
        let discoveryResult = JSONValue.object(discovery)
        try await withRawPeer(route: { post, _ in
            .fixed(post.result(post.method == "server/discover" ? discoveryResult : emptyTools))
        }) { peer, url in
            try await withClient(url) { client in
                #expect(client.protocolVersion.rawValue == "2026-07-28")
                #expect(client.serverInfo?.name == "raw-s3-peer")
                let tools = try await client.listTools(options: request)
                #expect(tools.value.items.isEmpty)
            }
            #expect(peer.posts.map(\.method) == ["server/discover", "tools/list"])
        }
    }

    @Test func modernResourceAndPromptHeadersMirrorTheirSourceFields() async throws {
        let revision = "2026-07-28"
        let path = "memo:///note"
        let unicodePath = "memo:///café"
        let paddedPrompt = " explain "
        let sentinelPrompt = "=?base64?SGVsbG8=?="
        let resources: [(value: String, header: String)] = [
            (path, path),
            (unicodePath, "=?base64?bWVtbzovLy9jYWbDqQ==?="),
        ]
        let prompts: [(value: String, header: String)] = [
            ("explain", "explain"),
            (paddedPrompt, "=?base64?IGV4cGxhaW4g?="),
            (sentinelPrompt, "=?base64?PT9iYXNlNjQ/U0dWc2JHOD0/PQ==?="),
        ]
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "server/discover":
                return .fixed(post.result(modernDiscovery))
            case "resources/read":
                return .fixed(post.result([
                    "resultType": "complete", "ttlMs": 0, "cacheScope": "private", "contents": [],
                ]))
            case "prompts/get":
                return .fixed(post.result([
                    "resultType": "complete", "ttlMs": 0, "cacheScope": "private", "messages": [],
                ]))
            default:
                return .fixed(post.error(-32601, "Unexpected method", data: nil), status: 404)
            }
        }) { peer, url in
            try await withClient(url) { client in
                #expect(client.protocolVersion.rawValue == revision)
                for (uri, _) in resources {
                    _ = try await client.readResource(uri, options: request)
                }
                for (name, _) in prompts {
                    _ = try await client.getPrompt(name, options: request)
                }
            }
            let posts = peer.posts
            let expected = resources.map { (method: "resources/read", source: "uri", $0.value, $0.header) }
                + prompts.map { (method: "prompts/get", source: "name", $0.value, $0.header) }
            #expect(posts.map(\.method) == ["server/discover"] + expected.map { $0.method })
            for (post, (method, source, value, header)) in zip(posts.dropFirst(), expected) {
                #expect(post.method == method)
                #expect(post.params[source] == .string(value))
                #expect(post.headers["mcp-method"] == method)
                #expect(post.headers["mcp-name"] == header)
                #expect(post.headers["mcp-protocol-version"] == revision)
                #expect(post.params["_meta"]?["io.modelcontextprotocol/protocolVersion"] == .string(revision))
            }
        }
    }

    @Test func discoveryVersionErrorRetainsDataAndClosesItsPool() async throws {
        let data: JSONValue = ["supported": ["2025-11-25"], "requested": "2026-07-28"]
        try await withRawPeer(route: { post, _ in
            .fixed(post.error(-32022, "unsupported", data: data), status: 400)
        }) { peer, url in
            await #expect(throws: MCPError(code: -32022, message: "unsupported", data: data)) {
                try await Client.connect(http: .init(url), options: .init(timeout: .seconds(3)))
            }
            try await waitForPeer { peer.openConnections.isEmpty }
            #expect(peer.posts.map(\.method) == ["server/discover"])
        }
    }

    @Test func discoveryRetriesTheSameSupportedVersionWithFreshID() async throws {
        let versionData: JSONValue = ["supported": ["2025-11-25", "2026-07-28"], "requested": "2026-07-28"]
        try await withRawPeer(route: { post, count in
            if post.method == "server/discover" && count == 2 { return .fixed(post.result(modernDiscovery)) }
            return .fixed(post.error(-32022, "unsupported", data: versionData), status: 400)
        }) { peer, url in
            try await withClient(url, options: .init(bearerToken: "fixture")) { client in
                #expect(client.protocolVersion.rawValue == "2026-07-28")
                await #expect(throws: MCPError(code: -32022, message: "unsupported", data: versionData)) {
                    try await client.listTools(options: request)
                }
            }
            let posts = peer.posts
            try #require(posts.map(\.method) == ["server/discover", "server/discover", "tools/list"])
            #expect(posts[0].id.stringValue != nil)
            #expect(posts[1].id.stringValue != nil)
            #expect(posts[0].id != posts[1].id)
            #expect(posts[0].params == posts[1].params)
            #expect(posts[0].headers.filter { $0.key != "content-length" }
                == posts[1].headers.filter { $0.key != "content-length" })
            #expect(posts.prefix(2).allSatisfy { ($0.headers["content-length"].flatMap(Int.init) ?? 0) > 0 })
            #expect(posts.allSatisfy { $0.headers["authorization"] == "Bearer fixture" })
            try await waitForPeer { peer.openConnections.isEmpty }
        }
    }

    @Test(arguments: ["wrong-requested", "malformed-supported", "malformed-version", "foreign-id", "second-rejection"])
    func discoveryDoesNotRetryAnIneligibleOrSecondRejection(_ scenario: String) async throws {
        let supported: JSONValue
        switch scenario {
        case "malformed-supported": supported = ["2026-07-28", 42]
        case "malformed-version": supported = ["2026-07-28", "garbage"]
        default: supported = ["2026-07-28"]
        }
        let requested: JSONValue = scenario == "wrong-requested" ? "2025-11-25" : "2026-07-28"
        let firstData: JSONValue = ["supported": supported, "requested": requested, "stage": 1]
        let secondData: JSONValue = ["supported": ["2026-07-28"], "requested": "2026-07-28", "stage": 2]
        try await withRawPeer(route: { post, count in
            let id: JSONValue? = scenario == "foreign-id" ? "foreign-discovery" : nil
            return .fixed(post.error(-32022, "unsupported", data: count == 1 ? firstData : secondData, id: id), status: 400)
        }) { peer, url in
            if scenario == "foreign-id" {
                do {
                    let client = try await Client.connect(http: .init(url), options: .init(timeout: .seconds(3)))
                    await client.close()
                    Issue.record("Discovery accepted an error with a foreign ID")
                } catch is MCPError {
                    Issue.record("Discovery exposed an RPC error with a foreign ID")
                } catch {}
            } else {
                let original = scenario == "second-rejection" ? secondData : firstData
                await #expect(throws: MCPError(code: -32022, message: "unsupported", data: original)) {
                    try await Client.connect(http: .init(url), options: .init(timeout: .seconds(3)))
                }
            }
            let expectedCount = scenario == "second-rejection" ? 2 : 1
            #expect(peer.posts.map(\.method) == Array(repeating: "server/discover", count: expectedCount))
            try await waitForPeer { peer.openConnections.isEmpty }
        }
    }

    @Test func incompatibleDiscoveryVersionsPreserveTheOriginalList() async throws {
        try await withRawPeer(route: { post, _ in
            .fixed(post.result(["resultType": "complete", "supportedVersions": ["2025-11-25", "other"],
                                "ttlMs": 0, "cacheScope": "private", "capabilities": [:]]))
        }) { peer, url in
            await #expect(throws: HTTPClientConnectionError.unsupportedVersions(["2025-11-25", "other"])) {
                try await Client.connect(http: .init(url), options: .init(timeout: .seconds(3)))
            }
            try await waitForPeer { peer.openConnections.isEmpty }
            #expect(peer.posts.count == 1)
        }
    }

    @Test(arguments: [401, 403]) func authorizationRetainsOrderedChallenges(_ status: Int) async throws {
        let challenges = [#"Bearer realm="first", error="invalid_token""#, #"Basic realm="second""#]
        try await withRawPeer(route: { post, _ in
            if post.method == "server/discover" { return .fixed(post.result(modernDiscovery)) }
            return .fixed(status: status, fields: challenges.map { "WWW-Authenticate: " + $0 })
        }) { peer, url in
            try await withClient(url) { client in
                await #expect(throws: ClientError.httpAuthorizationRejected(status: status, challenges: challenges, delivery: .unknown)) {
                    try await client.listTools(options: request)
                }
            }
            #expect(peer.posts.count == 2)
        }
    }

    @Test(arguments: [307, 429, 503]) func statusDoesNotRedirectOrRetry(_ status: Int) async throws {
        try await withRawPeer(route: { post, _ in
            if post.method == "server/discover" { return .fixed(post.result(modernDiscovery)) }
            return .fixed(status: status, fields: ["Location: /redirect", "Retry-After: 0"])
        }) { peer, url in
            try await withClient(url) { client in
                await #expect(throws: ClientError.httpRejected(status: status, delivery: .unknown)) {
                    try await client.listTools(options: request)
                }
            }
            #expect(peer.posts.map(\.requestLine) == Array(repeating: "POST /mcp?route=fixture HTTP/1.1", count: 2))
        }
    }

    @Test func validRPCErrorWithNonSuccessHTTPStatusReachesCaller() async throws {
        let data: JSONValue = ["reason": "peer"]
        try await withRawPeer(route: { post, _ in
            if post.method == "server/discover" { return .fixed(post.result(modernDiscovery)) }
            return .fixed(post.error(-32601, "missing", data: data), status: 404)
        }) { peer, url in
            try await withClient(url) { client in
                await #expect(throws: MCPError(code: -32601, message: "missing", data: data)) {
                    try await client.listTools(options: request)
                }
            }
            #expect(peer.posts.count == 2)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func successfulHTTPResponseRequiresAnExactTerminalErrorID(_ streaming: Bool, _ nullID: Bool) async throws {
        let id = nullID ? #""id":null,"# : ""
        let error = #"{"jsonrpc":"2.0",\#(id)"error":{"code":-32602,"message":"fixture","data":{"flag":true}}}"#
        try await withRawPeer(route: { post, count in
            if post.method == "server/discover" { return .fixed(post.result(modernDiscovery)) }
            switch count {
            case 1: return streaming ? .stream("data: " + error + "\n\n", end: true) : .fixed(error)
            case 2: return .fixed(error, status: 400)
            default: return .fixed(post.result(emptyTools))
            }
        }) { peer, url in
            try await withClient(url) { client in
                await #expect(throws: ClientError.protocolViolation(.unknown)) {
                    try await client.listTools(options: request)
                }
                await #expect(throws: MCPError(code: -32602, message: "fixture", data: ["flag": true])) {
                    try await client.listTools(options: request)
                }
                let tools = try await client.listTools(options: request)
                #expect(tools.value.items.isEmpty)
            }
            #expect(peer.posts.map(\.method) == ["server/discover", "tools/list", "tools/list", "tools/list"])
        }
    }

    @Test(arguments: ["wrong-id", "wrong-media", "duplicate-media", "encoding", "envelope", "truncated-sse", "disconnect"])
    func failedExchangeDoesNotReplayOrBreakSibling(_ fault: String) async throws {
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list": return .fixed(post.result(emptyTools))
            default:
                switch fault {
                case "wrong-id": return .fixed(post.result(emptyTools, id: "unrelated"))
                case "wrong-media": return .fixed(post.result(emptyTools), media: "text/plain")
                case "duplicate-media": return .fixed(post.result(emptyTools), fields: ["Content-Type: text/event-stream"])
                case "encoding": return .fixed(post.result(emptyTools), fields: ["Content-Encoding: gzip"])
                case "envelope": return .fixed(#"{"jsonrpc":"2.0","jsonrpc":"2.0"}"#)
                case "truncated-sse": return .stream("id: resume-here\nretry: 0\ndata: " + post.result(emptyTools), end: true)
                default: return .lost
                }
            }
        }) { peer, url in
            try await withClient(url) { client in
                async let sibling = client.listTools(options: request)
                let expected: ClientError = ["truncated-sse", "disconnect"].contains(fault)
                    ? .exchangeLost(.unknown) : .protocolViolation(.unknown)
                await #expect(throws: expected) {
                    try await client.request("fixture/fails", timeout: .seconds(3))
                }
                let siblingReply = try await sibling
                #expect(siblingReply.value.items.isEmpty)
                let tools = try await client.listTools(options: request)
                #expect(tools.value.items.isEmpty)
            }
            #expect(peer.posts.filter { $0.method == "fixture/fails" }.count == 1)
            #expect(peer.posts.allSatisfy { $0.headers["last-event-id"] == nil })
        }
    }

    @Test(arguments: [
        "application/json; charset=utf-8, text/event-stream",
        "application/json; charset",
        #"application/json; profile="x"junk"#,
    ])
    func invalidContentTypesAreRejectedButQuotedCommaIsValid(_ invalid: String) async throws {
        try await withRawPeer(route: { post, count in
            if post.method == "server/discover" { return .fixed(post.result(modernDiscovery)) }
            let media = count == 1
                ? invalid
                : #"application/json; profile="example,fixture"; charset=utf-8"#
            return .fixed(post.result(emptyTools), media: media)
        }) { peer, url in
            try await withClient(url) { client in
                await #expect(throws: ClientError.protocolViolation(.unknown)) {
                    try await client.listTools(options: request)
                }
                let valid = try await client.listTools(options: request)
                #expect(valid.value.items.isEmpty)
            }
            #expect(peer.posts.map(\.method) == ["server/discover", "tools/list", "tools/list"])
        }
    }

    @Test func decodedHeadFieldCountIsBoundedAndIdentityAcceptsOuterWhitespace() async throws {
        try await withRawPeer(route: { post, count in
            if post.method == "server/discover" { return .fixed(post.result(modernDiscovery)) }
            // The fixed reply supplies Content-Type and Content-Length.
            let fields = count == 1 ? (0..<127).map { "X-Fixture-\($0): v" } : ["Content-Encoding: \tidentity \t"]
            return .fixed(post.result(emptyTools), fields: fields)
        }) { peer, url in
            try await withClient(url) { client in
                await #expect(throws: ClientError.protocolViolation(.unknown)) {
                    try await client.listTools(options: request)
                }
                let result = try await client.listTools(options: request)
                #expect(result.value.items.isEmpty)
            }
            #expect(peer.posts.map(\.method) == ["server/discover", "tools/list", "tools/list"])
        }
    }

    #if os(macOS) || os(Linux)
    @Test func aLongValidRequestTimeoutStillAllowsNormalCompletion() async {
        _ = await #expect(processExitsWith: .success) {
            // Keep the parent runner alive if conversion traps, and bound
            // the subprocess even if the client fails to resolve the request.
            let watchdog = Task.detached {
                try await Task.sleep(for: .seconds(10))
                fatalError("Long-timeout HTTP request did not complete within ten seconds")
            }
            defer { watchdog.cancel() }
            do {
                try await withRawPeer(route: { post, _ in
                    .fixed(post.result(post.method == "server/discover" ? modernDiscovery : emptyTools))
                }) { peer, url in
                    try await withClient(url) { client in
                        let options = ClientRequestOptions(timeout: .seconds(10_000_000_000))
                        let tools = try await client.listTools(options: options)
                        guard tools.value.items.isEmpty, peer.posts.map(\.method) == ["server/discover", "tools/list"] else {
                            throw HTTPFixtureError("Expected the long-timeout POST to complete normally")
                        }
                    }
                }
            } catch {
                print("Long-timeout request failed: \(error)")
                exit(EXIT_FAILURE)
            }
        }
    }
    #endif

    @Test(arguments: [false, true]) func oversizedBodyEndsOnlyItsExchange(_ streaming: Bool) async throws {
        let oversized = String(repeating: "x", count: 4_096)
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list": return .fixed(post.result(emptyTools))
            default:
                let body = post.result(["data": .string(oversized)])
                return streaming ? .stream("data: " + body + "\n\n") : .fixed(body)
            }
        }) { peer, url in
            try await withClient(url, options: .init(maxFrameBytes: 1024, maxBufferedBytes: 2048)) { client in
                await #expect(throws: ClientError.protocolViolation(.unknown)) {
                    try await client.request("fixture/limit", timeout: .seconds(3))
                }
                let tools = try await client.listTools(options: request)
                #expect(tools.value.items.isEmpty)
            }
            #expect(peer.posts.filter { $0.method == "fixture/limit" }.count == 1)
        }
    }

    @Test func sharedInboundBudgetRecoversAfterHeldExchangeIsCancelled() async throws {
        let probe: JSONValue = ["payload": .string(String(repeating: "p", count: 500))]
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "server/discover":
                return .fixed(post.result(modernDiscovery))
            case "fixture/hold":
                let total = post.result(["payload": .string(String(repeating: "h", count: 850))])
                let partial = String(total.prefix(650))
                let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n"
                let chunk = "\(String(partial.utf8.count, radix: 16))\r\n\(partial)\r\n"
                return .init(head + chunk)
            default:
                return .fixed(post.result(probe))
            }
        }) { peer, url in
            try await withClient(url, options: .init(maxFrameBytes: 2048, maxBufferedBytes: 1024)) { client in
                let before = try await client.request("fixture/probe", timeout: .seconds(3))
                #expect(before["payload"] == probe["payload"])
                let held = Task { try await client.request("fixture/hold", timeout: .seconds(12)) }
                defer { held.cancel() }
                try await waitForPeer {
                    guard let post = peer.posts.last, post.method == "fixture/hold" else { return false }
                    return peer.hasWritten(post.id)
                }
                let hold = try #require(peer.posts.last)
                var exhausted = false
                for _ in 0..<64 {
                    do {
                        _ = try await client.request("fixture/probe", timeout: .seconds(1))
                    } catch ClientError.protocolViolation(.unknown) {
                        exhausted = true
                        break
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
                try #require(exhausted, "Concurrent response never exhausted the aggregate budget")
                #expect(peer.openConnections.contains(hold.connection))
                held.cancel()
                await #expect(throws: ClientError.cancelled(.unknown)) { try await held.value }
                try await waitForPeer { !peer.openConnections.contains(hold.connection) }
                let after = try await client.request("fixture/probe", timeout: .seconds(3))
                #expect(after["payload"] == probe["payload"])
            }
        }
    }

    @Test func terminalSSEClosesSocketWithoutRequiringEOF() async throws {
        try await withRawPeer(route: { post, _ in
            if post.method == "server/discover" { return .fixed(post.result(modernDiscovery)) }
            let final = post.result(emptyTools)
            return .stream("\u{FEFF}:comment\r\nevent: skipped\rdata: broken\r\rdata: " + final + "\r\n\r\n")
        }) { peer, url in
            try await withClient(url) { client in
                let tools = try await client.listTools(options: request)
                #expect(tools.value.items.isEmpty)
                let connection = try #require(peer.posts.last?.connection)
                try await waitForPeer { !peer.openConnections.contains(connection) }
            }
            #expect(peer.posts.map(\.method) == ["server/discover", "tools/list"])
        }
    }

    @Test(arguments: [false, true]) func cancellationReleasesSocketBeforeOrAfterHead(_ afterHead: Bool) async throws {
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "fixture/hold": return afterHead ? .stream(":waiting\n\n") : .init("")
            default: return .fixed(post.result(emptyTools))
            }
        }) { peer, url in
            try await withClient(url) { client in
                // Warm the connection first, then match the socket holding the user POST.
                _ = try await client.listTools(options: request)
                let operation = Task { try await client.request("fixture/hold", timeout: .seconds(3)) }
                try await waitForPeer { peer.posts.contains { $0.method == "fixture/hold" } }
                let hold = try #require(peer.posts.last)
                #expect(hold.connection == peer.posts.dropLast().last?.connection)
                if afterHead { try await waitForPeer { peer.hasWritten(hold.id) } }
                operation.cancel()
                await #expect(throws: ClientError.cancelled(.unknown)) { try await operation.value }
                try await waitForPeer { !peer.openConnections.contains(hold.connection) }
                let tools = try await client.listTools(options: request)
                #expect(tools.value.items.isEmpty)
            }
            #expect(peer.posts.map(\.method) == ["server/discover", "tools/list", "fixture/hold", "tools/list"])
        }
    }
}
