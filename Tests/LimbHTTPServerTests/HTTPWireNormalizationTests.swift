import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

@Suite(.serialized) struct HTTPWireNormalizationTests {
    @Test func optionalWhitespaceIsAcceptedAroundEachSingletonValue() async throws {
        let core = modernServer()
        let calls = Observation(0)
        let name = "MixedCase"
        let origin = "https://allowed.example"
        try core.register(tool: ToolDefinition(name: name)) { _, _ in
            calls.update { $0 += 1 }
            return .text("called")
        }

        try await withHTTPServer(core, configuration: .init(allowedOrigins: [origin])) { port, _ in
            let request = MCPPost(method: "tools/call", name: name)
            let valid = request.wire(port: port, fields: [("Origin", origin)])
            let fields = request.metadata + [
                ("Host", "127.0.0.1:\(port)"),
                ("Origin", origin),
                ("Content-Length", String(request.body.utf8.count)),
            ]
            for (field, value) in fields {
                let padded = valid.replacingOccurrences(of: "\r\n\(field): \(value)\r\n", with: "\r\n\(field):\t  \(value) \t\r\n")
                try #require(padded != valid)
                let reply = try await HTTPReply(exchange(port, padded))
                #expect(reply.status == 200, Comment(rawValue: field))
                if reply.status == 200 {
                    #expect(try firstText(reply) == "called", Comment(rawValue: field))
                }
            }
            #expect(calls.current == fields.count)

            let invalid = [
                request.wire(port: port, metadata: request.metadata.map { field, value in
                    (field, field == "Mcp-Name" ? "\t mixedcase \t" : value)
                }),
                request.wire(port: port, fields: [("MCP-METHOD", "\t tools/call \t")]),
            ]
            for wire in invalid {
                let reply = try await HTTPReply(exchange(port, wire))
                #expect(reply.status == 400)
            }
            #expect(calls.current == fields.count)
        }
    }

    @Test func paddedContentLengthWorksAcrossSeparateWritesAndPreservesFramingChecks() async throws {
        let core = modernServer()
        let calls = Observation(0)
        let name = "framing"
        try core.register(tool: ToolDefinition(name: name)) { arguments, _ in
            calls.update { $0 += 1 }
            return .text(arguments["value"]?.stringValue ?? "missing")
        }

        try await withHTTPServer(core) { port, _ in
            let request = MCPPost(method: "tools/call", name: name, argument: "body received")
            let wire = request.wire(port: port)
            let length = String(request.body.utf8.count)
            let field = "Content-Length: \(length)\r\n"
            let range = try #require(wire.range(of: field))
            let prefix = String(wire[..<range.lowerBound])
            let suffix = String(wire[range.upperBound...])
            let validField = "Content-Length:\t \(length) \t\r\n"
            let invalidFields = [
                "Content-Length:\t \(length.prefix(1)) \(length.dropFirst()) \t\r\n",
                "Content-Length:\t \(length.prefix(1))\t\(length.dropFirst()) \t\r\n",
                "Content-Length:\t +\(length) \t\r\n",
                validField + "content-length: \(length)\r\n",
                validField + "Transfer-Encoding: chunked\r\n",
            ]
            for invalid in invalidFields {
                let raw = try await exchange(port, prefix + invalid + suffix)
                if !raw.isEmpty {
                    #expect(try HTTPReply(raw).status == 400, Comment(rawValue: invalid.debugDescription))
                }
                #expect(calls.current == 0, Comment(rawValue: invalid.debugDescription))
            }

            let peer = try HTTPPeer(port: port)
            // Separate application writes exercise the socket path without assuming TCP read boundaries.
            for slice in [prefix + "Content-Le", "ngth:\t ", String(length.prefix(1)), "\(length.dropFirst()) ", "\t\r", "\n" + suffix] {
                try await peer.write(slice)
            }
            let reply = try await HTTPReply(peer.readToClose())
            #expect(try firstText(reply) == "body received")
            #expect(calls.current == 1)
        }
    }

    @Test func chunkedTransferEncodingAcceptsOnlyOuterOptionalWhitespace() async throws {
        let core = modernServer()
        let calls = Observation(0)
        let name = "transfer-coding"
        try core.register(tool: ToolDefinition(name: name)) { arguments, _ in
            calls.update { $0 += 1 }
            return .text(arguments["value"]?.stringValue ?? "missing")
        }

        try await withHTTPServer(core) { port, _ in
            let request = MCPPost(method: "tools/call", name: name, argument: "chunk received")
            let chunkSize = String(request.body.utf8.count, radix: 16)
            let chunkedBody = "\(chunkSize)\r\n\(request.body)\r\n0\r\n\r\n"
            let wire = request.wire(port: port, body: chunkedBody)
            let field = "Content-Length: \(chunkedBody.utf8.count)\r\n"
            let malformed = wire.replacingOccurrences(of: field, with: "Transfer-Encoding:\t chun\tked \t\r\n")
            try #require(malformed != wire)
            let raw = try await exchange(port, malformed)
            if !raw.isEmpty {
                #expect(try HTTPReply(raw).status == 400)
            }
            #expect(calls.current == 0)

            for coding in ["chunked", "\t chunked \t"] {
                let valid = wire.replacingOccurrences(of: field, with: "Transfer-Encoding: \(coding)\r\n")
                let reply = try await HTTPReply(exchange(port, valid))
                #expect(try firstText(reply) == "chunk received", Comment(rawValue: coding.debugDescription))
            }
            #expect(calls.current == 2)
        }
    }

