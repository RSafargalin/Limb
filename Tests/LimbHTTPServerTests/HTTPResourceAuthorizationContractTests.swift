import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

let authorizationResource = "https://Resource.example:443/mcp"
let authorizationIssuer = "https://issuer.example/oauth"
let authorizationMetadataPath = "/.well-known/oauth-protected-resource/mcp"

struct AuthorizationVerifier: HTTPResourceVerifier {
    let handle: @Sendable (BearerCredential, ResourceVerificationContext) async throws -> VerificationResult

    func verify(
        _ credential: BearerCredential, context: ResourceVerificationContext
    ) async throws -> VerificationResult {
        try await handle(credential, context)
    }
}

struct AuthorizationPolicy: MCPOperationPolicy {
    var rpc: @Sendable (VerifiedOperation, VerifiedAccess) async throws -> OperationDecision = { _, _ in .allow }
    var transport: @Sendable (VerifiedTransportAction, VerifiedAccess) async throws -> OperationDecision = { _, _ in .allow }

    func authorize(_ operation: VerifiedOperation, access: VerifiedAccess) async throws -> OperationDecision {
        try await rpc(operation, access)
    }

    func authorizeTransport(
        _ action: VerifiedTransportAction, access: VerifiedAccess
    ) async throws -> OperationDecision {
        try await transport(action, access)
    }
}

func authorizationAccess(
    resource: String = authorizationResource, audiences: Set<String> = [authorizationResource],
    subject: String = "alice", scopes: Set<String> = ["files:admin"],
    expiresAt: Date = .distantFuture
) throws -> VerifiedAccess {
    let principal = try VerifiedPrincipal(
        verifierNamespace: "fixture", issuer: authorizationIssuer, resource: resource,
        tenant: "tenant-a", subject: subject
    )
    return try VerifiedAccess(
        issuer: authorizationIssuer, audiences: audiences, expiresAt: expiresAt,
        principal: principal, scopes: scopes, claims: ["fixture": "verified"]
    )
}

func authorizationPublication(alternate: String? = nil) throws -> ProtectedResourcePublication {
    try ProtectedResourcePublication(
        resourceIdentifier: authorizationResource, authorizationServers: [authorizationIssuer],
        challengeMetadataURL: alternate
    )
}

func authorizationConfig(
    publication: ProtectedResourcePublication?, verifier: AuthorizationVerifier,
    policy: AuthorizationPolicy = .init()
) throws -> HTTPServerConfiguration {
    var config = HTTPServerConfiguration()
    config.authorization = try ResourceAuthorizationConfiguration(
        resource: authorizationResource, publication: publication, verifier: verifier,
        policy: policy, maxConcurrentAdmissions: 8, admissionTimeout: .seconds(2)
    )
    return config
}

func authorizationFields(_ token: String) -> [(String, String)] {
    [("Authorization", "Bearer \(token)")]
}

func fixtureCredential() -> String { UUID().uuidString }

