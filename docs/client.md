# Use an MCP client

**English** · [Русский](client.ru.md) · [Guide index](README.md)

Create a `Client` with one of the [connection examples](transports.md). The examples below receive an open client. Its owner closes it with `await client.close()` after use. Tool and resource names refer to the [server guide examples](server.md) and the [HTTP example](../Examples/LimbHTTPServerExample/main.swift).

## Peer and catalog

`protocolVersion` is the agreed revision. `serverInfo` and `serverCapabilities` are optional peer data. The list methods return a `ClientPage` in `ClientResult.value`. Follow `nextCursor` with the same list method until it is `nil`. The resource, template and prompt lists accept the same `cursor` option. `ClientResult.raw` preserves the wire object, `metadata` exposes `_meta` and `cache` exposes available cache hints. A zero TTL calls for a fresh lookup. For modern MRTR continuations, read any wire cache fields from `raw`.


```swift
import Limb

func discoverCatalog(on client: Client) async throws {
    print(client.protocolVersion, client.serverInfo?.name ?? "")
    print(client.serverCapabilities as Any)

    var cursor: String?
    repeat {
        let page = try await client.listTools(cursor: cursor)
        print(page.value.items.map(\.name))
        if let cache = page.cache {
            print(cache.ttlMilliseconds, cache.scope)
        }
        cursor = page.value.nextCursor
    } while cursor != nil

    let resources = try await client.listResources()
    let templates = try await client.listResourceTemplates()
    let prompts = try await client.listPrompts()
    print(resources.value.items.map(\.uri))
    print(templates.value.items.map(\.uriTemplate))
    print(prompts.value.items.map(\.name))
}
```

## Tool calls and typed results

Call a tool by name for its ordinary JSON arguments and protocol result. A tool execution failure is returned in `value.isError`. Passing a catalog `ToolDefinition` also validates successful output against its advertised schema. That overload accepts raw `JSONObject` or a typed `JSONEncodable` argument with a `JSONDecodable` result. The name overload also supports typed arguments and results. Typed arguments must encode an object. When successful structured content is missing, the typed overload can decode a single text block of JSON or use an `extracting:` closure. It leaves `TypedToolResult.output` empty on a tool error.


```swift
import Limb

@Schema
struct CityArguments {
    let city: String
}

@Schema
struct CityOutput {
    let city: String
    let wordCount: Int
}

func callTools(on client: Client) async throws {
    let echo = try await client.callTool("echo", arguments: ["text": "Hello"])
    print(echo.value.isError, echo.value.content)
    print(echo.metadata as Any)

    let catalog = try await client.listTools()
    if let definition = catalog.value.items.first(where: { $0.name == "city_summary" }) {
        let reply = try await client.callTool(
            definition, arguments: CityArguments(city: "New York"), decoding: CityOutput.self
        )
        if let value = reply.value.output { print(value.wordCount) }
    }
}

func readTagline(from client: Client, city: String) async throws -> String? {
    let reply = try await client.callTool(
        "tagline", arguments: CityArguments(city: city), decoding: String.self,
        extracting: { result throws(JSONDecodingError) in
            guard result.content.count == 1, case .text(let text, _, _) = result.content[0] else {
                throw JSONDecodingError("expected one plain-text block")
            }
            return .string(text)
        }
    )
    return reply.value.output
}
```

The `readTagline` function expects a `tagline` tool that returns one plain-text block.

A peer JSON-RPC error is an `MCPError`. An invalid shape or output schema produces a `ClientResponseError`. Local failures such as timeouts and cancellation produce `ClientError`. Where a failure includes `ClientDelivery`, `.notSent` establishes that the request was never published and `.unknown` leaves its outcome open. Use that distinction when deciding whether an operation can be repeated.

## Resources, prompts, and completions

`readResource` sends the URI to the connected server. `getPrompt` accepts string arguments. `complete` refers to either a named prompt or a resource URI template and returns values, an optional total, and an optional `hasMore`. `context:` supplies previously resolved arguments on MCP `2025-06-18` and later.


```swift
import Limb

func exploreCity(on client: Client) async throws {
    let overview = try await client.readResource("demo://catalog/overview")
    let binary = try await client.readResource("demo://catalog/binary")
    for content in overview.value + binary.value {
        switch content {
        case .text(let uri, _, let text, _): print(uri, text)
        case .blob(let uri, _, let base64, _): print(uri, Base64.decode(base64)?.count ?? 0)
        }
    }
    let city = try await client.readResource("demo://city/Paris")
    print(city.value)

    let prompt = try await client.getPrompt("plan_trip", arguments: ["city": "Paris"])
    print(prompt.value.messages)
    let promptSuggestions = try await client.complete(.prompt(name: "plan_trip"), argument: "city", value: "P")
    let resourceSuggestions = try await client.complete(
        .resource(uri: "demo://city/{city}"), argument: "city", value: "P",
        context: ["country": "France"]
    )
    print(promptSuggestions.value.values, resourceSuggestions.value.values)
}
```

## Deadlines, progress, and logging

`ClientRequestOptions.timeout` covers a logical operation from admission to decoding, including modern input rounds. A quick `onProgress` callback receives ordered updates, with intermediate values eligible for dropping when the callback lags. Cancel the enclosing Swift task to withdraw a request. `logMessages(bufferSize:)` keeps the newest buffered messages. Use `logLevel` per modern request and `setLogLevel` for a legacy session. Shared stdio logs carry no per-call correlation.

