import Foundation
import LimbCore
import LimbServer
import Testing

private let mirrorName = "mirror"
private let mirrorSchema: JSONObject = [
    "type": "object", "properties": [
        "payload": ["type": "object", "properties": [
            "label": ["type": "string", "x-mcp-header": "Label"],
            "flag": ["type": "boolean", "x-mcp-header": "Flag"],
            "count": ["type": "integer", "x-mcp-header": "Count"],
        ]],
    ],
]

private func mirrorReply(
    _ port: UInt16, arguments: String, fields: [(String, String)]
) async throws -> HTTPReply {
    let request = MCPPost(method: "tools/call", name: mirrorName)
    let body = request.body.replacingOccurrences(of: "\"_meta\"", with: "\"arguments\":\(arguments),\"_meta\"")
    return try await HTTPReply(exchange(port, request.wire(port: port, body: body, fields: fields)))
}

private func base64Field(_ value: String) -> String {
    "=?base64?\(Data(value.utf8).base64EncodedString())?="
}

@Suite(.serialized) struct HTTPHeaderContractTests {
    @Test func staticNestedHeaderMappingsAreDiscoverableAndCompareNonNullValues() async throws {
        let core = modernServer()
        let calls = Observation(0)
        try core.register(tool: ToolDefinition(name: mirrorName, inputSchema: mirrorSchema)) { arguments, _ in
            calls.update { $0 += 1 }
            return .text(arguments["payload"]?["label"]?.stringValue ?? "absent")
        }
        try await withHTTPServer(core) { port, _ in
            let listing = try await post(port, MCPPost(method: "tools/list"))
            #expect(listing.status == 200)
            let tools = try #require(wireResult(listing.json())["tools"] as? [[String: Any]])
            let mirror = try #require(tools.first { $0["name"] as? String == mirrorName })
            let schema = try #require(mirror["inputSchema"] as? [String: Any])
            let properties = try #require(schema["properties"] as? [String: [String: Any]])
            let nested = try #require(properties["payload"]?["properties"] as? [String: [String: Any]])
            #expect(nested["label"]?["x-mcp-header"] as? String == "Label")
            #expect(nested["flag"]?["x-mcp-header"] as? String == "Flag")
            #expect(nested["count"]?["x-mcp-header"] as? String == "Count")

            let cases: [(body: String, fields: [(String, String)], result: String)] = [
                (#"{"payload":{"label":"","flag":false,"count":0}}"#,
                 [("mCp-PaRaM-lAbEl", ""), ("Mcp-Param-Flag", "false"), ("Mcp-Param-Count", "0")], ""),
                (#"{"payload":{"label":" café ","flag":true,"count":42.0}}"#,
                 [("Mcp-Param-Label", base64Field(" café ")), ("Mcp-Param-Flag", "true"), ("Mcp-Param-Count", "42")], " café "),
                (#"{"payload":{"label":"=?base64?literal?=","count":9007199254740991}}"#,
                 [("Mcp-Param-Label", base64Field("=?base64?literal?=")), ("Mcp-Param-Count", "9007199254740991")], "=?base64?literal?="),
                (#"{"payload":{"label":"line\n二","count":-9007199254740991}}"#,
                 [("Mcp-Param-Label", base64Field("line\n二")), ("Mcp-Param-Count", "-9007199254740991")], "line\n二"),
                (#"{"payload":{}}"#, [("Mcp-Param-Unknown", "=?base64?%%%?=")], "absent"),
            ]
            for item in cases {
                let reply = try await mirrorReply(port, arguments: item.body, fields: item.fields)
                #expect(try firstText(reply) == item.result, Comment(rawValue: item.body))
            }
            #expect(calls.current == cases.count)
        }
    }

    @Test func recognizedHeaderFailuresAreRejectedBeforeHandler() async throws {
        let core = modernServer()
        let calls = Observation(0)
        try core.register(tool: ToolDefinition(name: mirrorName, inputSchema: mirrorSchema)) { _, _ in
            calls.update { $0 += 1 }
            return .text("called")
        }
        try await withHTTPServer(core) { port, _ in
            let cases: [(label: String, arguments: String, fields: [(String, String)])] = [
                ("omitted empty string", #"{"payload":{"label":""}}"#, []),
                ("omitted false", #"{"payload":{"flag":false}}"#, []),
                ("omitted zero", #"{"payload":{"count":0}}"#, []),
                ("duplicate same value", #"{"payload":{"label":"fern"}}"#, [("Mcp-Param-Label", "fern"), ("mcp-param-label", "fern")]),
                ("value mismatch", #"{"payload":{"label":"fern"}}"#, [("Mcp-Param-Label", "moss")]),
                ("noncanonical boolean", #"{"payload":{"flag":false}}"#, [("Mcp-Param-Flag", "FALSE")]),
                ("absent property", #"{"payload":{}}"#, [("Mcp-Param-Label", "")]),
                ("explicit null", #"{"payload":{"label":null}}"#, [("Mcp-Param-Label", "")]),
                ("absent object", #"{}"#, [("Mcp-Param-Label", "fern")]),
                ("incorrect static path", #"{"payload":{"label":"fern"},"label":"moss"}"#, [("Mcp-Param-Label", "moss")]),
                ("bad base64", #"{"payload":{"label":"a"}}"#, [("Mcp-Param-Label", "=?base64?%%%?=")]),
                ("noncanonical padding bits", #"{"payload":{"label":"a"}}"#, [("Mcp-Param-Label", "=?base64?YR==?=")]),
                ("invalid UTF-8", #"{"payload":{"label":"�"}}"#, [("Mcp-Param-Label", "=?base64?/w==?=")]),
                ("unescaped sentinel literal", #"{"payload":{"label":"=?base64?literal?="}}"#, [("Mcp-Param-Label", "=?base64?literal?=")]),
                ("Unicode normalization", #"{"payload":{"label":"\u00e9"}}"#, [("Mcp-Param-Label", base64Field("e\u{0301}"))]),
                ("unsafe positive range", #"{"payload":{"count":9007199254740992}}"#, [("Mcp-Param-Count", "9007199254740992")]),
                ("unsafe negative range", #"{"payload":{"count":-9007199254740992}}"#, [("Mcp-Param-Count", "-9007199254740992")]),
                ("rounded fraction near safe limit", #"{"payload":{"count":9007199254740990.9}}"#, [("Mcp-Param-Count", "9007199254740991")]),
            ]
            for item in cases {
                let reply = try await mirrorReply(port, arguments: item.arguments, fields: item.fields)
                #expect(reply.status == 400, Comment(rawValue: item.label))
                try reply.checkError(-32020, id: 17)
                #expect(calls.current == 0, Comment(rawValue: item.label))
            }

            // A null body value needs no mirror field. Tool argument validation can still reject it.
            let withoutField = try await mirrorReply(port, arguments: #"{"payload":{"label":null}}"#, fields: [])
            let reply = try withoutField.json()
            let error = reply["error"] as? [String: Any]
            #expect(error?["code"] as? Int != -32020)
        }
    }

    @Test func unknownSchemaKeywordRetainsToolWhenItsAnnotationDataContainsHeaderSpelling() async throws {
        let core = modernServer()
        let calls = Observation(0)
        let name = "opaque-annotation"
        let schema: JSONObject = [
            "type": "object",
            "properties": ["value": ["type": "string"]],
            "x-custom": ["x-mcp-header": "description"],
        ]
        try core.register(tool: ToolDefinition(name: name, inputSchema: schema)) { arguments, _ in
            calls.update { $0 += 1 }
            return .text(arguments["value"]?.stringValue ?? "missing")
        }

        try await withHTTPServer(core) { port, _ in
            let listing = try await post(port, MCPPost(method: "tools/list"))
            #expect(listing.status == 200)
            let tools = try #require(wireResult(listing.json())["tools"] as? [[String: Any]])
            #expect(tools.compactMap { $0["name"] as? String } == [name])
            #expect(calls.current == 0)

            let request = MCPPost(method: "tools/call", name: name, argument: "opaque data")
            let reply = try await post(port, request)
            #expect(try firstText(reply) == "opaque data")
            #expect(calls.current == 1)
        }
    }

    @Test func headerInspectionUsesEachSchemaResourcesEffectiveDialectAndVocabulary() async throws {
        let customURI = "https://example.test/limb/http-meta-limited-vocab"
        let draft7: JSONValue = "http://json-schema.org/draft-07/schema#"
        let draft2020: JSONValue = "https://json-schema.org/draft/2020-12/schema"
        let core = modernServer { configuration in
            configuration.schemaResources[customURI] = [
                "$schema": draft2020,
                "$id": .string(customURI),
                "$vocabulary": [
                    "https://json-schema.org/draft/2020-12/vocab/core": true,
                    "https://json-schema.org/draft/2020-12/vocab/applicator": true,
                    "https://json-schema.org/draft/2020-12/vocab/validation": true,
                ],
            ]
        }

        let annotatedString: JSONValue = ["type": "string", "x-mcp-header": "Off-Chain"]
        func prefixItemsSchema(dialect: JSONValue, arrayDialect: JSONValue? = nil) -> JSONObject {
            var array: JSONObject = ["type": "array", "prefixItems": [annotatedString]]
            if let arrayDialect {
                array["$id"] = "https://example.test/limb/http-embedded-array"
                array["$schema"] = arrayDialect
            }
            return [
                "$schema": dialect, "type": "object",
                "properties": ["value": ["type": "string"], "items": .object(array)],
            ]
        }

        let defaultUnevaluated: JSONObject = [
            "type": "object", "properties": ["value": ["type": "string"]],
            "unevaluatedProperties": annotatedString,
        ]
        var inactiveUnevaluated = defaultUnevaluated
        inactiveUnevaluated["$schema"] = .string(customURI)
        let defaultContent: JSONObject = [
            "type": "object", "properties": [
                "value": ["type": "string"], "document": [
                    "type": "string", "contentMediaType": "application/json", "contentSchema": annotatedString,
                ],
            ],
        ]
        var inactiveContent = defaultContent
        inactiveContent["$schema"] = .string(customURI)
        let cases: [(name: String, schema: JSONObject, arguments: [String: Any], visible: Bool)] = [
            ("draft7-prefix-items", prefixItemsSchema(dialect: draft7), ["items": ["oak"]], true),
            ("draft2020-prefix-items", prefixItemsSchema(dialect: draft2020), ["items": ["oak"]], false),
            ("embedded-draft7", prefixItemsSchema(dialect: draft2020, arrayDialect: draft7), ["items": ["oak"]], true),
            ("embedded-draft2020", prefixItemsSchema(dialect: draft7, arrayDialect: draft2020), ["items": ["oak"]], false),
            ("inactive-unevaluated", inactiveUnevaluated, ["unclaimed": "oak"], true),
            ("default-unevaluated", defaultUnevaluated, ["unclaimed": "oak"], false),
            ("inactive-content", inactiveContent, ["document": #""oak""#], true),
            ("default-content", defaultContent, ["document": #""oak""#], false),
        ]

        let runs = Observation<[String]>([])
        for item in cases {
            let name = item.name
            try core.register(tool: ToolDefinition(name: name, inputSchema: item.schema)) { arguments, _ in
                runs.update { $0.append(name) }
                return .text(arguments["value"]?.stringValue ?? "missing")
            }
        }
        try await withHTTPServer(core) { port, _ in
            let listing = try await post(port, MCPPost(method: "tools/list"))
            #expect(listing.status == 200)
            let tools = try #require(wireResult(listing.json())["tools"] as? [[String: Any]])
            let expected = cases.filter(\.visible).map(\.name)
            #expect(Set(tools.compactMap { $0["name"] as? String }) == Set(expected))
            #expect(runs.current.isEmpty)

            for item in cases {
                var arguments = item.arguments
                arguments["value"] = "fixture"
                let request = ModernHTTPPost(method: "tools/call", params: ["name": item.name, "arguments": arguments])
                let reply = try await HTTPReply(exchange(port, request.wire(port: port)))
                let frame = try reply.json()
                if item.visible {
                    #expect(reply.status == 200, Comment(rawValue: item.name))
                    let result = frame["result"] as? [String: Any]
                    let content = result?["content"] as? [[String: Any]]
                    #expect(frame["error"] == nil, Comment(rawValue: item.name))
                    #expect(content?.first?["text"] as? String == "fixture", Comment(rawValue: item.name))
                } else {
                    #expect(frame["result"] == nil, Comment(rawValue: item.name))
                    #expect(frame["error"] != nil, Comment(rawValue: item.name))
                }
            }
            #expect(runs.current == expected)
        }
    }

    @Test func refSiblingHeaderIsIgnoredInDraft7AndEnforcedIn2020() async throws {
        let core = modernServer()
        let draft7 = "ref-siblings-draft7"
        let draft2020 = "ref-siblings-2020"
        let calls = Observation<[String]>([])
        for (name, dialect, definitions) in [
            (draft7, "http://json-schema.org/draft-07/schema#", "definitions"),
            (draft2020, "https://json-schema.org/draft/2020-12/schema", "$defs"),
        ] {
            var schema: JSONObject = [
                "$schema": .string(dialect),
                "type": "object",
                "properties": [
                    "value": [
                        "$ref": .string("#/\(definitions)/text"),
                        "type": "string",
                        "x-mcp-header": "Value",
                    ],
                ],
            ]
            schema[definitions] = ["text": ["type": "string"]]
            try core.register(tool: ToolDefinition(name: name, inputSchema: schema)) { arguments, _ in
                calls.update { $0.append(name) }
                return .text(arguments["value"]?.stringValue ?? "missing")
            }
        }

        try await withHTTPServer(core) { port, _ in
            let listing = try await post(port, MCPPost(method: "tools/list"))
            #expect(listing.status == 200)
            let tools = try #require(wireResult(listing.json())["tools"] as? [[String: Any]])
            #expect(Set(tools.compactMap { $0["name"] as? String }) == Set([draft7, draft2020]))

            let ignored = try await post(port, MCPPost(method: "tools/call", name: draft7, argument: "oak"))
            #expect(try firstText(ignored) == "oak")
            #expect(calls.current == [draft7])

            let call = MCPPost(method: "tools/call", name: draft2020, argument: "oak")
            let missing = try await post(port, call)
            #expect(missing.status == 400)
            try missing.checkError(-32020, id: call.id)
            #expect(calls.current == [draft7])

            let matched = try await HTTPReply(exchange(port, call.wire(port: port, fields: [("Mcp-Param-Value", "oak")])))
            #expect(try firstText(matched) == "oak")
            #expect(calls.current == [draft7, draft2020])
        }
    }

    @Test func dependencyMapPropertyNamesAreDataAndOffChainAnnotationsRemainInvalid() async throws {
        let core = modernServer()
        let calls = Observation<Set<String>>([])
        let forbiddenCalls = Observation(0)
        let draft7: JSONValue = "http://json-schema.org/draft-07/schema#"
        let object: JSONObject = [
            "type": "object", "properties": [
                "x-mcp-header": ["type": "string"], "value": ["type": "string"],
            ],
        ]
        let literalNames: [(String, JSONObject)] = [
            ("literal-required", ["dependentRequired": ["x-mcp-header": ["value"]]]),
            ("literal-draft7-array", ["$schema": draft7, "dependencies": ["x-mcp-header": ["value"]]]),
            ("literal-draft7-schema", [
                "$schema": draft7, "dependencies": [
                    "x-mcp-header": ["properties": ["value": ["type": "string"]], "required": ["value"]],
                ],
            ]),
        ]
        for (name, keyword) in literalNames {
            let schema = object.merging(keyword)
            try core.register(tool: ToolDefinition(name: name, inputSchema: schema)) { arguments, _ in
                calls.update { _ = $0.insert(name) }
                return .text(arguments["x-mcp-header"]?.stringValue ?? "missing")
            }
        }
        var invalid = object
        invalid["$schema"] = draft7
        invalid["dependencies"] = ["x-mcp-header": [
            "properties": ["value": ["type": "string", "x-mcp-header": "Off-Chain"]],
        ]]
        try core.register(tool: ToolDefinition(name: "genuine-off-chain", inputSchema: invalid)) { _, _ in
            forbiddenCalls.update { $0 += 1 }
            return .text("unexpected")
        }

        try await withHTTPServer(core) { port, _ in
            let listing = try await post(port, MCPPost(method: "tools/list"))
            #expect(listing.status == 200)
            let tools = try #require(wireResult(listing.json())["tools"] as? [[String: Any]])
            let validNames = Set(literalNames.map(\.0))
            #expect(Set(tools.compactMap { $0["name"] as? String }) == validNames)

            for name in validNames.sorted() {
                let request = ModernHTTPPost(method: "tools/call", params: [
                    "name": name, "arguments": ["x-mcp-header": "literal", "value": "present"],
                ])
                let reply = try await HTTPReply(exchange(port, request.wire(port: port)))
                #expect(reply.status == 200, Comment(rawValue: name))
                let response = try reply.json()
                let result = response["result"] as? [String: Any]
                let content = result?["content"] as? [[String: Any]]
                #expect(response["error"] == nil, Comment(rawValue: name))
                #expect(content?.first?["text"] as? String == "literal", Comment(rawValue: name))
            }
            #expect(calls.current == validNames)

            let blocked = ModernHTTPPost(method: "tools/call", params: [
                "name": "genuine-off-chain", "arguments": ["x-mcp-header": "trigger", "value": "present"],
            ])
            let reply = try await HTTPReply(exchange(port, blocked.wire(port: port)))
            let envelope = try reply.json()
            #expect(envelope["result"] == nil)
            #expect(envelope["error"] != nil)
            #expect(forbiddenCalls.current == 0)
        }
    }

    @Test func ambiguousOrDynamicHeaderMappingsCannotBeListedOrCalled() async throws {
        let core = modernServer()
        let calls = Observation(0)
        let invalid: [String: JSONObject] = [
            "duplicate": ["type": "object", "properties": [
                "one": ["type": "string", "x-mcp-header": "Route"],
                "two": ["type": "object", "properties": ["three": ["type": "boolean", "x-mcp-header": "route"]]],
            ]],
            "array": ["type": "object", "properties": [
                "one": ["type": "array", "items": ["type": "string", "x-mcp-header": "Item"]],
            ]],
            "number": ["type": "object", "properties": [
                "one": ["type": "number", "x-mcp-header": "Number"],
            ]],
            "composition": ["type": "object", "allOf": [
                ["properties": ["one": ["type": "string", "x-mcp-header": "Composed"]]],
            ]],
        ]
        for (name, schema) in invalid {
            try core.register(tool: ToolDefinition(name: name, inputSchema: schema)) { _, _ in
                calls.update { $0 += 1 }
                return .text("forbidden")
            }
        }
        try core.register(tool: ToolDefinition(name: "plain")) { _, _ in .text("plain") }
        try await withHTTPServer(core) { port, _ in
            let response = try await post(port, MCPPost(method: "tools/list"))
            #expect(response.status == 200)
            let tools = try #require(wireResult(response.json())["tools"] as? [[String: Any]])
            #expect(tools.compactMap { $0["name"] as? String } == ["plain"])
            for name in invalid.keys.sorted() {
                let reply = try await post(port, MCPPost(method: "tools/call", name: name))
                let envelope = try reply.json()
                #expect(envelope["result"] == nil)
                #expect(envelope["error"] != nil)
            }
            #expect(calls.current == 0)
        }
    }
}
