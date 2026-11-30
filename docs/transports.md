# Choose and configure a transport

**English** · [Русский](transports.ru.md) · [Guide index](README.md)

## MCP revisions

The server and clients negotiate one revision per connection or exchange profile. Gate optional behavior on the peer's capabilities and the selected revision. The 2025 revisions use `initialize` and `notifications/initialized`. The 2026 profile uses `server/discover` and request metadata.

| Capability | 2025-03-26 | 2025-06-18 | 2025-11-25 | 2026-07-28 |
| --- | --- | --- | --- | --- |
| JSON-RPC batches at the server | Yes | — | — | — |
| Structured tool output on the wire | Text fallback | Objects | Objects | Any JSON value |
| Client input | Reverse JSON-RPC sampling and roots | Also form elicitation | Also URL elicitation and completion notifications | MRTR with forms, URLs, sampling, and roots |
| Subscriptions | Legacy methods | Legacy methods | Legacy methods | `subscriptions/listen` |
| Log level | Per session | Per session | Per session | Per request |
| Cache hints and `x-mcp-header` | — | — | — | Cache hints and modern HTTP header mapping |

Use `client.protocolVersion` and `RevisionProfile.profile(for:)` to select a client-side path. [Input callbacks, log levels and subscriptions](client.md)

## stdio