private func checkChallenge(
    _ reply: HTTPReply, error: String? = nil, metadata: String? = nil, scopes: Set<String> = []
) throws {
    let challenge = try #require(reply.headers["www-authenticate"])
    let parsed = try NSRegularExpression(pattern: #"(?i)^Bearer(?:\s|$)"#)
    #expect(parsed.firstMatch(in: challenge, range: NSRange(challenge.startIndex..., in: challenge)) != nil)
    let parameter = try NSRegularExpression(pattern: #"(?:^Bearer\s+|,\s*)([A-Za-z_]+)\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^,\s]+))"#)
    var attributes: [String: String] = [:]
    let values = parameter.matches(in: challenge, range: NSRange(challenge.startIndex..., in: challenge))
    for value in values {
        guard let key = Range(value.range(at: 1), in: challenge),
              let contents = Range(value.range(at: 2), in: challenge) ?? Range(value.range(at: 3), in: challenge)
        else { throw PeerFailure("malformed challenge attribute") }
        #expect(attributes.updateValue(String(challenge[contents]), forKey: String(challenge[key])) == nil)
    }
    #expect(attributes["error"] == error)
    if let metadata { #expect(attributes["resource_metadata"] == metadata) }
    if !scopes.isEmpty {
        let scope = try #require(attributes["scope"])
        #expect(Set(scope.split(separator: " ").map(String.init)) == scopes)
    }
}

func authorizationLegacy(
    _ port: UInt16, _ body: String, token: String? = nil,
    session: String? = nil, version: String? = nil
) async throws -> HTTPReply {
    try await HTTPReply(exchange(port, legacyWire(
        port, body, session: session, version: version,
        fields: token.map(authorizationFields) ?? []
    )))
}

func authorizationSession(_ port: UInt16, version: String, token: String) async throws -> String {
    let reply = try await authorizationLegacy(port, legacyInitialize(offer: version), token: token)
    let result = try legacyResult(reply, id: 1)
    try #require(result["protocolVersion"] as? String == version)
    let session = try #require(reply.headers["mcp-session-id"])
    let initialized = try await authorizationLegacy(
        port, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        token: token, session: session, version: version
    )
    try #require(initialized.status == 202)
    return session
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct HTTPResourceAuthorizationContractTests {
    @Test func openHTTPKeepsNilContextAndDoesNotRequireBearer() async throws {
        let core = modernServer()
        let seen = Observation<[Bool]>([])
        try core.register(tool: ToolDefinition(name: "open")) { _, context in
            seen.update { $0.append(context.access == nil) }
            return .text("open")
        }
        try await withHTTPServer(core) { port, _ in
            let call = MCPPost(method: "tools/call", name: "open")
            let response = try await post(port, call)
            #expect(try firstText(response) == "open")
            let invalidBearer = [("Authorization", "Bearer not a bearer token")]
            let authenticatedHeaderOnOpen = try await HTTPReply(exchange(port, call.wire(port: port, fields: invalidBearer)))
            #expect(try firstText(authenticatedHeaderOnOpen) == "open")
            #expect(seen.current == [true, true])
        }
    }

    @Test(arguments: [ProtocolVersion.v2025_06_18, .v2025_11_25, .v2026_07_28])
    func requiresPublicationAtConstruction(version: ProtocolVersion) throws {
        let verifier = AuthorizationVerifier { _, _ in .invalidToken }
        let core = modernServer { $0.supportedVersions = [version] }
        let omitted = try authorizationConfig(publication: nil, verifier: verifier)
        #expect(throws: (any Error).self) { try HTTPServer(server: core, configuration: omitted) }

        #expect(throws: (any Error).self) {
            let wrongResource = try ProtectedResourcePublication(
                resourceIdentifier: "https://resource.example/mcp", authorizationServers: [authorizationIssuer]
            )
            let config = try authorizationConfig(publication: wrongResource, verifier: verifier)
            return try HTTPServer(server: core, configuration: config)
        }
        _ = try HTTPServer(server: core, configuration: authorizationConfig(
            publication: authorizationPublication(), verifier: verifier
        ))
    }

    @Test(arguments: [ProtocolVersion.v2025_06_18, .v2025_11_25, .v2026_07_28])
    func servesDerivedMetadataThroughLocalRoute(version: ProtocolVersion) async throws {
        let verificationCount = Observation(0)
        let verifier = AuthorizationVerifier { _, _ in
            verificationCount.update { $0 += 1 }
            return .invalidToken
        }
        let core = modernServer { $0.supportedVersions = [version] }
        let config = try authorizationConfig(publication: authorizationPublication(), verifier: verifier)
        try await withHTTPServer(core, configuration: config) { port, _ in
            let discover = MCPPost(method: "server/discover")
            let initialize = legacyInitialize()
            let denied = try await HTTPReply(exchange(
                port, version == .v2026_07_28 ? discover.wire(port: port) : legacyWire(port, initialize)
            ))
            #expect(denied.status == 401)
            try checkChallenge(denied, metadata: "https://Resource.example:443" + authorizationMetadataPath)
            #expect(denied.headers["mcp-session-id"] == nil)

            // The proxy's upstream uses an origin-form target and an accepted local Host.
            let route = "GET \(authorizationMetadataPath) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAccept: application/json\r\n\r\n"
            let metadata = try await HTTPReply(exchange(port, route))
            try #require(metadata.status == 200)
            #expect(metadata.headers["content-type"]?.lowercased().hasPrefix("application/json") == true)
            let document = try #require(JSONSerialization.jsonObject(with: metadata.body) as? [String: Any])
            #expect(document["resource"] as? String == authorizationResource)
            #expect(document["authorization_servers"] as? [String] == [authorizationIssuer])
            #expect(verificationCount.current == 0)
        }
    }

    @Test func modernFailuresHaveBearerSemanticsAndNeverDispatch() async throws {
        let valid = fixtureCredential()
        let expired = fixtureCredential()
        let audience = fixtureCredential()
        let resourceMismatch = fixtureCredential()
        let unavailable = fixtureCredential()
        let alternate = "https://Resource.example:443/custom"
        let verifications = Observation<[String]>([])
        let seen = Observation<[String]>([])
        let verifier = AuthorizationVerifier { credential, context in
            verifications.update { $0.append(context.expectedResource) }
            return try credential.withValue { token in
                switch token {
                case valid: return .valid(try authorizationAccess())
                case expired: return .valid(try authorizationAccess(expiresAt: .distantPast))
                case audience: return .valid(try authorizationAccess(audiences: ["https://resource.example/mcp"]))
                case resourceMismatch: return .valid(try authorizationAccess(resource: "https://resource.example/mcp"))
                case unavailable: throw PeerFailure("fixture verifier unavailable")
                default: return .invalidToken
                }
            }
        }
        let policy = AuthorizationPolicy { operation, access in
            guard operation.method == "tools/call" else { return .allow }
            guard operation.resolvedNameOrURI == "read", !operation.isNotification,
                  access.principal.tenant == "tenant-a"
            else { return .deny }
            switch operation.arguments?["value"]?.stringValue {
            case "deny": return .deny
            case "needs-scope": return .insufficientScope(required: ["files:read", "tenant:read"])
            case "policy-error": throw PeerFailure("fixture policy unavailable")
            case "allow" where access.scopes.contains("files:admin"): return .allow
            default: return .deny
            }
        }
        let core = modernServer()
        try core.register(tool: ToolDefinition(name: "read")) { _, context in
            let access = try #require(context.access)
            #expect(access.grantedScopes == ["files:admin"])
            #expect(access.claims?["fixture"]?.stringValue == "verified")
            seen.update { $0.append(access.principal.subject) }
            return .text(access.principal.subject)
        }
        let configuration = try authorizationConfig(
            publication: authorizationPublication(alternate: alternate), verifier: verifier, policy: policy
        )

        try await withHTTPServer(core, configuration: configuration) { port, _ in
            let call = MCPPost(method: "tools/call", name: "read", argument: "allow")
            let malformed = [("Authorization", "Bearer bad value")]
            let duplicate = authorizationFields(valid) + [("authorization", "Bearer " + valid)]
            let cases: [(String, [(String, String)], Int, String?)] = [
                ("missing", [], 401, nil), ("malformed", malformed, 400, "invalid_request"),
                ("duplicate", duplicate, 400, "invalid_request"),
                ("invalid", authorizationFields(fixtureCredential()), 401, "invalid_token"),
                ("expired", authorizationFields(expired), 401, "invalid_token"),
                ("audience", authorizationFields(audience), 401, "invalid_token"),
                ("principal resource", authorizationFields(resourceMismatch), 401, "invalid_token"),
                ("verifier error", authorizationFields(unavailable), 503, nil),
            ]
            for (label, fields, status, error) in cases {
                let response = try await HTTPReply(exchange(port, call.wire(
                    port: port, fields: fields + [("X-Principal-Subject", "spoofed")]
                )))
                #expect(response.status == status, Comment(rawValue: label))
                if status != 503 { try checkChallenge(response, error: error, metadata: status == 401 ? alternate : nil) }
                #expect(seen.current.isEmpty, Comment(rawValue: label))
            }
            #expect(verifications.current == Array(repeating: authorizationResource, count: 5))

            for (argument, status) in [("deny", 403), ("needs-scope", 403), ("policy-error", 503)] {
                let deniedCall = MCPPost(method: "tools/call", name: "read", argument: argument)
                let response = try await HTTPReply(exchange(port, deniedCall.wire(port: port, fields: authorizationFields(valid))))
                #expect(response.status == status, Comment(rawValue: argument))
                #expect(seen.current.isEmpty)
                if argument == "needs-scope" {
                    try checkChallenge(response, error: "insufficient_scope", scopes: ["files:read", "tenant:read"])
                } else {
                    #expect(response.headers["www-authenticate"]?.contains("insufficient_scope") != true)
                }
            }

            let discovery = MCPPost(method: "server/discover")
            let discovered = try await HTTPReply(exchange(port, discovery.wire(port: port, fields: authorizationFields(valid))))
            #expect(discovered.status == 200)
            #expect(discovered.headers["mcp-session-id"] == nil)
            let allowed = try await HTTPReply(exchange(port, call.wire(port: port, fields: authorizationFields(valid))))
            #expect(try firstText(allowed) == "alice")
            #expect(seen.current == ["alice"])
        }
    }

    @Test(arguments: [ProtocolVersion.v2025_06_18, .v2025_11_25])
    func publishedLegacyHandshakeAndOrdinaryCallCarryVerifiedAccess(version: ProtocolVersion) async throws {
        let token = fixtureCredential()
        let verifiedResources = Observation<[String]>([])
        let operations = Observation<[String]>([])
        let handled = Observation<[String]>([])
        let verifier = AuthorizationVerifier { credential, context in
            verifiedResources.update { $0.append(context.expectedResource) }
            return try credential.withValue { value in
                guard value == token else { return .invalidToken }
                return .valid(try authorizationAccess(subject: "legacy-reader", scopes: ["files:read"]))
            }
        }
        let policy = AuthorizationPolicy(rpc: { operation, access in
            operations.update { $0.append(operation.method) }
            guard access.principal.tenant == "tenant-a", access.scopes == ["files:read"] else { return .deny }
            if operation.method == "tools/call" {
                guard operation.resolvedNameOrURI == "legacy-read",
                      operation.arguments?["value"]?.stringValue == "fixture-file"
                else { return .deny }
            }
            return .allow
        })
        let core = modernServer { $0.supportedVersions = [version] }
        try core.register(tool: ToolDefinition(name: "legacy-read")) { arguments, context in
            let access = try #require(context.access)
            let argument = try #require(arguments["value"]?.stringValue)
            #expect(access.principal.resource == authorizationResource)
            #expect(access.grantedScopes == ["files:read"])
            #expect(access.claims?["fixture"]?.stringValue == "verified")
            handled.update { $0.append(argument) }
            return .text(access.principal.subject)
        }
        let config = try authorizationConfig(publication: authorizationPublication(), verifier: verifier, policy: policy)
        try await withHTTPServer(core, configuration: config) { port, _ in
            let offer = version.rawValue
            let challengeURL = "https://Resource.example:443" + authorizationMetadataPath
            let anonymous = try await authorizationLegacy(port, legacyInitialize(offer: offer))
            #expect(anonymous.status == 401)
            #expect(anonymous.headers["mcp-session-id"] == nil)
            try checkChallenge(anonymous, metadata: challengeURL)
            #expect(verifiedResources.current.isEmpty)
            #expect(operations.current.isEmpty)

            let session = try await authorizationSession(port, version: offer, token: token)
            let request = legacyRequest(
                "tools/call", id: 17, params: #"{"name":"legacy-read","arguments":{"value":"fixture-file"}}"#
            )
            let rejectedCall = try await authorizationLegacy(port, request, session: session, version: offer)
            #expect(rejectedCall.status == 401)
            try checkChallenge(rejectedCall, metadata: challengeURL)
            #expect(handled.current.isEmpty)
            #expect(operations.current == ["initialize", "notifications/initialized"])

            let reply = try await authorizationLegacy(port, request, token: token, session: session, version: offer)
            #expect(try firstText(reply) == "legacy-reader")
            #expect(handled.current == ["fixture-file"])
            #expect(operations.current == ["initialize", "notifications/initialized", "tools/call"])
            #expect(verifiedResources.current == Array(repeating: authorizationResource, count: 3))
        }
    }

    @Test func marchWithoutMetadataInitializesAndRejectsBatchAtomically() async throws {
        let version = "2025-03-26"
        let valid = fixtureCredential()
        let operations = Observation<[String]>([])
        let handlers = Observation<[String]>([])
        let verifier = AuthorizationVerifier { credential, _ in
            try credential.withValue { token in
                token == valid ? .valid(try authorizationAccess()) : .invalidToken
            }
        }
        let policy = AuthorizationPolicy { operation, _ in
            operations.update { $0.append(operation.method) }
            if operation.method == "notifications/initialized" {
                #expect(operation.isNotification)
            }
            if operation.method == "tools/call" && operation.arguments?["value"]?.stringValue == "blocked" {
                return .deny
            }
            return .allow
        }
        let core = modernServer {
            $0.supportedVersions = [.v2025_03_26]
        }
        try core.register(tool: ToolDefinition(name: "write")) { arguments, context in
            let principal = try #require(context.access?.principal)
            let value = try #require(arguments["value"]?.stringValue)
            handlers.update { $0.append(value) }
            return .text(principal.subject)
        }
        let configuration = try authorizationConfig(publication: nil, verifier: verifier, policy: policy)
        try await withHTTPServer(core, configuration: configuration) { port, _ in
            let refused = try await authorizationLegacy(port, legacyInitialize(offer: version))
            #expect(refused.status == 401)
            #expect(refused.headers["mcp-session-id"] == nil)
            try checkChallenge(refused)
            #expect(refused.headers["www-authenticate"]?.contains("resource_metadata") != true)
            #expect(operations.current.isEmpty)
            let session = try await authorizationSession(port, version: version, token: valid)
            #expect(operations.current == ["initialize", "notifications/initialized"])
            let accepted = legacyRequest(
                "tools/call", id: 17, params: #"{"name":"write","arguments":{"value":"accepted"}}"#
            )
            let blocked = legacyRequest(
                "tools/call", id: 18, params: #"{"name":"write","arguments":{"value":"blocked"}}"#
            )
            let rejectedBatch = try await authorizationLegacy(
                port, "[\(accepted),\(blocked)]", token: valid, session: session, version: version
            )
            #expect(rejectedBatch.status == 403)
            #expect(handlers.current.isEmpty)

            // Reuse the first ID to detect state left behind by the rejected batch.
            let allowed = try await authorizationLegacy(port, accepted, token: valid, session: session, version: version)
            #expect(try firstText(allowed) == "alice")
            #expect(handlers.current == ["accepted"])
        }
    }

    @Test func overlappingModernCallsKeepIndependentAccessContexts() async throws {
        let alice = fixtureCredential()
        let bob = fixtureCredential()
        let entered = Observation<Set<String>>([])
        let release = Observation(false)
        let verifier = AuthorizationVerifier { credential, _ in
            try credential.withValue { token in
                if token == alice { return .valid(try authorizationAccess()) }
                if token == bob { return .valid(try authorizationAccess(subject: "bob", scopes: ["files:read"])) }
                return .invalidToken
            }
        }
        let core = modernServer()
        try core.register(tool: ToolDefinition(name: "who")) { arguments, context in
            let name = try #require(arguments["value"]?.stringValue)
            entered.update { $0.insert(name) }
            guard await observe({ release.current }) else { throw PeerFailure("fixture barriers did not release") }
            let access = try #require(context.access)
            let scopes = access.grantedScopes.sorted().joined(separator: " ")
            return .text("\(access.principal.subject) \(scopes)")
        }
        let config = try authorizationConfig(publication: authorizationPublication(), verifier: verifier)
        try await withHTTPServer(core, configuration: config) { port, _ in
            let first = MCPPost(method: "tools/call", name: "who", argument: "first")
            let second = MCPPost(method: "tools/call", name: "who", argument: "second")
            async let firstWire = exchange(port, first.wire(port: port, fields: authorizationFields(alice)))
            async let secondWire = exchange(port, second.wire(port: port, fields: authorizationFields(bob)))
            defer { release.update { $0 = true } }
            try #require(await observe { entered.current == ["first", "second"] })
            release.update { $0 = true }
            let replies = try await (firstWire, secondWire)
            #expect(try firstText(HTTPReply(replies.0)) == "alice files:admin")
            #expect(try firstText(HTTPReply(replies.1)) == "bob files:read")
        }
    }
}
