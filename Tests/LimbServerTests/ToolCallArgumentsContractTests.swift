import Limb
import Testing

struct ToolCallArgumentsContractTests {
    @Test(arguments: [ProtocolVersion.v2026_07_28, .v2025_11_25, .v2025_06_18, .v2025_03_26])
    func explicitNullToolArgumentsAreRevisionSpecific(_ version: ProtocolVersion) async throws {
        let modern = version == .v2026_07_28
        let server = independentConcurrencyServer { $0.supportedVersions = [version] }
        let calls = IndependentConcurrencyBox(0)
        try server.register(tool: ToolDefinition(name: "empty-arguments")) { arguments, _ in
            calls.update { $0 += 1 }
            return .text(arguments.isEmpty ? "empty" : "nonempty")
        }
        let wire = IndependentConcurrencyWire(server, modern: modern)
        if !modern {
            let initialized = try await wire.initialize(version: version)
            try #require(initialized["result"]?["protocolVersion"] == .string(version.rawValue))
        }

        let null = try await wire.request("tools/call", ["name": "empty-arguments", "arguments": .null])
        if modern {
            #expect(null.independentConcurrencyErrorCode == -32602)
            #expect(null["result"] == nil)
            #expect(calls.value == 0)
        } else {
            #expect(null["error"] == nil)
            #expect(null.independentConcurrencyText == "empty")
            #expect(calls.value == 1)
        }

        let malformed = try await wire.request("tools/call", ["name": "empty-arguments", "arguments": []])
        #expect(malformed.independentConcurrencyErrorCode == -32602)
        #expect(malformed["result"] == nil)
        #expect(calls.value == (modern ? 0 : 1))

        for params: JSONObject in [["name": "empty-arguments"], ["name": "empty-arguments", "arguments": [:]]] {
            let reply = try await wire.request("tools/call", params)
            #expect(reply["error"] == nil)
            #expect(reply.independentConcurrencyText == "empty")
        }
        #expect(calls.value == (modern ? 2 : 3))
        await wire.connection.close(graceSeconds: 0)
    }
}
