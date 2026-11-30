# Configuration reference

**English** · [Русский](configuration.ru.md) · [Guide index](README.md)

Options for Limb 0.1.0. KiB and MiB use powers of 1024. Set options before creating the server or connecting the client.

## ServerConfiguration

Set options before constructing the server. You can also use the `configure:` closure on the named initializer. Negative cache TTL becomes zero, which requests a fresh lookup. `CachePolicy` accepts `.public` or `.private`.

| Option | Default | Purpose |
| --- | --- | --- |
| `info` | required | Implementation metadata |
| `instructions` | nil | Instructions during negotiation or discovery |
| `supportedVersions` | ProtocolVersion.all | Allowed MCP revisions |
| `budgets` | .local | Core limits |
| `execution` | .concurrent | Use .serial for one handler at a time |
| `listCache` | 0 ms, .public | Discovery and catalog list freshness |
| `resourceCache` | 0 ms, .private | Default resource read freshness |
| `pageSize` | nil | Items per page. nil returns one page. Values below one become one |
| `parseOptions` | JSONParseOptions() | Incoming JSON parser limits |
| `schemaResources` | [:] | Schema documents keyed by absolute URI |
| `maxToolOutputDepth` | 128 | Max nested arrays and objects in typed tool results |
| `requestStateLifetimeSeconds` | 900 s | Lifetime of sealed modern continuation state |
| `maxRequestStateBytes` | 1 MiB | Max state size before sealing |
| `requestStateSealer` | nil | Default process key or a supplied sealer |
| `clientRequestTimeoutSeconds` | 900 s | Legacy reverse request deadline |
| `shutdownGraceSeconds` | 5 s | How long in-flight work may finish after stdio EOF |
| `outputDrainSeconds` | 5 s | How long the stdio writer may drain without progress |
| `diagnostics` | standardErrorDiagnostics | Sendable callback for diagnostics |

Pass at least 32 bytes per key from your app's secret store. `keyID` chooses the current key and `previous` permits opening states during rotation. For one process, leave `requestStateSealer` unset or use `AEADRequestStateSealer.ephemeral()`. A custom `RequestStateSealer` implements `seal` and `open`. Nonpositive legacy input timeouts disable sending, and nonpositive stdio grace or drain durations stop waiting immediately.

```swift
import Limb

func configuredServer(key: [UInt8], oldKey: [UInt8]) -> Server {
    var options = ServerConfiguration(info: .init(
        name: "catalog", title: "City Catalog", version: "1.0.0",
        description: "A local city catalog", websiteURL: "https://example.com/catalog",
        icons: [.init(src: "https://example.com/catalog.png", sizes: ["64x64"], theme: .light)]
    ))
    options.instructions = "Read the catalog overview first."
    options.supportedVersions = [.v2026_07_28, .v2025_11_25]
    options.execution = .serial
    options.pageSize = 20
    options.listCache = .init(ttlMilliseconds: 5_000, scope: .public)
    options.resourceCache = .init(ttlMilliseconds: 2_000, scope: .private)
    options.parseOptions = .init(maxDepth: 48, maxNodes: 20_000)
    options.schemaResources = [
        "https://example.com/schemas/city.json": ["type": "string", "minLength": 1],
    ]
    options.maxToolOutputDepth = 32
    options.requestStateLifetimeSeconds = 300
    options.maxRequestStateBytes = 64 * 1024
    options.requestStateSealer = AEADRequestStateSealer(
        key: key, keyID: "current", previous: ["previous": oldKey]
    )
    options.clientRequestTimeoutSeconds = 120
    options.shutdownGraceSeconds = 3
    options.outputDrainSeconds = 2
    options.diagnostics = { ServerConfiguration.standardErrorDiagnostics("[catalog] " + $0) }

    options.budgets = ServerBudgets(
        maxConcurrentHandlers: 16, maxQueuedRequests: 64, maxQueuedBytes: 8 * 1024 * 1024,
        maxFrameBytes: 2 * 1024 * 1024, maxResponseBytes: 4 * 1024 * 1024, maxBatchItems: 16,
        maxOutboundBytes: 8 * 1024 * 1024, maxSubscriptions: 8,
        maxSubscribedResources: 256, maxSubscribedResourceBytes: 64 * 1024,
        maxInputResponses: 16, maxRequestIDBytes: 1024
    )
    return Server(configuration: options)
}
```


