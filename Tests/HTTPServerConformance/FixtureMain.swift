import Foundation
import LimbCore
import LimbServer
import LimbHTTPServer

private actor ReconnectionGate {
    private let commands = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var waiting = false

    nonisolated func finishReconnection() {
        commands.continuation.yield(())
    }

    nonisolated func close() {
        commands.continuation.finish()
    }

    func waitForCommand() async throws -> Bool {
        guard !waiting else { return false }
        waiting = true
        defer { waiting = false }
        var iterator = commands.stream.makeAsyncIterator()
        let receivedCommand = await iterator.next() != nil
        try Task.checkCancellation()
        return receivedCommand
    }
}

@main enum Main {
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { fatalError("LimbHTTPServerConformance <revision>") }
        let version = ProtocolVersion(rawValue: CommandLine.arguments[1])
        let enableSSEPolling = version == .v2025_11_25
            && ProcessInfo.processInfo.environment["LIMB_CONFORMANCE_SSE_POLLING"] == "1"
        let reconnectionGate = enableSSEPolling ? ReconnectionGate() : nil
        let requestedPort: UInt16
        if let value = ProcessInfo.processInfo.environment["LIMB_CONFORMANCE_PORT"] {
            guard value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let port = UInt16(value), port != 0 else {
                FileHandle.standardError.write(Data("LIMB_CONFORMANCE_PORT must be a decimal port from 1 to 65535.\n".utf8))
                exit(1)
            }
            requestedPort = port
        } else {
            requestedPort = 0
        }

        var config = ServerConfiguration(info: .init(name: "LimbHTTPServerConformance", version: "1"))
        config.supportedVersions = [version]
        config.budgets = .network
        let server = Server(configuration: config)

        if let reconnectionGate {
            try server.register(tool: ToolDefinition(
                name: "test_reconnection",
                description: "Wait for the conformance driver to finish the reconnection test.",
                inputSchema: ["type": "object"]
            )) { _, _ in
                guard try await reconnectionGate.waitForCommand() else {
                    return .error("No reconnection command is available.")
                }
                return .text("Reconnection test completed successfully")
            }
        }

        if version == .v2026_07_28 {
            // The header validation runner calls the first listed tool with empty arguments.
            try server.register(tool: ToolDefinition(
                name: "test_header_validation",
                description: "Return the optional text mirrored in Mcp-Param-Text.",
                inputSchema: [
                    "type": "object", "properties": ["text": ["type": "string", "x-mcp-header": "Text"]],
                ]
            )) { args, _ in
                .text(args["text"]?.stringValue ?? "No text was supplied.")
            }
        }

        try server.register(tool: ToolDefinition(
            name: "echo",
            description: "Return the supplied text.",
            inputSchema: [
                "type": "object", "properties": ["text": ["type": "string"]], "required": ["text"],
            ]
        )) { args, _ in
            .text(try args.required("text"))
        }

        // The official server-stateless scenario calls these diagnostic tools by name.
        try server.register(tool: ToolDefinition(
            name: "test_missing_capability",
            description: "Ask the client for a sampled response."
        )) { _, context in
            let result = try await context.sample(
                "sample",
                SamplingRequest(prompt: "Name a color.", maxTokens: 20)
            )
            return .text(result.text ?? "The sampled response contained no text.")
        }

        try server.register(tool: ToolDefinition(
            name: "test_streaming_elicitation",
            description: "Report progress when requested, then ask the client for a name."
        )) { _, context in
            context.progress(1, total: 2, message: "Requesting a name.")
            let answer = try await context.elicit(
                "name",
                message: "What name should the fixture use?",
                schema: [
                    "type": "object", "properties": ["name": ["type": "string"]], "required": ["name"],
                ]
            )
            guard answer.action == .accept, let name = answer.content?["name"]?.stringValue else {
                return .text("No name was provided.")
            }
            context.progress(2, total: 2, message: "Received a name.")
            return .text("Hello, \(name)!")
        }

        try server.register(tool: ToolDefinition(
            name: "test_logging_tool",
            description: "Attempt to emit a request-scoped log message."
        )) { _, context in
            context.log(.error, "Diagnostic log message", logger: "conformance-fixture")
            return .text("Logging probe completed.")
        }

        try server.register(tool: ToolDefinition(
            name: "test_trigger_tool_change",
            description: "Register a new tool so listeners can observe a tool list change."
        )) { [weak server] _, _ in
            guard let server else { return .error("The fixture server is unavailable.") }
            let name = "diagnostic_" + UUID().uuidString.lowercased()
            try server.register(tool: ToolDefinition(name: name, description: "Return the diagnostic tool name.")) { _, _ in
                .text(name)
            }
            return .text(name)
        }

        try registerConformanceFeatures(on: server)

        // Legacy progress, logging and reverse requests travel on the POST SSE stream.
        var httpConfig = HTTPServerConfiguration(enableLegacyPostSSE: true)
        httpConfig.enableLegacyBackgroundSSE = version == .v2025_06_18 || version == .v2025_11_25
        httpConfig.enableLegacyReplay = enableSSEPolling
        if requestedPort != 0 {
            httpConfig.allowedOrigins = ["http://127.0.0.1:\(requestedPort)"]
        }
        let listener = try HTTPServer(server: server, configuration: httpConfig)
        let port = try await listener.start(port: requestedPort)
        FileHandle.standardOutput.write(Data("http://127.0.0.1:\(port)/mcp\n".utf8))
        while let line = readLine() {
            if line == "finish-reconnection" {
                reconnectionGate?.finishReconnection()
            }
        }
        reconnectionGate?.close()
        await listener.stop()
    }
}
