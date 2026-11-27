import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient
import Synchronization
import Testing

private let clientLegacyRevisions: [ProtocolVersion] = [.v2025_03_26, .v2025_06_18, .v2025_11_25]
private let resumableLegacyRevisions: [ProtocolVersion] = [.v2025_06_18, .v2025_11_25]
private let revisionTools: JSONValue = ["tools": []]

private func revisionInitialize(
    _ post: RecordedPost, _ revision: ProtocolVersion, session: String? = nil,
    capabilities: JSONValue = ["tools": [:]]
) -> RawReply {
    let result: JSONValue = [
        "protocolVersion": .string(revision.rawValue),
        "capabilities": capabilities,
        "serverInfo": ["name": "revision-peer", "version": "1"],
    ]
    return .fixed(post.result(result), fields: session.map { ["Mcp-Session-Id: \($0)"] } ?? [])
}

private func automaticRevisionOptions(timeout: Duration = .seconds(3)) -> HTTPClientOptions {
    var options = HTTPClientOptions(timeout: timeout)
    options.negotiateLegacy = true
    return options
}

private func checkRevisionHeader(_ post: RecordedPost, _ revision: ProtocolVersion) {
    let header = post.headers["mcp-protocol-version"]
    if revision == .v2025_03_26 {
        // This revision predates the requirement to send the version as an HTTP header.
        #expect(header == nil || header == revision.rawValue)
    } else {
        #expect(header == revision.rawValue)
    }
}

private func failedRevisionConnection(_ url: URL, _ options: HTTPClientOptions) async -> (any Error)? {
    do {
        let client = try await Client.connect(http: .init(url), options: options)
        await client.close()
        Issue.record("Connection unexpectedly succeeded")
        return nil
    } catch {
        return error
    }
}

