# Build an MCP server

**English** · [Русский](server.ru.md) · [Guide index](README.md)

Import `Limb`. Use one configured `Server` with [stdio or Streamable HTTP](transports.md).

## Tools with the macro

`@Tool` derives argument types and schemas from `call`, turns its documentation into descriptions, and generates an `MCPTool` implementation. Stored properties can hold the tool's dependencies. The default name is the type's name converted to snake case. `contextParameter` identifies a context passed through a type alias. For a `ToolContext` parameter, the macro recognizes the type directly.


```swift
import Limb

typealias CityRequest = ToolContext

@Schema
struct CitySummary {
    let city: String
    let wordCount: Int
}

@Tool(
    "city_summary", title: "City summary",
    readOnly: true, destructive: false, idempotent: true, openWorld: false,
    contextParameter: "request"
)
struct CitySummaryTool {
    func call(city: String, countWords: Bool = true, request: CityRequest) -> CitySummary {
        request.log(.info, "Summarizing a city", logger: "catalog")
        let count = countWords ? city.split(separator: " ").count : 0
        return CitySummary(city: city, wordCount: count)
    }
}

func makeServer() throws -> Server {
    try Server(name: "catalog", version: "1.0.0", title: "City catalog",
               instructions: "Use city_summary to count words in a city name.") {
        CitySummaryTool()
    }
}
```

Use the annotations to describe behavior for clients. `readOnly` describes whether the tool changes state, `destructive` whether updates can destroy data, `idempotent` whether repetition causes further effects, and `openWorld` whether the tool interacts with an external environment. These are hints. Put access rules in the application's authorization policy. For a tool isolated to a global actor, annotate the tool type itself, for example `@MainActor @Tool`.

## Manual definitions

Use `ToolDefinition` when you want to write the schema, metadata, and handler explicitly. For a reusable manual implementation, conform a `Sendable` type to `MCPTool` with `static var definition: ToolDefinition` and `call(arguments:context:)`. The server compiles tool schemas at registration, checks arguments before dispatch, and validates successful structured results against a declared output schema.


```swift
import Limb

func registerEcho(on server: Server) throws {
    let definition = ToolDefinition(
        name: "echo", title: "Echo", description: "Return the supplied text.",
        inputSchema: [
            "type": "object",
            "properties": ["text": ["type": "string"]],
            "required": ["text"],
            "additionalProperties": false,
        ],
        outputSchema: [
            "type": "object",
            "properties": ["echo": ["type": "string"]],
            "required": ["echo"],
        ],
        annotations: .init(readOnlyHint: true, idempotentHint: true),
        icons: [.init(src: "https://example.com/echo.png", mimeType: "image/png", sizes: ["64x64"])],
        meta: ["example.com/category": "demo"]
    )
    try server.register(tool: definition) { arguments, _ in
        let text: String = try arguments.required("text")
        guard !text.isEmpty else { return .error("Supply non-empty text.") }
        return .structured(["echo": .string(text)])
    }
    try server.register(method: "example/status") { _, _ in ["status": "ready"] }
}
```

Use `.error(...)` or throw `ToolError` when the tool ran and failed. The client sees `ToolResult.isError` and can inspect the content. For a raw application method use `register(method:handler:)` and a custom method name. A separate MCP client that sends custom JSON-RPC, or `TestClient.request`, can exercise it. Built-in MCP methods are reserved.

## Resources, templates, prompts, and completions

Use a stable URI for a fixed resource. A template accepts `{name}` or `{+name}`, with each variable appearing once. The plus form can match a raw slash. Variables are percent-decoded. The example uses them as text. Validate them before mapping them to filesystem paths. Completion callbacks receive the current value, argument name, and any resolved arguments. Modern cache hints are set in milliseconds with `CachePolicy`.


```swift
import Limb

func registerCatalog(on server: Server) throws {
    let uri = "demo://catalog/overview"
    try server.register(
        resource: .init(uri: uri, name: "overview", title: "Catalog overview",
                        description: "A short description of the catalog.",
                        mimeType: "text/plain", annotations: .init(audience: [.user], priority: 0.8)),
        cache: .init(ttlMilliseconds: 30_000, scope: .public)
    ) { request, _ in
        [.text(uri: request.uri, mimeType: "text/plain", text: "Three cities")]
    }

    try server.register(
        resource: .init(uri: "demo://catalog/binary", name: "example-bytes",
                        mimeType: "application/octet-stream", size: 3)
    ) { request, _ in
        [.blob(uri: request.uri, mimeType: "application/octet-stream", bytes: [0x4C, 0x4D, 0x42] as [UInt8])]
    }

    let suggestCity: CompletionHandler = { request, _ in
        guard request.argumentName == "city" else { return .init() }
        let cities = request.resolvedArguments["country"] == "France" ? ["Paris"] : ["Paris", "Prague", "Rome"]
        let values = cities.filter { $0.hasPrefix(request.value) }
        return .init(values: values, total: values.count, hasMore: false)
    }

    try server.register(
        resourceTemplate: .init(uriTemplate: "demo://city/{city}", name: "city", mimeType: "text/plain"),
        cache: .init(ttlMilliseconds: 5_000, scope: .private),
        complete: suggestCity
    ) { request, _ in
        let city = request.variables["city"] ?? ""
        return [.text(uri: request.uri, text: "City: \(city)")]
    }

    try server.register(
        prompt: .init(name: "plan_trip", description: "Start a trip plan.",
                      arguments: [.init(name: "city", description: "Destination city", required: true)]),
        complete: suggestCity
    ) { arguments, _ in
        .init(description: "Trip planning", messages: [
            .user("Plan a trip to \(arguments["city", default: "Paris"])."),
        ])
    }
}

func removeCatalogEntries(from server: Server) {
    server.removeTool(named: "echo")
    server.removeResource(uri: "demo://catalog/overview")
    server.removePrompt(named: "plan_trip")
}

func announceUpdatedOverview(on server: Server) {
    server.notifyResourceUpdated(uri: "demo://catalog/overview")
}
```

