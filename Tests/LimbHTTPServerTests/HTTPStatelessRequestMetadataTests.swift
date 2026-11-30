import LimbCore
import LimbServer
import Testing

@Suite(.serialized) struct HTTPStatelessRequestMetadataTests {
    enum InvalidRequest: CaseIterable {
        case missingBodyMetadata
        case missingBodyProtocolVersion
        case missingProtocolVersionHeader
        case mismatchedProtocolVersion
    }

    @Test(arguments: InvalidRequest.allCases)
    func rejectsMalformedMetadataBeforeDispatch(_ invalid: InvalidRequest) async throws {
        let core = modernServer()
        let calls = Observation(0)
        let tool = "stateless-metadata"
        try core.register(tool: ToolDefinition(name: tool)) { _, _ in
            calls.update { $0 += 1 }
            return .text("called")
        }

        try await withHTTPServer(core) { port, _ in
            let request = MCPPost(method: "tools/call", name: tool, id: 73)
            let wire: String
            let expectedCode: Int
            switch invalid {
            case .missingBodyMetadata:
                let body = #"{"jsonrpc":"2.0","id":73,"method":"tools/call","params":{"name":"stateless-metadata"}}"#
                wire = request.wire(port: port, body: body)
                expectedCode = -32602
            case .missingBodyProtocolVersion:
                let body = #"{"jsonrpc":"2.0","id":73,"method":"tools/call","params":{"name":"stateless-metadata","_meta":{"io.modelcontextprotocol/clientCapabilities":{}}}}"#
                wire = request.wire(port: port, body: body)
                expectedCode = -32602
            case .missingProtocolVersionHeader:
                let metadata = request.metadata.filter { $0.0 != "MCP-Protocol-Version" }
                wire = request.wire(port: port, metadata: metadata)
                expectedCode = -32020
            case .mismatchedProtocolVersion:
                let mismatched = MCPPost(method: request.method, name: tool, id: request.id, version: "2025-11-25")
                wire = request.wire(port: port, body: mismatched.body)
                expectedCode = -32020
            }

            let reply = try await HTTPReply(exchange(port, wire))
            #expect(reply.status == 400)
            let message = try reply.checkError(expectedCode, id: request.id)
            #expect(message?.isEmpty == false)
            #expect(calls.current == 0)
        }
    }
}