@Suite(.timeLimit(.minutes(1)))
struct HTTPLegacyRevisionClientContractTests {
    @Test(arguments: clientLegacyRevisions)
    func explicitPinHonorsRevisionThroughGETAndDELETE(_ revision: ProtocolVersion) async throws {
        try await withRawPeer(route: { post, _ in
            if post.requestLine.hasPrefix("GET ") { return .stream(": ready\n\n") }
            if post.requestLine.hasPrefix("DELETE ") { return .fixed(status: 204) }
            switch post.method {
            case "initialize": return revisionInitialize(post, revision, session: "pinned")
            case "notifications/initialized": return .fixed(status: 202)
            case "tools/list": return .fixed(post.result(revisionTools))
            default: return .fixed(status: 405)
            }
        }) { peer, url in
            try await withClient(url, options: .init(timeout: .seconds(3), legacyVersion: revision)) { client in
                #expect(client.protocolVersion == revision)
                let listed = try await client.listTools()
                #expect(listed.value.items.isEmpty)
                let background = try await client.backgroundEvents()
                try await waitForPeer { peer.posts.contains { $0.requestLine.hasPrefix("GET ") } }
                await background.cancel()
            }
            let posts = peer.posts
            #expect(posts.filter { $0.requestLine.hasPrefix("POST ") }.map(\.method)
                == ["initialize", "notifications/initialized", "tools/list"])
            try #require(posts.count == 5)
            #expect(posts[3].requestLine.hasPrefix("GET "))
            #expect(posts[3].headers["accept"] == "text/event-stream")
            #expect(posts[4].requestLine.hasPrefix("DELETE "))
            #expect(posts[0].params["protocolVersion"] == .string(revision.rawValue))
            #expect(posts[0].headers["mcp-protocol-version"] == nil)
            #expect(posts[0].headers["mcp-session-id"] == nil)
            #expect(posts[1].body["id"] == nil)
            for post in posts.dropFirst() {
                #expect(post.headers["mcp-session-id"] == "pinned")
                #expect(post.headers["mcp-method"] == nil)
                checkRevisionHeader(post, revision)
            }
        }
    }

    @Test(arguments: clientLegacyRevisions)
    func inputCapabilitiesFollowPinnedRevisionAndRootsUsePOSTSSE(_ revision: ProtocolVersion) async throws {
        let handlers = ClientInputHandlers(
            elicitForm: { _, _ in .init(action: .accept, content: ["name": "Ada"]) },
            elicitURL: { _, _ in .init(action: .accept) },
            sample: { _, _ in
                .init(role: .assistant, content: ["type": "text", "text": "Four"], model: "fixture")
            },
            roots: { context in
                #expect(context.protocolVersion == revision)
                #expect(context.legacyRequestID == RequestID(73))
                return [.init(uri: "file:///workspace")]
            }
        )
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "initialize": return revisionInitialize(post, revision, session: "input-projection")
            case "notifications/initialized": return .fixed(status: 202)
            case "tools/call":
                return .stream("data: " + #"{"jsonrpc":"2.0","id":73,"method":"roots/list"}"# + "\n\n")
            default:
                return .fixed(status: post.requestLine.hasPrefix("DELETE ") ? 204 : 202)
            }
        }) { peer, url in
            let options = HTTPClientOptions(timeout: .seconds(5), inputHandlers: handlers, legacyVersion: revision)
            try await withClient(url, options: options) { client in
                let initialize = try #require(peer.posts.first)
                var capabilities: JSONObject = ["roots": [:], "sampling": [:]]
                switch revision {
                case .v2025_06_18: capabilities["elicitation"] = [:]
                case .v2025_11_25: capabilities["elicitation"] = ["form": [:], "url": [:]]
                default: break
                }
                #expect(initialize.method == "initialize")
                #expect(initialize.params["capabilities"] == .object(capabilities))

                let call = Task { try await client.callTool("roots-fixture") }
                defer { call.cancel() }
                try await waitForPeer {
                    peer.posts.contains { $0.requestLine.hasPrefix("POST ") && $0.id == 73 && $0.body["method"] == nil }
                }
                let posts = peer.posts
                let source = try #require(posts.first { $0.method == "tools/call" })
                let answer = try #require(posts.first {
                    $0.requestLine.hasPrefix("POST ") && $0.id == 73 && $0.body["method"] == nil
                })
                #expect(answer.connection != source.connection)
                #expect(answer.headers["mcp-session-id"] == "input-projection")
                checkRevisionHeader(answer, revision)
                #expect(answer.body == [
                    "jsonrpc": "2.0", "id": 73, "result": ["roots": [["uri": "file:///workspace"]]],
                ])

                let terminal = source.result(["content": [["type": "text", "text": "done"]]])
                let frame = "data: \(terminal)\n\n"
                let chunk = "\(String(frame.utf8.count, radix: 16))\r\n\(frame)\r\n0\r\n\r\n"
                try await peer.send(RawReply(chunk), on: source)
                let result = try await call.value
                #expect(result.value.content == [.text("done")])
            }
        }
    }

    @Test(arguments: clientLegacyRevisions)
    func malformedNestedServerCapabilityDoesNotAcknowledgeOrDeleteSession(_ revision: ProtocolVersion) async throws {
        try await withRawPeer(route: { post, _ in
            if post.method == "initialize" {
                return revisionInitialize(
                    post, revision, session: "untrusted",
                    capabilities: ["tools": [:], "resources": ["subscribe": "yes"]]
                )
            }
            return .fixed(status: post.requestLine.hasPrefix("DELETE ") ? 204 : 202)
        }) { peer, url in
            let failure = await failedRevisionConnection(url, .init(timeout: .seconds(3), legacyVersion: revision))
            #expect((failure as? ClientError) == .protocolViolation(.unknown))
            let posts = peer.posts
            #expect(posts.map(\.method) == ["initialize"])
            #expect(posts.first?.id != .null)
        }
    }

    @Test(arguments: clientLegacyRevisions)
    func pinAndAutoConflictBeforeAnyConnection(_ revision: ProtocolVersion) async throws {
        try await withRawPeer(route: { _, _ in .lost }) { peer, url in
            var options = HTTPClientOptions(timeout: .seconds(3), legacyVersion: revision)
            #expect(options.negotiateLegacy == false)
            options.negotiateLegacy = true
            let failure = await failedRevisionConnection(url, options)
            #expect(failure as? HTTPClientConnectionError == .invalidOptions)
            #expect(peer.posts.isEmpty)
            #expect(peer.openConnections.isEmpty)
        }
    }

    @Test(arguments: clientLegacyRevisions, ["empty", "text", "bracket-text", "brace-text", "json"])
    func completeOrdinary400AllowsLegacyBootstrap(_ revision: ProtocolVersion, _ rejection: String) async throws {
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "server/discover":
                switch rejection {
                case "empty": return .fixed(status: 400)
                case "text": return .fixed("Expected initialize", status: 400, media: "text/plain")
                case "bracket-text": return .fixed("[gateway] legacy MCP", status: 400, media: "text/plain")
                case "brace-text": return .fixed("{proxy} not supported", status: 400, media: "text/plain")
                default: return .fixed(post.error(-32600, "Expected initialize", data: .null, id: .null), status: 400)
                }
            case "initialize": return revisionInitialize(post, revision)
            case "notifications/initialized": return .fixed(status: 202)
            case "tools/call": return .fixed(status: 404)
            case "tools/list": return .fixed(post.result(revisionTools))
            default: return .fixed(status: 405)
            }
        }) { peer, url in
            try await withClient(url, options: automaticRevisionOptions()) { client in
                #expect(client.protocolVersion == revision)
                do {
                    _ = try await client.callTool("never-replay")
                    Issue.record("Stateless peer's HTTP 404 did not fail its caller")
                } catch {
                    #expect((error as? ClientError) == .httpRejected(status: 404, delivery: .unknown))
                }
                let listed = try await client.listTools()
                #expect(listed.value.items.isEmpty)
            }
            let posts = peer.posts
            try #require(posts.map(\.method) == [
                "server/discover", "initialize", "notifications/initialized", "tools/call", "tools/list",
            ])
            #expect(posts.allSatisfy { $0.requestLine.hasPrefix("POST ") && $0.headers["mcp-session-id"] == nil })
            #expect(posts[0].headers["mcp-method"] == "server/discover")
            #expect(posts[0].headers["mcp-protocol-version"] == "2026-07-28")
            #expect(posts[1].params["protocolVersion"] == "2025-11-25")
            #expect(posts[1].headers["mcp-protocol-version"] == nil)
            #expect(posts[2].body["id"] == nil)
            for post in posts.dropFirst(2) { checkRevisionHeader(post, revision) }
        }
    }

    @Test(arguments: [false, true])
    func ordinary400OnlyFallsBackWithOptIn(_ optIn: Bool) async throws {
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "server/discover": return .fixed(status: 400)
            case "initialize": return revisionInitialize(post, .v2025_06_18)
            case "notifications/initialized": return .fixed(status: 202)
            default: return .fixed(status: 405)
            }
        }) { peer, url in
            let options = optIn ? automaticRevisionOptions() : .init(timeout: .seconds(3), legacyVersion: nil)
            if optIn {
                try await withClient(url, options: options) { client in
                    #expect(client.protocolVersion == .v2025_06_18)
                }
            } else {
                _ = await failedRevisionConnection(url, options)
            }
            #expect(peer.posts.map(\.method) == (optIn
                ? ["server/discover", "initialize", "notifications/initialized"]
                : ["server/discover"]))
        }
    }

    @Test(arguments: [false, true])
    func modernDiscoveryPublishesModernClientWithoutLegacyTraffic(_ optIn: Bool) async throws {
        try await withRawPeer(route: { post, _ in
            switch post.method {
            case "server/discover": return .fixed(post.result(modernDiscovery))
            case "tools/list": return .fixed(post.result(emptyTools))
            default: return .fixed(status: 405)
            }
        }) { peer, url in
            let options = optIn ? automaticRevisionOptions() : .init(timeout: .seconds(3), legacyVersion: nil)
            try await withClient(url, options: options) { client in
                #expect(client.protocolVersion == .v2026_07_28)
                let listed = try await client.listTools()
                #expect(listed.value.items.isEmpty)
            }
            let posts = peer.posts
            #expect(posts.map(\.method) == ["server/discover", "tools/list"])
            #expect(posts.allSatisfy {
                $0.headers["mcp-protocol-version"] == "2026-07-28" && $0.headers["mcp-session-id"] == nil
            })
        }
    }

    @Test(arguments: clientLegacyRevisions)
    func explicitPinRejectsDifferentRecognizedRevision(_ pinned: ProtocolVersion) async throws {
        let returned: ProtocolVersion = pinned == .v2025_03_26 ? .v2025_11_25 : .v2025_03_26
        try await withRawPeer(route: { post, _ in
            revisionInitialize(post, returned, session: "untrusted")
        }) { peer, url in
            let failure = await failedRevisionConnection(url, .init(timeout: .seconds(3), legacyVersion: pinned))
            #expect(failure as? HTTPClientConnectionError == .unsupportedVersions([returned.rawValue]))
            #expect(peer.posts.map(\.method) == ["initialize"])
        }
    }

    @Test(arguments: [200, 302, 307, 401, 403, 404, 405, 415, 429, 500, 503])
    func non400ResponseDoesNotStartLegacy(_ status: Int) async throws {
        try await withRawPeer(route: { _, _ in .fixed(status: status, fields: ["Location: /redirect"]) }) { peer, url in
            _ = await failedRevisionConnection(url, automaticRevisionOptions())
            #expect(peer.posts.map(\.method) == ["server/discover"])
            #expect(peer.posts.first?.requestLine == "POST /mcp?route=fixture HTTP/1.1")
        }
    }

    @Test(arguments: ["truncated", "deadline"])
    func incomplete400DoesNotStartLegacy(_ variant: String) async throws {
        try await withRawPeer(route: { _, _ in
            RawReply("HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\nContent-Length: 20\r\n\r\npartial",
                     closes: variant == "truncated")
        }) { peer, url in
            let timeout = variant == "deadline" ? Duration.milliseconds(500) : .seconds(3)
            _ = await failedRevisionConnection(url, automaticRevisionOptions(timeout: timeout))
            #expect(peer.posts.map(\.method) == ["server/discover"])
        }
    }

    @Test(arguments: [-32020, -32021, -32022], ["valid", "malformed", "foreign-id"])
    func claimedModernErrorsNeverStartLegacy(_ code: Int, _ form: String) async throws {
        let validData: JSONValue
        switch code {
        case -32021: validData = ["requiredCapabilities": ["elicitation": [:]]]
        case -32022: validData = ["requested": "2026-07-28", "supported": ["2025-11-25"]]
        default: validData = ["fixture": true]
        }
        let suppliedData: JSONValue = form == "malformed" ? "invalid-data" : validData
        try await withRawPeer(route: { post, _ in
            let id: JSONValue? = form == "foreign-id" ? "different-probe" : nil
            return .fixed(post.error(code, "fixture", data: suppliedData, id: id), status: 400)
        }) { peer, url in
            let failure = await failedRevisionConnection(url, automaticRevisionOptions())
            if form == "valid" {
                #expect(failure as? MCPError == MCPError(code: code, message: "fixture", data: validData))
            }
            #expect(peer.posts.map(\.method) == ["server/discover"])
        }
    }

    @Test func duplicateModernErrorMembersDoNotEnableLegacyBootstrap() async throws {
        try await withRawPeer(route: { post, _ in
            guard post.method == "server/discover" else { return .fixed(status: 405) }
            let body = #"{"jsonrpc":"2.0","id":\#(post.id.description),"error":{"code":-32022,"code":-32600,"message":"ambiguous","data":{"requested":"2026-07-28","supported":["2025-03-26"]}}}"#
            return .fixed(body, status: 400)
        }) { peer, url in
            _ = await failedRevisionConnection(url, automaticRevisionOptions())
            #expect(peer.posts.map(\.method) == ["server/discover"])
        }
    }

    @Test(arguments: ["success", "another-version-error", "plain-400"])
    func modernVersionRejectionAllowsOnlyOneReadOnlyRetry(_ outcome: String) async throws {
        let data: JSONValue = ["requested": "2026-07-28", "supported": ["2025-11-25", "2026-07-28"]]
        try await withRawPeer(route: { post, count in
            switch post.method {
            case "server/discover":
                if count == 2 && outcome == "success" { return .fixed(post.result(modernDiscovery)) }
                if count == 2 && outcome == "plain-400" { return .fixed(status: 400) }
                return .fixed(post.error(-32022, "fixture", data: data), status: 400)
            case "tools/list": return .fixed(post.result(emptyTools))
            default: return .fixed(status: 405)
            }
        }) { peer, url in
            if outcome == "success" {
                try await withClient(url, options: automaticRevisionOptions()) { client in
                    #expect(client.protocolVersion == .v2026_07_28)
                    let listed = try await client.listTools()
                    #expect(listed.value.items.isEmpty)
                }
            } else {
                let failure = await failedRevisionConnection(url, automaticRevisionOptions())
                if outcome == "another-version-error" {
                    #expect(failure as? MCPError == MCPError(code: -32022, message: "fixture", data: data))
                }
            }
            let posts = peer.posts
            try #require(posts.map(\.method) == (outcome == "success"
                ? ["server/discover", "server/discover", "tools/list"] : ["server/discover", "server/discover"]))
            #expect(posts[0].id != .null)
            #expect(posts[1].id != .null)
            #expect(posts[0].id != posts[1].id)
            #expect(posts[0].params == posts[1].params)
        }
    }

    @Test(arguments: clientLegacyRevisions)
    func expiredNegotiatedSessionRepairsOnlyForFutureRequests(_ revision: ProtocolVersion) async throws {
        try await withRawPeer(route: { post, count in
            if post.requestLine.hasPrefix("DELETE ") { return .fixed(status: 204) }
            switch post.method {
            case "server/discover": return .fixed(status: 400)
            case "initialize": return revisionInitialize(post, revision, session: "generation-\(count)")
            case "notifications/initialized": return .fixed(status: 202)
            case "tools/call": return .fixed(status: 404)
            case "tools/list": return .fixed(post.result(revisionTools))
            default: return .fixed(status: 405)
            }
        }) { peer, url in
            try await withClient(url, options: automaticRevisionOptions()) { client in
                do {
                    _ = try await client.callTool("never-replay")
                    Issue.record("Expired session's HTTP 404 did not fail its caller")
                } catch {
                    #expect((error as? ClientError) == .httpRejected(status: 404, delivery: .unknown))
                }
                let deadline = ContinuousClock.now + .seconds(3)
                while true {
                    do {
                        let listed = try await client.listTools()
                        #expect(listed.value.items.isEmpty)
                        break
                    } catch ClientError.recovering where ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
                #expect(client.protocolVersion == revision)
            }
            let posts = peer.posts
            try #require(posts.map(\.method) == [
                "server/discover", "initialize", "notifications/initialized", "tools/call",
                "initialize", "notifications/initialized", "tools/list", "",
            ])
            #expect(posts.map { $0.headers["mcp-session-id"] } == [
                nil, nil, "generation-1", "generation-1", nil, "generation-2", "generation-2", "generation-2",
            ])
            #expect(posts[4].headers["mcp-protocol-version"] == nil)
            #expect(posts[5].body["id"] == nil)
            #expect(posts[7].requestLine.hasPrefix("DELETE "))
            for index in [2, 3, 5, 6, 7] { checkRevisionHeader(posts[index], revision) }
        }
    }

    @Test(arguments: resumableLegacyRevisions)
    func recoveryContinuesInterruptedInitializeUsingSelectedRevision(_ revision: ProtocolVersion) async throws {
        let replacement = Mutex<RecordedPost?>(nil)
        try await withRawPeer(route: { post, count in
            if post.requestLine.hasPrefix("GET ") {
                guard let initialize = replacement.withLock({ $0 }) else { return .fixed(status: 404) }
                let result = initialize.result([
                    "protocolVersion": .string(revision.rawValue), "capabilities": ["tools": [:]],
                    "serverInfo": ["name": "replacement-peer", "version": "1"],
                ])
                return .fragmentedSSE("data: " + result + "\n\n", end: true)
            }
            if post.requestLine.hasPrefix("DELETE ") { return .fixed(status: 204) }
            switch post.method {
            case "server/discover": return .fixed(status: 400)
            case "initialize":
                if count == 1 { return revisionInitialize(post, revision, session: "generation-1") }
                replacement.withLock { $0 = post }
                return .fragmentedSSE(
                    "id: replacement.cursor\nretry: 0\ndata:\n\n",
                    fields: ["Mcp-Session-Id: generation-2"], end: true, closes: true
                )
            case "notifications/initialized": return .fixed(status: 202)
            case "tools/call": return .fixed(status: 404)
            case "tools/list": return .fixed(post.result(revisionTools))
            default: return .fixed(status: 405)
            }
        }) { peer, url in
            try await withClient(url, options: automaticRevisionOptions()) { client in
                try #require(client.protocolVersion == revision)
                do {
                    _ = try await client.callTool("never-replay")
                    Issue.record("Expired session's HTTP 404 did not fail its caller")
                } catch {
                    #expect((error as? ClientError) == .httpRejected(status: 404, delivery: .unknown))
                }
                try await waitForPeer { peer.posts.contains { $0.requestLine.hasPrefix("GET ") } }
                let resume = try #require(peer.posts.first { $0.requestLine.hasPrefix("GET ") })
                #expect(resume.headers["mcp-session-id"] == "generation-2")
                #expect(resume.headers["mcp-protocol-version"] == revision.rawValue)
                #expect(resume.headers["last-event-id"] == "replacement.cursor")

                let deadline = ContinuousClock.now + .seconds(3)
                while true {
                    do {
                        let listed = try await client.listTools()
                        #expect(listed.value.items.isEmpty)
                        break
                    } catch ClientError.recovering where ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
                #expect(client.protocolVersion == revision)
            }
            let posts = peer.posts
            let methods = posts.map(\.method)
            try #require(methods == [
                "server/discover", "initialize", "notifications/initialized", "tools/call",
                "initialize", "", "notifications/initialized", "tools/list", "",
            ])
            #expect(posts[4].params["protocolVersion"] == .string(revision.rawValue))
            #expect(posts[4].headers["mcp-session-id"] == nil)
            #expect(posts[6].body["id"] == nil)
            #expect(posts[6].headers["mcp-session-id"] == "generation-2")
            #expect(posts[7].headers["mcp-session-id"] == "generation-2")
            #expect(posts[8].requestLine.hasPrefix("DELETE "))
        }
    }

    @Test(arguments: ["GET", "POST"])
    func recoveryReoffersNegotiatedRevisionWhenPeerGainsNewerSupport(_ verb: String) async throws {
        let original = ProtocolVersion.v2025_03_26
        try await withRawPeer(route: { post, count in
            if post.requestLine.hasPrefix("GET ") { return .fixed(status: 404) }
            if post.requestLine.hasPrefix("DELETE ") { return .fixed(status: 204) }
            switch post.method {
            case "server/discover": return .fixed(status: 400)
            case "initialize":
                if count == 1 { return revisionInitialize(post, original, session: "generation-1") }
                guard let offered = clientLegacyRevisions.first(where: {
                    post.params["protocolVersion"] == .string($0.rawValue)
                }) else { return .fixed(status: 400) }
                return revisionInitialize(post, offered, session: "generation-2")
            case "notifications/initialized": return .fixed(status: 202)
            case "tools/call": return .fixed(status: 404)
            case "tools/list": return .fixed(post.result(revisionTools))
            default: return .fixed(status: 405)
            }
        }) { peer, url in
            try await withClient(url, options: automaticRevisionOptions()) { client in
                try #require(client.protocolVersion == original)
                if verb == "GET" {
                    let handle = try await client.backgroundEvents()
                    var events = handle.makeAsyncIterator()
                    do {
                        _ = try await events.next()
                        Issue.record("Background GET did not surface the expired session")
                    } catch {
                        #expect((error as? HTTPBackgroundEventsError) == .sessionExpired)
                    }
                    await handle.cancel()
                } else {
                    do {
                        _ = try await client.callTool("never-replay")
                        Issue.record("Tool POST did not surface the expired session")
                    } catch {
                        #expect((error as? ClientError) == .httpRejected(status: 404, delivery: .unknown))
                    }
                }

                try await waitForPeer { peer.posts.filter { $0.method == "initialize" }.count >= 2 }
                let attempts = peer.posts.filter { $0.method == "initialize" }
                try #require(attempts.count == 2)
                #expect(attempts[0].params["protocolVersion"] == "2025-11-25")
                try #require(attempts[1].params["protocolVersion"] == "2025-03-26")
                #expect(attempts[1].headers["mcp-session-id"] == nil)
                #expect(attempts[1].headers["mcp-protocol-version"] == nil)

                let deadline = ContinuousClock.now + .seconds(3)
                while true {
                    do {
                        let listed = try await client.listTools()
                        #expect(listed.value.items.isEmpty)
                        break
                    } catch ClientError.recovering where ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
                #expect(client.protocolVersion == original)
            }
            let posts = peer.posts
            let discoveries = posts.filter { $0.method == "server/discover" }.count
            let initializations = posts.filter { $0.method == "initialize" }.count
            let acknowledgements = posts.filter { $0.method == "notifications/initialized" }
            let triggers = verb == "GET"
                ? posts.filter { $0.requestLine.hasPrefix("GET ") }
                : posts.filter { $0.method == "tools/call" }
            let lists = posts.filter { $0.method == "tools/list" }
            let acknowledgedSessions = acknowledgements.map { $0.headers["mcp-session-id"] }
            let triggeringSessions = triggers.map { $0.headers["mcp-session-id"] }
            let listingSessions = lists.map { $0.headers["mcp-session-id"] }
            #expect(discoveries == 1)
            #expect(initializations == 2)
            #expect(acknowledgedSessions == ["generation-1", "generation-2"])
            #expect(triggeringSessions == ["generation-1"])
            #expect(listingSessions == ["generation-2"])
        }
    }

}
