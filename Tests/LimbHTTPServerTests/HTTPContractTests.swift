import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

private let echo = "Echo_0-v.1"
private let allowedOrigin = "https://allowed.example"
private let annotated = ToolDefinition(name: "headerTool", inputSchema: [
    "type": "object", "properties": ["value": ["type": "string", "x-mcp-header": "not a field name"]],
])

private func result(_ reply: HTTPReply, id: Int = 17) throws -> [String: Any] {
    #expect(reply.status == 200)
    let envelope = try reply.json()
    #expect(envelope["id"] as? Int == id)
    #expect(envelope["error"] == nil)
    return try #require(envelope["result"] as? [String: Any])
}

func firstText(_ reply: HTTPReply, id: Int = 17) throws -> String? {
    let content = try result(reply, id: id)["content"] as? [[String: Any]]
    return content?.first?["text"] as? String
}

private func tools(_ reply: HTTPReply) throws -> [[String: Any]] {
    let payload = try result(reply)
    return try #require(payload["tools"] as? [[String: Any]])
}

@Suite(.serialized) struct HTTPContractTests {
    @Test func discoveryAndRealTools() async throws {
        let core = modernServer()
        let called = Observation(0)
        try core.register(tool: ToolDefinition(name: echo)) { arguments, _ in
            called.update { $0 += 1 }
            return .text(arguments["value"]?.stringValue ?? "missing")
        }
        try core.register(
            prompt: PromptDefinition(name: "guide", arguments: [PromptArgument(name: "topic")]),
            complete: { _, _ in CompletionResult(values: ["plant care"]) }
        ) { _, _ in PromptResult(messages: [.user("guide")]) }
        try core.register(resource: ResourceDefinition(uri: "fixture://notes", name: "notes")) { _, _ in [] }
        try await withHTTPServer(core, configuration: .init(path: "/rpc", allowedOrigins: [allowedOrigin])) { port, _ in
            let discover = MCPPost(method: "server/discover")
            let raw = try await exchange(port, discover.wire(port: port, path: "/rpc", fields: [("Origin", allowedOrigin)]))
            let details = try result(HTTPReply(raw))
            #expect(details["supportedVersions"] as? [String] == ["2026-07-28"])
            let capabilities = try #require(details["capabilities"] as? [String: Any])
            let toolCapability = try #require(capabilities["tools"] as? [String: Any])
            #expect(toolCapability["listChanged"] as? Bool == true)
            for available in ["resources", "prompts", "completions", "logging"] {
                #expect(capabilities[available] != nil, Comment(rawValue: available))
            }
            let list = MCPPost(method: "tools/list")
            let listings = try await tools(HTTPReply(exchange(port, list.wire(port: port, path: "/rpc"))))
            #expect(listings.compactMap { $0["name"] as? String } == [echo])
            let prompts = MCPPost(method: "prompts/list")
            let promptReply = try await HTTPReply(exchange(port, prompts.wire(port: port, path: "/rpc")))
            let promptList = try #require(result(promptReply)["prompts"] as? [[String: Any]])
            #expect(promptList.compactMap { $0["name"] as? String } == ["guide"])
            let resources = MCPPost(method: "resources/list")
            let resourceReply = try await HTTPReply(exchange(port, resources.wire(port: port, path: "/rpc")))
            let resourceList = try #require(result(resourceReply)["resources"] as? [[String: Any]])
            #expect(resourceList.compactMap { $0["uri"] as? String } == ["fixture://notes"])

            let complete = MCPPost(method: "completion/complete")
            let body = complete.body.replacingOccurrences(
                of: "\"_meta\"", with: #""ref":{"type":"ref/prompt","name":"guide"},"argument":{"name":"topic","value":"p"},"_meta""#)
            let completed = try await HTTPReply(exchange(port, complete.wire(port: port, path: "/rpc", body: body)))
            let completions = try #require(result(completed)["completion"] as? [String: Any])
            #expect(completions["values"] as? [String] == ["plant care"])

            for method in ["initialize", "logging/setLevel", "resources/subscribe", "resources/unsubscribe"] {
                let legacy = MCPPost(method: method)
                let reply = try await HTTPReply(exchange(port, legacy.wire(port: port, path: "/rpc")))
                #expect(reply.status == 404, Comment(rawValue: method))
                try reply.checkError(-32601, id: legacy.id)
            }

            let call = MCPPost(method: "tools/call", name: echo, argument: "round trip")
            let responseText = try await firstText(HTTPReply(exchange(port, call.wire(port: port, path: "/rpc"))))
            #expect(responseText == "round trip")
            #expect(called.current == 1)
            let wrongPathStatus = try await HTTPReply(exchange(port, call.wire(port: port))).status
            #expect(wrongPathStatus == 404)
            #expect(called.current == 1)
        }
    }

    @Test func invalidConfiguration() throws {
        let core = modernServer()
        #expect(throws: (any Error).self) {
            try HTTPServer(server: Server(name: "no versions", version: "1") { $0.supportedVersions = [] })
        }
        for path in ["", "relative", "https://localhost/mcp", "/mcp?query=1", "/mcp#fragment"] {
            #expect(throws: (any Error).self) { try HTTPServer(server: core, configuration: .init(path: path)) }
        }
        for limits: HTTPServerLimits in [
            .init(maxConnections: 0), .init(maxActiveRequests: -1), .init(maxHeaderCount: 0),
            .init(maxHeaderBytes: -1), .init(maxBodyBytes: -1), .init(maxBufferedBodyBytes: 0),
            .init(headerReadTimeout: .zero), .init(bodyReadTimeout: .seconds(-1)),
            .init(responseWriteTimeout: .zero), .init(requestTimeout: .zero), .init(shutdownTimeout: .zero),
            .init(maxSSEEventBytes: 0), .init(maxQueuedSSEBytes: -1), .init(maxBufferedSSEBytes: 0),
            .init(maxSubscriptions: 0), .init(subscriptionLifetime: .zero),
            .init(maxLegacySessions: 0), .init(legacySessionIdleTimeout: .zero),
            .init(maxLegacyRequestIDsPerSession: 0), .init(maxBufferedLegacyRequestIDBytes: 0),
        ] {
            #expect(throws: (any Error).self) { try HTTPServer(server: core, configuration: .init(limits: limits)) }
        }
    }

