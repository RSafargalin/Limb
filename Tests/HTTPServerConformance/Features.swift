import Foundation
import LimbCore
import LimbServer

// Offline assets: one pixel PNG and one PCM silence sample in a WAV container.
private let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX1sAAAAASUVORK5CYII=")!
private let wav = Data(base64Encoded: "UklGRiYAAABXQVZFZm10IBAAAAABAAEAQB8AAEAfAAABAAgAZGF0YQIAAACAgA==")!
private let nameForm: JSONObject = ["type": "object", "properties": ["name": ["type": "string"]], "required": ["name"]]

func registerConformanceFeatures(on server: Server) throws {
    let image = ContentBlock.image(bytes: png, mimeType: "image/png")
    let embedded = ContentBlock.resource(.text(uri: "test://embedded-resource", mimeType: "text/plain", text: "This is an embedded resource content."))
    let results: [(String, ToolResult)] = [
        ("test_simple_text", .text("This is a simple text response for testing.")),
        ("test_image_content", ToolResult(content: [image])),
        ("test_audio_content", ToolResult(content: [.audio(bytes: wav, mimeType: "audio/wav")])),
        ("test_embedded_resource", ToolResult(content: [embedded])),
        ("test_multiple_content_types", ToolResult(content: [.text("Multiple content types test:"), image, embedded])),
        ("test_error_handling", .error("This tool intentionally returns an error for testing")),
    ]
    for (name, result) in results {
        try server.register(tool: ToolDefinition(name: name, description: "Return fixed offline conformance content.")) { _, _ in result }
    }
    try server.register(tool: ToolDefinition(name: "json_schema_2020_12_tool", description: "Preserve JSON Schema 2020-12 vocabulary.", inputSchema: [
        "$schema": "https://json-schema.org/draft/2020-12/schema", "type": "object",
        "$defs": ["address": ["$anchor": "addressDef", "type": "object", "properties": ["street": ["type": "string"], "city": ["type": "string"]]]],
        "properties": ["name": ["type": "string"], "address": ["$ref": "#/$defs/address"], "contactMethod": ["type": "string", "enum": ["phone", "email"]], "phone": ["type": "string"], "email": ["type": "string"]],
        "allOf": [["anyOf": [["required": ["phone"]], ["required": ["email"]]]]],
        "if": ["properties": ["contactMethod": ["const": "phone"]], "required": ["contactMethod"]],
        "then": ["required": ["phone"]], "else": ["required": ["email"]], "additionalProperties": false,
    ])) { _, _ in .text("Schema arguments accepted.") }
    try server.register(tool: ToolDefinition(name: "test_structured_content", description: "Return structured content.", outputSchema: ["type": "object", "properties": ["value": ["type": "integer"]], "required": ["value"]])) { _, _ in
        .structured(["value": 123])
    }
    try server.register(tool: ToolDefinition(name: "test_tool_with_progress", description: "Report three progress updates.")) { _, context in
        for progress in [0.0, 50.0, 100.0] {
            context.progress(progress, total: 100)
            try await Task.sleep(for: .milliseconds(50))
        }
        return .text("Progress completed.")
    }
    try server.register(tool: ToolDefinition(name: "test_tool_with_logging", description: "Emit three informational log messages.")) { _, context in
        for message in ["Tool execution started", "Tool processing data", "Tool execution completed"] {
            context.log(.info, .string(message))
            try await Task.sleep(for: .milliseconds(50))
        }
        return .text("Logging completed.")
    }
    try server.register(tool: ToolDefinition(name: "test_sampling", description: "Sample the client's model.", inputSchema: ["type": "object", "properties": ["prompt": ["type": "string"]], "required": ["prompt"]])) { args, context in
        let response = try await context.sample("sample", SamplingRequest(prompt: try args.required("prompt"), maxTokens: 100))
        return .text("LLM response: \(response.text ?? "")")
    }
    try server.register(tool: ToolDefinition(name: "test_elicitation", description: "Request user information.", inputSchema: ["type": "object", "properties": ["message": ["type": "string"]], "required": ["message"]])) { args, context in
        let response = try await context.elicit("user_info", message: try args.required("message"), schema: ["type": "object", "properties": ["username": ["type": "string"], "email": ["type": "string"]], "required": ["username", "email"]])
        return .text("User response: \(response.action)")
    }
    try server.register(resource: ResourceDefinition(uri: "test://static-text", name: "Static text", description: "Offline text resource", mimeType: "text/plain")) { request, _ in
        [.text(uri: request.uri, mimeType: "text/plain", text: "This is the content of the static text resource.")]
    }
    try server.register(resource: ResourceDefinition(uri: "test://static-binary", name: "Static binary", description: "Offline PNG resource", mimeType: "image/png")) { request, _ in
        [.blob(uri: request.uri, mimeType: "image/png", bytes: png)]
    }
    try server.register(resource: ResourceDefinition(uri: "test://watched-resource", name: "Watched resource", description: "Subscription target", mimeType: "text/plain")) { request, _ in
        [.text(uri: request.uri, mimeType: "text/plain", text: "Watched resource")]
    }
    try server.register(resourceTemplate: ResourceTemplateDefinition(uriTemplate: "test://template/{id}/data", name: "Template", description: "Return the requested URI", mimeType: "text/plain")) { request, _ in
        [.text(uri: request.uri, mimeType: "text/plain", text: "Data for \(request.uri)")]
    }
    for name in ["test_simple_prompt", "test_prompt"] {
        try server.register(prompt: PromptDefinition(name: name, description: "Simple prompt")) { _, _ in PromptResult(messages: [.user("This is a simple prompt for testing.")]) }
    }
    try server.register(prompt: PromptDefinition(name: "test_prompt_with_arguments", description: "Parameterized prompt", arguments: [PromptArgument(name: "arg1", required: true), PromptArgument(name: "arg2", required: true)]), complete: { _, _ in CompletionResult(values: ["test", "testing"]) }) { args, _ in
        PromptResult(messages: [.user("Prompt with arguments: arg1='\(args["arg1"] ?? "")', arg2='\(args["arg2"] ?? "")'")])
    }
    try server.register(prompt: PromptDefinition(name: "test_prompt_with_image", description: "Image prompt")) { _, _ in PromptResult(messages: [PromptMessage(role: .user, content: image)]) }
    try server.register(prompt: PromptDefinition(name: "test_prompt_with_embedded_resource", description: "Resource prompt", arguments: [PromptArgument(name: "resourceUri", required: true)])) { args, _ in
        PromptResult(messages: [PromptMessage(role: .user, content: .resource(.text(uri: args["resourceUri"] ?? "test://example-resource", mimeType: "text/plain", text: "Embedded resource content for testing."))), .user("Please process the embedded resource above.")])
    }
    try server.register(tool: ToolDefinition(name: "test_trigger_prompt_change", description: "Register a prompt.")) { [weak server] _, _ in
        guard let server else { return .error("The fixture server is unavailable.") }
        let name = "diagnostic_" + UUID().uuidString.lowercased()
        try server.register(prompt: PromptDefinition(name: name, description: "Dynamic prompt")) { _, _ in PromptResult(messages: [.user("Dynamic prompt")]) }
        return .text(name)
    }
    let forms: [(String, JSONObject)] = [
        ("test_elicitation_sep1034_defaults", ["type": "object", "properties": [
            "name": ["type": "string", "default": "John Doe"], "age": ["type": "integer", "default": 30],
            "score": ["type": "number", "default": 95.5], "status": ["type": "string", "enum": ["active", "inactive", "pending"], "default": "active"],
            "verified": ["type": "boolean", "default": true],
        ]]),
        ("test_elicitation_sep1330_enums", ["type": "object", "properties": [
            "untitledSingle": ["type": "string", "enum": ["option1", "option2", "option3"]],
            "titledSingle": ["type": "string", "oneOf": [["const": "value1", "title": "First Option"], ["const": "value2", "title": "Second Option"]]],
            "legacyEnum": ["type": "string", "enum": ["opt1", "opt2", "opt3"], "enumNames": ["Option One", "Option Two", "Option Three"]],
            "untitledMulti": ["type": "array", "items": ["type": "string", "enum": ["option1", "option2", "option3"]]],
            "titledMulti": ["type": "array", "items": ["anyOf": [["const": "value1", "title": "First Choice"], ["const": "value2", "title": "Second Choice"]]]],
        ]]),
    ]
    for (name, schema) in forms {
        try server.register(tool: ToolDefinition(name: name, description: "Request a form with published conformance schema fields.")) { _, context in
            let answer = try await context.elicit("form", message: "Please complete the test form.", schema: schema)
            return .text("Elicitation completed: action=\(answer.action)")
        }
    }
    try registerInputFeatures(on: server)
}

