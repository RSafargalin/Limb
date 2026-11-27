import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

private let subscriptionIDKey = "io.modelcontextprotocol/subscriptionId"
private let acknowledgement = "notifications/subscriptions/acknowledged"

private func listen(
    id: Any, filter: [String: Any], meta: [String: Any] = [:]
) -> ModernHTTPPost {
    ModernHTTPPost(method: "subscriptions/listen", id: id, params: ["notifications": filter], meta: meta)
}

private func subscriptionNotification(
    _ frame: [String: Any], _ method: String, id: Any
) throws -> [String: Any] {
    #expect(frame["method"] as? String == method)
    #expect(frame["id"] == nil)
    #expect(frame["result"] == nil)
    #expect(frame["error"] == nil)
    let params = try #require(frame["params"] as? [String: Any])
    let meta = try #require(params["_meta"] as? [String: Any])
    checkWireID(meta[subscriptionIDKey], id)
    return params
}

private func checkAcknowledgement(
    _ peer: StreamingHTTPPeer, id: Any, tools: Bool = false, prompts: Bool = false,
    resources: Bool = false, uris: [String] = []
) async throws {
    try await peer.head().checkSSE()
    let ack = try subscriptionNotification(#require(await peer.next()), acknowledgement, id: id)
    let filter = try #require(ack["notifications"] as? [String: Any])
    #expect((filter["toolsListChanged"] as? Bool ?? false) == tools)
    #expect((filter["promptsListChanged"] as? Bool ?? false) == prompts)
    #expect((filter["resourcesListChanged"] as? Bool ?? false) == resources)
    #expect((filter["resourceSubscriptions"] as? [String] ?? []) == uris)
}

private func checkGracefulEnd(_ peer: StreamingHTTPPeer, id: Any) async throws {
    let cancellation = try subscriptionNotification(#require(await peer.next()), "notifications/cancelled", id: id)
    checkWireID(cancellation["requestId"], id)
    let final = try wireResult(#require(await peer.next()), id: id)
    #expect(final["resultType"] as? String == "complete")
    let meta = try #require(final["_meta"] as? [String: Any])
    checkWireID(meta[subscriptionIDKey], id)
    try await peer.checkEnd()
}

@Suite(.serialized) struct HTTPSubscriptionContractTests {
    @Test func ackFilterAndCorrelationRemainScopedToTheirPost() async throws {
        let core = modernServer()
        let selectedURI = "fixture://selected"
        let ignoredURI = "fixture://ignored"
        for uri in [selectedURI, ignoredURI] {
            try core.register(resource: ResourceDefinition(uri: uri, name: uri)) { _, _ in
                [.text(uri: uri, text: "fixture")]
            }
        }
        try core.register(tool: ToolDefinition(name: "no-subscription-logs")) { _, context in
            context.progress(1)
            context.log(.error, "isolated to tool request")
            return .text("done")
        }
        try await withHTTPServer(core) { port, server in
            let tools = try StreamingHTTPPeer(port: port)
            let resources = try StreamingHTTPPeer(port: port)
            let prompts = try StreamingHTTPPeer(port: port)
            try await tools.write(listen(id: "same", filter: ["toolsListChanged": true], meta: [
                "progressToken": 9, "io.modelcontextprotocol/logLevel": "debug",
            ]).wire(port: port))
            try await resources.write(listen(id: "same", filter: [
                "resourceSubscriptions": [selectedURI], "toolsListChanged": false,
            ]).wire(port: port))
            try await prompts.write(listen(id: 6, filter: ["promptsListChanged": true, "resourcesListChanged": true]).wire(port: port))
            try await checkAcknowledgement(tools, id: "same", tools: true)
            try await checkAcknowledgement(resources, id: "same", uris: [selectedURI])
            try await checkAcknowledgement(prompts, id: 6, prompts: true, resources: true)

            core.notifyResourceUpdated(uri: ignoredURI)
            try core.register(resource: ResourceDefinition(uri: "fixture://new", name: "new")) { _, _ in [] }
            _ = try subscriptionNotification(#require(await prompts.next()), "notifications/resources/list_changed", id: 6)
            let call = ModernHTTPPost(method: "tools/call", id: "same", params: [
                "name": "no-subscription-logs", "arguments": [String: String](),
            ], meta: ["progressToken": 9, "io.modelcontextprotocol/logLevel": "error"])
            let ordinary = try StreamingHTTPPeer(port: port)
            try await ordinary.write(call.wire(port: port))
            try await ordinary.head().checkSSE()
            let progress = try #require(await ordinary.next())
            #expect(progress["method"] as? String == "notifications/progress")
            let log = try #require(await ordinary.next())
            #expect(log["method"] as? String == "notifications/message")
            let result = try wireResult(#require(await ordinary.next()), id: "same")
            #expect(try wireText(result) == "done")
            try await ordinary.checkEnd()

            try core.register(tool: ToolDefinition(name: "new-tool")) { _, _ in .text("new") }
            try core.register(prompt: PromptDefinition(name: "new-prompt")) { _, _ in PromptResult(messages: [.user("new")]) }
            core.notifyResourceUpdated(uri: selectedURI)
            _ = try subscriptionNotification(#require(await tools.next()), "notifications/tools/list_changed", id: "same")
            let changed = try subscriptionNotification(#require(await resources.next()), "notifications/resources/updated", id: "same")
            #expect(changed["uri"] as? String == selectedURI)
            _ = try subscriptionNotification(#require(await prompts.next()), "notifications/prompts/list_changed", id: 6)

            async let stopped = boundedStop(server)
            try await checkGracefulEnd(tools, id: "same")
            try await checkGracefulEnd(resources, id: "same")
            try await checkGracefulEnd(prompts, id: 6)
            let stopResult = await stopped
            #expect(stopResult)
        }
    }

    @Test func aFullSubscriptionQuotaRejectsBeforeHeadAndDisconnectPermitsReopenWithoutReplay() async throws {
        let core = modernServer()
        let firstURI = "fixture://earlier"
        let laterURI = "fixture://later"
        for uri in [firstURI, laterURI] {
            try core.register(resource: ResourceDefinition(uri: uri, name: uri)) { _, _ in []
            }
        }
        let uris = [firstURI, laterURI]
        try core.register(tool: ToolDefinition(name: "update-resource")) { _, _ in
            core.notifyResourceUpdated(uri: firstURI)
            return .text("published")
        }
        let limits = HTTPServerLimits(maxActiveRequests: 1, maxSubscriptions: 1)
        try await withHTTPServer(core, configuration: .init(limits: limits)) { port, server in
            let existing = try StreamingHTTPPeer(port: port)
            let request = listen(id: 31, filter: ["resourceSubscriptions": uris])
            try await existing.write(request.wire(port: port))
            try await checkAcknowledgement(existing, id: 31, uris: uris)
            let refused = try await HTTPReply(exchange(port, request.wire(port: port)))
            #expect(refused.status == 503)
            #expect(refused.headers["content-type"]?.contains("text/event-stream") != true)
            let published = try await post(port, MCPPost(method: "tools/call", name: "update-resource"))
            #expect(try firstText(published) == "published")
            let prior = try subscriptionNotification(#require(await existing.next()), "notifications/resources/updated", id: 31)
            #expect(prior["uri"] as? String == firstURI)
            existing.disconnect()

            let cutoff = ContinuousClock.now + .seconds(4)
            var reopened: StreamingHTTPPeer?
            while ContinuousClock.now < cutoff {
                let candidate = try StreamingHTTPPeer(port: port)
                try await candidate.write(request.wire(port: port, fields: [("Last-Event-ID", "prior")]))
                let head = try await candidate.head(within: ContinuousClock.now.duration(to: cutoff))
                if head.status == 200 {
                    reopened = candidate
                    break
                }
                #expect(head.status == 503)
                try await Task.sleep(for: .milliseconds(20))
            }
            let new = try #require(reopened)
            try await checkAcknowledgement(new, id: 31, uris: uris)
            core.notifyResourceUpdated(uri: laterURI)
            let subsequent = try subscriptionNotification(#require(await new.next()), "notifications/resources/updated", id: 31)
            #expect(subsequent["uri"] as? String == laterURI)
            async let stopped = boundedStop(server)
            try await checkGracefulEnd(new, id: 31)
            let stopResult = await stopped
            #expect(stopResult)
        }
    }

    @Test func acknowledgedSubscriptionOutlivesRequestDeadlineThenExpiresGracefully() async throws {
        let core = modernServer()
        let limits = HTTPServerLimits(
            requestTimeout: .milliseconds(800), maxSubscriptions: 1, subscriptionLifetime: .seconds(3))
        try await withHTTPServer(core, configuration: .init(limits: limits)) { port, server in
            let peer = try StreamingHTTPPeer(port: port)
            let request = listen(id: "expiry", filter: ["toolsListChanged": true])
            try await peer.write(request.wire(port: port))
            try await checkAcknowledgement(peer, id: "expiry", tools: true)
            do {
                _ = try await peer.next(within: .milliseconds(1100))
                Issue.record("subscription closed or produced a frame during its idle interval")
            } catch let failure as PeerFailure {
                #expect(failure.description == "socket deadline expired")
            }

            try core.register(tool: ToolDefinition(name: "after-ordinary-deadline")) { _, _ in .text("new") }
            _ = try subscriptionNotification(#require(await peer.next()), "notifications/tools/list_changed", id: "expiry")
            try await checkGracefulEnd(peer, id: "expiry")

            let recovered = try StreamingHTTPPeer(port: port)
            try await recovered.write(request.wire(port: port))
            try await checkAcknowledgement(recovered, id: "expiry", tools: true)
            async let stopped = boundedStop(server)
            try await checkGracefulEnd(recovered, id: "expiry")
            let stopResult = await stopped
            #expect(stopResult)
        }
    }
}