    @Test func routingFramingAndMediaPrecedence() async throws {
        let core = modernServer()
        let called = Observation(0)
        try core.register(tool: ToolDefinition(name: echo)) { _, _ in
            called.update { $0 += 1 }
            return .text("called")
        }
        try await withHTTPServer(core, configuration: .init(allowedOrigins: [allowedOrigin])) { port, _ in
            let call = MCPPost(method: "tools/call", name: echo)
            let invalid: [(String, Int, String)] = [
                ("Host precedes Origin", 400, call.wire(port: port, host: "localhost:\(port)", fields: [("Origin", "null")])),
                ("Host needs exact port", 400, call.wire(port: port, host: "127.0.0.1")),
                ("Origin precedes path", 403, call.wire(port: port, path: "/wrong", fields: [("Origin", "null")])),
                ("Origin case", 403, call.wire(port: port, fields: [("Origin", "https://ALLOWED.example")])),
                ("Origin port", 403, call.wire(port: port, fields: [("Origin", "\(allowedOrigin):443")])),
                ("path precedes method", 404, call.wire(port: port, path: "/wrong", verb: "GET")),
                ("percent-encoded path", 404, call.wire(port: port, path: "/%6dcp")),
                ("method precedes media", 405, call.wire(port: port, verb: "GET", contentType: "text/plain")),
                ("DELETE", 405, call.wire(port: port, verb: "DELETE")),
                ("media precedes JSON", 415, call.wire(port: port, body: "{", contentType: "text/plain")),
                ("JSON-only Accept", 406, call.wire(port: port, accept: "application/json")),
                ("SSE-only Accept", 406, call.wire(port: port, accept: "text/event-stream")),
                ("SSE explicitly excluded", 406, call.wire(port: port, accept: "application/json, text/event-stream;q=0")),
                ("duplicate Host", 400, call.wire(port: port, fields: [("hOsT", "127.0.0.1:\(port)")])),
                ("duplicate Origin", 400, call.wire(port: port, fields: [("Origin", allowedOrigin), ("oRiGiN", allowedOrigin)])),
                ("duplicate Content-Type", 400, call.wire(port: port, fields: [("content-type", "application/json")])),
                ("duplicate method", 400, call.wire(port: port, fields: [("MCP-METHOD", "tools/call")])),
                ("duplicate name", 400, call.wire(port: port, fields: [("MCP-NAME", echo)])),
                ("duplicate version", 400, call.wire(port: port, fields: [("mcp-protocol-version", "2026-07-28")])),
            ]
            for (label, expected, wire) in invalid {
                let response = try await HTTPReply(exchange(port, wire))
                #expect(response.status == expected, Comment(rawValue: label))
                #expect(called.current == 0, Comment(rawValue: label))
            }
            let parserRejections = [
                call.wire(port: port, fields: [("Content-Length", "0")]),
                call.wire(port: port, fields: [("Transfer-Encoding", "chunked")]),
            ]
            for wire in parserRejections {
                let raw = try await exchange(port, wire)
                if !raw.isEmpty {
                    let parserStatus = try HTTPReply(raw).status
                    #expect(parserStatus == 400)
                }
                #expect(called.current == 0)
            }
            let valid = call.wire(port: port, fields: [("Origin", allowedOrigin)], metadata: call.metadata.map {
                ($0.0.lowercased(), $0.1)
            })
            let validText = try await firstText(HTTPReply(exchange(port, valid)))
            #expect(validText == "called")
            #expect(called.current == 1)
        }
    }