private func registerInputFeatures(on server: Server) throws {
    for name in ["test_input_required_result_elicitation", "test_input_required_result_tampered_state"] {
        try server.register(tool: ToolDefinition(name: name, description: "Request a name through the SDK input API.")) { _, context in
            let response = try await context.elicit("user_name", message: "What is your name?", schema: nameForm)
            return .text("Hello, \(response.content?["name"]?.stringValue ?? "guest")!")
        }
    }
    for name in ["test_input_required_result_sampling", "test_input_required_result_capabilities"] {
        try server.register(tool: ToolDefinition(name: name, description: "Request model input through the SDK.")) { _, context in
            let response = try await context.sample("capital_question", SamplingRequest(prompt: "What is the capital of France?", maxTokens: 100))
            return .text(response.text ?? "Sampling completed.")
        }
    }
    try server.register(tool: ToolDefinition(name: "test_input_required_result_list_roots", description: "Request workspace roots.")) { _, context in
        .text("Roots: \(try await context.roots("workspace_roots").count)")
    }
    try server.register(tool: ToolDefinition(name: "test_input_required_result_request_state", description: "Request confirmation with SDK authenticated state.")) { _, context in
        let answer = try await context.elicit("confirm", message: "Please confirm", schema: ["type": "object", "properties": ["ok": ["type": "boolean"]], "required": ["ok"]])
        return .text("Confirmation: \(answer.action)")
    }
    try server.register(tool: ToolDefinition(name: "test_input_required_result_multi_round", description: "Request name and then color in separate rounds.")) { _, context in
        let name = try await context.elicit("step1", message: "What is your name?", schema: nameForm)
        let color = try await context.elicit("step2", message: "What is your favorite color?", schema: ["type": "object", "properties": ["color": ["type": "string"]], "required": ["color"]])
        return .text("\(name.content?["name"]?.stringValue ?? "guest"): \(color.content?["color"]?.stringValue ?? "unknown")")
    }
    try server.register(tool: ToolDefinition(name: "test_input_required_result_multiple_inputs", description: "Request form, model and workspace inputs together.")) { _, context in
        let answers = try await context.input([
            "user_name": .elicit(ElicitRequest(message: "What is your name?", requestedSchema: nameForm)),
            "greeting": .sample(SamplingRequest(prompt: "Say hello.", maxTokens: 100)),
            "workspace_roots": .roots,
        ])
        return .text("Received \(answers.count) inputs.")
    }
    try server.register(prompt: PromptDefinition(name: "test_input_required_result_prompt", description: "Request context before expanding the prompt.")) { _, context in
        let answer = try await context.elicit("user_context", message: "What context should the prompt use?", schema: ["type": "object", "properties": ["context": ["type": "string"]], "required": ["context"]])
        return PromptResult(messages: [.user(answer.content?["context"]?.stringValue ?? "No context provided.")])
    }
}
