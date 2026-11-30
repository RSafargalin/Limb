import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

private let backgroundVersion = "2025-11-25"
private let initializedBody = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#

private func backgroundConfiguration(
    limits: HTTPServerLimits = .init(), postSSE: Bool = false
) -> HTTPServerConfiguration {
    var configuration = HTTPServerConfiguration(limits: limits, enableLegacyPostSSE: postSSE)
    configuration.enableLegacyBackgroundSSE = true
    return configuration
}

private func backgroundWire(
    _ port: UInt16, _ session: String? = nil, version: String? = backgroundVersion,
    accept: String = "text/event-stream", body: String = "", fields: [(String, String)] = []
) -> String {
    legacyWire(port, body, verb: "GET", session: session, version: version, fields: [("Accept", accept)] + fields)
}

private func checkBackgroundHead(_ head: StreamingHTTPHead) throws {
    try #require(head.status == 200)
    try #require(head.headers["content-type"]?.lowercased().hasPrefix("text/event-stream") == true)
    #expect(head.headers["mcp-session-id"] == nil)
}

private func openBackground(
    _ port: UInt16, _ session: String, version: String? = backgroundVersion, fin: Bool = false
) async throws -> StreamingHTTPPeer {
    let peer = try StreamingHTTPPeer(port: port)
    try await peer.write(backgroundWire(port, session, version: version))
    if fin { try peer.finishSending() }
    try await checkBackgroundHead(peer.head())
    return peer
}

@discardableResult
private func backgroundNotification(_ peer: StreamingHTTPPeer, _ method: String) async throws -> [String: Any]? {
    let frame = try #require(await peer.next())
    try #require(frame["method"] as? String == method)
    #expect(frame["id"] == nil)
    #expect(frame["result"] == nil)
    #expect(frame["error"] == nil)
    return frame["params"] as? [String: Any]
}

private func checkBackgroundIdle(_ peer: StreamingHTTPPeer, within timeout: Duration = .milliseconds(150)) async throws {
    do {
        let next = try await peer.next(within: timeout)
        Issue.record(next == nil ? "background stream ended during its idle interval" : "unexpected background frame")
    } catch let failure as PeerFailure {
        try #require(failure.description == "socket deadline expired")
    }
}