In the server executable, call `try makeServer()`, then `try registerEcho(on: server)` and `try registerCatalog(on: server)` before starting the transport. Registering or removing an entry updates its catalog and allows subscribed clients to observe the change. Publish a resource update after changing the stored value. The client can then read the URI again. [Running update example](../Examples/LimbHTTPServerExample/main.swift)

## Content blocks

Tools return text, structured data, one or more `ContentBlock` values, or a full `ToolResult`. Use an embedded resource when the content should travel with the response, or a resource link when the client should read it separately. For older revisions Limb projects unsupported fields where it has a compatible representation, such as text for resource links. Content and resource annotations can set `audience`, `priority` and, on applicable revisions, `lastModified`.


```swift
import Limb

func mediaResult(png: [UInt8], wav: [UInt8]) -> ToolResult {
    let overview = ResourceDefinition(uri: "demo://catalog/overview", name: "overview")
    return ToolResult(content: [
        .text("Tour preview", annotations: .init(audience: [.user], priority: 0.8)),
        .image(bytes: png, mimeType: "image/png"),
        .audio(bytes: wav, mimeType: "audio/wav"),
        .resourceLink(overview),
        .resource(.text(uri: overview.uri, mimeType: "text/plain", text: "Three cities")),
    ], meta: ["example.com/version": 1])
}
```

## Progress, logging, cancellation, and context

Progress uses the client's request token. Check cancellation in long-running loops and use cancellable I/O. `RequestContext` also exposes `requestID`, `method`, `protocolVersion`, `profile`, `clientInfo`, `clientCapabilities`, `meta`, `access` and `isCancelled`. On authenticated HTTP, `access` is the verified principal, granted scopes, and claims supplied by the server policy. Protocol notifications and stderr diagnostics have separate destinations.


```swift
import Limb

@Tool(readOnly: true)
struct CountSteps {
    func call(steps: Int, context: ToolContext) async throws -> String {
        guard (1...20).contains(steps) else { throw ToolError("Use 1 to 20 steps.") }
        for step in 1...steps {
            try Task.checkCancellation()
            context.progress(Double(step), total: Double(steps), message: "Step \(step)")
            try await Task.sleep(for: .milliseconds(50))
        }
        context.log(.info, "Count completed", logger: "counter")
        return "Counted \(steps)"
    }
}
```

Add `CountSteps()` beside `CitySummaryTool()` inside the `makeServer()` builder to register the tool. The macro exposes it as `count_steps`. Pass that name to `client.callTool` with a `steps` argument. [Client progress example](client.md#deadlines-progress-and-logging)

## Elicitation, sampling, and roots

Use form elicitation from MCP `2025-06-18`, URL elicitation from `2025-11-25`, and sampling or roots when the client advertises them. Sampling and roots are deprecated in `2026-07-28` and remain available in that revision. The same server helpers use reverse JSON-RPC in legacy sessions and multi-round-trip requests (MRTR) in modern exchanges. Modern `input` can group requests keyed by application-chosen IDs. Legacy handlers that need several kinds of input can use the individual helpers sequentially.


```swift
import Limb

@Tool(readOnly: true)
struct AskDestination {
    func call(context: ToolContext) async throws -> String {
        let answer = try await context.elicit(
            "destination", message: "Where are you going?",
            schema: [
                "type": "object",
                "properties": ["city": ["type": "string", "title": "Destination"]],
                "required": ["city"],
            ]
        )
        guard answer.action == .accept,
              let city = answer.content?["city"]?.stringValue else { return "No destination selected." }
        return city
    }
}

func askForInput(context: RequestContext, url: String, elicitationID: String) async throws {
    let response = try await context.elicit(
        "browser", message: "Open the trip planner?", url: url, elicitationID: elicitationID
    )
    print(response.action)
    let summary = try await context.sample(
        "summary", SamplingRequest(
            prompt: "Summarize Paris in one line.", systemPrompt: "Write for a traveler.",
            maxTokens: 60, temperature: 0.2
        )
    )
    print(summary.text ?? "")
    print(try await context.roots("workspace").map(\.uri))
}

func requestIndependentInputs(context: RequestContext) async throws -> [String: InputResponse] {
    try await context.input([
        "workspace": .roots,
        "summary": .sample(.init(prompt: "Describe the catalog.", maxTokens: 60)),
    ])
}

func confirmVisit(on connection: Connection, elicitationID: String) -> Bool {
    connection.notifyElicitationComplete(elicitationID)
}
```

The client supplies a [handler for each input type](client.md#input-handlers). Form results distinguish `accept`, `decline`, and `cancel`. For URL elicitation, use an application-owned URL and notify completion after the interaction finishes when using the `2025-11-25` completion notification. For modern MRTR, choose keys that stay stable across reruns and put side effects after required input has been obtained. Limb may re-enter the handler for a continuation. [Set the state lifetime and sealer](configuration.md#serverconfiguration)
