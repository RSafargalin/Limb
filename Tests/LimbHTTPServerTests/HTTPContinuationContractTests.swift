import Foundation
import LimbCore
import LimbServer
import Testing

private let preferenceForm: JSONObject = [
    "type": "object", "properties": ["plant": ["type": "string"]], "required": ["plant"],
]

private func unaryReply(_ port: UInt16, _ request: ModernHTTPPost) async throws -> HTTPReply {
    try await HTTPReply(exchange(port, request.wire(port: port)))
}

private func requireInput(
    _ result: [String: Any], key: String, method: String
) throws -> (params: [String: Any]?, state: String) {
    #expect(result["resultType"] as? String == "input_required")
    let requests = try #require(result["inputRequests"] as? [String: [String: Any]])
    #expect(Set(requests.keys) == Set([key]))
    let request = try #require(requests[key])
    #expect(request["method"] as? String == method)
    #expect(request["id"] == nil)
    #expect(request["jsonrpc"] == nil)
    let state = try #require(result["requestState"] as? String)
    try #require(!state.isEmpty)
    return (request["params"] as? [String: Any], state)
}

private func retry(
    _ original: ModernHTTPPost, id: Int, state: String, responses: [String: Any]
) -> ModernHTTPPost {
    var request = original
    request.id = id
    request.meta = [:]
    request.params["requestState"] = state
    request.params["inputResponses"] = responses
    return request
}

@Suite(.serialized) struct HTTPContinuationContractTests {
    @Test func toolElicitationResumesOnNewPostAndRejectsTamperedOrMisboundStateBeforeDispatch() async throws {
        let core = modernServer()
        let entered = Observation(0)
        let completed = Observation<[String]>([])
        try core.register(tool: ToolDefinition(name: "label")) { arguments, context in
            entered.update { $0 += 1 }
            let prefix = arguments["prefix"]?.stringValue ?? ""
            let answer = try await context.elicit("preference", message: "Choose a plant", schema: preferenceForm)
            let label = prefix + (answer.content?["plant"]?.stringValue ?? "")
            completed.update { $0.append(label) }
            return .text(label)
        }
        try await withHTTPServer(core) { port, _ in
            let initial = ModernHTTPPost(method: "tools/call", id: 101, params: [
                "name": "label", "arguments": ["prefix": "Plant: "],
            ], capabilities: ["elicitation": ["form": [String: String]()]])
            let reply = try await unaryReply(port, initial)
            #expect(reply.status == 200)
            let needed = try wireResult(reply.json(), id: 101)
            let elicitation = try requireInput(needed, key: "preference", method: "elicitation/create")
            #expect(elicitation.params?["mode"] as? String == "form")
            #expect(elicitation.params?["message"] as? String == "Choose a plant")
            #expect(elicitation.params?["requestedSchema"] != nil)
            #expect(needed["content"] == nil)
            #expect(entered.current == 1)
            #expect(completed.current.isEmpty)

            let responses: [String: Any] = [
                "preference": ["action": "accept", "content": ["plant": "fern"]],
            ]
            var tampered = Array(elicitation.state.utf8)
            let index = tampered.count / 2
            tampered[index] = tampered[index] == 0x41 ? 0x42 : 0x41
            var misbound = retry(initial, id: 104, state: elicitation.state, responses: responses)
            misbound.params["arguments"] = ["prefix": "Wrong: "]
            for bad in [
                retry(initial, id: 102, state: "not-a-state", responses: responses),
                retry(initial, id: 103, state: String(decoding: tampered, as: UTF8.self), responses: responses),
                misbound,
            ] {
                let rejected = try await unaryReply(port, bad)
                try rejected.checkError(-32602, id: bad.id as? Int)
                #expect(entered.current == 1)
                #expect(completed.current.isEmpty)
            }

            let completedReply = try await unaryReply(port, retry(initial, id: 105, state: elicitation.state, responses: responses))
            #expect(completedReply.status == 200)
            let result = try wireResult(completedReply.json(), id: 105)
            #expect(result["resultType"] as? String == "complete")
            #expect(result["requestState"] == nil)
            #expect(result["inputRequests"] == nil)
            #expect(try wireText(result) == "Plant: fern")
            #expect(entered.current == 2)
            #expect(completed.current == ["Plant: fern"])
        }
    }

