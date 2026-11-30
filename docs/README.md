# Limb 0.1.1 user guide

**English** · [Русский](README.ru.md) · [Project README](../README.md)

Use Swift 6.2 or later. The runnable examples target macOS 15 or later. Add the package dependency from the [installation example](../README.md#installation) and select the products your target uses.

When distributing a standalone executable for macOS 15, check its linked libraries with `otool -L`. If it links `@rpath/libswiftCompatibilitySpan.dylib`, ship that library from the build toolchain's `usr/lib/swift-6.2/macosx` directory in a location covered by the executable's runtime search paths. [Swift back-deployment guidance](https://github.com/apple/swift-collections/issues/732)

| Product | Purpose | Example |
| --- | --- | --- |
| `Limb` | MCP server, stdio transport, the macOS stdio client, and shared protocol types | [Launch a stdio server or client](transports.md#stdio) |
| `LimbHTTPClient` | Connect to a Streamable HTTP peer | [Connect an HTTP client](transports.md#http) |
| `LimbHTTPServer` | Serve MCP over a local Streamable HTTP listener | [Start a listener](transports.md#http) |
| `LimbTesting` | Exercise a server in-process from a Swift test target | [Test a server](schema-and-testing.md#limbtesting) |

## Guides

| Goal | Guide |
| --- | --- |
| Build a server with tools, resources, URI templates, prompts, and completions | [Server guide](server.md) |
| Call a server, consume subscriptions, handle progress, cancellation, and requests for input | [Client guide](client.md) |
| Configure stdio, HTTP, legacy SSE and replay, or a custom adapter | [Transports](transports.md) |
| Use bearer authentication, built-in OAuth, a custom provider, and server access policies | [Authorization](authorization.md) |
| Use macros, JSON and JSON Schema, and test handlers in memory | [Schemas, JSON, and testing](schema-and-testing.md) |
| See option defaults, units, and examples of how to override them | [Configuration reference](configuration.md) |

The guides use imports from the public products and identify which snippets require application adapters or code from another example. The repository's [HTTP example](../Examples/LimbHTTPServerExample/main.swift) combines tools, progress, resource updates, requests for roots, and `x-mcp-header` in one executable.