## ServerBudgets

Defaults are shown as `.local` / `.network`. Pick a preset, then modify the properties you need. Negative values clamp to zero. The effective concurrent handler limit is at least one.

| Option | Default | Purpose |
| --- | --- | --- |
| `maxConcurrentHandlers` | 32 / 64 | Active handlers |
| `maxQueuedRequests` | 64 / 256 | Queued requests by count |
| `maxQueuedBytes` | 64 / 128 MiB | Queued request bytes |
| `maxFrameBytes` | 16 / 4 MiB | Max incoming frame |
| `maxResponseBytes` | 16 / 16 MiB | Max response or acknowledgement |
| `maxBatchItems` | 64 / 32 | Elements per March 2025 batch |
| `maxOutboundBytes` | 64 / 32 MiB | Queued output and separate retained batch reply budget |
| `maxSubscriptions` | 16 / 16 | Modern subscription streams per connection |
| `maxSubscribedResources` | 10,000 / 10,000 | Resource URI subscriptions by count |
| `maxSubscribedResourceBytes` | 1 / 1 MiB | Combined storage for subscribed resource URIs |
| `maxInputResponses` | 64 / 64 | Items in modern inputResponses |
| `maxRequestIDBytes` | 8 / 8 KiB | Encoded request ID bytes excluding string quotes |


## HTTPServerConfiguration

