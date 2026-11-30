import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer

@main
enum LoopbackExample {
    static func main() async throws {
        var configuration = ServerConfiguration(info: Implementation(name: "limb-http-example", version: "1.0"))
        configuration.supportedVersions = [.v2026_07_28]
        configuration.budgets = .network
        let server = Server(configuration: configuration)
        try server.register(tool: ToolDefinition(
            name: "echo", description: "Returns the supplied text.",
            inputSchema: [
                "type": "object",
                "properties": ["text": ["type": "string"]],
                "required": ["text"],
            ]
        )) { arguments, _ in
            .text(try arguments.required("text"))
        }

        try server.register(tool: ToolDefinition(
            name: "count", description: "Counts with progress and supports cancellation by closing the stream.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "steps": ["type": "integer", "minimum": 1, "maximum": 10],
                    "delayMs": ["type": "integer", "minimum": 0, "maximum": 5_000],
                ],
                "required": ["steps"],
            ]
        )) { arguments, context in
            let steps: Int = try arguments.required("steps")
            let delayMs: Int = try arguments.optional("delayMs") ?? 150
            context.log(.debug, "count started")
            for step in 1...steps {
                try Task.checkCancellation()
                context.progress(Double(step), total: Double(steps))
                try await Task.sleep(for: .milliseconds(delayMs))
            }
            context.log(.info, "count finished")
            return .text("counted \(steps)")
        }

        let counter = Counter()
        let counterURI = "demo://counter"
        try server.register(resource: ResourceDefinition(uri: counterURI, name: "Counter", mimeType: "text/plain")) { request, _ in
            [.text(uri: request.uri, mimeType: "text/plain", text: String(await counter.value))]
        }
        try server.register(tool: ToolDefinition(
            name: "increment-counter", description: "Increments the demo resource and publishes an update.",
            inputSchema: ["type": "object", "additionalProperties": false]
        )) { [weak server] _, _ in
            let value = await counter.increment()
            server?.notifyResourceUpdated(uri: counterURI)
            return .text(String(value))
        }

        try server.register(tool: ToolDefinition(
            name: "workspace-roots", description: "Requests client roots and returns their URIs.",
            inputSchema: ["type": "object", "additionalProperties": false]
        )) { _, context in
            let roots = try await context.roots("workspace")
            return .text(roots.map(\.uri).joined(separator: "\n"))
        }

        try server.register(tool: ToolDefinition(
            name: "mirror-text", description: "Returns the text also mirrored in Mcp-Param-Echo-Text.",
            inputSchema: [
                "type": "object",
                "properties": ["text": ["type": "string", "x-mcp-header": "Echo-Text"]],
                "required": ["text"],
            ]
        )) { arguments, _ in
            .text(try arguments.required("text"))
        }

        let listener = try HTTPServer(server: server)
        let port = try await listener.start()
        FileHandle.standardOutput.write(Data("http://127.0.0.1:\(port)/mcp\n".utf8))
        while readLine() != nil {}
        await listener.stop()
    }
}

private actor Counter {
    private(set) var value = 0

    func increment() -> Int {
        value += 1
        return value
    }
}
