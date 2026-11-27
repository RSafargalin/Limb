import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

@Suite(.serialized) struct HTTPAuthorityContractTests {
    @Test func absoluteTargetAuthorityIsIndependentOfHostAndOriginAndRawPathIsExact() async throws {
        let core = modernServer()
        let calls = Observation(0)
        let origin = "https://allowed.example"
        let path = "/m%63p"
        try core.register(tool: ToolDefinition(name: "authority")) { _, _ in
            calls.update { $0 += 1 }
            return .text("accepted")
        }
        try await withHTTPServer(core, configuration: .init(path: path, allowedOrigins: [origin])) { port, _ in
            let request = MCPPost(method: "tools/call", name: "authority")
            let absolute = "http://127.0.0.1:\(port)\(path)"
            let local = "127.0.0.1:\(port)"
            let unrelated = "example.test:1234"
            let wrongPort: UInt16 = port == UInt16.max ? port - 1 : port + 1
            let originField = [("Origin", origin)]
            let forwarded = [("X-Forwarded-Host", local), ("Forwarded", "host=\(local)")]
            let valid: [(target: String, host: String, fields: [(String, String)])] = [
                (path, local, []),
                (path + "?", local, originField),
                (path + "?name=value%2F", local, []),
                (absolute, unrelated, []),
                (absolute + "?name=/elsewhere", unrelated, originField),
                (absolute + "?", "elsewhere", []),
            ]
            for item in valid {
                let reply = try await HTTPReply(exchange(port, request.wire(port: port, path: item.target, host: item.host, fields: item.fields)))
                #expect(try firstText(reply) == "accepted", Comment(rawValue: item.target))
            }
            #expect(calls.current == valid.count)

            var rejected: [(label: String, expected: Int, target: String, host: String, fields: [(String, String)])] = [
                ("decoded path", 404, "/mcp", local, []),
                ("dot segments", 404, "/else/..\(path)", local, []),
                ("empty absolute path on non-root endpoint", 404, "http://\(local)?q=1", unrelated, []),
                ("invalid path escape", 400, "/m%6", local, []),
                ("invalid query escape", 400, path + "?v=%XY", local, []),
                ("origin-form Host policy", 400, path, unrelated, forwarded),
                ("malformed absolute Host", 400, absolute, "invalid host", []),
                ("empty absolute Host", 400, absolute, "", []),
                ("duplicate absolute Host", 400, absolute, local, [("hOst", local)]),
                ("untrusted absolute authority", 400, "http://example.test:\(port)\(path)", local, forwarded),
                ("absolute wrong port", 400, "http://127.0.0.1:\(wrongPort)\(path)", local, []),
                ("IPv6 authority", 400, "http://[::1]:\(port)\(path)", local, []),
                ("userinfo", 400, "http://user@\(local)\(path)", local, []),
                ("fragment", 400, absolute + "#fragment", local, []),
                ("unsupported scheme", 400, "https://\(local)\(path)", local, []),
                ("authority form", 400, local, local, []),
                ("unapproved Origin", 403, absolute, unrelated, [("Origin", "https://wrong.example")]),
            ]
            if port != 80 {
                rejected.append(("implicit port", 400, "http://127.0.0.1\(path)", local, []))
            }
            for item in rejected {
                let reply = try await HTTPReply(exchange(port, request.wire(port: port, path: item.target, host: item.host, fields: item.fields)))
                #expect(reply.status == item.expected, Comment(rawValue: item.label))
                #expect(calls.current == valid.count, Comment(rawValue: item.label))
            }

            let noHost = request.wire(port: port, path: absolute).replacingOccurrences(of: "Host: \(local)\r\n", with: "")
            let invalid = try await HTTPReply(exchange(port, noHost))
            #expect(invalid.status == 400)
            #expect(calls.current == valid.count)
        }
    }

    @Test func absoluteFormRequiresASyntacticallyValidASCIIHostEvenWhenItUsesTargetAuthority() async throws {
        let core = modernServer()
        let calls = Observation(0)
        try core.register(tool: ToolDefinition(name: "host-syntax")) { _, _ in
            calls.update { $0 += 1 }
            return .text("accepted")
        }
        try await withHTTPServer(core) { port, _ in
            let request = MCPPost(method: "tools/call", name: "host-syntax")
            let target = "http://127.0.0.1:\(port)/mcp"

            let ascii = request.wire(port: port, path: target, host: "[v1.fixture]:\(port)")
            let accepted = try await HTTPReply(exchange(port, ascii))
            #expect(try firstText(accepted) == "accepted")
            #expect(calls.current == 1)

            let combiningMark = request.wire(port: port, path: target, host: "[v\u{0301}1.fixture]:\(port)")
            let rejected = try await HTTPReply(exchange(port, combiningMark))
            #expect(rejected.status == 400)
            #expect(calls.current == 1)
        }
    }

    @Test func absoluteTargetWithoutPathRoutesToRoot() async throws {
        try await withHTTPServer(modernServer(), configuration: .init(path: "/")) { port, _ in
            let request = MCPPost(method: "server/discover")
            for target in ["http://127.0.0.1:\(port)", "http://127.0.0.1:\(port)?q=1"] {
                let reply = try await HTTPReply(exchange(port, request.wire(port: port, path: target)))
                #expect(try isSuccessfulDiscovery(reply))
            }
        }
    }
}

@Test func removedPingReturnsMethodNotFoundForModernHTTP() async throws {
    try await withHTTPServer(modernServer()) { port, _ in
        let request = MCPPost(method: "ping", id: 71)
        let reply = try await post(port, request)
        #expect(reply.status == 404)
        try reply.checkError(-32601, id: 71)
    }
}
