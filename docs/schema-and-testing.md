# Schemas, JSON, and testing

**English** · [Русский](schema-and-testing.ru.md) · [Guide index](README.md)

## Swift types with @Schema

`@Schema` supports structs and string-backed enums. Swift scalar types `String`, `Bool`, `Int`, `Int64`, and `Double`, as well as `JSONValue`, arrays, optionals and string-keyed dictionaries, already participate in the schema system. Use them as tool fields or return values. Property comments become descriptions. Optional and defaulted properties can be omitted. Omission allows a Swift default to apply. An explicit JSON null is interpreted according to the declared type.


```swift
import Limb

@Schema
enum DistanceUnit: String {
    case kilometers
    case miles
}

@Schema
struct Route {
    /// Human-readable destination.
    let destination: String
    let unit: DistanceUnit = .kilometers
    let stops: [String]
    let notes: String?
}

func decodeRoute(_ text: String) throws -> Route {
    let value = try JSON.parse(text)
    let schema = try JSONSchema(.object(Route.jsonSchema))
    if let violation = schema.validate(value) { throw violation }
    let route = try Route(json: value)
    print(try route.jsonValue(maxDepth: 16))
    return route
}
```

Use `T.jsonSchema` for a complete document and `T(json:)` for decoding. `jsonValue(maxDepth:)` bounds nested arrays and objects. A custom `SchemaRepresentable` conformance implements `jsonSchema(in:)`, `init(json:)`, and `jsonValue`. Ask nested types for their schema through the same `SchemaBuilder`. `named` and `finish` assemble reusable definitions and references.

## Hand-written JSON Schema

Compile once, then call `validate`. It returns `nil` for a match or a `SchemaViolation` with a path and reason. The default dialect is 2020-12. To use draft-07, declare it with `"$schema"`. For example, 2020-12 uses `prefixItems` and `dependentRequired`, while draft-07 supports tuple-form `items` and `dependencies`. `format` is an annotation. Unsupported validation keywords or patterns are reported at compile time. Treat schema compilation, failed validation and a tool execution failure as separate outcomes.


```swift
import Limb

func compileCatalogSchema() throws -> JSONSchema {
    let documents: [String: JSONValue] = [
        "https://example.com/schemas/city.json": [
            "$id": "https://example.com/schemas/city.json",
            "type": "string", "minLength": 1, "maxLength": 80,
            "pattern": "^[A-Za-z ]+$",
        ],
    ]
    let arguments: JSONValue = [
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "type": "object",
        "properties": ["city": ["$ref": "https://example.com/schemas/city.json"]],
        "required": ["city"],
        "additionalProperties": false,
    ]
    var limits = JSONSchema.Limits()
    limits.maxSubschemas = 2_000
    let schema = try JSONSchema(arguments, registeredSchemas: documents, limits: limits)
    if let violation = schema.validate(["city": "Paris"]) { throw violation }
    return schema
}
```

Register referenced documents by their absolute retrieval URI. References resolve in memory. For tool input or output schemas supplied to `Server.register`, use the same document dictionary in `ServerConfiguration.schemaResources`. [Compiler and validation limits](configuration.md#jsonschemalimits)

## JSON values and codecs

`JSONObject.required` decodes a required field, and `optional` handles missing and null optional fields. Use `JSONValue` literals to assemble objects and arrays and `JSONWriter` to write a structured UTF-8 result. `JSONNumber.description` exposes the decimal representation. `doubleValue` asks for a binary floating-point approximation. Standard or URL-safe `Base64` is useful for binary resources and content.


```swift
import Limb

func jsonExample() throws -> [UInt8] {
    let value = try JSON.parse(
        #"{"id":9007199254740993,"notes":null,"items":["Paris","Rome"]}"#,
        options: .init(maxDepth: 16, maxNodes: 500, rejectDuplicateKeys: true)
    )
    let object = try JSONObject(json: value)
    guard let id = object["id"]?.numberValue else {
        throw JSONDecodingError("expected a number", path: ["id"])
    }
    let notes: String? = try object.optional("notes")
    let items: [String] = try object.required("items")
    print(id.description, id.doubleValue as Any, notes as Any)

    var writer = JSONWriter(capacity: 128)
    writer.beginObject()
    writer.field("id", id)
    writer.field("items", items)
    writer.field("notes", notes)
    writer.endObject()
    return writer.bytes
}

func binaryText(_ bytes: [UInt8]) -> String {
    let token = Base64.encode(bytes, urlSafe: true)
    assert(Base64.decode(token) == bytes)
    return token
}
```

The default build uses Limb's codec. Enable the `FoundationJSON` trait on the SwiftPM dependency to select Foundation for the public JSON parser and string encoding. Read `JSON.codec` to see the active choice. The Foundation parser accepts some non-strict JSON, including duplicate keys and trailing commas. Protocol code can enforce stricter parsing where required.


```swift
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "CodecExample",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(url: "https://github.com/RSafargalin/Limb.git", exact: "0.1.0", traits: ["FoundationJSON"]),
    ],
    targets: [
        .executableTarget(name: "CodecExample", dependencies: [.product(name: "Limb", package: "Limb")]),
    ]
)
```

## LimbTesting

Add `.product(name: "LimbTesting", package: "Limb")` to a test target. `TestClient` exercises the server in memory. With `modern: true`, it adds per-request metadata and optional `capabilities`. For a legacy profile use `initialize(version:capabilities:)`. `request` combines `post` and `response(to:timeout:)`. You can supply `id` or `meta` when posting a request, use `next(timeout:)` for the next frame, inspect captured side messages with `received`, or check for silence with `isSilent(for:)`. Use `send` for raw input and `notify` for a JSON-RPC notification. Close the test session with `close(graceSeconds:)`.


```swift
import Limb
import LimbTesting
import Testing

@Test func echoReturnsWhatWasSent() async throws {
    let server = Server(name: "test-echo", version: "1")
    try server.register(tool: .init(name: "echo", inputSchema: [
        "type": "object",
        "properties": ["text": ["type": "string"]],
        "required": ["text"],
    ])) { arguments, _ in
        .text(try arguments.required("text"))
    }

    let peer = TestClient(server)
    do {
        let id = peer.post("tools/call", ["name": "echo", "arguments": ["text": "Hello"]])
        let message = try await peer.response(to: id, timeout: .seconds(2))
        let text = message["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue
        #expect(text == "Hello")
        #expect(peer.received.isEmpty)
        peer.clearReceived()
    } catch {
        await peer.close()
        throw error
    }
    await peer.close()
}

@Test func aLegacyPeerCanListTools() async throws {
    let server = Server(name: "legacy", version: "1")
    try server.register(tool: .init(name: "ping-catalog")) { _, _ in .text("Ready") }
    let peer = TestClient(server, modern: false)
    do {
        let setup = try await peer.initialize(version: .v2025_11_25, capabilities: [:])
        #expect(setup["result"]?["protocolVersion"]?.stringValue == "2025-11-25")
        let list = try await peer.request("tools/list")
        let names = list["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue }
        #expect(names == ["ping-catalog"])
        #expect(await peer.isSilent(for: .milliseconds(30)))
    } catch {
        await peer.close(graceSeconds: 0)
        throw error
    }
    await peer.close(graceSeconds: 0)
}
```

Add transport-level checks when the behavior under test depends on pipes, sockets, real backpressure, or reconnection.