Pass the options to `HTTPServer(server:configuration:)`. `start(port:)` defaults to zero to select a free port. [Examples](transports.md#http)

| Option | Default | Purpose |
| --- | --- | --- |
| `path` | /mcp | Exact MCP endpoint path |
| `allowedOrigins` | [] | Exact accepted Origin values |
| `limits` | HTTPServerLimits() | Listener capacity, timeouts and replay |
| `authorization` | nil | Resource verifier and authorization policy |
| `enableLegacyPostSSE` | false | Request-local legacy SSE |
| `enableLegacyBackgroundSSE` | false | Standalone legacy GET stream |
| `enableLegacyReplay` | false | Event IDs and bounded in-memory replay |


## HTTPServerLimits

Traffic, count and timeout limits must be positive. With replay enabled, keep the listener budget at least as large as the session budget and the session budget at least as large as the stream budget. The cursor limit must fit Limb's event ID.

Size `maxLegacyReplayBytesPerStream` for the largest permitted SSE write plus storage overhead. Limb accounts for HTTP chunk framing, bookkeeping for the stream, writer and journal, and the platform's allocation or page rounding. The maximum write is bounded by the event size and the per-stream and listener queue limits. A budget equal to the write size can be rejected. Use the default replay budgets as a starting point and verify custom limits by constructing `HTTPServer` with replay enabled on the deployment platform. If the replay limits fail validation, the initializer throws `HTTPServerFailure.invalidConfiguration`.

| Option | Default | Purpose |
| --- | --- | --- |
| `maxConnections` | 128 | TCP connections |
| `maxActiveRequests` | 64 | Admitted HTTP requests |
| `maxHeaderBytes` | 16 KiB | HTTP request head bytes |
| `maxHeaderCount` | 100 | Headers per request |
| `maxBodyBytes` | 1 MiB | Body bytes per request |
| `maxBufferedBodyBytes` | 8 MiB | Buffered body bytes per listener |
| `headerReadTimeout` | 10 s | Time to read the request head |
| `bodyReadTimeout` | 30 s | Time to read the body |
| `responseWriteTimeout` | 30 s | Time to write a response |
| `requestTimeout` | 60 s | Request execution budget |
| `shutdownTimeout` | 5 s | Listener shutdown budget |
| `maxSSEEventBytes` | 1 MiB | Complete SSE event with framing |
| `maxQueuedSSEBytes` | 2 MiB | Queued SSE bytes per stream |
| `maxBufferedSSEBytes` | 8 MiB | Queued SSE bytes per listener |
| `maxSubscriptions` | 32 | Shared quota for modern subscriptions and legacy GET streams |
| `subscriptionLifetime` | 300 s | Modern subscription or legacy GET lifetime |
| `maxLegacySessions` | 64 | Provisional and published legacy sessions |
| `legacySessionIdleTimeout` | 300 s | Idle time between accepted legacy exchanges |
| `maxLegacyRequestIDsPerSession` | 4,096 | Retained distinct request IDs per session |
| `maxBufferedLegacyRequestIDBytes` | 1 MiB | Listener-wide retained request IDs in bytes |
| `maxLegacyReplayStreams` | 128 | Live and retained replay streams per listener |
| `maxLegacyReplayStreamsPerSession` | 32 | Live and retained replay streams per session |
| `maxLegacyReplayFramesPerStream` | 256 | Retained frames per stream |
| `maxLegacyReplayBytesPerStream` | 2 MiB | Replay storage per stream |
| `maxLegacyReplayBytesPerSession` | 4 MiB | Replay storage per session |
| `maxBufferedLegacyReplayBytes` | 16 MiB | Listener-wide replay and retained write storage |
| `legacyReplayRetention` | 60 s | Resume window after completion |
| `maxLegacyEventIDBytes` | 256 | Max event ID bytes |

```swift
import LimbHTTPServer

func limitedHTTP() -> HTTPServerConfiguration {
    var limits = HTTPServerLimits(
        maxConnections: 50, maxActiveRequests: 20, maxHeaderBytes: 16 * 1024, maxHeaderCount: 64,
        maxBodyBytes: 512 * 1024, maxBufferedBodyBytes: 4 * 1024 * 1024,
        headerReadTimeout: .seconds(5), bodyReadTimeout: .seconds(12),
        responseWriteTimeout: .seconds(15), requestTimeout: .seconds(25), shutdownTimeout: .seconds(5),
        maxSSEEventBytes: 512 * 1024, maxQueuedSSEBytes: 1024 * 1024,
        maxBufferedSSEBytes: 4 * 1024 * 1024, maxSubscriptions: 16,
        subscriptionLifetime: .seconds(120), maxLegacySessions: 32,
        legacySessionIdleTimeout: .seconds(120), maxLegacyRequestIDsPerSession: 2048,
        maxBufferedLegacyRequestIDBytes: 512 * 1024
    )
    limits.legacyReplayRetention = .seconds(30)
    limits.maxLegacyReplayStreams = 64
    limits.maxLegacyReplayStreamsPerSession = 8
    limits.maxLegacyReplayFramesPerStream = 128
    limits.maxLegacyReplayBytesPerStream = 2 * 1024 * 1024
    limits.maxLegacyReplayBytesPerSession = 4 * 1024 * 1024
    limits.maxBufferedLegacyReplayBytes = 16 * 1024 * 1024
    limits.maxLegacyEventIDBytes = 256
    var options = HTTPServerConfiguration(
        path: "/catalog", allowedOrigins: ["https://app.example.com"],
        limits: limits, enableLegacyPostSSE: true
    )
    options.enableLegacyBackgroundSSE = true
    options.enableLegacyReplay = true
    return options
}
```


## StdioServer

Supply a `StdioServer` to `Client.connect(stdio:options:)` on macOS. For the server adapter, `StdioTransport()` selects stdin, stdout and protection. Configure custom descriptor `input`, `output`, and `protectsStandardOutput` explicitly. [Examples](transports.md#stdio)

| Option | Default | Purpose |
| --- | --- | --- |
| `executable` | required | Absolute executable path |
| `arguments` | [] | Arguments passed to the process |
| `workingDirectory` | nil | Inherits host working directory |
| `environment` | nil | Inherits host environment or replaces it with the supplied dictionary |


## StdioClientOptions

[Launch and recovery example](transports.md#stdio).

`timeout` and `legacyInputTimeout` must be greater than zero and at most `Int32.max` seconds. `discoveryTimeout`, `maxFrameBytes` and `maxPending` must be positive. If you enable recovery, set `backoff` between zero and `Int32.max` seconds, inclusive. If you provide `inputHandlers`, both of its input limits must be positive. Use nonempty `clientInfo.name` and `clientInfo.version` and, when pinning, choose a supported legacy revision. Invalid values cause `StdioNegotiationError.invalidConfiguration` before negotiation.

| Option | Default | Purpose |
| --- | --- | --- |
| `clientInfo` | Limb 0.1.0 | Client identity and display metadata |
| `timeout` | 15 s | Launch and negotiation budget |
| `discoveryTimeout` | 5 s | Initial silent discovery before trying legacy |
| `maxFrameBytes` | 8 MiB | Bound on incoming and outgoing frames |
| `maxPending` | 128 | Outstanding client work limit |
| `inputHandlers` | nil | Callbacks for client-provided input |
| `legacyVersion` | nil | Pinned legacy handshake |
| `legacyInputTimeout` | 60 s | Deadline for incoming legacy input |
| `recovery` | nil | Enable relaunch with StdioRecoveryOptions(backoff:), whose default is 100 ms |


## HTTPClientOptions

Pass `HTTPServerEndpoint(url)` to `Client.connect(http:options:)`. Select fixed bearer or coordinator authorization. Select an explicit legacy pin or discovery fallback. [Connection examples](transports.md#http) · [Authorization](authorization.md)

`timeout` must be greater than zero and at most `Int32.max` seconds. Set `maxPending` between 1 and `Int.max / 2`, inclusive, and use positive values for `maxFrameBytes` and `maxBufferedBytes`. If you provide `inputHandlers`, both of its input limits must be positive. Use nonempty `clientInfo.name` and `clientInfo.version`. If you pin `legacyVersion`, choose a supported legacy revision and leave `negotiateLegacy` off. Invalid values cause `HTTPClientConnectionError.invalidOptions` before negotiation.

| Option | Default | Purpose |
| --- | --- | --- |
| `clientInfo` | Limb 0.1.0 | Identity sent in negotiation and metadata |
| `timeout` | 15 s | Discovery or legacy negotiation deadline |
| `maxPending` | 128 | Outstanding client work limit |
| `maxFrameBytes` | 8 MiB | Frame and response element bound |
| `maxBufferedBytes` | 64 MiB | HTTP response buffer budget |
| `inputHandlers` | nil | Callbacks for requested input |
| `bearerToken` | nil | Fixed token for this connection |
| `authorizationCoordinator` | nil | Shared credential coordinator for the endpoint, resource and local account |
| `authorizationProfile` | nil | Defaults to the coordinator profile when present and must match the revision |
| `legacyVersion` | nil | Pinned legacy handshake |
| `negotiateLegacy` | false | Allow fallback after an eligible modern discovery rejection |


## ClientRequestOptions

Pass options to any catalog, tool, resource, prompt or completion operation. [Deadline, progress and log example](client.md#deadlines-progress-and-logging)

| Option | Default | Purpose |
| --- | --- | --- |
| `timeout` | 60 s | Overall operation deadline |
| `logLevel` | nil | Requested log severity for a modern exchange |
| `onProgress` | nil | Sendable progress callback |


## ClientInputHandlers

[Install the host callbacks](client.md#input-handlers).

| Option | Default | Purpose |
| --- | --- | --- |
| `elicitForm` | nil | Ask the user for form input |
| `elicitURL` | nil | Ask the user about a URL interaction |
| `sample` | nil | Ask the host model for a result |
| `roots` | nil | Expose host-approved workspace roots |
| `maxInputRounds` | 10 | Max modern continuation rounds |
| `maxInputsPerRound` | 16 | Max input requests in one modern round |


## ClientSubscriptionFilter

`subscribe(filter:timeout:bufferSize:)` defaults to 15 seconds for opening and 32 events. Legacy HTTP allows 1–128 events, and raw `backgroundEvents(bufferSize:)` uses that range and defaults to 32. Log and elicitation completion streams default to 32 events. [Subscription example](client.md#subscriptions)

| Option | Default | Purpose |
| --- | --- | --- |
| `toolsListChanged` | false | Tool catalog change events |
| `promptsListChanged` | false | Prompt catalog change events |
| `resourcesListChanged` | false | Resource catalog change events |
| `resourceSubscriptions` | [] | Specific resource URIs to watch |


## OAuthProviderSettings

The coordinator takes an authority selector, browser and subject policy. The custom coordinator instead takes a binding, provider and timeout. Server authorization takes a resource, publication, verifier, policy, admission count and admission timeout. `ProtectedResourcePublication.challengeMetadataURL` starts as `nil`. [Examples for each authorization mode](authorization.md)

| Option | Default | Purpose |
| --- | --- | --- |
| `endpoint` | required | Actual MCP connection URL |
| `resourceIdentifier` | required | Exact OAuth resource identity |
| `profile` | required | MCP OAuth profile |
| `accountKey` | required | Stable host account key |
| `timeout` | 60 s | OAuth flow deadline budget |
| `maxConcurrentFlows` | 4 | Flow admission bound, valid range 1–32 |
| `clientMetadataDocument` | nil | Public metadata document with HTTPS client ID |


## JSONParseOptions

Pass options to `JSON.parse` or `ServerConfiguration.parseOptions`. `FoundationJSON` can accept duplicate keys in its public parser. [JSON example](schema-and-testing.md#json-values-and-codecs)

| Option | Default | Purpose |
| --- | --- | --- |
| `maxDepth` | 128 | Array and object nesting, capped at 256 |
| `maxNodes` | 1,000,000 | JSON values per input |
| `rejectDuplicateKeys` | true | Reject duplicate keys when using the Limb parser |


## JSONSchema.Limits

Use these limits when compiling a standalone `JSONSchema`. Tool registration uses the server's standard schema compiler limits.

| Option | Default | Purpose |
| --- | --- | --- |
| `maxDepth` | 32 | Subschema nesting including references |
| `maxSubschemas` | 10,000 | Compiled subschemas |
| `maxValidationRecursion` | 4,096 | Nested validation evaluations |
| `maxEvaluations` | 10,000,000 | Evaluations and structural comparisons per validation |
| `maxPatternStates` | 10,000 | Number of states in each compiled pattern |
| `maxPatternSteps` | 100,000,000 | Pattern steps per validation |

```swift
import Limb

func boundedSchema(_ document: JSONValue) throws -> JSONSchema {
    var limits = JSONSchema.Limits()
    limits.maxDepth = 16
    limits.maxSubschemas = 2_000
    limits.maxValidationRecursion = 512
    limits.maxEvaluations = 200_000
    limits.maxPatternStates = 1_000
    limits.maxPatternSteps = 200_000
    return try JSONSchema(document, limits: limits)
}
```

## Other options

- All `@Tool` arguments, `ToolDefinition` fields, and common resource, prompt, content, and annotation options are shown in the [server chapter](server.md).
- `HTTPServer.start(port:)` selects a port, and `StdioTransport(input:output:)` sets descriptors. For a custom transport, `LineFramer` takes `maxFrameBytes` and `initialCapacity` (64 KiB), `OutboundQueue` takes `budgetBytes` and `urgentReserveBytes` (1 MiB), and `Connection.close(graceSeconds:)` can override the grace period. [Transports](transports.md)
- `TestClient` defaults to modern with empty capabilities. `next` and `response` allow five seconds, `isSilent` uses 150 ms, and `close` allows one second. [Test examples](schema-and-testing.md#limbtesting)
