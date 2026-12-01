# Quick start

**English** · [Русский](quick-start.ru.md) · [Project README](../README.md) · [Documentation](README.md)

Build a small MCP server with Limb 0.1.1 and call its `echo` tool over stdio. You'll need Swift 6.2 or later, macOS 15 or later, and an MCP client that uses `mcpServers` to configure servers.

## Add Limb

Create a folder named `EchoServer` and save the following as `Package.swift` inside it.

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

## Build the server

In the same folder, create `Sources/EchoServer/EchoServer.swift`.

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

Run both commands from the `EchoServer` folder. The second prints the directory containing the `EchoServer` executable.

```sh
swift build
swift build --show-bin-path
```

## Call the tool

Add an `echo` entry under `mcpServers` in your MCP client's settings. Replace the `command` value with the absolute path to the `EchoServer` executable. [Claude Desktop setup](https://modelcontextprotocol.io/docs/develop/build-server#testing-your-server-with-claude-for-desktop)

```json
{
  "mcpServers": {
    "echo": {
      "command": "/absolute/path/to/EchoServer"
    }
  }
}
```

Once connected, call `echo` with `{"text": "Hello"}`. The server returns `Hello`.

[Connect over stdio from Swift](transports.md#stdio) · [Streamable HTTP server example](../Examples/LimbHTTPServerExample/main.swift)
