import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

@Suite(.serialized) struct HTTPAdmissionContractTests {
    @Test func invalidToolCallsAreUnaryBeforeAdmissionAndSSEAfterDispatch() async throws {
        let core = modernServer()
        let calls = Observation(0)
        let allowHandlerError = Observation(false)
        try core.register(tool: ToolDefinition(name: "registered-tool")) { arguments, _ in
            calls.update { $0 += 1 }
            if arguments["mode"]?.stringValue == "handler-error" {
                guard await observe(within: .seconds(8), { allowHandlerError.current }) else {
                    throw PeerFailure("handler barrier expired")
                }
                throw MCPError(code: -32602, message: "Fixture handler rejected its input")
            }
            return .text("registered handler ran")
        }

        try await withHTTPServer(core) { port, _ in
            defer { allowHandlerError.update { $0 = true } }
            let discover = try await post(port, MCPPost(method: "server/discover"))
            let details = try wireResult(discover.json())
            let capabilities = try #require(details["capabilities"] as? [String: Any])
            try #require(capabilities["tools"] != nil)

            let malformed = ModernHTTPPost(
                method: "tools/call", id: 41,
                params: ["name": "registered-tool", "arguments": "not an object"],
                meta: ["progressToken": "malformed"]
            )
            let unknown = ModernHTTPPost(
                method: "tools/call", id: 42,
                params: ["name": "unregistered-tool", "arguments": [String: String]()],
                meta: ["progressToken": "unknown"]
            )
            for request in [malformed, unknown] {
                let reply = try await HTTPReply(exchange(port, request.wire(port: port)))
                #expect(reply.status == 200)
                #expect(calls.current == 0)
                let isJSON = reply.headers["content-type"]?.lowercased().hasPrefix("application/json") == true
                #expect(isJSON, "pre-admission error used the wrong representation for request \(request.id)")
                if isJSON {
                    try reply.checkError(-32602, id: request.id as? Int)
                }
            }

            let accepted = ModernHTTPPost(
                method: "tools/call", id: 43,
                params: ["name": "registered-tool", "arguments": ["mode": "handler-error"]],
                meta: ["progressToken": "admitted"]
            )
            let stream = try StreamingHTTPPeer(port: port)
            try await stream.write(accepted.wire(port: port))
            try #require(await observe { calls.current == 1 })
            allowHandlerError.update { $0 = true }
            try await stream.head().checkSSE()
            let frame = try #require(await stream.next())
            checkWireID(frame["id"], 43)
            #expect(frame["method"] == nil)
            #expect(frame["result"] == nil)
            let error = try #require(frame["error"] as? [String: Any])
            #expect(error["code"] as? Int == -32602)
            #expect(error["message"] as? String == "Fixture handler rejected its input")
            try await stream.checkEnd()
            #expect(calls.current == 1)
        }
    }

    @Test func methodNotFoundFromAdmittedHandlerPreservesItsResponseRepresentation() async throws {
        let core = modernServer()
        let calls = Observation(0)
        let message = "The fixture handler returned method not found"
        try core.register(tool: ToolDefinition(name: "handler-method-error")) { _, _ in
            calls.update { $0 += 1 }
            throw MCPError(code: -32601, message: message)
        }
        try await withHTTPServer(core) { port, _ in
            let call = MCPPost(method: "tools/call", name: "handler-method-error", id: 72)
            let unary = try await post(port, call)
            #expect(unary.status == 200)
            #expect(try unary.checkError(-32601, id: 72) == message)
            #expect(calls.current == 1)

            let optedIn = ModernHTTPPost(
                method: "tools/call", id: 73, params: ["name": "handler-method-error"],
                meta: ["progressToken": "handler-error"]
            )
            let stream = try StreamingHTTPPeer(port: port)
            try await stream.write(optedIn.wire(port: port))
            try await stream.head().checkSSE()
            let frame = try #require(await stream.next())
            checkWireID(frame["id"], 73)
            #expect(frame["method"] == nil)
            #expect(frame["result"] == nil)
            let error = try #require(frame["error"] as? [String: Any])
            #expect(error["code"] as? Int == -32601)
            #expect(error["message"] as? String == message)
            try await stream.checkEnd()
            #expect(calls.current == 2)
        }
    }

    @Test func toolsCallWithoutAnAdvertisedToolsCapabilityIsAnUnavailableMethod() async throws {
        try await withHTTPServer(modernServer()) { port, _ in
            let discover = try await post(port, MCPPost(method: "server/discover"))
            let details = try wireResult(discover.json())
            let capabilities = try #require(details["capabilities"] as? [String: Any])
            try #require(capabilities["tools"] == nil)

            let request = ModernHTTPPost(
                method: "tools/call", id: 44,
                params: ["name": "unregistered-tool", "arguments": [String: String]()],
                meta: ["progressToken": "method"]
            )
            let reply = try await HTTPReply(exchange(port, request.wire(port: port)))
            #expect(reply.status == 404)
            try reply.checkError(-32601, id: 44)
        }
    }
}
