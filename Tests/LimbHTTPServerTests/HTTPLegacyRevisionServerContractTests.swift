import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

private let serverLegacyRevisions: [ProtocolVersion] = [.v2025_03_26, .v2025_06_18, .v2025_11_25]
private let revisionACK = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#

private func openRevision(_ port: UInt16, offer: String, expecting revision: ProtocolVersion) async throws -> String {
    let reply = try await legacyExchange(port, legacyInitialize(offer: offer))
    let result = try legacyResult(reply, id: 1)
    #expect(result["protocolVersion"] as? String == revision.rawValue)
    let session = try #require(reply.headers["mcp-session-id"])
    #expect(!session.isEmpty && session.utf8.allSatisfy { (0x21...0x7e).contains($0) })
    return session
}

private func revisionResponse(
    _ port: UInt16, _ body: String = "", verb: String = "POST", session: String,
    versions: [String], fields: [(String, String)] = []
) async throws -> HTTPReply {
    let wire = legacyWire(port, body, verb: verb, session: session,
                          fields: versions.map { ("MCP-Protocol-Version", $0) } + fields)
    return try await HTTPReply(exchange(port, wire))
}

@Suite(.timeLimit(.minutes(1)))
struct HTTPLegacyRevisionServerContractTests {
    @Test(arguments: serverLegacyRevisions)
    func mixedServerRoutesByNegotiatedSessionWithoutChangingModernIsolation(_ revision: ProtocolVersion) async throws {
        let core = modernServer {
            $0.supportedVersions = [.v2025_03_26, .v2025_06_18, .v2025_11_25, .v2026_07_28]
        }
        let other: ProtocolVersion = revision == .v2025_03_26 ? .v2025_06_18 : .v2025_03_26
        let effects = Observation(0)
        try core.register(tool: ToolDefinition(name: "increment")) { _, _ in
            effects.update { $0 += 1 }
            return .text("counted")
        }
        var configuration = HTTPServerConfiguration()
        configuration.enableLegacyBackgroundSSE = true
        try await withHTTPServer(core, configuration: configuration) { port, _ in
            let first = try await openRevision(port, offer: revision.rawValue, expecting: revision)
            let second = try await openRevision(port, offer: other.rawValue, expecting: other)
            #expect(first != second)

            let invalidHeaders = [[other.rawValue], [""], ["2024-11-05"],
                                  [revision.rawValue, revision.rawValue]]
            for versions in invalidHeaders + [["2026-07-28"]] {
                let invalidACK = try await revisionResponse(port, revisionACK, session: first, versions: versions)
                #expect(invalidACK.status == 400)
            }
            let early = try await legacyExchange(port, legacyRequest("tools/list", id: 90), session: first)
            #expect(early.status == 400)
            let ack1 = try await legacyExchange(port, revisionACK, session: first)
            let ack2 = try await legacyExchange(port, revisionACK, session: second, version: other.rawValue)
            #expect(ack1.status == 202 && ack1.body.isEmpty)
            #expect(ack2.status == 202 && ack2.body.isEmpty)

            let call = legacyRequest("tools/call", id: 17, params: #"{"name":"increment","arguments":{}}"#)
            for versions in invalidHeaders + [["2026-07-28"]] {
                let invalid = try await revisionResponse(port, call, session: first, versions: versions)
                #expect(invalid.status == 400)
            }
            #expect(effects.current == 0)
            let modern = MCPPost(method: "server/discover")
            let modernReply = try await HTTPReply(exchange(port, modern.wire(port: port, fields: [("Mcp-Session-Id", first)])))
            let modernResult = try legacyResult(modernReply, id: 17)
            #expect(modernResult["resultType"] as? String == "complete")
            #expect(modernReply.headers["mcp-session-id"] == nil)

            let firstCall = try await legacyExchange(port, call, session: first)
            let secondCall = try await legacyExchange(port, call, session: second, version: other.rawValue)
            _ = try legacyResult(firstCall, id: 17)
            _ = try legacyResult(secondCall, id: 17)
            #expect(effects.current == 2)

            let accept = [("Accept", "text/event-stream")]
            for versions in invalidHeaders {
                let badGET = try await revisionResponse(port, verb: "GET", session: first, versions: versions, fields: accept)
                let badDELETE = try await revisionResponse(port, verb: "DELETE", session: first, versions: versions)
                #expect(badGET.status == 400)
                #expect(badDELETE.status == 400)
            }
            for verb in ["GET", "DELETE"] {
                let modernControl = try await revisionResponse(
                    port, verb: verb, session: first, versions: ["2026-07-28"], fields: accept
                )
                #expect(modernControl.status == 405)
            }

            let background = try StreamingHTTPPeer(port: port)
            defer { background.disconnect() }
            let get = legacyWire(port, verb: "GET", session: first, fields: accept)
            try await background.write(get)
            let head = try await background.head()
            #expect(head.status == 200)
            #expect(head.headers["content-type"]?.lowercased().hasPrefix("text/event-stream") == true)

            let deletion = try await legacyExchange(port, verb: "DELETE", session: first, version: revision.rawValue)
            #expect(deletion.status == 204 && deletion.body.isEmpty)
            let ghostGET = try await revisionResponse(port, verb: "GET", session: first, versions: [revision.rawValue], fields: accept)
            let ghostDELETE = try await legacyExchange(port, verb: "DELETE", session: first, version: revision.rawValue)
            let ghostPOST = try await legacyExchange(port, call, session: first, version: revision.rawValue)
            #expect(ghostGET.status == 404)
            #expect(ghostDELETE.status == 404)
            #expect(ghostPOST.status == 404)

            let secondDeletion = try await legacyExchange(port, verb: "DELETE", session: second)
            #expect(secondDeletion.status == 204)
            #expect(effects.current == 2)
        }
    }

    @Test func disabledRevisionIsRejectedBeforeLookingUpExpiredSession() async throws {
        let enabled = ProtocolVersion.v2025_11_25
        let disabled = ProtocolVersion.v2025_03_26
        let core = modernServer { $0.supportedVersions = [enabled] }
        var configuration = HTTPServerConfiguration()
        configuration.enableLegacyBackgroundSSE = true
        try await withHTTPServer(core, configuration: configuration) { port, _ in
            let session = try await openRevision(port, offer: enabled.rawValue, expecting: enabled)
            let ack = try await legacyExchange(port, revisionACK, session: session, version: enabled.rawValue)
            try #require(ack.status == 202)
            let deletion = try await legacyExchange(port, verb: "DELETE", session: session, version: enabled.rawValue)
            try #require(deletion.status == 204)

            let ping = legacyRequest("ping", id: 2)
            for verb in ["GET", "DELETE", "POST"] {
                let body = verb == "POST" ? ping : ""
                let fields = verb == "GET" ? [("Accept", "text/event-stream")] : []
                let invalid = try await revisionResponse(
                    port, body, verb: verb, session: session, versions: [disabled.rawValue], fields: fields
                )
                let expired = try await revisionResponse(
                    port, body, verb: verb, session: session, versions: [enabled.rawValue], fields: fields
                )
                #expect(invalid.status == 400, "disabled revision on \(verb)")
                #expect(expired.status == 404, "enabled revision on \(verb)")
            }
        }
    }

    @Test func invalidInitializeFieldsDoNotPublishOrAllocateASession() async throws {
        let revision = ProtocolVersion.v2025_11_25
        let core = modernServer { $0.supportedVersions = [revision] }
        let configuration = HTTPServerConfiguration(limits: .init(maxLegacySessions: 1))
        try await withHTTPServer(core, configuration: configuration) { port, _ in
            let clientInfo = #"{"name":"revision-fixture","version":"1"}"#
            for (offer, capabilities) in [
                ("not-a-date", "{}"),
                ("2025-11-25", #"{"roots":{"listChanged":"yes"}}"#),
                ("2025-11-25", #"{"sampling":[]}"#),
                ("2025-11-25", #"{"elicitation":{"form":false}}"#),
            ] {
                let params = #"{"protocolVersion":"\#(offer)","capabilities":\#(capabilities),"clientInfo":\#(clientInfo)}"#
                let request = legacyRequest("initialize", id: 1, params: params)
                let reply = try await legacyExchange(port, request)
                #expect(reply.status == 400)
                #expect(reply.headers["mcp-session-id"] == nil)
            }
            let session = try await openRevision(port, offer: "2025-12-01", expecting: revision)
            let ack = try await legacyExchange(port, revisionACK, session: session, version: revision.rawValue)
            #expect(ack.status == 202)
        }
    }

    @Test(arguments: serverLegacyRevisions)
    func initializeValidatesFieldsOfItsRevisionAndAllowsExtensions(_ revision: ProtocolVersion) async throws {
        let core = modernServer { $0.supportedVersions = [revision] }
        let configuration = HTTPServerConfiguration(limits: .init(maxLegacySessions: 1))
        try await withHTTPServer(core, configuration: configuration) { port, _ in
            let baseInfo: JSONValue = ["name": "revision-fixture", "version": "1"]
            var invalid: [JSONObject] = [
                ["_meta": []],
                ["_meta": ["progressToken": true]],
            ]
            if revision != .v2025_03_26 {
                invalid += [["clientInfo": ["name": "revision-fixture", "version": "1", "title": false]]]
            }
            if revision == .v2025_11_25 {
                let invalidInfo: [(String, JSONValue)] = [
                    ("websiteUrl", 1), ("description", [:]), ("icons", [:]),
                ]
                for (field, value) in invalidInfo {
                    invalid.append(["clientInfo": .object(["name": "revision-fixture", "version": "1", field: value])])
                }
                let malformedIcons: [JSONValue] = [
                    [:], ["src": 9], ["src": "https://fixture.test/icon.png", "mimeType": false],
                    ["src": "https://fixture.test/icon.png", "sizes": [1]],
                    ["src": "https://fixture.test/icon.png", "theme": "other"],
                ]
                for icon in malformedIcons {
                    invalid.append(["clientInfo": [
                        "name": "revision-fixture", "version": "1", "icons": .array([icon]),
                    ]])
                }
                let malformedTasks: [JSONValue] = [
                    false, ["list": []], ["cancel": 0], ["requests": []],
                    ["requests": ["sampling": 1]],
                    ["requests": ["sampling": ["createMessage": true]]],
                    ["requests": ["elicitation": []]],
                    ["requests": ["elicitation": ["create": false]]],
                ]
                for tasks in malformedTasks { invalid.append(["capabilities": ["tasks": tasks]]) }
            }
            let baseParams: JSONObject = [
                "protocolVersion": .string(revision.rawValue), "capabilities": [:], "clientInfo": baseInfo,
            ]
            for (index, patch) in invalid.enumerated() {
                let params = JSONValue.object(baseParams.merging(patch))
                let request = legacyRequest("initialize", id: index + 1, params: params.description)
                let reply = try await legacyExchange(port, request)
                #expect(reply.status == 400, "case \(index)")
                #expect(reply.headers["mcp-session-id"] == nil)
                try reply.checkError(-32602, id: index + 1)
            }
            var extended = baseParams
            extended["capabilities"] = ["fixture.example/custom": ["arbitrary": [1]]]
            extended["clientInfo"] = ["name": "revision-fixture", "version": "1", "fixture.example/custom": true]
            extended["_meta"] = ["progressToken": "progress", "fixture.example/custom": [true]]
            let request = legacyRequest("initialize", id: 99, params: JSONValue.object(extended).description)
            let valid = try await legacyExchange(port, request)
            let result = try legacyResult(valid, id: 99)
            #expect(result["protocolVersion"] as? String == revision.rawValue)
            let session = try #require(valid.headers["mcp-session-id"])
            let ack = try await legacyExchange(port, revisionACK, session: session, version: revision.rawValue)
            #expect(ack.status == 202)
        }
    }

    @Test func wrongEnabledRevisionLeavesLiveSessionUsable() async throws {
        let owner = ProtocolVersion.v2025_11_25
        let wrong = ProtocolVersion.v2025_06_18
        let core = modernServer { $0.supportedVersions = [owner, wrong] }
        var configuration = HTTPServerConfiguration()
        configuration.enableLegacyBackgroundSSE = true
        try await withHTTPServer(core, configuration: configuration) { port, _ in
            let session = try await openRevision(port, offer: owner.rawValue, expecting: owner)
            let ack = try await legacyExchange(port, revisionACK, session: session, version: owner.rawValue)
            try #require(ack.status == 202)
            let ping = legacyRequest("ping", id: 2)
            let accept = [("Accept", "text/event-stream")]
            for verb in ["POST", "GET", "DELETE"] {
                let invalid = try await revisionResponse(
                    port, verb == "POST" ? ping : "", verb: verb, session: session,
                    versions: [wrong.rawValue], fields: verb == "GET" ? accept : []
                )
                #expect(invalid.status == 400)
            }

            let valid = try await legacyExchange(port, ping, session: session, version: owner.rawValue)
            _ = try legacyResult(valid, id: 2)
            let background = try StreamingHTTPPeer(port: port)
            defer { background.disconnect() }
            let get = legacyWire(port, verb: "GET", session: session, version: owner.rawValue, fields: accept)
            try await background.write(get)
            let head = try await background.head()
            #expect(head.status == 200)
            #expect(head.headers["content-type"]?.hasPrefix("text/event-stream") == true)

            let deletion = try await legacyExchange(port, verb: "DELETE", session: session, version: owner.rawValue)
            #expect(deletion.status == 204)
            let retired = try await legacyExchange(port, ping, session: session, version: owner.rawValue)
            #expect(retired.status == 404)
        }
    }

    @Test(arguments: [false, true])
    func invalidVersionHeadersAreRejectedWhileAnOrdinaryPOSTHoldsTheOnlySlot(_ postSSE: Bool) async throws {
        let owner = ProtocolVersion.v2025_06_18
        let other = ProtocolVersion.v2025_11_25
        let core = modernServer { $0.supportedVersions = [owner, other] }
        let invocations = Observation<[String]>([])
        let cancelled = Observation(false)
        try core.register(tool: ToolDefinition(name: "held")) { _, context in
            invocations.update { $0.append("held") }
            if postSSE { context.progress(1) }
            do {
                try await Task.sleep(for: .seconds(12))
            } catch is CancellationError {
                cancelled.update { $0 = true }
                throw CancellationError()
            }
            return .text("unexpected return")
        }
        try core.register(tool: ToolDefinition(name: "probe")) { _, _ in
            invocations.update { $0.append("probe") }
            return .text("unexpected dispatch")
        }
        let limits = HTTPServerLimits(maxActiveRequests: 1, requestTimeout: .seconds(10))
        let configuration = HTTPServerConfiguration(limits: limits, enableLegacyPostSSE: postSSE)
        try await withHTTPServer(core, configuration: configuration) { port, _ in
            let session = try await openRevision(port, offer: owner.rawValue, expecting: owner)
            let ack = try await legacyExchange(port, revisionACK, session: session, version: owner.rawValue)
            try #require(ack.status == 202)

            let stream = try StreamingHTTPPeer(port: port)
            defer { stream.disconnect() }
            let held = legacyRequest("tools/call", id: 2, params: #"{"name":"held","_meta":{"progressToken":"held"}}"#)
            try await stream.write(legacyWire(port, held, session: session, version: owner.rawValue))
            let started = await observe { invocations.current == ["held"] }
            try #require(started)
            if postSSE {
                let head = try await stream.head()
                try #require(head.status == 200)
                #expect(head.headers["content-type"]?.hasPrefix("text/event-stream") == true)
            }

            let probe = legacyRequest("tools/call", id: 3, params: #"{"name":"probe"}"#)
            let blocked = try await legacyExchange(port, probe, session: session, version: owner.rawValue)
            try #require(blocked.status == 503)
            let invalidVersions = [
                [""], ["not-a-version"], ["2025-03-26"], [other.rawValue], [owner.rawValue, owner.rawValue],
            ]
            for versions in invalidVersions {
                let invalid = try await revisionResponse(port, probe, session: session, versions: versions)
                #expect(invalid.status == 400)
            }
            #expect(invocations.current == ["held"])
            #expect(!cancelled.current)

            let cancel = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2}}"#
            let control = try await legacyExchange(port, cancel, session: session, version: owner.rawValue)
            if postSSE {
                #expect(control.status == 202 && control.body.isEmpty)
                let stopped = await observe { cancelled.current }
                try #require(stopped)
            } else {
                #expect(control.status == 503)
                #expect(!cancelled.current)
            }
            #expect(invocations.current == ["held"])
        }
    }

    @Test func terminatedSessionPOSTStays404WhileAnotherSessionHoldsUnarySlot() async throws {
        let core = legacyServer()
        let version = ProtocolVersion.v2025_11_25.rawValue
        let started = Observation(false)
        let release = Observation(false)
        let probeInvocations = Observation(0)
        try core.register(tool: ToolDefinition(name: "held")) { _, _ in
            started.update { $0 = true }
            guard await observe(within: .seconds(12), { release.current }) else {
                throw PeerFailure("unary handler gate")
            }
            try Task.checkCancellation()
            return .text("completed")
        }
        try core.register(tool: ToolDefinition(name: "probe")) { _, _ in
            probeInvocations.update { $0 += 1 }
            return .text("probe ran")
        }
        let limits = HTTPServerLimits(maxActiveRequests: 1, requestTimeout: .seconds(15))
        try await withHTTPServer(core, configuration: .init(limits: limits, enableLegacyPostSSE: false)) { port, _ in
            defer { release.update { $0 = true } }
            let retired = try await readySession(port)
            let live = try await readySession(port)
            try #require(retired != live)
            let deletion = try await legacyExchange(port, verb: "DELETE", session: retired, version: version)
            try #require(deletion.status == 204)

            let peer = try HTTPPeer(port: port)
            let held = legacyRequest("tools/call", id: 2, params: #"{"name":"held"}"#)
            try await peer.write(legacyWire(port, held, session: live, version: version))
            try #require(await observe { started.current })

            let probe = legacyRequest("tools/call", id: 3, params: #"{"name":"probe"}"#)
            for header: String? in [version, nil] {
                let reply = try await legacyExchange(port, probe, session: retired, version: header)
                #expect(reply.status == 404)
            }
            let overloaded = try await legacyExchange(port, probe, session: live, version: version)
            #expect(overloaded.status == 503)

            release.update { $0 = true }
            let heldReply = try await HTTPReply(peer.readToClose())
            let heldResult = try legacyResult(heldReply, id: 2)
            let content = try #require(heldResult["content"] as? [[String: Any]])
            #expect(content.first?["text"] as? String == "completed")
            let ping = try await legacyExchange(port, legacyRequest("ping", id: 4), session: live, version: version)
            _ = try legacyResult(ping, id: 4)
            #expect(probeInvocations.current == 0)
        }
    }

    @Test(arguments: serverLegacyRevisions)
    func fallsBackFromNewestOfferToOnlyConfiguredLegacyRevision(_ revision: ProtocolVersion) async throws {
        let core = modernServer { $0.supportedVersions = [revision, .v2026_07_28] }
        try await withHTTPServer(core, configuration: .init(enableLegacyPostSSE: true)) { port, _ in
            let session = try await openRevision(port, offer: "2025-11-25", expecting: revision)
            let disabled: ProtocolVersion = revision == .v2025_11_25 ? .v2025_06_18 : .v2025_11_25
            let rejected = try await legacyExchange(port, revisionACK, session: session, version: disabled.rawValue)
            #expect(rejected.status == 400)
            let ack = try await legacyExchange(port, revisionACK, session: session, version: revision.rawValue)
            #expect(ack.status == 202 && ack.body.isEmpty)

            let peer = try StreamingHTTPPeer(port: port)
            defer { peer.disconnect() }
            try await peer.write(legacyWire(port, legacyRequest("ping", id: 2), session: session))
            let head = try await peer.head()
            #expect(head.status == 200)
            #expect(head.headers["content-type"]?.lowercased().hasPrefix("text/event-stream") == true)
            let envelope = try #require(await peer.next())
            #expect(envelope["id"] as? Int == 2)
            #expect(envelope["result"] is [String: Any])
            #expect(envelope["error"] == nil)
            try await peer.checkEnd()
        }
    }
}