private func changeSubscription(_ port: UInt16, _ session: String, _ action: String, uri: String, id: Int) async throws {
    let request = legacyRequest("resources/\(action)", id: id, params: #"{"uri":"\#(uri)"}"#)
    _ = try await legacyResult(legacyExchange(port, request, session: session), id: id)
}

@Suite(.serialized) struct HTTPLegacyBackgroundSSEContractTests {
    @Test(arguments: [false, true], [false, true])
    func getAndPostFlagsOperateIndependently(_ getSSE: Bool, _ postSSE: Bool) async throws {
        for dual in [false, true] {
            var configuration = HTTPServerConfiguration(enableLegacyPostSSE: postSSE)
            #expect(!configuration.enableLegacyBackgroundSSE)
            configuration.enableLegacyBackgroundSSE = getSSE
            try await withHTTPServer(legacyServer(dual: dual), configuration: configuration) { port, _ in
                let session = try await readySession(port)
                if getSSE {
                    let get = try await openBackground(port, session, version: nil)
                    try await checkBackgroundIdle(get)
                    get.disconnect()
                } else {
                    let reply = try await HTTPReply(exchange(port, backgroundWire(port, session)))
                    #expect(reply.status == 405)
                }

                let ping = legacyRequest("ping", id: 2)
                if postSSE {
                    let postPeer = try StreamingHTTPPeer(port: port)
                    try await postPeer.write(legacyWire(port, ping, session: session))
                    try await checkBackgroundHead(postPeer.head())
                    _ = try wireResult(#require(await postPeer.next()), id: 2)
                    try await postPeer.checkEnd()
                } else {
                    let reply = try await legacyExchange(port, ping, session: session)
                    #expect(reply.headers["content-type"]?.hasPrefix("application/json") == true)
                    _ = try legacyResult(reply, id: 2)
                }
            }
        }
    }

    @Test func validatesProfileHeadersReadyPhaseAndEmptyBodyBeforeOpening() async throws {
        try await withHTTPServer(legacyServer(dual: true), configuration: backgroundConfiguration()) { port, _ in
            let handshake = try await legacyExchange(port, legacyInitialize())
            #expect(handshake.headers["content-type"]?.hasPrefix("application/json") == true)
            let session = try sessionID(handshake)
            let beforeAck = try await HTTPReply(exchange(port, backgroundWire(port, session)))
            #expect(beforeAck.status == 400)
            let ack = try await legacyExchange(port, initializedBody, session: session, version: backgroundVersion)
            try #require(ack.status == 202)
            #expect(ack.body.isEmpty)

            let get = backgroundWire(port, session)
            for (wire, status) in [
                (backgroundWire(port, version: nil), 405),
                (backgroundWire(port, session, version: "2026-07-28"), 405),
                (backgroundWire(port), 400),
                (backgroundWire(port, "bad session"), 400),
                (backgroundWire(port, session, version: "2025-06-18"), 400),
                (backgroundWire(port, session, fields: [("MCP-Protocol-Version", backgroundVersion)]), 400),
                (backgroundWire(port, "unknown-session", fields: [("Last-Event-ID", "prior")]), 404),
                (backgroundWire(port, session, accept: "application/json"), 406),
                (backgroundWire(port, session, accept: "*/*, text/event-stream;q=0"), 406),
                (backgroundWire(port, session, fields: [("Last-Event-ID", "prior")]), 409),
                (backgroundWire(port, session, body: "x", fields: [("Content-Length", "1")]), 400),
                (backgroundWire(port, session, fields: [("Content-Length", "0"), ("Content-Length", "1")]), 400),
                (backgroundWire(port, session, fields: [("Origin", "https://disallowed.example")]), 403),
                (get.replacingOccurrences(of: "Host: 127.0.0.1:\(port)", with: "Host: other.example:\(port)"), 400),
                (get.replacingOccurrences(of: "GET /mcp ", with: "GET /other "), 404),
            ] {
                let reply = try await HTTPReply(exchange(port, wire))
                #expect(reply.status == status, "GET status mismatch for \(wire)")
                #expect(reply.headers["content-type"]?.hasPrefix("text/event-stream") != true)
            }

            let peer = try StreamingHTTPPeer(port: port)
            // A response must wait for the terminal chunk, even when the decoded GET body is empty.
            let chunked = backgroundWire(port, session, fields: [("Transfer-Encoding", "chunked")])
            try await peer.write(chunked)
            do {
                _ = try await peer.head(within: .milliseconds(150))
                Issue.record("background HEAD preceded complete HTTP body framing")
            } catch let failure as PeerFailure {
                try #require(failure.description == "socket deadline expired")
            }
            try await peer.write("0\r\n\r\n")
            try await checkBackgroundHead(peer.head())
            try await checkBackgroundIdle(peer)

            let deleted = try await legacyExchange(port, verb: "DELETE", session: session)
            #expect(deleted.status == 204)
            #expect(deleted.body.isEmpty)
            try #expect(await peer.next() == nil)
            let stale = try await HTTPReply(exchange(port, backgroundWire(port, session)))
            #expect(stale.status == 404)
        }
    }

    @Test func broadcastsListChangesOncePerSessionAndSelectsAnAdmittedSurvivor() async throws {
        let core = legacyServer(dual: true)
        try core.register(tool: ToolDefinition(name: "seed-tool")) { _, _ in .text("seed") }
        try core.register(prompt: PromptDefinition(name: "seed-prompt")) { _, _ in
            PromptResult(messages: [.user("seed")])
        }
        let limits = HTTPServerLimits(maxSubscriptions: 4)
        try await withHTTPServer(core, configuration: backgroundConfiguration(limits: limits)) { port, _ in
            let modernStream = try StreamingHTTPPeer(port: port)
            let listen = ModernHTTPPost(method: "subscriptions/listen", id: "modern-tools", params: [
                "notifications": ["toolsListChanged": true],
            ])
            try await modernStream.write(listen.wire(port: port))
            try await modernStream.head().checkSSE()
            try await backgroundNotification(modernStream, "notifications/subscriptions/acknowledged")
            let firstSession = try await readySession(port)
            let secondSession = try await readySession(port)
            let first = try await openBackground(port, firstSession)
            let standby = try await openBackground(port, firstSession)
            let other = try await openBackground(port, secondSession)

            let schema: JSONObject = [
                "type": "object", "properties": ["value": ["type": "string", "x-mcp-header": "not a field name"]],
            ]
            try core.register(tool: ToolDefinition(name: "legacy-visible", inputSchema: schema)) { _, _ in .text("tool") }
            try await backgroundNotification(first, "notifications/tools/list_changed")
            try await backgroundNotification(other, "notifications/tools/list_changed")
            try await checkBackgroundIdle(standby)
            try await checkBackgroundIdle(modernStream)

            let tools = try await legacyResult(legacyExchange(port, legacyRequest("tools/list", id: 2), session: firstSession), id: 2)
            let legacyTools = try #require(tools["tools"] as? [[String: Any]])
            #expect(legacyTools.compactMap { $0["name"] as? String }.contains("legacy-visible"))
            let modern = try await post(port, MCPPost(method: "tools/list"))
            let modernTools = try #require(try legacyResult(modern, id: 17)["tools"] as? [[String: Any]])
            #expect(!modernTools.compactMap { $0["name"] as? String }.contains("legacy-visible"))

            try first.resetConnection()
            // A full GET quota gives an observable barrier for removal of the reset connection.
            let replacement = try await reopenBackground(port, secondSession)
            try core.register(prompt: PromptDefinition(name: "new-prompt")) { _, _ in
                PromptResult(messages: [.user("example")])
            }
            try await backgroundNotification(standby, "notifications/prompts/list_changed")
            try await backgroundNotification(other, "notifications/prompts/list_changed")
            try await checkBackgroundIdle(replacement)
            try core.register(tool: ToolDefinition(name: "visible-in-both")) { _, _ in .text("new") }
            try await backgroundNotification(modernStream, "notifications/tools/list_changed")
            try await backgroundNotification(standby, "notifications/tools/list_changed")
            try await backgroundNotification(other, "notifications/tools/list_changed")
        }
    }
}

private func reopenBackground(
    _ port: UInt16, _ session: String, within timeout: Duration = .seconds(3)
) async throws -> StreamingHTTPPeer {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        let peer = try StreamingHTTPPeer(port: port)
        try await peer.write(backgroundWire(port, session))
        let head = try await peer.head()
        if head.status == 200 {
            try checkBackgroundHead(head)
            return peer
        }
        try #require(head.status == 503)
        try await Task.sleep(for: .milliseconds(20))
    }
    throw PeerFailure("background stream quota was not released")
}

extension HTTPLegacyBackgroundSSEContractTests {
    @Test func subscriptionsUseExactURIsAndSurviveStreamLifetimeWithoutReplay() async throws {
        let core = modernServer {
            $0.supportedVersions = [.v2025_11_25]
            $0.budgets.maxSubscribedResources = 2
        }
        let exact = "fixture://host/one%2Ftwo"
        let variant = "fixture://host/one%2ftwo"
        let otherURI = "fixture://host/other"
        for uri in [exact, variant, otherURI] {
            try core.register(resource: ResourceDefinition(uri: uri, name: uri)) { _, _ in [] }
        }
        try core.register(tool: ToolDefinition(name: "before-initialize")) { _, _ in .text("ready") }
        try core.register(prompt: PromptDefinition(name: "before-initialize")) { _, _ in
            PromptResult(messages: [.user("ready")])
        }
        let limits = HTTPServerLimits(maxSubscriptions: 1, subscriptionLifetime: .seconds(3))
        try await withHTTPServer(core, configuration: backgroundConfiguration(limits: limits)) { port, server in
            let handshake = try await legacyExchange(port, legacyInitialize())
            let session = try sessionID(handshake)
            let capabilities = try #require(try legacyResult(handshake, id: 1)["capabilities"] as? [String: Any])
            for family in ["tools", "prompts", "resources"] {
                let capability = try #require(capabilities[family] as? [String: Any])
                #expect(capability["listChanged"] as? Bool == true, "family \(family)")
                if family == "resources" { #expect(capability["subscribe"] as? Bool == true) }
            }
            let ack = try await legacyExchange(port, initializedBody, session: session)
            try #require(ack.status == 202)
            #expect(ack.body.isEmpty)
            try await changeSubscription(port, session, "subscribe", uri: exact, id: 2)
            try await changeSubscription(port, session, "subscribe", uri: exact, id: 3)
            try await changeSubscription(port, session, "subscribe", uri: otherURI, id: 4)

            let overBudgetRequest = legacyRequest("resources/subscribe", id: 5, params: #"{"uri":"\#(variant)"}"#)
            let overBudget = try await legacyExchange(port, overBudgetRequest, session: session)
            #expect(overBudget.status == 200)
            let envelope = try overBudget.json()
            checkWireID(envelope["id"], 5)
            let error = try #require(envelope["error"] as? [String: Any])
            #expect(error["code"] as? Int == -31001)
            #expect(envelope["result"] == nil)

            let first = try await openBackground(port, session, fin: true)
            core.notifyResourceUpdated(uri: variant)
            core.notifyResourceUpdated(uri: exact)
            let selected = try await backgroundNotification(first, "notifications/resources/updated")
            let selectedURI = try #require(selected?["uri"] as? String)
            #expect(Array(selectedURI.utf8) == Array(exact.utf8))
            try core.register(resourceTemplate: ResourceTemplateDefinition(uriTemplate: "fixture://host/{part}", name: "template")) {
                _, _ in []
            }
            try await backgroundNotification(first, "notifications/resources/list_changed")
            try #expect(await first.next() == nil)

            // The old socket has ended; publish while this session has no listening GET.
            core.notifyResourceUpdated(uri: exact)
            let reopened = try await reopenBackground(port, session)
            core.notifyResourceUpdated(uri: otherURI)
            let afterReopen = try await backgroundNotification(reopened, "notifications/resources/updated")
            #expect(afterReopen?["uri"] as? String == otherURI)

            try await changeSubscription(port, session, "unsubscribe", uri: exact, id: 6)
            core.notifyResourceUpdated(uri: exact)
            core.notifyResourceUpdated(uri: otherURI)
            let afterUnsubscribe = try await backgroundNotification(reopened, "notifications/resources/updated")
            #expect(afterUnsubscribe?["uri"] as? String == otherURI)

            try await changeSubscription(port, session, "subscribe", uri: variant, id: 7)
            core.notifyResourceUpdated(uri: variant)
            let afterResubscribe = try await backgroundNotification(reopened, "notifications/resources/updated")
            let variantURI = try #require(afterResubscribe?["uri"] as? String)
            #expect(Array(variantURI.utf8) == Array(variant.utf8))

            try #require(await boundedStop(server))
            try #expect(await reopened.next() == nil)
        }
    }

    @Test func holdsSharedSubscriptionQuotaPastRequestDeadlineAndRefreshesSessionIdleOnExpiry() async throws {
        let core = legacyServer(dual: true)
        try core.register(tool: ToolDefinition(name: "before-deadlines")) { _, _ in .text("ready") }
        let limits = HTTPServerLimits(
            requestTimeout: .seconds(1), maxSubscriptions: 1, subscriptionLifetime: .seconds(4),
            legacySessionIdleTimeout: .milliseconds(1800)
        )
        try await withHTTPServer(core, configuration: backgroundConfiguration(limits: limits)) { port, _ in
            let session = try await readySession(port)
            let get = try await openBackground(port, session)
            try await checkBackgroundIdle(get, within: .milliseconds(2100))

            let modernListen = ModernHTTPPost(method: "subscriptions/listen", id: "quota", params: [
                "notifications": ["toolsListChanged": true],
            ])
            let denied = try await HTTPReply(exchange(port, modernListen.wire(port: port)))
            #expect(denied.status == 503)
            #expect(denied.headers["content-type"]?.hasPrefix("text/event-stream") != true)
            let secondGetDenied = try await HTTPReply(exchange(port, backgroundWire(port, session)))
            #expect(secondGetDenied.status == 503)

            try core.register(tool: ToolDefinition(name: "after-deadlines")) { _, _ in .text("ready") }
            try await backgroundNotification(get, "notifications/tools/list_changed")
            try #expect(await get.next() == nil)

            let modern = try StreamingHTTPPeer(port: port)
            try await modern.write(modernListen.wire(port: port))
            try await modern.head().checkSSE()
            let acknowledged = try #require(await modern.next())
            #expect(acknowledged["method"] as? String == "notifications/subscriptions/acknowledged")
            let stillReady = try await HTTPReply(exchange(port, backgroundWire(port, session)))
            #expect(stillReady.status == 503)
            modern.disconnect()

            // Avoid touching the session while the refreshed idle timer runs.
            try await Task.sleep(for: .milliseconds(2200))
            let expired = try await HTTPReply(exchange(port, backgroundWire(port, session)))
            #expect(expired.status == 404)
        }
    }

    @Test func independentGetDoesNotShareTheActivePostSlotOrItsCausalFrames() async throws {
        let core = legacyServer()
        let entered = Observation(false)
        let release = Observation(false)
        let cancelled = Observation(false)
        try core.register(tool: ToolDefinition(name: "held")) { _, context in
            try await withTaskCancellationHandler {
                entered.update { $0 = true }
                guard await observe(within: .seconds(8), { release.current }) else {
                    throw PeerFailure("held tool gate expired")
                }
                try Task.checkCancellation()
                context.progress(1)
                context.log(.warning, "causal")
                return .text("held")
            } onCancel: {
                cancelled.update { $0 = true }
            }
        }

        let limits = HTTPServerLimits(maxActiveRequests: 1, maxSubscriptions: 1)
        try await withHTTPServer(core, configuration: backgroundConfiguration(limits: limits, postSSE: true)) { port, _ in
            defer { release.update { $0 = true } }
            let session = try await readySession(port)
            let call = legacyRequest("tools/call", id: 2, params: #"{"name":"held","_meta":{"progressToken":"post"}}"#)
            let postPeer = try StreamingHTTPPeer(port: port)
            try await postPeer.write(legacyWire(port, call, session: session))
            try await checkBackgroundHead(postPeer.head())
            try #require(await observe { entered.current })
            let rejectedPost = try await legacyExchange(port, legacyRequest("ping", id: 3), session: session)
            #expect(rejectedPost.status == 503)

            let background = try await openBackground(port, session)
            try core.register(tool: ToolDefinition(name: "while-held")) { _, _ in .text("new") }
            try await backgroundNotification(background, "notifications/tools/list_changed")
            try background.resetConnection()
            let replacement = try await reopenBackground(port, session)
            release.update { $0 = true }

            let progress = try await backgroundNotification(postPeer, "notifications/progress")
            #expect(progress?["progressToken"] as? String == "post")
            let log = try await backgroundNotification(postPeer, "notifications/message")
            #expect(log?["data"] as? String == "causal")
            let result = try wireResult(#require(await postPeer.next()), id: 2)
            #expect(try wireText(result) == "held")
            try await postPeer.checkEnd()
            #expect(!cancelled.current)
            try core.register(tool: ToolDefinition(name: "after-post")) { _, _ in .text("new") }
            try await backgroundNotification(replacement, "notifications/tools/list_changed")
        }
    }
}

extension HTTPLegacyBackgroundSSEContractTests {
    @Test func overflowingSelectedStreamReleasesItsQuotaWithoutTryingTheStandby() async throws {
        let core = legacyServer()
        let largeURI = "fixture://background/" + String(repeating: "x", count: 1024)
        let shortURI = "fixture://background/next"
        try core.register(resource: ResourceDefinition(uri: shortURI, name: "fixture")) { _, _ in [] }
        let limits = HTTPServerLimits(maxSSEEventBytes: 256, maxSubscriptions: 2)
        try await withHTTPServer(core, configuration: backgroundConfiguration(limits: limits)) { port, _ in
            let session = try await readySession(port)
            try await changeSubscription(port, session, "subscribe", uri: largeURI, id: 2)
            try await changeSubscription(port, session, "subscribe", uri: shortURI, id: 3)
            let selected = try await openBackground(port, session)
            let standby = try await openBackground(port, session)

            core.notifyResourceUpdated(uri: largeURI)
            try #require(await selected.next() == nil)
            let replacement = try await reopenBackground(port, session)
            core.notifyResourceUpdated(uri: shortURI)
            let afterOverflow = try await backgroundNotification(standby, "notifications/resources/updated")
            #expect(afterOverflow?["uri"] as? String == shortURI)
            try await checkBackgroundIdle(replacement)
        }
    }
}

extension HTTPLegacyBackgroundSSEContractTests {
    @Test func aSlowReaderReleasesBothQuotasOnWriteTimeoutAndLeavesOtherStreamsLive() async throws {
        let core = modernServer {
            $0.supportedVersions = [.v2025_11_25]
            $0.budgets.maxResponseBytes = 12 << 20
            $0.budgets.maxOutboundBytes = 16 << 20
            $0.budgets.maxSubscribedResourceBytes = 12 << 20
        }
        let largeURI = "fixture://background/" + String(repeating: "x", count: 8 << 20)
        let markerURI = "fixture://background/available"
        try core.register(resource: ResourceDefinition(uri: markerURI, name: "available")) { _, _ in [] }
        let limits = HTTPServerLimits(
            maxConnections: 3, maxBodyBytes: 10 << 20, maxBufferedBodyBytes: 12 << 20,
            responseWriteTimeout: .seconds(2), requestTimeout: .seconds(15),
            maxSSEEventBytes: 10 << 20, maxQueuedSSEBytes: 11 << 20, maxBufferedSSEBytes: 12 << 20,
            maxSubscriptions: 2, subscriptionLifetime: .seconds(30)
        )
        try await withHTTPServer(core, configuration: backgroundConfiguration(limits: limits)) { port, _ in
            let slowSession = try await readySession(port)
            let otherSession = try await readySession(port)
            try await changeSubscription(port, slowSession, "subscribe", uri: largeURI, id: 2)
            try await changeSubscription(port, slowSession, "subscribe", uri: markerURI, id: 3)
            try await changeSubscription(port, otherSession, "subscribe", uri: markerURI, id: 2)

            let slow = try HTTPPeer(port: port, smallReceiveBuffer: true)
            defer { slow.disconnect() }
            try await slow.write(backgroundWire(port, slowSession))
            let headEnd = Data("\r\n\r\n".utf8)
            let headDeadline = ContinuousClock.now + .seconds(4)
            var received = Data()
            while received.range(of: headEnd) == nil {
                received.append(try #require(await slow.readSlice(until: headDeadline)))
                try #require(received.count <= 16 << 10)
            }
            let boundary = try #require(received.range(of: headEnd))
            try checkBackgroundHead(StreamingHTTPHead(Data(received[..<boundary.lowerBound])))
            received.removeSubrange(..<boundary.upperBound)

            let other = try await openBackground(port, otherSession)
            let denied = try await HTTPReply(exchange(port, backgroundWire(port, slowSession)))
            try #require(denied.status == 503)

            let released = ContinuousClock.now
            core.notifyResourceUpdated(uri: largeURI)
            let framePrefix = Data("data:".utf8)
            let frameDeadline = ContinuousClock.now + .seconds(4)
            while received.range(of: framePrefix) == nil {
                received.append(try #require(await slow.readSlice(until: frameDeadline)))
                try #require(received.count <= 16 << 10)
            }
            try #require(received.count < largeURI.utf8.count)

            // Keep the slow socket open and unread after observing the frame start.
            let replacement = try await reopenBackground(port, slowSession, within: .seconds(7))
            try #require(released.duration(to: .now) >= .seconds(1))
            try #require(released.duration(to: .now) < .seconds(15))

            // With both stream slots filled again, ping needs the TCP slot vacated by the slow peer.
            let pong = try await legacyExchange(port, legacyRequest("ping", id: 4), session: slowSession)
            _ = try legacyResult(pong, id: 4)
            core.notifyResourceUpdated(uri: markerURI)
            for stream in [other, replacement] {
                let update = try await backgroundNotification(stream, "notifications/resources/updated")
                #expect(update?["uri"] as? String == markerURI)
            }
        }
    }
}

extension HTTPLegacyBackgroundSSEContractTests {
    @Test func methodNotAllowedAdvertisesOnlyMethodsOfTheSelectedProfile() async throws {
        func check(_ port: UInt16, session: String?, version: String, allowed: Set<String>) async throws {
            let put = legacyWire(port, verb: "PUT", session: session, version: version)
            let response = try await HTTPReply(exchange(port, put))
            try #require(response.status == 405)
            let allow = try #require(response.headers["allow"])
            let methods = Set(allow.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            #expect(methods == allowed)
        }

        for dual in [false, true] {
            try await withHTTPServer(legacyServer(dual: dual), configuration: backgroundConfiguration()) { port, _ in
                let session = try await readySession(port)
                try await check(port, session: session, version: backgroundVersion, allowed: ["POST", "GET", "DELETE"])
                if dual {
                    try await check(port, session: session, version: "2026-07-28", allowed: ["POST"])
                }
            }
        }
        try await withHTTPServer(legacyServer()) { port, _ in
            let session = try await readySession(port)
            try await check(port, session: session, version: backgroundVersion, allowed: ["POST", "DELETE"])
        }
        try await withHTTPServer(modernServer()) { port, _ in
            try await check(port, session: nil, version: "2026-07-28", allowed: ["POST"])
        }
    }
}
