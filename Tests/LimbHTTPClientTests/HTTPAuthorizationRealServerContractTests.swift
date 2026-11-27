import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LimbClient
import LimbCore
import LimbHTTPClient
import LimbHTTPServer
import LimbServer
import NIOCore
import Synchronization
import Testing

private let interopAccount = "local-account"
private let interopSubject = "verified-reader"
private let interopScope = "tools.read"
private let interopRedirect = "http://127.0.0.1:49192/callback"

private struct InteropVerifier: HTTPResourceVerifier {
    let resource: String
    let issuer: String
    let token: String

    func verify(
        _ credential: BearerCredential, context: ResourceVerificationContext
    ) async throws -> VerificationResult {
        #expect(context.expectedResource == resource)
        guard credential.withValue({ $0 == token }) else { return .invalidToken }
        let principal = try VerifiedPrincipal(
            verifierNamespace: "interop", issuer: issuer, resource: resource,
            tenant: "local-tenant", subject: interopSubject
        )
        return try .valid(VerifiedAccess(
            issuer: issuer, audiences: [resource], expiresAt: .distantFuture,
            principal: principal, scopes: [interopScope], claims: ["source": "interop-verifier"]
        ))
    }
}

private final class InteropPolicy: MCPOperationPolicy {
    private let calls = Mutex<[String]>([])

    var observedMethods: [String] { calls.withLock { $0 } }

    func authorize(_ operation: VerifiedOperation, access: VerifiedAccess) async throws -> OperationDecision {
        calls.withLock { $0.append(operation.method) }
        guard access.principal.subject == interopSubject, access.scopes == [interopScope] else { return .deny }
        if operation.method == "tools/call" {
            guard operation.resolvedNameOrURI == "whoami",
                  operation.arguments?["probe"]?.stringValue == "read", !operation.isNotification
            else { return .deny }
        }
        return .allow
    }

    func authorizeTransport(
        _ action: VerifiedTransportAction, access: VerifiedAccess
    ) async throws -> OperationDecision {
        .allow
    }
}