    @Test func contentLengthPaddingCountsTowardHeaderByteLimit() async throws {
        let core = modernServer()
        let calls = Observation(0)
        let name = "framing"
        try core.register(tool: ToolDefinition(name: name)) { _, _ in
            calls.update { $0 += 1 }
            return .text("called")
        }

        let limits = HTTPServerLimits(maxHeaderBytes: 512)
        try await withHTTPServer(core, configuration: .init(limits: limits)) { port, _ in
            let request = MCPPost(method: "tools/call", name: name)
            let wire = request.wire(port: port)
            let field = "Content-Length: \(request.body.utf8.count)"
            let padding = String(repeating: " \t", count: 260)
            let overBudget = wire.replacingOccurrences(of: field + "\r\n", with: field + padding + "\r\n")
            try #require(overBudget != wire)
            let rejected = try await HTTPReply(exchange(port, overBudget))
            #expect(rejected.status == 431)
            #expect(calls.current == 0)

            let fitting = try await HTTPReply(exchange(port, wire))
            #expect(try firstText(fitting) == "called")
            #expect(calls.current == 1)
        }
    }

    @Test func parameterHeadersPreserveInternalAndDecodedWhitespace() async throws {
        let core = modernServer()
        let calls = Observation<[String]>([])
        let name = "header-echo"
        try core.register(tool: ToolDefinition(name: name, inputSchema: [
            "type": "object",
            "properties": ["label": ["type": "string", "x-mcp-header": "Label"]],
        ])) { arguments, _ in
            let value = arguments["label"]?.stringValue ?? ""
            calls.update { $0.append(value) }
            return .text(value)
        }

        try await withHTTPServer(core) { port, _ in
            let plain = "Fern  Leaf"
            let spaced = " \tFern  Leaf\t "
            let encoded = "=?base64?\(Data(spaced.utf8).base64EncodedString())?="
            let cases: [(label: String, fields: [String], accepted: Bool)] = [
                (plain, [plain], true),
                (spaced, [encoded], true),
                (plain, ["Fern Leaf"], false),
                (plain, ["fern  leaf"], false),
                (plain, [encoded], false),
                (plain, [plain, plain], false),
            ]
            for item in cases {
                let body = ModernHTTPPost(method: "tools/call", params: ["name": name, "arguments": ["label": item.label]])
                let fields = item.fields.map { ("Mcp-Param-Label", "\t  \($0) \t") }
                let reply = try await HTTPReply(exchange(port, body.wire(port: port, fields: fields)))
                #expect(reply.status == (item.accepted ? 200 : 400), Comment(rawValue: String(describing: item)))
                if item.accepted && reply.status == 200 {
                    #expect(try firstText(reply) == item.label)
                } else if !item.accepted {
                    try reply.checkError(-32020, id: 17)
                }
            }
            #expect(calls.current == [plain, spaced])
        }
    }

    @Test func explicitNullToolArgumentsFailBeforeUnaryOrStreamingDispatch() async throws {
        let core = modernServer()
        let calls = Observation(0)
        let name = "empty-arguments"
        try core.register(tool: ToolDefinition(name: name)) { arguments, _ in
            calls.update { $0 += 1 }
            return .text(arguments.isEmpty ? "empty" : "nonempty")
        }

        try await withHTTPServer(core) { port, _ in
            for (id, meta) in [(41, [:]), (42, ["progressToken": "null-arguments"])] as [(Int, [String: Any])] {
                let request = ModernHTTPPost(method: "tools/call", id: id, params: ["name": name, "arguments": NSNull()], meta: meta)
                let reply = try await HTTPReply(exchange(port, request.wire(port: port)))
                #expect(reply.status == 200, "request \(id)")
                let isJSON = reply.headers["content-type"]?.lowercased().hasPrefix("application/json") == true
                #expect(isJSON, "request \(id)")
                if isJSON {
                    try reply.checkError(-32602, id: id)
                }
                #expect(calls.current == 0, "request \(id)")
            }

            for (id, params) in [(43, ["name": name]), (44, ["name": name, "arguments": [String: String]()])] as [(Int, [String: Any])] {
                let request = ModernHTTPPost(method: "tools/call", id: id, params: params)
                let reply = try await HTTPReply(exchange(port, request.wire(port: port)))
                #expect(try firstText(reply, id: id) == "empty")
            }
            #expect(calls.current == 2)
        }
    }
}
