import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient

private struct FixtureFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func check(_ condition: Bool, _ message: String) throws {
    guard condition else { throw FixtureFailure(message) }
}

private let requestOptions = ClientRequestOptions(timeout: .seconds(5))

private func checkTool(
    _ client: Client, _ name: String, arguments: JSONObject = [:], text: String
) async throws {
    let result = try await client.callTool(name, arguments: arguments, options: requestOptions)
    try check(result.value.isError == false, "Tool \(name) reported an error")
    try check(result.value.content == [.text(text)], "Unexpected result from \(name): \(result.raw)")
}

private actor MRTRProbe {
    var client: Client?

    func use(_ client: Client?) { self.client = client }

    func checkSibling() async throws {
        guard let client else { throw FixtureFailure("No client for the concurrent MRTR check") }
        try await checkTool(client, "test_mrtr_unrelated", text: "unrelated-ok")
    }
}

private enum BackgroundInteropObservation: Sendable {
    case background(ContinuousClock.Instant)
    case foreground(ContinuousClock.Instant)
}

private func exerciseRMCPBackground(_ client: Client, names: Set<String>) async throws {
    try check(names.isSuperset(of: ["trigger", "foreground"]), "RMCP background tools missing")
    let handle = try await client.backgroundEvents(readyBy: .now + .seconds(5))
    do {
        try await checkTool(client, "trigger", text: "scheduled")
        try await withThrowingTaskGroup(of: BackgroundInteropObservation.self) { group in
            group.addTask {
                var iterator = handle.makeAsyncIterator()
                guard let event = try await iterator.next() else {
                    throw FixtureFailure("Standalone GET ended before the RMCP notification")
                }
                try check(event.method == "notifications/tools/list_changed" && event.params.isEmpty,
                          "Unexpected standalone GET event: \(event)")
                return .background(.now)
            }
            group.addTask {
                try await checkTool(client, "foreground", text: "foreground complete")
                return .foreground(.now)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw FixtureFailure("Timed out waiting for standalone GET and the foreground POST")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let second = try await group.next(),
                  case let .background(eventTime) = first,
                  case let .foreground(responseTime) = second, eventTime < responseTime else {
                throw FixtureFailure("The standalone GET notification did not arrive before the foreground POST completed")
            }
        }
    } catch {
        await handle.cancel()
        throw error
    }
    await handle.cancel()
}

private func exerciseElicitationDefaults(_ client: Client) async throws {
    // This mock sends server-initiated elicitation on the standalone GET stream.
    // Wait for the server to establish that channel before discovery.
    let background = try await client.backgroundEvents(readyBy: .now + .seconds(5))
    do {
        let tools = try await client.listTools(options: requestOptions)
        let names = Set(tools.value.items.map(\.name))
        try check(names.contains("test_client_elicitation_defaults"), "Missing elicitation defaults tool")
        let result = try await client.callTool("test_client_elicitation_defaults", options: requestOptions)
        try check(!result.value.isError, "Elicitation defaults tool reported an error")
        guard result.value.content.count == 1, case let .text(text, _, _) = result.value.content[0],
              text.hasPrefix("Elicitation completed: ") else {
            throw FixtureFailure("Unexpected elicitation defaults tool response")
        }
        let accepted = try JSON.parse(String(text.dropFirst("Elicitation completed: ".count)))
        try check(accepted == ["name": "John Doe", "age": 30, "score": 95.5,
                               "status": "active", "verified": true],
                  "Elicitation form defaults were not returned unchanged")
    } catch {
        await background.cancel()
        throw error
    }
    await background.cancel()
}

private func exercise(_ scenario: String, client: Client, context: String?) async throws {
    if scenario == "initialize" { return }
    if scenario == "elicitation-sep1034-client-defaults" {
        try await exerciseElicitationDefaults(client)
        return
    }
    let tools = try await client.listTools(options: requestOptions)
    let names = Set(tools.value.items.map(\.name))
    switch scenario {
    case "request-metadata":
        try check(names.isEmpty, "Unexpected tools in request metadata scenario")
        if client.protocolVersion.rawValue == "2026-07-28" {
            // The metadata mock sends a complete result without prompt messages.
            do {
                _ = try await client.getPrompt("metadata_probe", options: requestOptions)
                throw FixtureFailure("Metadata probe returned a valid prompt result")
            } catch ClientResponseError.invalidResult(method: "prompts/get", error: let error)
                where error.path == ["messages"] && error.reason == "missing required field" {}
        }
    case "json-schema-2020-12-preservation":
        guard let focal = tools.value.items.first(where: { $0.name == "json_schema_2020_12_tool" }) else {
            throw FixtureFailure("Missing focal JSON Schema tool")
        }
        try check(names.contains("json_schema_echo"), "Missing JSON Schema echo tool")
        try check(focal.inputSchema["$schema"]?.stringValue == "https://json-schema.org/draft/2020-12/schema",
                  "JSON Schema dialect was not preserved")
        try check(focal.inputSchema["$defs"]?["address"]?.objectValue != nil,
                  "JSON Schema definitions were not preserved")
        try check(focal.inputSchema["additionalProperties"] == false,
                  "JSON Schema additionalProperties was not preserved")
        try await checkTool(client, "json_schema_echo", arguments: ["schema": .object(focal.inputSchema)], text: "echoed")
    case "tools_call":
        try check(names.contains("add_numbers"), "Missing add_numbers")
        try await checkTool(client, "add_numbers", arguments: ["a": 3, "b": 5], text: "The sum of 3 and 5 is 8")
    case "sse-retry":
        try check(names.contains("test_reconnection"), "Missing test_reconnection")
        try await checkTool(client, "test_reconnection", text: "Reconnection test completed successfully")
    case "http-standard-headers":
        for name in ["test_headers", "my-hyphenated-tool"] {
            try check(names.contains(name), "Missing \(name)")
            try await checkTool(client, name, text: "Headers test completed")
        }
        let resources = try await client.listResources(options: requestOptions)
        try check(resources.value.items.count == 2, "Missing resource listings")
        for resource in resources.value.items {
            _ = try await client.readResource(resource.uri, options: requestOptions)
        }
        let prompts = try await client.listPrompts(options: requestOptions)
        try check(prompts.value.items.map(\.name) == ["test_prompt"], "Missing test_prompt")
        _ = try await client.getPrompt("test_prompt", options: requestOptions)
    case "http-custom-headers":
        guard let context, let calls = try JSON.parse(context)["toolCalls"]?.arrayValue else {
            throw FixtureFailure("Missing Conformance toolCalls context")
        }
        try check(calls.count == 2, "Expected two custom-header calls")
        for call in calls {
            guard let name = call["name"]?.stringValue, let args = call["arguments"]?.objectValue else {
                throw FixtureFailure("Invalid Conformance toolCalls context")
            }
            try check(names.contains(name), "Missing \(name)")
            try await checkTool(client, name, arguments: args, text: "Custom headers test completed")
        }
    case "http-invalid-tool-headers":
        try check(names == ["valid_tool"], "Invalid headers leaked into typed tools")
        let rawNames = tools.raw["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue }
        try check(rawNames == ["valid_tool"], "Invalid headers leaked into raw tools")
        try await checkTool(client, "valid_tool", arguments: ["region": "us-west1"], text: "Tool call received")
        do {
            _ = try await client.callTool("invalid_empty_header", arguments: ["value": "local rejection"], options: requestOptions)
            throw FixtureFailure("Invalid tool call succeeded")
        } catch ClientError.httpPreparationFailed(reason: .unavailableTool, delivery: .notSent) {}
    case "json-schema-ref-no-deref":
        try check(names.isEmpty, "Tool with unresolved network reference was retained")
    case "sep-2322-client-request-state":
        for (name, result) in [
            ("test_mrtr_echo_state", "echo-state-ok"),
            ("test_mrtr_no_state", "no-state-ok"),
        ] {
            try check(names.contains(name), "Missing \(name)")
            try await checkTool(client, name, text: result)
        }
        do {
            _ = try await client.callTool("test_mrtr_no_result_type", options: requestOptions)
            throw FixtureFailure("Modern response without resultType was accepted")
        } catch ClientResponseError.invalidResult(method: "tools/call", error: _) {}
    case "rmcp-legacy-background":
        try await exerciseRMCPBackground(client, names: names)
    case "rmcp", "rmcp-legacy", "rmcp-legacy-stateful":
        try check(names.isSuperset(of: ["say_hello", "echo"]), "RMCP tools missing")
        try await checkTool(client, "say_hello", text: "hello")
        try await checkTool(client, "echo", arguments: ["value": "Limb HTTP"], text: #"{"value":"Limb HTTP"}"#)
        if scenario == "rmcp-legacy-stateful" {
            try check(names.isSuperset(of: ["increment", "get_value"]), "RMCP counter tools missing")
            try await checkTool(client, "increment", text: "1")
            try await checkTool(client, "get_value", text: "1")
        }
    default:
        throw FixtureFailure("Unknown HTTP client scenario \(scenario)")
    }
}

func reportNegotiation(scenario: String, requested: String, client: Client) throws {
    let evidence: [String: String] = [
        "kind": "limb-client-negotiation", "scenario": scenario,
        "requestedProtocolVersion": requested, "actualProtocolVersion": client.protocolVersion.rawValue,
    ]
    let data = try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

private let env = ProcessInfo.processInfo.environment
guard let scenario = env["MCP_CONFORMANCE_SCENARIO"] ?? CommandLine.arguments.dropFirst().dropLast().first,
      let address = CommandLine.arguments.dropFirst().last, let url = URL(string: address) else {
    throw FixtureFailure("Usage: LimbHTTPClientConformance (rmcp|rmcp-legacy|rmcp-legacy-stateful|rmcp-legacy-background) <server-url> or MCP_CONFORMANCE_SCENARIO=<scenario> LimbHTTPClientConformance <server-url>")
}
let expectedVersion = env["MCP_CONFORMANCE_PROTOCOL_VERSION"]
    ?? (["rmcp-legacy", "rmcp-legacy-stateful", "rmcp-legacy-background", "sse-retry"].contains(scenario) ? "2025-11-25" : "2026-07-28")
try check(["2025-03-26", "2025-06-18", "2025-11-25", "2026-07-28"].contains(expectedVersion), "Unsupported fixture protocol version")

private let probe = MRTRProbe()
let handler: ClientInputHandlers
switch scenario {
case "request-metadata" where expectedVersion == "2026-07-28":
    handler = .init(
        elicitForm: { _, _ in .init(action: .decline) },
        sample: { _, _ in
            .init(role: .assistant, content: ["type": "text", "text": "Fixture response"],
                  model: "fixture", stopReason: "endTurn")
        },
        roots: { _ in [.init(uri: "file:///fixture", name: "Fixture")] }
    )
case "sep-2322-client-request-state":
    handler = .init(elicitForm: { _, _ in
        try await probe.checkSibling()
        return .init(action: .accept, content: ["confirmed": true])
    })
case "elicitation-sep1034-client-defaults":
    handler = .init(elicitForm: { request, _ in
        guard case let .form(schema) = request.mode,
              let properties = schema["properties"]?.objectValue else {
            throw FixtureFailure("Missing elicitation form properties")
        }
        var defaults: JSONObject = [:]
        for (name, schema) in properties {
            if let value = schema["default"] { defaults[name] = value }
        }
        try check(defaults.count == properties.count, "Fixture form field has no default")
        return .init(action: .accept, content: defaults)
    })
default:
    handler = .init()
}
let useLegacy = expectedVersion != "2026-07-28"
if scenario.hasPrefix("auth/") {
    do {
        try await runOAuthConformance()
        print("Completed \(scenario)")
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("OAuth conformance fixture failed\n".utf8))
        exit(1)
    }
}
let client = try await Client.connect(http: .init(url), options: .init(
    timeout: .seconds(5), inputHandlers: handler,
    legacyVersion: useLegacy ? ProtocolVersion(rawValue: expectedVersion) : nil
))
await probe.use(client)
do {
    try reportNegotiation(scenario: scenario, requested: expectedVersion, client: client)
    try check(client.protocolVersion.rawValue == expectedVersion, "Unexpected negotiated version")
    try await exercise(scenario, client: client, context: env["MCP_CONFORMANCE_CONTEXT"])
} catch {
    await probe.use(nil)
    await client.close()
    throw error
}
await probe.use(nil)
await client.close()
print("Completed \(scenario)")