Both functions below call `count` from the bundled HTTP server. From the repository root, run `swift run LimbHTTPServerExample` and connect with `openHTTP(url:)` using the printed URL. To run the same examples with the [server guide's counting tool](server.md#progress-logging-cancellation-and-context), register `CountSteps()` and use `"count_steps"` in both calls. [HTTP connection example](transports.md#http)

```swift
import Limb

func runCountingTool(on client: Client) async throws {
    var options = ClientRequestOptions(timeout: .seconds(10), onProgress: { update in
        print(update.progress, update.total as Any, update.message ?? "")
    })
    if client.protocolVersion == .v2026_07_28 {
        options.logLevel = .info
    } else {
        try await client.setLogLevel(.info)
    }

    let messages = await client.logMessages(bufferSize: 16)
    let logging = Task {
        for await event in messages {
            print(event.level, event.logger ?? "", event.data)
        }
    }
    defer { logging.cancel() }

    let result = try await client.callTool("count", arguments: ["steps": 3], options: options)
    print(result.value.content)
}

func startCount(on client: Client) -> Task<ClientResult<ToolResult>, Error> {
    Task { try await client.callTool("count", arguments: ["steps": 10]) }
}

func stopCount(_ task: Task<ClientResult<ToolResult>, Error>) async {
    task.cancel()
    switch await task.result {
    case .success(let response): print(response.value.content)
    case .failure(let error): print(error)
    }
}
```

## Subscriptions

The server may confirm a subset of the requested `ClientSubscriptionFilter`. Use a single iterator. The timeout covers opening the subscription. When leaving the loop, cancel the subscription to release it. A receiver that falls behind can get `ClientSubscriptionError.bufferOverflow` after the buffered prefix.


```swift
import Limb

func observeOneChange(on client: Client) async throws {
    let subscription = try await client.subscribe(
        filter: .init(
            toolsListChanged: true, promptsListChanged: true, resourcesListChanged: true,
            resourceSubscriptions: ["demo://counter"]
        ),
        timeout: .seconds(5), bufferSize: 16
    )
    print(subscription.confirmedFilter)
    do {
        var events = subscription.makeAsyncIterator()
        if let next = try await events.next() {
            switch next {
            case .resourceUpdated(let uri), .resourceInvalidated(let uri):
                print(try await client.readResource(uri).value)
            case .toolsListChanged, .promptsListChanged, .resourcesListChanged:
                print("Refresh the changed catalog")
            case .interrupted:
                print("Wait for reconnection, then refresh")
            case .resubscribed(let filter):
                print("Active again", filter)
            }
        }
    } catch {
        await subscription.cancel()
        throw error
    }
    await subscription.cancel()
}
```

With the [HTTP example](../Examples/LimbHTTPServerExample/main.swift), subscribe to `demo://counter` and invoke `increment-counter` from another task or client to generate an update. For legacy HTTP, enable the listener's background SSE and use a stateful peer. With stdio recovery enabled, `interrupted` and `resubscribed` let the host invalidate cached state and read again.

## Input handlers

Pass `ClientInputHandlers` as `inputHandlers:` in `StdioClientOptions` or `HTTPClientOptions`. The host shows the server identity, explains the request, and lets the user provide or decline input. `elicitForm` returns accepted values matching the form schema. `elicitURL` returns a user action without form content. `sample` delegates to a host model if permitted, and `roots` exposes only the roots selected for that peer. Handlers can run concurrently. The context carries the peer, method, round, request key, optional legacy ID, and deadline.


```swift
import Limb

func inputHandlers(
    presentForm: @escaping @Sendable (ElicitRequest, ClientInputContext) async throws -> ElicitResult,
    requestVisit: @escaping @Sendable (ElicitRequest, ClientInputContext) async throws -> ElicitResult,
    runSampling: @escaping @Sendable (SamplingRequest, ClientInputContext) async throws -> SamplingResult,
    approvedRoots: [Root]
) -> ClientInputHandlers {
    ClientInputHandlers(
        elicitForm: presentForm, elicitURL: requestVisit, sample: runSampling,
        roots: { _ in approvedRoots },
        maxInputRounds: 4, maxInputsPerRound: 8
    )
}

func deterministicInputForTests() -> ClientInputHandlers {
    ClientInputHandlers(
        elicitForm: { _, _ in .init(action: .accept, content: ["city": "Paris"]) },
        elicitURL: { _, _ in .init(action: .decline) },
        sample: { _, _ in
            .init(role: .assistant, content: ["type": "text", "text": "A short trip plan."],
                  model: "test-model", stopReason: "endTurn")
        },
        roots: { _ in [.init(uri: "file:///approved/workspace", name: "Workspace")] }
    )
}

func observeCompletedVisits(on client: Client) -> Task<Void, Never> {
    Task {
        for await id in await client.elicitationCompletions(bufferSize: 8) {
            print("Completed visit", id)
        }
    }
}
```

Pass `nil` to surface an unhandled modern input-required result as `ClientResponseError.inputRequired`. An empty `ClientInputHandlers()` permits state-only modern continuation. `maxInputRounds` and `maxInputsPerRound` bound automatic continuation. `elicitationCompletions` receives legacy `2025-11-25` completion IDs. Keep the returned task and cancel it when the host stops observing.