private actor InteropFrontEnd {
    private var upstream: String?
    private var origin: String?
    private let token: String
    private(set) var oauthRequests: [String] = []

    init(token: String) { self.token = token }

    func configure(upstream: String, origin: String) {
        self.upstream = upstream
        self.origin = origin
    }

    func reply(_ request: OAuthWireRequest) async -> RawReply {
        guard let origin, let upstream else { return .fixed(status: 503) }
        switch (request.method, request.target) {
        case ("GET", "/.well-known/oauth-authorization-server"):
            oauthRequests.append("metadata")
            let document: JSONValue = [
                "issuer": .string(origin), "authorization_endpoint": .string(origin + "/authorize"),
                "token_endpoint": .string(origin + "/token"), "response_types_supported": ["code"],
                "grant_types_supported": ["authorization_code"], "token_endpoint_auth_methods_supported": ["none"],
                "code_challenge_methods_supported": ["S256"],
            ]
            return .fixed(document.description)
        case ("POST", "/token"):
            oauthRequests.append("token")
            let form = request.form
            guard form.filter({ $0.name == "grant_type" }).map(\.value) == ["authorization_code"],
                  form.filter({ $0.name == "code" }).map(\.value) == ["fixture-code"],
                  form.filter({ $0.name == "redirect_uri" }).map(\.value) == [interopRedirect],
                  form.filter({ $0.name == "code_verifier" }).count == 1,
                  !form.contains(where: { $0.name == "resource" })
            else {
                Issue.record("Authorization code exchange did not match the March profile")
                return .fixed(#"{"error":"invalid_grant"}"#, status: 400)
            }
            let document: JSONValue = [
                "access_token": .string(token), "token_type": "Bearer", "scope": .string(interopScope),
                "expires_in": 120,
            ]
            return .fixed(document.description)
        default:
            guard request.target == "/mcp" || request.target == "/.well-known/oauth-protected-resource/mcp",
                  let url = URL(string: upstream + request.target)
            else { return .fixed(status: 404) }
            return await forward(request, to: url)
        }
    }

    private func forward(_ request: OAuthWireRequest, to url: URL) async -> RawReply {
        var outgoing = URLRequest(url: url, timeoutInterval: 5)
        outgoing.httpMethod = request.method
        for (name, value) in request.headers where !["host", "content-length", "connection"].contains(name) {
            outgoing.setValue(value, forHTTPHeaderField: name)
        }
        if !request.body.isEmpty { outgoing.httpBody = Data(request.body.utf8) }
        do {
            let (body, response) = try await URLSession.shared.data(for: outgoing)
            guard let http = response as? HTTPURLResponse else { return .fixed(status: 502) }
            let responseFields = ["WWW-Authenticate", "Mcp-Session-Id", "MCP-Protocol-Version", "Mcp-Method", "Mcp-Name"]
            let fields = responseFields.compactMap { header in
                http.value(forHTTPHeaderField: header).map { "\(header): \($0)" }
            }
            return .fixed(
                String(decoding: body, as: UTF8.self), status: http.statusCode,
                media: http.value(forHTTPHeaderField: "Content-Type") ?? "application/json", fields: fields
            )
        } catch {
            Issue.record("Local resource-server forwarding failed")
            return .fixed(status: 502)
        }
    }
}

private actor InteropOAuthHost: OAuthAuthoritySelector, OAuthBrowser {
    let origin: String
    private(set) var openedBrowser = 0

    init(origin: String) { self.origin = origin }

    func select(
        resource: String, profile: OAuthProfile, candidates: [OAuthAuthorityCandidate],
        deadline: ContinuousClock.Instant
    ) async throws -> OAuthAuthority {
        #expect(resource == origin + "/mcp")
        #expect(profile == .r2025_03_26)
        #expect(candidates.count == 1)
        return .issuer(origin)
    }

    func registration(
        for authority: OAuthAuthority, accountKey: String, deadline: ContinuousClock.Instant
    ) async throws -> OAuthRegistration {
        #expect(authority == .issuer(origin))
        #expect(accountKey == interopAccount)
        return try .init(
            id: "interop-registration", authority: authority, clientID: "local-client",
            authentication: .none, redirectURI: interopRedirect
        )
    }

    func trustDiscovery(
        destination: OAuthTransportDestination, originalURI: String,
        provenance: OAuthDiscoveryProvenance, purpose: OAuthEndpointPurpose,
        expectedAuthority: String?, deadline: ContinuousClock.Instant
    ) async throws -> Bool {
        originalURI == origin + "/.well-known/oauth-authorization-server"
            && destination.pathAndQuery == "/.well-known/oauth-authorization-server"
    }

    func trustVerifiedEndpoint(
        destination: OAuthTransportDestination, originalURI: String,
        purpose: OAuthEndpointPurpose, authority: OAuthAuthority, deadline: ContinuousClock.Instant
    ) async throws -> Bool {
        guard authority == .issuer(origin),
              let components = URLComponents(string: originalURI),
              let originComponents = URLComponents(string: origin),
              components.scheme == originComponents.scheme,
              components.host == originComponents.host,
              components.port == originComponents.port,
              components.user == nil, components.password == nil, components.fragment == nil,
              destination.scheme == "http", destination.asciiHost == "127.0.0.1",
              destination.effectivePort == originComponents.port
        else { return false }
        let path = components.percentEncodedPath
        guard let encodedQuery = components.percentEncodedQuery else {
            return purpose == .token && originalURI == origin + "/token" && destination.pathAndQuery == "/token"
        }
        guard purpose == .authorization, path == "/authorize",
              originalURI == origin + "/authorize?" + encodedQuery,
              destination.pathAndQuery == "/authorize?" + encodedQuery,
              let query = components.queryItems
        else { return false }
        let required = [
            "client_id": "local-client", "response_type": "code", "redirect_uri": interopRedirect,
            "code_challenge_method": "S256", "scope": interopScope,
        ]
        guard Set(query.map(\.name)) == Set(required.keys).union(["code_challenge", "state"]),
              query.count == required.count + 2,
              required.allSatisfy({ key, value in
                  query.first(where: { $0.name == key })?.value == value
              })
        else { return false }
        return ["code_challenge", "state"].allSatisfy { name in
            query.first(where: { $0.name == name })?.value?.isEmpty == false
        }
    }

    func authorize(url: URL, redirectURI: URL, deadline: ContinuousClock.Instant) async throws -> URL {
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let query = try #require(components.queryItems)
        let states = query.filter { $0.name == "state" }.compactMap(\.value)
        try #require(states.count == 1)
        #expect(components.path == "/authorize")
        #expect(query.filter { $0.name == "code_challenge_method" }.map(\.value) == ["S256"])
        #expect(!query.contains { $0.name == "resource" })
        var callback = try #require(URLComponents(url: redirectURI, resolvingAgainstBaseURL: false))
        callback.queryItems = [.init(name: "state", value: states[0]), .init(name: "code", value: "fixture-code")]
        openedBrowser += 1
        return try #require(callback.url)
    }
}

private struct InteropPRMProvider: HTTPAuthorizationProvider {
    let resource: String
    let issuer: String
    let token: String

    func initialCredential(for request: CredentialRequest) async throws -> BearerCredential? { nil }

    func recover(
        _ context: AuthorizationRecoveryContext, action: AuthorizationAction,
        deadline: ContinuousClock.Instant
    ) async throws -> AuthorizationCandidate {
        #expect(context.resourceIdentifier == resource)
        #expect(context.requestURL == resource)
        let metadata = try #require(context.selectedChallenge.parameters["resource_metadata"])
        let expected = resource.replacingOccurrences(of: "/mcp", with: "/.well-known/oauth-protected-resource/mcp")
        try #require(metadata == expected)
        let url = try #require(URL(string: metadata))
        let (data, response) = try await URLSession.shared.data(from: url)
        try #require((response as? HTTPURLResponse)?.statusCode == 200)
        let document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(document["resource"] as? String == resource)
        #expect(document["authorization_servers"] as? [String] == [issuer])
        return try AuthorizationCandidate(
            credential: BearerCredential(token), requestedScopes: [interopScope], grantedScopes: [interopScope]
        )
    }

    func close() async {}
}

@Suite(.timeLimit(.minutes(1)))
struct HTTPAuthorizationRealServerContractTests {
    @Test(arguments: [ProtocolVersion.v2025_03_26, .v2025_11_25, .v2026_07_28])
    func explicitRecoveryReachesVerifiedHandler(version: ProtocolVersion) async throws {
        let token = UUID().uuidString
        let frontEnd = InteropFrontEnd(token: token)
        let wire = OAuthWirePeer { await frontEnd.reply($0) }
        let listener = try await wire.listen()
        do {
            let port = try #require(listener.localAddress?.port)
            let origin = "http://127.0.0.1:\(port)"
            let resource = origin + "/mcp"
            let endpoint = try #require(URL(string: resource))
            let march = version == .v2025_03_26
            let issuer = march ? origin : "https://issuer.fixture.invalid"
            let publication: ProtectedResourcePublication? = march ? nil : try ProtectedResourcePublication(
                resourceIdentifier: resource, authorizationServers: [issuer]
            )
            let policy = InteropPolicy()
            let core = Server(name: "authorized-interop", version: "1") {
                $0.supportedVersions = [version]
                $0.diagnostics = { _ in }
            }
            let schema: JSONObject = ["type": "object", "properties": ["probe": ["type": "string"]]]
            try core.register(tool: ToolDefinition(name: "whoami", inputSchema: schema)) { _, context in
                let access = try #require(context.access)
                #expect(access.principal.issuer == issuer)
                #expect(access.principal.resource == resource)
                #expect(access.principal.tenant == "local-tenant")
                #expect(access.grantedScopes == [interopScope])
                #expect(access.claims?["source"]?.stringValue == "interop-verifier")
                return .text(access.principal.subject)
            }
            var configuration = HTTPServerConfiguration(limits: .init(maxLegacySessions: 1))
            configuration.authorization = try .init(
                resource: resource, publication: publication,
                verifier: InteropVerifier(resource: resource, issuer: issuer, token: token),
                policy: policy,
                maxConcurrentAdmissions: 8, admissionTimeout: .seconds(2)
            )
            let server = try HTTPServer(server: core, configuration: configuration)
            do {
                let upstreamPort = try await server.start(port: 0)
                await frontEnd.configure(upstream: "http://127.0.0.1:\(upstreamPort)", origin: origin)
                let host = InteropOAuthHost(origin: origin)
                let profile: OAuthProfile = version == .v2026_07_28 ? .r2026_07_28 : (march ? .r2025_03_26 : .r2025_11_25)
                let coordinator: HTTPAuthorizationCoordinator
                if march {
                    coordinator = try .oauth(
                        settings: .init(
                            endpoint: resource, resourceIdentifier: resource, profile: profile,
                            accountKey: interopAccount, timeout: .seconds(10)
                        ),
                        authoritySelector: host, browser: host, subjectPolicy: .acceptUnverified
                    )
                } else {
                    coordinator = try .init(
                        binding: .init(endpoint: resource, resourceIdentifier: resource, profile: profile),
                        provider: InteropPRMProvider(resource: resource, issuer: issuer, token: token),
                        timeout: .seconds(10)
                    )
                }
                var options = HTTPClientOptions(
                    timeout: .seconds(5), legacyVersion: version == .v2026_07_28 ? nil : version
                )
                options.authorizationCoordinator = coordinator
                options.authorizationProfile = profile
                do {
                    let failure = try await connectForChallenge(endpoint, options: options)
                    #expect(failure.status == 401)
                    #expect(failure.recovery != nil)
                    #expect(policy.observedMethods.isEmpty)
                    #expect(await frontEnd.oauthRequests.isEmpty)
                    #expect(wire.requests.count == 1)
                    let expectedMethods = version == .v2026_07_28
                        ? ["server/discover", "tools/list", "tools/call"]
                        : ["initialize", "notifications/initialized", "tools/call"]
                    let outcome = try await coordinator.authorize(
                        failure, selector: nil, action: .authorize(scopes: [interopScope]),
                        deadline: .now + .seconds(10)
                    )
                    #expect(outcome.grantedScopes == [interopScope])
                    #expect(wire.requests.filter { $0.target == "/mcp" }.count == 1)
                    try await withClient(endpoint, options: options) { client in
                        #expect(client.protocolVersion == version)
                        let answer = try await client.callTool(
                            "whoami", arguments: ["probe": "read"], options: .init(timeout: .seconds(5))
                        )
                        #expect(answer.value.content == [.text(interopSubject)])
                    }
                    #expect(policy.observedMethods == expectedMethods)
                    #expect(await frontEnd.oauthRequests == (march ? ["metadata", "token"] : []))
                    #expect(await host.openedBrowser == (march ? 1 : 0))
                } catch {
                    await coordinator.close()
                    throw error
                }
                await coordinator.close()
            } catch {
                await server.stop()
                throw error
            }
            await server.stop()
        } catch {
            try? await listener.close().get()
            throw error
        }
        try await listener.close().get()
    }

    private func connectForChallenge(_ endpoint: URL, options: HTTPClientOptions) async throws -> HTTPAuthorizationFailure {
        do {
            let client = try await Client.connect(http: .init(endpoint), options: options)
            await client.close()
        } catch let failure as HTTPAuthorizationFailure {
            return failure
        }
        throw HTTPFixtureError("Anonymous connection unexpectedly succeeded")
    }
}
