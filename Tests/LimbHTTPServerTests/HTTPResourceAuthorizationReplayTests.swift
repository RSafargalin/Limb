import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

private struct AuthorizedReplayFrame {
    let cursor: String?
    let payload: String
}

private func authorizedReplayFrames(_ reply: HTTPReply) throws -> [AuthorizedReplayFrame] {
    var body = reply.body
    if reply.headers["transfer-encoding"]?.lowercased() == "chunked" {
        let crlf = Data("\r\n".utf8)
        var decoded = Data()
        while true {
            let boundary = try #require(body.range(of: crlf))
            let sizeText = String(decoding: body[..<boundary.lowerBound], as: UTF8.self)
            let size = try #require(sizeText.split(separator: ";").first.flatMap { Int($0, radix: 16) })
            body.removeSubrange(..<boundary.upperBound)
            if size == 0 { break }
            try #require(size >= 0 && body.count >= size + 2)
            decoded.append(body.prefix(size))
            body.removeFirst(size)
            try #require(body.prefix(2) == crlf)
            body.removeFirst(2)
        }
        body = decoded
    }

    let text = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
    return text.components(separatedBy: "\n\n").compactMap { event in
        let fields = event.split(separator: "\n")
        let data = fields.filter { $0.hasPrefix("data:") }
        guard !data.isEmpty else { return nil }
        let id = fields.first { $0.hasPrefix("id:") }?.dropFirst(3).trimmingCharacters(in: .whitespaces)
        let payload = data.map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
        return AuthorizedReplayFrame(cursor: id, payload: payload)
    }
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct HTTPResourceAuthorizationReplayTests {
    @Test func replayRechecksOriginatingRPCWithRefreshedScopes() async throws {
        let read = fixtureCredential()
        let admin = fixtureCredential()
        let reduced = fixtureCredential()
        let foreign = fixtureCredential()
        let revision = "2025-11-25"
        let privateResult = "fixture-private-result"
        let toolCalls = Observation(0)
        let rpcScopes = Observation<[Set<String>]>([])
        let resumeScopes = Observation<[Set<String>]>([])
        let verifier = AuthorizationVerifier { credential, _ in
            try credential.withValue { token in
                switch token {
                case read: .valid(try authorizationAccess(scopes: ["files:read"]))
                case admin: .valid(try authorizationAccess(scopes: ["files:admin"]))
                case reduced: .valid(try authorizationAccess(scopes: ["files:describe"]))
                case foreign: .valid(try authorizationAccess(subject: "bob"))
                default: .invalidToken
                }
            }
        }
        let policy = AuthorizationPolicy(rpc: { operation, access in
            guard operation.method == "tools/call" else { return .allow }
            rpcScopes.update { $0.append(access.scopes) }
            guard operation.resolvedNameOrURI == "read-fixture",
                  operation.arguments?["value"]?.stringValue == "fixture-file"
            else { return .deny }
            let permitted = access.scopes.contains("files:read") || access.scopes.contains("files:admin")
            return permitted ? .allow : .insufficientScope(required: ["files:read"])
        }, transport: { action, access in
            if case .resume = action.kind {
                resumeScopes.update { $0.append(access.scopes) }
                return .allow
            }
            return .deny
        })
        let core = legacyServer()
        try core.register(tool: ToolDefinition(name: "read-fixture")) { _, _ in
            toolCalls.update { $0 += 1 }
            return .text(privateResult)
        }
        var config = try authorizationConfig(publication: authorizationPublication(), verifier: verifier, policy: policy)
        config.enableLegacyPostSSE = true
        config.enableLegacyReplay = true

        try await withHTTPServer(core, configuration: config) { port, _ in
            let session = try await authorizationSession(port, version: revision, token: read)
            let original = legacyRequest(
                "tools/call", id: 2, params: #"{"name":"read-fixture","arguments":{"value":"fixture-file"}}"#
            )
            let reply = try await authorizationLegacy(port, original, token: read, session: session, version: revision)
            try #require(reply.status == 200)
            try #require(reply.headers["content-type"]?.hasPrefix("text/event-stream") == true)
            let frames = try authorizedReplayFrames(reply)
            let first = try #require(frames.first)
            let cursor = try #require(first.cursor)
            #expect(first.payload.isEmpty)
            #expect(frames.dropFirst().contains { $0.payload.contains(privateResult) })

            func resume(token: String, session: String) async throws -> HTTPReply {
                try await HTTPReply(exchange(port, legacyWire(
                    port, verb: "GET", session: session, version: revision,
                    fields: [("Accept", "text/event-stream"), ("Last-Event-ID", cursor)] + authorizationFields(token)
                )))
            }

            let wrongOwner = try await resume(token: foreign, session: session)
            let unknown = try await resume(token: foreign, session: "unknown")
            #expect(wrongOwner.status == unknown.status)
            #expect(!String(decoding: wrongOwner.body, as: UTF8.self).contains(privateResult))
            #expect(resumeScopes.current.isEmpty)

            let allowed = try await resume(token: admin, session: session)
            try #require(allowed.status == 200)
            let replayed = try authorizedReplayFrames(allowed)
            #expect(replayed.contains { $0.payload.contains(privateResult) })
            #expect(resumeScopes.current.contains(["files:admin"]))
            #expect(rpcScopes.current.contains(["files:admin"]))

            let denied = try await resume(token: reduced, session: session)
            if denied.status == 200 {
                // A stream whose headers already went out can only close without delivering data.
                let deniedFrames = try authorizedReplayFrames(denied)
                #expect(deniedFrames.allSatisfy { $0.payload.isEmpty })
            } else {
                #expect(denied.status == 403)
            }
            #expect(!String(decoding: denied.body, as: UTF8.self).contains(privateResult))
            #expect(resumeScopes.current.contains(["files:describe"]))
            #expect(rpcScopes.current.contains(["files:describe"]))
            #expect(toolCalls.current == 1)
        }
    }
}
