<h1 align="center">
  <img alt="Limb" src="./assets/limb-logo-black-1200.png#gh-light-mode-only" width="360">
  <img alt="Limb" src="./assets/limb-logo-white-1200.png#gh-dark-mode-only" width="360">
</h1>

**English** · [Русский](README.ru.md)

Limb is a Swift package for building [Model Context Protocol](https://modelcontextprotocol.io/) (MCP) servers and clients. Both roles support stdio and Streamable HTTP. The stdio client is available on macOS.

## Features

- Register tools, resources, URI templates, and prompts.
- Define tools with `@Tool` or manually with `ToolDefinition`.
- Generate JSON Schema from Swift types with `@Schema` and validate arguments before invoking handlers.
- Call tools, read resources, fetch prompts, and request completions from a Swift client.
- Use subscriptions, notifications, progress, and cancellation where supported by the negotiated MCP revision.
- Exercise your server in memory with `LimbTesting`.

| Transport | MCP revisions |
| --- | --- |
| stdio | `2026-07-28`, `2025-11-25`, `2025-06-18`, `2025-03-26` |
| Streamable HTTP | `2026-07-28`, `2025-11-25`, `2025-06-18`, `2025-03-26` |

The user guide includes examples for each feature and the configuration reference. [Limb 0.1.1 documentation](docs/README.md)

- [Server and catalog](docs/server.md) · [Client operations and input](docs/client.md)
- [Transports and SSE](docs/transports.md) · [OAuth and server authorization](docs/authorization.md)
- [Schemas and testing](docs/schema-and-testing.md) · [Option defaults](docs/configuration.md)

## Requirements

The examples below target macOS 15 or later and require Swift 6.2 or later to build.

## Installation

Add Limb as a package dependency and include the `Limb` product in your target. The `EchoServer` example uses this `Package.swift`.

```swift
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "EchoServer",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/RSafargalin/Limb.git", exact: "0.1.1"),
    ],
    targets: [
        .executableTarget(
            name: "EchoServer",
            dependencies: [.product(name: "Limb", package: "Limb")]
        ),
    ]
)
```

## stdio example

In the directory containing `Package.swift`, create `Sources/EchoServer/EchoServer.swift`.

```swift
import Limb

/// Returns the supplied text.
@Tool(readOnly: true)
struct Echo {
    func call(text: String) -> String {
        text
    }
}

@main
struct EchoServer {
    static func main() async throws {
        let server = try Server(name: "echo-server", version: "1.0.0") {
            Echo()
        }
        await server.run()
    }
}
```

From the package directory, run `swift build`. Run `swift build --show-bin-path` to find the directory containing the `EchoServer` executable.

If your MCP client uses an `mcpServers` configuration, add the following entry with the absolute path to the executable.

```json
{
  "mcpServers": {
    "echo": {
      "command": "/absolute/path/to/EchoServer"
    }
  }
}
```

After connecting, call the `echo` tool with `{"text":"Hello"}`. It returns the supplied text.

A Swift client on macOS can launch the same server using its absolute path. Call this function from a separate target that depends on `Limb`.

```swift
import Limb

func runEcho(executable: String) async throws {
    let client = try await Client.connect(stdio: StdioServer(executable: executable))
    do {
        let result = try await client.callTool("echo", arguments: ["text": "Hello"])
        print(result.value.content)
    } catch {
        await client.close()
        throw error
    }
    await client.close()
}
```

## Streamable HTTP

Add `LimbHTTPClient` or `LimbHTTPServer` to the target that uses Streamable HTTP.

From the Limb repository, run the included HTTP server example.

```sh
swift run LimbHTTPServerExample
```

The server listens on `127.0.0.1`, selects an available port, and prints a URL like `http://127.0.0.1:<port>/mcp`. Close standard input with Ctrl-D to stop the server. [HTTP server example source](Examples/LimbHTTPServerExample/main.swift)

In your client executable target, depend on `.product(name: "Limb", package: "Limb")` and `.product(name: "LimbHTTPClient", package: "Limb")`. Pass the URL printed by the server as the first argument to the executable.

```swift
import Foundation
import Limb
import LimbHTTPClient

@main
struct EchoClient {
    static func main() async throws {
        guard CommandLine.arguments.count == 2,
              let url = URL(string: CommandLine.arguments[1]) else {
            print("Usage: EchoClient <server-url>")
            return
        }
        let client = try await Client.connect(http: HTTPServerEndpoint(url))
        do {
            let result = try await client.callTool("echo", arguments: ["text": "Hello"])
            print(result.value.content)
        } catch {
            await client.close()
            throw error
        }
        await client.close()
    }
}
```

The client uses `2026-07-28` by default. To connect to a server that requires an older revision, pass options such as `HTTPClientOptions(legacyVersion: .v2025_11_25)` to `connect`. Set `negotiateLegacy` to opt into a legacy handshake if the server rejects discovery.

`HTTPServer` binds to IPv4 loopback. Use `allowedOrigins` to control accepted `Origin` header values. Legacy SSE streams and replay use separate settings in `HTTPServerConfiguration`. Replay has size and time limits and is stored in memory. The client can resume supported legacy SSE streams when event IDs are available.

### Authorization

The HTTP client accepts a fixed bearer token over HTTPS or HTTP on a numeric loopback address. For built-in OAuth, configure an `HTTPAuthorizationCoordinator` in `HTTPClientOptions` with the profile for your MCP revision. The application supplies browser integration, selects a trusted authorization server, and configures subject verification. The coordinator keeps credentials in memory. On the server, the application supplies token verification and access policy.

Metadata discovery follows the selected profile. On MCP `2025-11-25` and `2026-07-28`, use `performWithOAuthScopeStepUp` to opt into repeating an operation after requesting additional permissions. Use it for operations that are safe to repeat.

## Contributing

The Russian-language contribution guide covers building from source, reporting bugs, and submitting changes. [CONTRIBUTING.md](CONTRIBUTING.md)

## License

Limb is available under the Apache License 2.0. [LICENSE](LICENSE)