    @Test func jsonAndRoutingMetadata() async throws {
        let core = modernServer()
        let called = Observation(0)
        try core.register(tool: ToolDefinition(name: echo)) { _, _ in
            called.update { $0 += 1 }
            return .text("called")
        }
        try await withHTTPServer(core) { port, _ in
            let call = MCPPost(method: "tools/call", name: echo)
            let invalidJSON: [(String, Int)] = [
                ("{", -32700), ("[]", -32600), ("[\(call.body)]", -32600),
                (call.body.replacingOccurrences(of: "\"jsonrpc\":\"2.0\"", with: "\"jsonrpc\":1"), -32600),
                (call.body + "{}", -32700),
            ]
            for (body, code) in invalidJSON {
                let reply = try await HTTPReply(exchange(port, call.wire(port: port, body: body)))
                #expect(reply.status == 400)
                try reply.checkError(code)
            }
            let notification = MCPPost(method: "tools/call", name: echo, id: nil)
            let notificationStatus = try await post(port, notification).status
            #expect(notificationStatus == 400)
            let methodCase = MCPPost(method: "Tools/call", name: echo)
            let wrongNameCase = MCPPost(method: "tools/call", name: echo.lowercased())
            let old = MCPPost(method: "tools/call", name: echo, version: "2025-11-25")
            for altered in [methodCase.metadata, wrongNameCase.metadata] {
                let reply = try await HTTPReply(exchange(port, call.wire(port: port, metadata: altered)))
                #expect(reply.status == 400)
                try reply.checkError(-32020, id: call.id)
            }
            let unsupported = try await post(port, old)
            #expect(unsupported.status == 400)
            try unsupported.checkError(-32022, id: old.id)
            let versionError = try #require(unsupported.json()["error"] as? [String: Any])
            let errorData = try #require(versionError["data"] as? [String: Any])
            #expect(errorData["supported"] as? [String] == ["2026-07-28"])
            let missing = MCPPost(method: "fixture/no-such-method")
            let unknown = try await post(port, missing)
            #expect(unknown.status == 404)
            try unknown.checkError(-32601, id: missing.id)
            #expect(called.current == 0)
            let callText = try await firstText(post(port, call))
            #expect(callText == "called")
            #expect(called.current == 1)
        }
    }

    @Test func invalidAnnotationHidesToolAndPreventsDispatch() async throws {
        let core = modernServer()
        let called = Observation(0)
        try core.register(tool: annotated) { _, _ in
            called.update { $0 += 1 }
            return .text("forbidden side effect")
        }
        try core.register(tool: ToolDefinition(name: echo)) { _, _ in .text("plain") }
        try await withHTTPServer(core) { port, _ in
            let list = try await tools(post(port, MCPPost(method: "tools/list")))
            #expect(list.compactMap { $0["name"] as? String } == [echo])
            let call = MCPPost(method: "tools/call", name: annotated.name, argument: "match")
            for value in [nil, "mismatch", "match"] as [String?] {
                let fields = value.map { [("Mcp-Param-value", $0)] } ?? []
                let reply = try await HTTPReply(exchange(port, call.wire(port: port, fields: fields)))
                let response = try reply.json()
                #expect(response["result"] == nil)
                #expect(response["error"] != nil)
                #expect(called.current == 0)
            }
            let plainText = try await firstText(post(port, MCPPost(method: "tools/call", name: echo)))
            #expect(plainText == "plain")
        }
    }

    @Test func replacementStressNeverDispatchesOrListsToolWithInvalidAnnotation() async throws {
        let core = modernServer()
        let forbiddenRuns = Observation(0)
        let replacements = Observation(0)
        let finished = Observation(false)
        let changing = Observation(true)
        let plain = ToolDefinition(name: annotated.name, description: "plain snapshot")
        let restricted = ToolDefinition(name: annotated.name, description: "restricted snapshot", inputSchema: annotated.inputSchema)
        try core.register(tool: plain) { _, _ in .text("plain snapshot") }
        try await withHTTPServer(core) { port, _ in
            let mutation = Task.detached {
                defer { finished.update { $0 = true } }
                do {
                    while changing.current, !Task.isCancelled {
                        core.removeTool(named: plain.name)
                        try core.register(tool: restricted) { _, _ in
                            forbiddenRuns.update { $0 += 1 }
                            return .text("restricted snapshot")
                        }
                        replacements.update { $0 += 1 }
                        try await Task.sleep(for: .microseconds(400))
                        core.removeTool(named: plain.name)
                        try core.register(tool: plain) { _, _ in .text("plain snapshot") }
                        try await Task.sleep(for: .microseconds(400))
                    }
                } catch is CancellationError { }
                catch { Issue.record("registry mutation failed: \(error)") }
            }
            defer { changing.update { $0 = false }; mutation.cancel() }
            try #require(await observe { replacements.current > 0 })
            let call = MCPPost(method: "tools/call", name: annotated.name, argument: "example")
            for _ in 1...100 {
                let reply = try await post(port, call)
                let object = try reply.json()
                if let value = object["result"] as? [String: Any] {
                    #expect(try wireText(value) == "plain snapshot")
                } else {
                    #expect(object["error"] != nil)
                }
                let list = try await tools(post(port, MCPPost(method: "tools/list")))
                #expect(list.count <= 1)
                for tool in list { #expect(tool["description"] as? String == "plain snapshot") }
            }
            changing.update { $0 = false }
            try #require(await observe { finished.current })
            #expect(replacements.current > 1)
            #expect(forbiddenRuns.current == 0)
        }
    }
}