Use `await server.run()` to serve standard input and output. With the default `StdioTransport()`, stray stdout output goes to stderr while the server runs. With explicit descriptors, `protectsStandardOutput` starts as `false`. Turn it on only when the output is descriptor 1 and the process owns it. EOF or cancellation starts the server shutdown sequence. Adjust `shutdownGraceSeconds` and `outputDrainSeconds` in [ServerConfiguration](configuration.md#serverconfiguration).


```swift
import Limb

func serveStdio(_ server: Server, input: Int32, output: Int32) async {
    var transport = StdioTransport(input: input, output: output)
    transport.protectsStandardOutput = false
    await server.run(transport)
}
```

For a macOS Swift client, pass the absolute path of a trusted executable. Use its actual arguments, or `[]` if it accepts none. `workingDirectory: nil` uses the host's working directory. `environment: nil` inherits the host environment. A supplied dictionary replaces it. `legacyVersion: nil` starts with discovery and permits legacy negotiation. Set `legacyVersion: .v2025_11_25`, `.v2025_06_18`, or `.v2025_03_26` to start the exact legacy handshake.


```swift
import Limb

func openStdio(
    executable: String, directory: String,
    environment: [String: String]? = nil, handlers: ClientInputHandlers? = nil
) async throws -> Client {
    let program = StdioServer(
        executable: executable, arguments: ["--stdio"],
        workingDirectory: directory, environment: environment
    )
    let options = StdioClientOptions(
        clientInfo: .init(name: "trip-planner", version: "1.0.0"),
        timeout: .seconds(15), discoveryTimeout: .seconds(2),
        maxFrameBytes: 4 * 1024 * 1024, maxPending: 32,
        inputHandlers: handlers, legacyVersion: nil, legacyInputTimeout: .seconds(90),
        recovery: .init(backoff: .milliseconds(200))
    )
    return try await Client.connect(stdio: program, options: options)
}
```

With `recovery`, the client can relaunch the process once after an unexpected disconnect and restore active subscriptions when the revision agrees. Refresh data after a gap in the event stream. In-flight calls can fail and the client does not replay them. The owner calls `await client.close()` to release the subprocess and resources.

## HTTP

Use `LimbHTTPServer` for the listener and `LimbHTTPClient` for the client. The listener binds to `127.0.0.1`. Choose a port explicitly or use `0` to let the operating system choose. `path` sets the MCP endpoint, while `allowedOrigins` contains exact `Origin` values accepted from browser clients. The empty set accepts requests that omit `Origin`. Call `stop()` before discarding a listener. Create a new `HTTPServer` for a new listener lifecycle. [Listener limits](configuration.md#httpserverlimits)


```swift
import Foundation
import Limb
import LimbHTTPServer

func serveHTTP(_ server: Server) async throws {
    let configuration = HTTPServerConfiguration(
        path: "/mcp", allowedOrigins: ["https://app.example.com"],
        limits: .init(maxConnections: 64, maxActiveRequests: 32)
    )
    let listener = try HTTPServer(server: server, configuration: configuration)
    let port = try await listener.start(port: 0)
    print("http://127.0.0.1:\(port)/mcp")
    while readLine() != nil {}
    await listener.stop()
}
```

HTTP uses modern MCP by default. `negotiateLegacy` adds fallback after an eligible discovery rejection. `legacyVersion` starts directly in the specified legacy profile. Choose one mode. When a coordinator is configured, match its endpoint, resource and profile, as shown in the [authorization guide](authorization.md). The client supports HTTPS to a peer and the local HTTP URL printed by the listener.


```swift
import Foundation
import Limb
import LimbHTTPClient

func openHTTP(url: URL, handlers: ClientInputHandlers? = nil) async throws -> Client {
    var options = HTTPClientOptions(
        clientInfo: .init(name: "trip-planner", version: "1.0.0"),
        timeout: .seconds(12), maxPending: 32, maxFrameBytes: 2 * 1024 * 1024,
        maxBufferedBytes: 16 * 1024 * 1024, inputHandlers: handlers
    )
    options.negotiateLegacy = true
    return try await Client.connect(http: HTTPServerEndpoint(url), options: options)
}

func openNovemberHTTP(url: URL) async throws -> Client {
    try await Client.connect(http: .init(url), options: .init(legacyVersion: .v2025_11_25))
}
```

## Legacy SSE

Legacy POST SSE delivers progress, logs, reverse requests where applicable, and the final response on the request's stream. A separate legacy GET stream carries background notifications. Enable `enableLegacyPostSSE` and `enableLegacyBackgroundSSE` independently. A capable client can read background notifications as typed subscriptions with `Client.subscribe` or as raw `HTTPBackgroundEvent` values below. The `backgroundEvents` call reserves a legacy listener. Its stream produces events or a terminal error. Use one iterator and cancel the stream to end an early read.

Replay adds event IDs to enabled streams and retains a bounded window. A compatible client can resume with `Last-Event-ID` while the session and replay window remain valid. Retention is in memory. The behavior differs from re-running a request whose outcome is unknown. March MCP batching and the negotiated legacy result shape are preserved. [Replay limits](configuration.md#httpserverlimits)


```swift
import Limb
import LimbHTTPClient
import LimbHTTPServer

func legacyListener(for server: Server) throws -> HTTPServer {
    var options = HTTPServerConfiguration(enableLegacyPostSSE: true)
    options.enableLegacyBackgroundSSE = true
    options.enableLegacyReplay = true
    options.limits.legacyReplayRetention = .seconds(45)
    options.limits.maxLegacyReplayFramesPerStream = 128
    return try HTTPServer(server: server, configuration: options)
}

func observeLegacy(on client: Client) async throws {
    let stream = try await client.backgroundEvents(bufferSize: 16)
    do {
        for try await event in stream {
            print(event.method, event.params)
            break
        }
    } catch {
        await stream.cancel()
        throw error
    }
    await stream.cancel()
}
```

## x-mcp-header

In modern HTTP, annotate a named property in a tool input schema with `"x-mcp-header"` and a valid header suffix. Limb maps a supported string, integer or boolean value to `Mcp-Param-<suffix>`. The typed client builds the headers from the tool catalog and the actual arguments. An optional argument that is absent has no associated header. The server checks the headers against the request body before dispatch. Invalid or ambiguous mappings make a definition unavailable to the HTTP catalog. This annotation applies to modern HTTP.


```swift
import Limb

func registerHeaderTool(on server: Server) throws {
    try server.register(tool: .init(name: "find-city", inputSchema: [
        "type": "object",
        "properties": [
            "city": ["type": "string", "x-mcp-header": "City"],
            "limit": ["type": "integer", "x-mcp-header": "Limit"],
            "exact": ["type": "boolean", "x-mcp-header": "Exact"],
        ],
        "required": ["city"],
    ])) { arguments, _ in
        let city: String = try arguments.required("city")
        return .text(city)
    }
}

func findCity(on client: Client) async throws -> ToolResult {
    try await client.callTool(
        "find-city", arguments: ["city": "Paris", "limit": 5, "exact": true]
    ).value
}
```

## Custom transport

The optional low-level server API separates reading complete UTF-8 JSON frames from writing response frames. Use `Server.connect(to:)` or pass an application-authenticated `authenticatedPrincipal` for request-state binding. A `FrameSink` accepts complete output frames without suspending, can discard queued frames for cancelled requests, and supplies backpressure through `waitForCapacity()`. `OutboundQueue` implements that contract. The example uses a dedicated blocking writer thread. The host supplies `writeFrame`, which writes a complete frame in the adapter's framing format and returns only after that write is complete. A real adapter owns I/O errors and writer shutdown.


```swift
import Foundation
import Limb

func openCustomConnection(
    server: Server, principal: String? = nil,
    writeFrame: @escaping @Sendable ([UInt8]) -> Void
) -> (Connection, OutboundQueue) {
    let queue = OutboundQueue(budgetBytes: 2 * 1024 * 1024, urgentReserveBytes: 128 * 1024)
    let connection = server.connect(to: queue, authenticatedPrincipal: principal)
    Thread.detachNewThread {
        while let batch = queue.take() {
            for frame in batch { writeFrame(frame) }
            queue.didWrite()
        }
    }
    return (connection, queue)
}

func feed(_ bytes: [UInt8], to connection: Connection, framer: inout LineFramer) {
    var offset = 0
    while offset < bytes.count && !connection.hasOverflowed {
        offset += framer.append(bytes[offset...])
        while let event = framer.next() {
            switch event {
            case .frame(let range): connection.receive(Array(framer.buffer[range]))
            case .oversized:
                if !connection.receivedOversizedFrame() { return }
            }
            if connection.hasOverflowed { return }
        }
    }
}

func closeCustomConnection(_ connection: Connection, queue: OutboundQueue) async {
    await connection.close(graceSeconds: 2)
    queue.close()
}
```

Create one `LineFramer(maxFrameBytes:initialCapacity:)` per inbound line-framed stream. Drain `next()` after each append and preserve partial bytes between reads. Handle `receivedOversizedFrame()` and release the connection once it overflows. A manual connection forwards frames without their terminators. For an adapter with a non-line framing format, supply complete message bytes directly to `receive`.

## JSON-RPC frame helpers

`Frame` builds complete JSON-RPC messages for an adapter or a test peer. `IncomingMessage.classify` classifies one parsed envelope. Keep an integer or string `RequestID` to correlate a reply. An `InvalidMessage` describes the envelope error and whether the incoming value was a notification, reply, or ambiguous message. Normal `Server` and `Client` operation handles framing and correlation.

```swift
import Limb

func sampleFrames() throws -> [[UInt8]] {
    let id = RequestID("guide-1")
    let request = Frame.request(id: id, method: "example/status")
    let incoming = try IncomingMessage.classify(JSON.parse(request))
    guard case .request(let receivedID, _, _) = incoming, receivedID == id else {
        throw MCPError.invalidRequest("Expected the status request.")
    }

    let result = Frame.result(id: id) { writer in
        let payload: JSONObject = ["status": "ready"]
        writer.write(payload)
    }
    let error = Frame.error(id: id, .methodNotFound("example/unknown"))
    let notification = Frame.notification(method: "notifications/tools/list_changed")
    return [request, result, error, notification]
}
```