    @Test func resourceRootsAndPromptSamplingUseOnlyMRTRFramesAndContinueWithNewIDs() async throws {
        let core = modernServer()
        let uri = "fixture://workspace"
        try core.register(resource: ResourceDefinition(uri: uri, name: "workspace")) { request, context in
            let roots = try await context.roots("workspace")
            return [.text(uri: request.uri, text: roots.map(\.uri).joined(separator: ","))]
        }
        try core.register(prompt: PromptDefinition(name: "summary", arguments: [PromptArgument(name: "topic", required: true)])) { arguments, context in
            context.progress(1)
            let topic = arguments["topic"] ?? ""
            let sample = try await context.sample("draft", SamplingRequest(prompt: "Summarize \(topic)", maxTokens: 20))
            return PromptResult(messages: [.user(topic + ": " + (sample.text ?? ""))])
        }
        try await withHTTPServer(core) { port, _ in
            let resource = ModernHTTPPost(method: "resources/read", id: 201, params: ["uri": uri], capabilities: ["roots": [String: String]()])
            let initialResource = try await unaryReply(port, resource)
            #expect(initialResource.status == 200)
            let roots = try requireInput(wireResult(initialResource.json(), id: 201), key: "workspace", method: "roots/list")
            let resumedResource = try await unaryReply(port, retry(resource, id: 202, state: roots.state, responses: [
                "workspace": ["roots": [["uri": "file:///workspace"]]],
            ]))
            #expect(resumedResource.status == 200)
            let contents = try wireResult(resumedResource.json(), id: 202)
            #expect(contents["resultType"] as? String == "complete")
            let entries = try #require(contents["contents"] as? [[String: Any]])
            #expect(entries.count == 1)
            #expect(entries.first?["uri"] as? String == uri)
            #expect(entries.first?["text"] as? String == "file:///workspace")

            let prompt = ModernHTTPPost(method: "prompts/get", id: 301, params: [
                "name": "summary", "arguments": ["topic": "Swift"],
            ], meta: ["progressToken": "draft"], capabilities: ["sampling": [String: String]()])
            let stream = try StreamingHTTPPeer(port: port)
            try await stream.write(prompt.wire(port: port))
            try await stream.head().checkSSE()
            let progress = try #require(await stream.next())
            #expect(progress["method"] as? String == "notifications/progress")
            #expect(progress["id"] == nil)
            #expect((progress["params"] as? [String: Any])?["progressToken"] as? String == "draft")
            let inputRequired = try wireResult(#require(await stream.next()), id: 301)
            let sampling = try requireInput(inputRequired, key: "draft", method: "sampling/createMessage")
            #expect(sampling.params?["maxTokens"] as? Int == 20)
            let requests = try #require(sampling.params?["messages"] as? [[String: Any]])
            #expect(requests.first?["role"] as? String == "user")
            let requestContent = try #require(requests.first?["content"] as? [String: Any])
            #expect(requestContent["text"] as? String == "Summarize Swift")
            try await stream.checkEnd()

            let resumedPrompt = try await unaryReply(port, retry(prompt, id: 302, state: sampling.state, responses: [
                "draft": ["role": "assistant", "content": ["type": "text", "text": "Concurrent programming"], "model": "fixture"],
            ]))
            #expect(resumedPrompt.status == 200)
            let answer = try wireResult(resumedPrompt.json(), id: 302)
            #expect(answer["resultType"] as? String == "complete")
            let messages = try #require(answer["messages"] as? [[String: Any]])
            #expect(messages.count == 1)
            #expect(messages.first?["role"] as? String == "user")
            let content = try #require(messages.first?["content"] as? [String: Any])
            #expect(content["text"] as? String == "Swift: Concurrent programming")
        }
    }

    @Test func inputKindsAndElicitationModesRequireTheirOwnCapability() async throws {
        let core = modernServer()
        try core.register(tool: ToolDefinition(name: "ask-kind")) { arguments, context in
            switch arguments["kind"]?.stringValue {
            case "form": _ = try await context.elicit("ask", message: "Choose a plant", schema: preferenceForm)
            case "url": _ = try await context.elicit("ask", message: "Open the page", url: "https://example.com/fixture", elicitationID: "fixture")
            case "roots": _ = try await context.roots("ask")
            case "sampling": _ = try await context.sample("ask", SamplingRequest(prompt: "Choose a plant", maxTokens: 8))
            default: throw PeerFailure("unexpected fixture kind")
            }
            return .text("answered")
        }
        try await withHTTPServer(core) { port, _ in
            let noFields = [String: String]()
            let form = ["elicitation": ["form": noFields]]
            let url = ["elicitation": ["url": noFields]]
            let cases: [(kind: String, capabilities: [String: Any], required: String, method: String?)] = [
                ("form", url, "elicitation", nil),
                ("url", form, "elicitation", nil),
                ("roots", form, "roots", nil),
                ("sampling", ["roots": noFields], "sampling", nil),
                ("url", url, "elicitation", "elicitation/create"),
            ]
            for (offset, item) in cases.enumerated() {
                let id = 401 + offset
                let request = ModernHTTPPost(method: "tools/call", id: id, params: [
                    "name": "ask-kind", "arguments": ["kind": item.kind],
                ], capabilities: item.capabilities)
                let reply = try await unaryReply(port, request)
                if let method = item.method {
                    #expect(reply.status == 200)
                    let input = try requireInput(wireResult(reply.json(), id: id), key: "ask", method: method)
                    #expect(input.params?["mode"] as? String == "url")
                    #expect(input.params?["url"] as? String == "https://example.com/fixture")
                } else {
                    #expect(reply.status == 400)
                    try reply.checkError(-32021, id: id)
                    let envelope = try reply.json()
                    let error = try #require(envelope["error"] as? [String: Any])
                    let data = try #require(error["data"] as? [String: Any])
                    let required = try #require(data["requiredCapabilities"] as? [String: Any])
                    #expect(required[item.required] != nil)
                }
            }
        }
    }
}
