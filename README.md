<h1 align="center">
  <img alt="Limb" src="./assets/limb-logo-black-1200.png#gh-light-mode-only" width="360">
  <img alt="Limb" src="./assets/limb-logo-white-1200.png#gh-dark-mode-only" width="360">
</h1>

**English** · [Русский](README.ru.md)

[![Release](https://img.shields.io/github/v/release/RSafargalin/Limb)](https://github.com/RSafargalin/Limb/releases)
[![Swift versions](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FRSafargalin%2FLimb%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/RSafargalin/Limb)
[![Platforms](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FRSafargalin%2FLimb%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/RSafargalin/Limb)

**Limb is a Swift SDK for building MCP servers and clients.**

[Quick start](docs/quick-start.md) · [Documentation](docs/README.md) · [Roadmap](#roadmap)

## Why Limb?

Limb is a high-level, declarative Swift framework for MCP.

| Capability | Limb 0.1.1 | Official Swift SDK 0.12.1 |
| --- | --- | --- |
| **Tools** | `@Tool` and `@Schema` generate JSON Schema, and Limb validates arguments against it. You can also write the schema yourself. | You write the JSON Schema and validate arguments in your code. |
| **stdio** | MCP server and client. On macOS, the client starts the MCP server when it connects and stops the server when you close the client. | MCP server and client. Your app starts and stops the MCP server. |
| **Streamable HTTP** | MCP server and client. You can run the server locally without a separate web server. | MCP server and client. You can integrate the server into a web app. |
| **Authorization** | Built-in OAuth for the client. Your app decides when to obtain a token and retry a request. The server supports token validation and access rules for MCP operations. | Built-in OAuth for the client. Once configured, the SDK obtains tokens and retries requests automatically. The server supports token validation. |
| **Testing** | In-memory server tests with a ready-to-use `TestClient` in the `LimbTesting` module. | In-memory server tests with the standard client and `InMemoryTransport`. |
| **Modularity** | `Limb` is the core module. The HTTP client (`LimbHTTPClient`), HTTP server (`LimbHTTPServer`), and testing tools (`LimbTesting`) are available as separate modules. | The client, server, and transports are available in one module, `MCP`. |

[Tool macros](docs/server.md#tools-with-the-macro) · [Schema macros](docs/schema-and-testing.md#swift-types-with-schema) · [Testing](docs/schema-and-testing.md#limbtesting) · [OAuth in Limb](docs/authorization.md#built-in-oauth-adapters)

[Transports in Limb](docs/transports.md) · [Transports in Swift SDK 0.12.1](https://github.com/modelcontextprotocol/swift-sdk/blob/0.12.1/README.md#transports)

<details>
<summary>The same tool in both SDKs</summary>

The `greet` tool takes `{"person": {"name": "Ada"}}` and returns `Hello, Ada!`.

**Limb**

```swift
import Limb

@Schema
struct Person {
    let name: String
}

/// Greets a person.
@Tool("greet")
struct Greet {
    func call(person: Person) -> String {
        "Hello, \(person.name)!"
    }
}

func makeServer() throws -> Server {
    try Server(name: "greeter", version: "1.0.0") {
        Greet()
    }
}
```

**Official Swift SDK 0.12.1**

```swift
import MCP

func makeServer() async -> Server {
    let server = Server(
        name: "greeter", version: "1.0.0",
        capabilities: .init(tools: .init())
    )

    await server.withMethodHandler(ListTools.self) { _ in
        .init(tools: [
            Tool(
                name: "greet",
                description: "Greets a person.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "person": [
                            "type": "object",
                            "properties": ["name": ["type": "string"]],
                            "required": ["name"],
                        ],
                    ],
                    "required": ["person"],
                ]
            ),
        ])
    }

    await server.withMethodHandler(CallTool.self) { params in
        guard params.name == "greet" else {
            throw MCPError.invalidParams("Unknown tool: \(params.name)")
        }
        guard let name = params.arguments?["person"]?.objectValue?["name"]?.stringValue else {
            throw MCPError.invalidParams("Expected person.name to be a string")
        }

        return .init(content: [.text(text: "Hello, \(name)!", annotations: nil, _meta: nil)], isError: false)
    }

    return server
}
```

</details>

## SDK requirements

- Swift 6.2 or later.
- macOS 15+, iOS 18+, iPadOS 18+, tvOS 18+, or visionOS 2+.
- The stdio client is available on macOS.

The watchOS 11+ build target covers JSON and in-memory MCP. Apple Watch networking limits prevent full HTTP transport support. [Apple's watchOS networking guidance](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)

## MCP support

- **Modern** — `2026-07-28`.
- **Legacy** — `2025-11-25`, `2025-06-18`, and `2025-03-26`.

Both the server and client support all four revisions over stdio and Streamable HTTP. [Features by revision](docs/transports.md#mcp-revisions)

### MCP Conformance

We tested the Limb `0.1.0` server and client over Streamable HTTP with MCP revisions `2026-07-28` and `2025-11-25`. The scenarios covered tool calls, resources, prompts, SSE, and authorization.

All **234 required scenario runs** were verified across both JSON codecs. The MCP Conformance report was sufficient for 198 runs. The other 36 needed additional checks. A second run produced the same result. [MCP Conformance test suite](https://github.com/modelcontextprotocol/conformance)

## Roadmap

| Version | Planned changes |
| --- | --- |
| **0.2.0** | Improve request cancellation and connection recovery. Make release checks reproducible. |
| **0.3.0** | An HTTP adapter for Swift web services and an example of serving MCP over HTTPS. |
| **0.4.0** | Custom client transports and direct connections between the client and server in the same process. |

[Release tasks in GitHub Projects](https://github.com/users/RSafargalin/projects/1)

## Documentation

[Limb user guide](docs/README.md) · [MCP revisions](docs/transports.md#mcp-revisions) · [Configuration reference](docs/configuration.md)

[Contributing](CONTRIBUTING.md) · [Apache 2.0 license](LICENSE)
