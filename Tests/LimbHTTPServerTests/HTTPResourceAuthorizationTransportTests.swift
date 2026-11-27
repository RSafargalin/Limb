import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

private let version = "2025-11-25"

private func authorizationAction(
    _ port: UInt16, token: String, session: String, verb: String, cursor: String? = nil
) -> String {
    var fields = authorizationFields(token)
    if verb == "GET" { fields.append(("Accept", "text/event-stream")) }
    if let cursor { fields.append(("Last-Event-ID", cursor)) }
    return legacyWire(port, verb: verb, session: session, version: version, fields: fields)
}

private func kindName(_ kind: VerifiedTransportAction.Kind) -> String {
    switch kind {
    case .openStream: "open"
    case .resume: "resume"
    case .deleteSession: "delete"
    case .reverseReply: "reply"
    @unknown default: "unknown"
    }
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct HTTPResourceAuthorizationTransportTests {
    @Test func foreignPrincipalCannotUseSessionAndDeniedDeleteKeepsItAlive() async throws {
        let owner = fixtureCredential()
        let secondOwnerCredential = fixtureCredential()
        let foreign = fixtureCredential()
        let unprivileged = fixtureCredential()
        let transportCalls = Observation<[String]>([])
        let verifier = AuthorizationVerifier { credential, _ in
            try credential.withValue { token in
                switch token {
                case owner, secondOwnerCredential: .valid(try authorizationAccess())
                case foreign: .valid(try authorizationAccess(subject: "bob"))
                case unprivileged: .valid(try authorizationAccess(scopes: ["files:read"]))
                default: .invalidToken
                }
            }
        }
        let policy = AuthorizationPolicy(transport: { action, access in
            let name = kindName(action.kind)
            transportCalls.update { $0.append(name + " " + access.principal.subject) }
            if name == "delete" || name == "open" {
                return access.scopes.contains("files:admin") ? .allow : .deny
            }
            return .deny
        })
        let core = legacyServer()
        var config = try authorizationConfig(publication: authorizationPublication(), verifier: verifier, policy: policy)
        config.enableLegacyBackgroundSSE = true

        try await withHTTPServer(core, configuration: config) { port, _ in
            let session = try await authorizationSession(port, version: version, token: owner)
            let ping = legacyRequest("ping", id: 2)
            let unknown = try await authorizationLegacy(port, ping, token: foreign, session: "unknown", version: version)
            let foreignPing = try await authorizationLegacy(port, ping, token: foreign, session: session, version: version)
            #expect(foreignPing.status == unknown.status)
            #expect(foreignPing.headers["mcp-session-id"] == nil)

            let foreignDelete = try await HTTPReply(exchange(port, authorizationAction(
                port, token: foreign, session: session, verb: "DELETE"
            )))
            let unknownDelete = try await HTTPReply(exchange(port, authorizationAction(
                port, token: foreign, session: "unknown", verb: "DELETE"
            )))
            #expect(foreignDelete.status == unknownDelete.status)
            #expect(transportCalls.current.isEmpty)

            for verb in ["GET", "DELETE"] {
                let denied = try await HTTPReply(exchange(port, authorizationAction(
                    port, token: unprivileged, session: session, verb: verb
                )))
                #expect(denied.status == 403)
                #expect(denied.headers["content-type"]?.hasPrefix("text/event-stream") != true)
            }

            let get = try StreamingHTTPPeer(port: port)
            try await get.write(authorizationAction(port, token: secondOwnerCredential, session: session, verb: "GET"))
            let head = try await get.head()
            try #require(head.status == 200)
            #expect(head.headers["content-type"]?.hasPrefix("text/event-stream") == true)
            let alive = try await authorizationLegacy(port, ping, token: secondOwnerCredential, session: session, version: version)
            _ = try legacyResult(alive, id: 2)
            let deleted = try await HTTPReply(exchange(port, authorizationAction(
                port, token: secondOwnerCredential, session: session, verb: "DELETE"
            )))
            #expect(deleted.status == 204)
            try await get.checkForcedSSEEnd()
            let retired = try await authorizationLegacy(port, ping, token: owner, session: session, version: version)
            #expect(retired.status == 404)
            #expect(transportCalls.current == ["open alice", "delete alice", "open alice", "delete alice"])
        }
    }

    @Test func reverseReplyRequiresCurrentOwnerAndTransportPermission() async throws {
        let owner = fixtureCredential()
        let foreign = fixtureCredential()
        let unprivileged = fixtureCredential()
        let transportCalls = Observation<[String]>([])
        let outcomes = Observation<[String]>([])
        let verifier = AuthorizationVerifier { credential, _ in
            try credential.withValue { token in
                switch token {
                case owner: .valid(try authorizationAccess())
                case foreign: .valid(try authorizationAccess(subject: "bob"))
                case unprivileged: .valid(try authorizationAccess(scopes: ["files:read"]))
                default: .invalidToken
                }
            }
        }
        let policy = AuthorizationPolicy(transport: { action, access in
            let name = kindName(action.kind)
            transportCalls.update { $0.append(name + " " + access.principal.subject) }
            guard name == "reply", access.scopes.contains("files:admin") else { return .deny }
            return .allow
        })
        let core = legacyServer()
        try core.register(tool: ToolDefinition(name: "ask")) { _, context in
            let roots = try await context.roots("fixture")
            let uri = try #require(roots.first?.uri)
            outcomes.update { $0.append(uri) }
            return .text(uri)
        }
        var config = try authorizationConfig(publication: authorizationPublication(), verifier: verifier, policy: policy)
        config.enableLegacyPostSSE = true

        try await withHTTPServer(core, configuration: config) { port, _ in
            let initBody = legacyRequest("initialize", id: 1, params:
                #"{"protocolVersion":"2025-11-25","capabilities":{"roots":{}},"clientInfo":{"name":"authorized-reverse","version":"1"}}"#
            )
            let initReply = try await authorizationLegacy(port, initBody, token: owner)
            let session = try sessionID(initReply)
            let ack = try await authorizationLegacy(
                port, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
                token: owner, session: session, version: version
            )
            try #require(ack.status == 202)

            let request = legacyRequest("tools/call", id: 2, params: #"{"name":"ask","arguments":{}}"#)
            let peer = try StreamingHTTPPeer(port: port)
            try await peer.write(legacyWire(
                port, request, session: session, version: version, fields: authorizationFields(owner)
            ))
            try await peer.head().checkSSE()
            let frame = try #require(await peer.next())
            try #require(frame["method"] as? String == "roots/list")
            let id = try #require(frame["id"])
            let idValue = String(decoding: try JSONSerialization.data(withJSONObject: id, options: .fragmentsAllowed), as: UTF8.self)
            let forged = #"{"jsonrpc":"2.0","id":\#(idValue),"result":{"roots":[{"uri":"file:///wrong"}]}}"#
            let foreignReply = try await authorizationLegacy(port, forged, token: foreign, session: session, version: version)
            let unknownReply = try await authorizationLegacy(port, forged, token: foreign, session: "unknown", version: version)
            #expect(foreignReply.status == unknownReply.status)
            #expect(transportCalls.current.isEmpty)

            let unauthorized = try await authorizationLegacy(port, forged, token: unprivileged, session: session, version: version)
            #expect(unauthorized.status == 403)
            #expect(outcomes.current.isEmpty)

            let permitted = #"{"jsonrpc":"2.0","id":\#(idValue),"result":{"roots":[{"uri":"file:///allowed"}]}}"#
            let accepted = try await authorizationLegacy(port, permitted, token: owner, session: session, version: version)
            #expect(accepted.status == 202)
            let terminal = try #require(await peer.next())
            #expect(try wireText(wireResult(terminal, id: 2)) == "file:///allowed")
            #expect(outcomes.current == ["file:///allowed"])
            #expect(transportCalls.current == ["reply alice", "reply alice"])
            try await peer.checkEnd()
        }
    }

    @Test func expiryBeforeAdmissionCommitRejectsWithoutInvokingHandler() async throws {
        let token = fixtureCredential()
        let calls = Observation(0)
        let timedPolicyRan = Observation(false)
        let verifier = AuthorizationVerifier { _, _ in
            .valid(try authorizationAccess(expiresAt: Date().addingTimeInterval(0.6)))
        }
        let policy = AuthorizationPolicy(rpc: { _, access in
            timedPolicyRan.update { $0 = true }
            let remaining = max(0, access.expiresAt.timeIntervalSinceNow)
            try await Task.sleep(for: .seconds(remaining) + .milliseconds(75))
            return .allow
        })
        let core = modernServer()
        try core.register(tool: ToolDefinition(name: "expired")) { _, _ in
            calls.update { $0 += 1 }
            return .text("too late")
        }
        let config = try authorizationConfig(publication: authorizationPublication(), verifier: verifier, policy: policy)
        try await withHTTPServer(core, configuration: config) { port, _ in
            let call = MCPPost(method: "tools/call", name: "expired")
            let reply = try await HTTPReply(exchange(port, call.wire(port: port, fields: authorizationFields(token))))
            #expect(timedPolicyRan.current)
            #expect(reply.status == 401)
            #expect(reply.headers["www-authenticate"]?.contains("invalid_token") == true)
            #expect(calls.current == 0)
        }
    }

    @Test func admittedBackgroundStreamClosesAtExpiryAndReconnectVerifiesAgain() async throws {
        let owner = fixtureCredential()
        let short = fixtureCredential()
        let verificationCalls = Observation(0)
        let actions = Observation<[String]>([])
        let verifier = AuthorizationVerifier { credential, _ in
            verificationCalls.update { $0 += 1 }
            return try credential.withValue { token in
                switch token {
                case owner: .valid(try authorizationAccess())
                case short: .valid(try authorizationAccess(expiresAt: Date().addingTimeInterval(0.8)))
                default: .invalidToken
                }
            }
        }
        let policy = AuthorizationPolicy(transport: { action, _ in
            actions.update { $0.append(kindName(action.kind)) }
            return .allow
        })
        var config = try authorizationConfig(publication: authorizationPublication(), verifier: verifier, policy: policy)
        config.enableLegacyBackgroundSSE = true

        try await withHTTPServer(legacyServer(), configuration: config) { port, _ in
            let session = try await authorizationSession(port, version: version, token: owner)
            let peer = try StreamingHTTPPeer(port: port)
            try await peer.write(authorizationAction(port, token: short, session: session, verb: "GET"))
            try #require(await peer.head().status == 200)
            try await peer.checkForcedSSEEnd(within: .seconds(3))
            #expect(verificationCalls.current == 3)
            #expect(actions.current == ["open"])

            let resumed = try StreamingHTTPPeer(port: port)
            try await resumed.write(authorizationAction(port, token: owner, session: session, verb: "GET"))
            try #require(await resumed.head().status == 200)
            #expect(verificationCalls.current == 4)
            #expect(actions.current == ["open", "open"])
            resumed.disconnect()
        }
    }
}
