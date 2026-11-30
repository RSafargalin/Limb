import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient
import NIOCore
import Synchronization
import Testing

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

private enum OAuthDiscoveryCase: Sendable {
    case modern
    case modernTrailingSlash
    case modernRootSlash
    case marchMetadata
    case marchMetadataRedirect
    case marchDefaults
    case june
    case juneMissingChallenge
    case november
    case novemberPathWithoutScopes
    case novemberTrailingSlash

    var profile: OAuthProfile {
        switch self {
        case .modern, .modernTrailingSlash, .modernRootSlash: .r2026_07_28
        case .marchMetadata, .marchMetadataRedirect, .marchDefaults: .r2025_03_26
        case .june, .juneMissingChallenge: .r2025_06_18
        case .november, .novemberPathWithoutScopes, .novemberTrailingSlash: .r2025_11_25
        }
    }

    var legacy: ProtocolVersion? {
        switch self {
        case .modern, .modernTrailingSlash, .modernRootSlash: nil
        case .marchMetadata, .marchMetadataRedirect, .marchDefaults: .v2025_03_26
        case .june, .juneMissingChallenge: .v2025_06_18
        case .november, .novemberPathWithoutScopes, .novemberTrailingSlash: .v2025_11_25
        }
    }

    var endpointTarget: String {
        switch self {
        case .modernTrailingSlash: "/mcp/?tenant=blue%2Fgreen"
        case .modernRootSlash: "/?tenant=blue%2Fgreen"
        case .novemberTrailingSlash: "/mcp/"
        default: "/mcp"
        }
    }

    var trailingSlashMetadataTarget: String? {
        switch self {
        case .modernTrailingSlash: "/.well-known/oauth-protected-resource/mcp/?tenant=blue%2Fgreen"
        case .modernRootSlash: "/.well-known/oauth-protected-resource?tenant=blue%2Fgreen"
        case .novemberTrailingSlash: "/.well-known/oauth-protected-resource/mcp/"
        default: nil
        }
    }
}

private enum OAuthCallbackCase: String, CaseIterable, Sendable {
    case valid, wrongState, duplicateState, duplicateCode, duplicateError, codeAndError
    case otherIssuer, duplicateIssuer, absentIssuer, differentRedirect
}

private enum OAuthMetadataFault: String, CaseIterable, Sendable {
    case none, wrongResource, wrongIssuer, denyPRM, denyAS, denyRoot, denyRedirectHop, unavailablePRM
    case denyBrowser, denyToken, unavailableAS
}

private enum OAuthTokenReply: Sendable {
    case grant(access: String, refresh: String?, scope: String? = nil)
    case grantRequestedScopes(access: String)
    case rejected
    case lost
    case redirect
    case held(access: String, refresh: String)
}

private let oauthClientID = "same-client-id"
private let oauthAccount = "independent-fixture"
private let oauthRedirect = "http://127.0.0.1:49191/callback?channel=fixture%2Bquery"

private func oauthScope(_ value: String?) -> Set<String>? {
    value.map { Set($0.split(separator: " ").map(String.init)) }
}

private func oauthQuery(_ url: URL, _ name: String) -> [String] {
    guard let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery else {
        return []
    }
    return query.split(separator: "&").compactMap { field in
        let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard pair.count == 2,
              pair[0].replacingOccurrences(of: "+", with: " ").removingPercentEncoding == name
        else { return nil }
        return pair[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }
}

private actor OAuthFixtureSubjectVerifier: OAuthSubjectVerifier {
    private let subjects: [String]
    private let issuerSuffix: String
    private(set) var calls = 0

    init(subjects: [String], issuerSuffix: String = "") {
        self.subjects = subjects
        self.issuerSuffix = issuerSuffix
    }

    func verify(
        _ grant: OAuthGrantForSubjectVerification, authority: OAuthAuthority, accountKey: String,
        deadline: ContinuousClock.Instant
    ) async throws -> OAuthSubjectDecision {
        #expect(accountKey == oauthAccount)
        guard case .issuer(let issuer) = authority, calls < subjects.count else {
            throw HTTPFixtureError("Unexpected subject verification")
        }
        defer { calls += 1 }
        return .verified(issuer: issuer + issuerSuffix, subject: subjects[calls])
    }
}

private actor OAuthFixtureHost: OAuthAuthoritySelector, OAuthBrowser {
    let origin: String
    let resource: String
    let endpoint: String
    private var authority: OAuthAuthority
    let profile: OAuthProfile
    let callback: OAuthCallbackCase
    let fault: OAuthMetadataFault
    let expectedCandidates: Int
    private(set) var browserURLs: [URL] = []
    private(set) var discoveries: Set<String> = []
    private(set) var approvedEndpoints: Set<String> = []
    private(set) var deniedTokenChecks = 0
    private var denyNextTokenCheck = false
    private(set) var registrations: [OAuthAuthority] = []
    private(set) var browserDeadlines: [ContinuousClock.Instant] = []
    private(set) var waitingForBrowserCancellation = false
    private var refuseNextConsent = false
    private var suspendNextConsent = false

    init(
        origin: String, resource: String, endpoint: String, authority: OAuthAuthority,
        profile: OAuthProfile, callback: OAuthCallbackCase, fault: OAuthMetadataFault,
        expectedCandidates: Int
    ) {
        self.origin = origin
        self.resource = resource
        self.endpoint = endpoint
        self.authority = authority
        self.profile = profile
        self.callback = callback
        self.fault = fault
        self.expectedCandidates = expectedCandidates
    }

    func denyNextConsent() { refuseNextConsent = true }

    func waitForCancellationOnNextConsent() { suspendNextConsent = true }

    func denyNextTokenEndpoint() { denyNextTokenCheck = true }

    func selectAuthority(_ authority: OAuthAuthority) { self.authority = authority }

    func select(
        resource: String, profile: OAuthProfile, candidates: [OAuthAuthorityCandidate],
        deadline: ContinuousClock.Instant
    ) async throws -> OAuthAuthority {
        #expect(resource == self.resource)
        #expect(profile == self.profile)
        #expect(candidates.count == expectedCandidates)
        return authority
    }

    func registration(
        for authority: OAuthAuthority, accountKey: String, deadline: ContinuousClock.Instant
    ) async throws -> OAuthRegistration {
        #expect(authority == self.authority)
        #expect(accountKey == oauthAccount)
        registrations.append(authority)
        return try .init(
            id: "fixture-registration", authority: authority, clientID: oauthClientID,
            authentication: .none, redirectURI: oauthRedirect
        )
    }

    func trustDiscovery(
        destination: OAuthTransportDestination, originalURI: String,
        provenance: OAuthDiscoveryProvenance, purpose: OAuthEndpointPurpose,
        expectedAuthority: String?, deadline: ContinuousClock.Instant
    ) async throws -> Bool {
        checkDestination(destination, originalURI: originalURI)
        let path = destination.pathAndQuery
        if path == "/metadata/prm" {
            guard case .challenge(let url) = provenance else {
                Issue.record("Challenge metadata lost its provenance")
                return false
            }
            #expect(url == endpoint)
        }
        if path.hasPrefix("/.well-known/oauth-protected-resource") {
            guard case .wellKnown(let identifier) = provenance else {
                Issue.record("Constructed metadata lost its provenance")
                return false
            }
            let expected = path == "/.well-known/oauth-protected-resource" ? origin : endpoint
            #expect(identifier == expected)
        }
        if path.contains("oauth-authorization-server/issuer-") || path.contains("openid-configuration") {
            guard case .authorityMetadata(let identifier) = provenance else {
                Issue.record("AS metadata lost its expected issuer")
                return false
            }
            #expect([origin + "/issuer-a", origin + "/issuer-b"].contains(identifier))
        }

        switch fault {
        case .denyPRM where path == "/metadata/prm",
             .denyAS where path.hasPrefix("/.well-known/oauth-authorization-server"),
             .denyRoot where path == "/.well-known/oauth-protected-resource",
             .denyRedirectHop where path == "/metadata/redirect-denied":
            return false
        default:
            discoveries.insert(path)
            return true
        }
    }

    func trustVerifiedEndpoint(
        destination: OAuthTransportDestination, originalURI: String,
        purpose: OAuthEndpointPurpose, authority: OAuthAuthority, deadline: ContinuousClock.Instant
    ) async throws -> Bool {
        checkDestination(destination, originalURI: originalURI)
        #expect(authority == self.authority)
        let path = destination.pathAndQuery
        if fault == .denyBrowser, path.hasPrefix("/authorize") { return false }
        if path == "/token" || path.hasPrefix("/tokens/") {
            if fault == .denyToken { return false }
            if denyNextTokenCheck {
                denyNextTokenCheck = false
                deniedTokenChecks += 1
                return false
            }
        }
        approvedEndpoints.insert(path)
        return true
    }

    func authorize(url: URL, redirectURI: URL, deadline: ContinuousClock.Instant) async throws -> URL {
        let trustedURL = String(url.absoluteString.dropFirst(origin.count))
        #expect(approvedEndpoints.contains(trustedURL))
        #expect(redirectURI.absoluteString == oauthRedirect)
        #expect(oauthQuery(url, "client_id") == [oauthClientID])
        #expect(oauthQuery(url, "response_type") == ["code"])
        #expect(oauthQuery(url, "redirect_uri") == [oauthRedirect])
        #expect(oauthQuery(url, "code_challenge_method") == ["S256"])
        #expect(oauthQuery(url, "code_verifier").isEmpty)
        #expect(oauthQuery(url, "code_challenge").count == 1)
        #expect(oauthQuery(url, "resource") == (profile == .r2025_03_26 ? [] : [resource]))
        let state = try #require(oauthQuery(url, "state").only)
        #expect(!state.isEmpty)
        browserURLs.append(url)
        browserDeadlines.append(deadline)
        if suspendNextConsent {
            suspendNextConsent = false
            waitingForBrowserCancellation = true
            try await Task.sleep(until: deadline)
            throw HTTPFixtureError("Browser wait reached its deadline before cancellation")
        }
        let code = "fixture-code-\(browserURLs.count)"
        var response = [
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "state", value: callback == .wrongState ? "wrong-state" : state),
        ]
        if case .issuer(let issuer) = authority, profile == .r2026_07_28, callback != .absentIssuer {
            response.append(.init(name: "iss", value: callback == .otherIssuer ? issuer + "/" : issuer))
            if callback == .duplicateIssuer { response.append(.init(name: "iss", value: issuer)) }
        }
        if refuseNextConsent {
            refuseNextConsent = false
            response.removeFirst()
            response.append(.init(name: "error", value: "access_denied"))
        }
        switch callback {
        case .duplicateState: response.append(.init(name: "state", value: state))
        case .duplicateCode: response.append(.init(name: "code", value: code))
        case .duplicateError:
            response.removeFirst()
            response.append(.init(name: "error", value: "access_denied"))
            response.append(.init(name: "error", value: "access_denied"))
        case .codeAndError: response.append(.init(name: "error", value: "access_denied"))
        default: break
        }
        var encoded = URLComponents()
        encoded.queryItems = response
        let query = try #require(encoded.percentEncodedQuery)
        let base = callback == .differentRedirect
            ? oauthRedirect.replacingOccurrences(of: "/callback?", with: "/different?")
            : oauthRedirect
        return try #require(URL(string: base + "&" + query))
    }

    private func checkDestination(_ destination: OAuthTransportDestination, originalURI: String) {
        let prepared = URLComponents(string: originalURI)
        #expect(destination.scheme == "http")
        #expect(destination.asciiHost == "127.0.0.1")
        #expect(destination.effectivePort == URLComponents(string: origin)?.port)
        if let prepared {
            let suffix = prepared.percentEncodedPath + (prepared.percentEncodedQuery.map { "?" + $0 } ?? "")
            #expect(destination.pathAndQuery == suffix)
        } else {
            Issue.record("Trust callback supplied an invalid original URI")
        }
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}

private final class OAuthFixture: Sendable {
    private struct State {
        var host: OAuthFixtureHost?
        var origin = ""
        var demandChallenge = true
        var consent: [OAuthTokenReply]
        var refresh: [OAuthTokenReply]
        var releaseHeldReply = false
        var enteredHeldReply = false
        var protectedOperation: (@Sendable (JSONValue, String, Set<String>) -> RawReply)?
        var scopesByAuthorization: [String: Set<String>] = [:]
    }

    let discovery: OAuthDiscoveryCase
    let fault: OAuthMetadataFault
    let selectedIssuerSupportsOfflineAccess: Bool?
    private let state: Mutex<State>

    init(
        discovery: OAuthDiscoveryCase, fault: OAuthMetadataFault, consent: [OAuthTokenReply],
        refresh: [OAuthTokenReply], selectedIssuerSupportsOfflineAccess: Bool?
    ) {
        self.discovery = discovery
        self.fault = fault
        self.selectedIssuerSupportsOfflineAccess = selectedIssuerSupportsOfflineAccess
        state = Mutex(.init(consent: consent, refresh: refresh))
    }

    func configure(origin: String, host: OAuthFixtureHost) {
        state.withLock {
            $0.origin = origin
            $0.host = host
        }
    }

    func requireChallenge(_ required: Bool) { state.withLock { $0.demandChallenge = required } }
    func serveProtectedOperation(
        _ reply: @escaping @Sendable (JSONValue, String, Set<String>) -> RawReply
    ) {
        state.withLock { $0.protectedOperation = reply }
    }

    var enteredHeldReply: Bool { state.withLock { $0.enteredHeldReply } }
    func releaseHeldReply() { state.withLock { $0.releaseHeldReply = true } }

    func route(_ request: OAuthWireRequest) async -> RawReply {
        let (origin, host) = state.withLock { ($0.origin, $0.host) }
        guard let host else { return .fixed(status: 500) }
        if request.target == discovery.endpointTarget {
            return mcp(request, origin: origin)
        }
        if request.method == "GET" {
            let approved = await host.discoveries
            #expect(approved.contains(request.target))
            return metadata(request.target, origin: origin)
        }
        if request.method == "POST", ["/token", "/tokens/a", "/tokens/b"].contains(request.target) {
            let approved = await host.approvedEndpoints
            #expect(approved.contains(request.target))
            #expect(request.headers["content-type"]?.hasPrefix("application/x-www-form-urlencoded") == true)
            #expect(request.headers["authorization"] == nil)
            #expect(request.form.filter { $0.name == "client_id" }.map(\.value) == [oauthClientID])
            #expect(request.form.filter { $0.name == "resource" }.map(\.value)
                == (discovery.profile == .r2025_03_26 ? [] : [host.resource]))
            let grant = request.form.first { $0.name == "grant_type" }?.value
            let reply: OAuthTokenReply? = state.withLock {
                switch grant {
                case "authorization_code": return $0.consent.isEmpty ? nil : $0.consent.removeFirst()
                case "refresh_token": return $0.refresh.isEmpty ? nil : $0.refresh.removeFirst()
                default: return nil
                }
            }
            guard let reply else {
                Issue.record("Unexpected OAuth token POST at \(request.target)")
                return .fixed(status: 500)
            }
            let requestedScope = grant == "authorization_code" ? await checkCodeExchange(request, host: host) : nil
            return await tokenReply(reply, origin: origin, requestedScope: requestedScope)
        }
        Issue.record("Unexpected listener request: \(request.method) \(request.target)")
        return .fixed(status: 404)
    }

    private func mcp(_ request: OAuthWireRequest, origin: String) -> RawReply {
        guard request.method == "POST", let body = try? JSON.parse(request.body) else { return .fixed(status: 405) }
        let method = body["method"]?.stringValue
        if method == "notifications/initialized" { return .fixed(status: 202) }
        if method == "tools/list", let operation = state.withLock({ $0.protectedOperation }) {
            let authorization = request.headers["authorization"] ?? ""
            let scopes = state.withLock { $0.scopesByAuthorization[authorization] ?? [] }
            return operation(body, origin, scopes)
        }
        if method == "tools/list", discovery == .modern {
            return .fixed(status: 403, fields: [
                "WWW-Authenticate: Bearer error=\"insufficient_scope\", "
                    + "resource_metadata=\"\(origin)/metadata/prm\", scope=\"tools.write tools.admin\"",
            ])
        }
        guard method == (discovery.legacy == nil ? "server/discover" : "initialize") else {
            Issue.record("Unexpected MCP method: \(String(describing: method))")
            return .fixed(status: 405)
        }
        if state.withLock({ $0.demandChallenge }) || request.headers["authorization"] == nil {
            let parameters: String
            switch discovery {
            case .modern:
                parameters = "resource_metadata=\"\(origin)/metadata/prm\", scope=\"tools.read tools.write\""
            case .june:
                parameters = "resource_metadata=\"\(origin)/metadata/prm\""
            default:
                parameters = "realm=\"loopback-fixture\""
            }
            return .fixed(status: 401, fields: ["WWW-Authenticate: Bearer \(parameters)"])
        }
        let result: JSONValue
        if let legacy = discovery.legacy {
            result = [
                "protocolVersion": .string(legacy.rawValue),
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": "oauth-wire-peer", "version": "1"],
            ]
        } else {
            result = modernDiscovery
        }
        let response: JSONValue = ["jsonrpc": "2.0", "id": body["id"] ?? .null, "result": result]
        return .fixed(response.description)
    }

    private func metadata(_ path: String, origin: String) -> RawReply {
        if let expected = discovery.trailingSlashMetadataTarget,
           path.hasPrefix("/.well-known/oauth-protected-resource")
        {
            guard path == expected else { return .fixed(status: 404) }
            let prm: JSONValue = [
                "resource": .string(origin + discovery.endpointTarget),
                "authorization_servers": [.string(origin + "/issuer-a")],
            ]
            return .fixed(prm.description)
        }
        switch path {
        case "/metadata/prm" where fault == .denyRedirectHop:
            return .fixed(status: 302, fields: ["Location: \(origin)/metadata/redirect-allowed"])
        case "/metadata/redirect-allowed":
            return .fixed(status: 302, fields: ["Location: \(origin)/metadata/redirect-denied"])
        case "/metadata/prm":
            let resource = origin + (fault == .wrongResource ? "/resource/%7Efixture" : "/mcp")
            var servers: [JSONValue] = [.string(origin + "/issuer-a")]
            if discovery.legacy == nil { servers.append(.string(origin + "/issuer-b")) }
            let prm: JSONValue = [
                "resource": .string(resource), "authorization_servers": .array(servers),
                "scopes_supported": ["prm.default"],
            ]
            return .fixed(prm.description)
        case "/.well-known/oauth-protected-resource/mcp":
            if case .novemberPathWithoutScopes = discovery {
                let prm: JSONValue = [
                    "resource": .string(origin + "/mcp"), "authorization_servers": [.string(origin + "/issuer-a")],
                ]
                return .fixed(prm.description)
            }
            return .fixed(status: fault == .unavailablePRM ? 503 : 404)
        case "/.well-known/oauth-protected-resource":
            let prm: JSONValue = [
                "resource": .string(origin), "authorization_servers": [.string(origin + "/issuer-a")],
                "scopes_supported": ["prm.default"],
            ]
            return .fixed(prm.description)
        case "/.well-known/oauth-authorization-server":
            if case .marchDefaults = discovery { return .fixed(status: 404) }
            if case .marchMetadataRedirect = discovery {
                return .fixed(status: 302, fields: ["Location: \(origin)/metadata/march-as"])
            }
            fallthrough
        case "/metadata/march-as":
            return authorityMetadata(issuer: origin, authorization: origin + "/authorize-meta", token: origin + "/token")
        case "/.well-known/oauth-authorization-server/issuer-a":
            if fault == .unavailableAS { return .fixed(status: 503) }
            if case .november = discovery { return .fixed(status: 404) }
            let issuer = fault == .wrongIssuer ? origin + "/issuer-a/" : origin + "/issuer-a"
            return authorityMetadata(issuer: issuer, authorization: origin + "/authorize-a", token: origin + "/tokens/a")
        case "/.well-known/openid-configuration/issuer-a":
            return .fixed(status: 410)
        case "/issuer-a/.well-known/openid-configuration":
            return authorityMetadata(
                issuer: origin + "/issuer-a", authorization: origin + "/authorize-a", token: origin + "/tokens/a"
            )
        case "/.well-known/oauth-authorization-server/issuer-b":
            let issuer = fault == .wrongIssuer ? origin + "/issuer-b/" : origin + "/issuer-b"
            return authorityMetadata(issuer: issuer, authorization: origin + "/authorize-b", token: origin + "/tokens/b")
        default:
            Issue.record("Unexpected OAuth metadata GET: \(path)")
            return .fixed(status: 404)
        }
    }

    private func authorityMetadata(issuer: String, authorization: String, token: String) -> RawReply {
        var metadata: JSONObject = [
            "issuer": .string(issuer), "authorization_endpoint": .string(authorization),
            "token_endpoint": .string(token), "response_types_supported": ["code"],
            "grant_types_supported": ["authorization_code", "refresh_token"],
            "token_endpoint_auth_methods_supported": ["none"],
            "code_challenge_methods_supported": ["S256"],
            "authorization_response_iss_parameter_supported": .bool(discovery.legacy == nil),
            "jwks_uri": .string(issuer + "/jwks"),
            "subject_types_supported": ["public"],
            "id_token_signing_alg_values_supported": ["RS256"],
        ]
        if let selectedIssuerSupportsOfflineAccess {
            if issuer.hasSuffix("/issuer-a") || selectedIssuerSupportsOfflineAccess {
                metadata["scopes_supported"] = ["tools.read", "tools.write", "offline_access"]
            } else {
                metadata["scopes_supported"] = ["tools.read", "tools.write"]
            }
        }
        return .fixed(JSONValue.object(metadata).description)
    }

    private func checkCodeExchange(_ request: OAuthWireRequest, host: OAuthFixtureHost) async -> String? {
        let form = request.form
        func values(_ key: String) -> [String] {
            form.filter { $0.name == key }.compactMap(\.value)
        }
        let codes = values("code")
        #expect(codes.count == 1)
        guard let code = codes.only, code.hasPrefix("fixture-code-"),
              let index = Int(code.dropFirst("fixture-code-".count)) else {
            Issue.record("Code exchange did not use the browser's fixture code")
            return nil
        }
        let urls = await host.browserURLs
        guard index > 0, index <= urls.count, let verifier = values("code_verifier").only else {
            Issue.record("Code exchange omitted its unique verifier or did not match a browser transaction")
            return nil
        }
        let digest = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        #expect((43...128).contains(verifier.utf8.count))
        #expect(oauthQuery(urls[index - 1], "code_challenge") == [digest])
        #expect(values("redirect_uri") == [oauthRedirect])
        return oauthQuery(urls[index - 1], "scope").only
    }

    private func tokenReply(_ reply: OAuthTokenReply, origin: String, requestedScope: String?) async -> RawReply {
        switch reply {
        case .lost: return .lost
        case .redirect: return .fixed(status: 307, fields: ["Location: \(origin)/redirected-token"])
        case .rejected: return .fixed(#"{"error":"invalid_grant"}"#, status: 400)
        case .grant(let access, let refresh, let scope): return tokenGrant(access, refresh, scope)
        case .grantRequestedScopes(let access): return tokenGrant(access, nil, requestedScope)
        case .held(let access, let refresh):
            state.withLock { $0.enteredHeldReply = true }
            let deadline = ContinuousClock.now + .seconds(8)
            while !state.withLock({ $0.releaseHeldReply }) {
                guard ContinuousClock.now < deadline else {
                    Issue.record("Test did not release the in-flight token reply")
                    return .fixed(status: 500)
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return tokenGrant(access, refresh, nil)
        }
    }

    private func tokenGrant(_ access: String, _ refresh: String?, _ scope: String?) -> RawReply {
        var grant: JSONObject = ["access_token": .string(access), "token_type": "Bearer", "expires_in": 3600]
        if let refresh { grant["refresh_token"] = .string(refresh) }
        if let scope {
            grant["scope"] = .string(scope)
            let scopes = oauthScope(scope) ?? []
            state.withLock { $0.scopesByAuthorization["Bearer \(access)"] = scopes }
        }
        return .fixed(JSONValue.object(grant).description)
    }
}

private func withOAuthFixture(
    _ discovery: OAuthDiscoveryCase = .modern,
    callback: OAuthCallbackCase = .valid,
    fault: OAuthMetadataFault = .none,
    consent: [OAuthTokenReply] = [.grant(access: "access-a", refresh: "refresh-a")],
    refresh: [OAuthTokenReply] = [],
    subjectPolicy: OAuthSubjectPolicy = .acceptUnverified,
    selectedIssuerSupportsOfflineAccess: Bool? = nil,
    run: (OAuthFixture, OAuthWirePeer, OAuthFixtureHost, OAuthSession) async throws -> Void
) async throws {
    let fixture = OAuthFixture(
        discovery: discovery, fault: fault, consent: consent, refresh: refresh,
        selectedIssuerSupportsOfflineAccess: selectedIssuerSupportsOfflineAccess
    )
    let peer = OAuthWirePeer { request in await fixture.route(request) }
    let listener = try await peer.listen()
    do {
        let port = try #require(listener.localAddress?.port)
        let origin = "http://127.0.0.1:\(port)"
        let endpoint = origin + discovery.endpointTarget
        let resource = discovery.trailingSlashMetadataTarget == nil ? origin + "/resource/%7Efixture" : endpoint
        let selected: OAuthAuthority
        switch discovery {
        case .modern: selected = .issuer(origin + "/issuer-b")
        case .marchMetadata, .marchMetadataRedirect: selected = .issuer(origin)
        case .marchDefaults: selected = .legacyOrigin(origin)
        default: selected = .issuer(origin + "/issuer-a")
        }
        let host = OAuthFixtureHost(
            origin: origin, resource: resource, endpoint: endpoint, authority: selected,
            profile: discovery.profile, callback: callback, fault: fault,
            expectedCandidates: discovery == .modern ? 2 : 1
        )
        fixture.configure(origin: origin, host: host)
        let settings = try OAuthProviderSettings(
            endpoint: endpoint, resourceIdentifier: resource, profile: discovery.profile,
            accountKey: oauthAccount, timeout: .seconds(10)
        )
        let coordinator = try HTTPAuthorizationCoordinator.oauth(
            settings: settings, authoritySelector: host, browser: host, subjectPolicy: subjectPolicy
        )
        var options = HTTPClientOptions(timeout: .seconds(3), legacyVersion: discovery.legacy)
        options.authorizationCoordinator = coordinator
        options.authorizationProfile = discovery.profile
        let session = OAuthSession(
            url: try #require(URL(string: endpoint)), options: options, coordinator: coordinator
        )
        do {
            try await run(fixture, peer, host, session)
        } catch {
            fixture.releaseHeldReply()
            await coordinator.close()
            throw error
        }
        fixture.releaseHeldReply()
        await coordinator.close()
        try await listener.close().get()
    } catch {
        try? await listener.close().get()
        throw error
    }
}

private struct OAuthSession: Sendable {
    let url: URL
    let options: HTTPClientOptions
    let coordinator: HTTPAuthorizationCoordinator

    func challenge() async throws -> HTTPAuthorizationFailure {
        do {
            let client = try await Client.connect(http: .init(url), options: options)
            await client.close()
            throw HTTPFixtureError("Fixture connection unexpectedly succeeded")
        } catch let failure as HTTPAuthorizationFailure {
            #expect(failure.status == 401)
            return failure
        }
    }

    func stepUpChallenge() async throws -> HTTPAuthorizationFailure {
        let client = try await Client.connect(http: .init(url), options: options)
        do {
            _ = try await client.listTools()
        } catch let failure as HTTPAuthorizationFailure {
            await client.close()
            #expect(failure.status == 403)
            #expect(failure.challenges.first?.parameters["error"] == "insufficient_scope")
            return failure
        } catch {
            await client.close()
            throw error
        }
        await client.close()
        throw HTTPFixtureError("Fixture RPC unexpectedly succeeded")
    }

    func recover(
        _ action: AuthorizationAction = .authorize(scopes: nil), with failure: HTTPAuthorizationFailure
    ) async throws -> AuthorizationOutcome {
        try await coordinator.authorize(
            failure, selector: nil, action: action, deadline: ContinuousClock.now + .seconds(10)
        )
    }

    func connect() async throws {
        let client = try await Client.connect(http: .init(url), options: options)
        await client.close()
    }
}

private extension OAuthWirePeer {
    var mcpRequests: [OAuthWireRequest] { requests.filter { $0.target == "/mcp" } }
    var metadataPaths: [String] { requests.filter { $0.method == "GET" }.map(\.target) }
    var tokenRequests: [OAuthWireRequest] {
        requests.filter { $0.method == "POST" && ($0.target == "/token" || $0.target.hasPrefix("/tokens/")) }
    }
    var refreshTokens: [String?] {
        tokenRequests.filter { $0.form.contains(.init(name: "grant_type", value: "refresh_token")) }
            .map { $0.form.first { $0.name == "refresh_token" }?.value }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct BuiltinOAuthWireContractTests {
    @Test(arguments: [OAuthDiscoveryCase.novemberTrailingSlash, .modernTrailingSlash, .modernRootSlash])
    fileprivate func pathDerivedMetadataPreservesExactResource(_ discovery: OAuthDiscoveryCase) async throws {
        try await withOAuthFixture(discovery) { fixture, peer, host, session in
            let failure = try await session.challenge()
            #expect(failure.challenges.first?.parameters["resource_metadata"] == nil)
            let metadataPath = try #require(discovery.trailingSlashMetadataTarget)
            defer {
                #expect(peer.metadataPaths == [metadataPath, "/.well-known/oauth-authorization-server/issuer-a"])
            }
            _ = try await session.recover(with: failure)
            #expect(peer.tokenRequests.map(\.target) == ["/tokens/a"])
            fixture.requireChallenge(false)
            try await session.connect()
            let mcp = peer.requests.filter { $0.target == discovery.endpointTarget }
            #expect(mcp.first?.headers["authorization"] == nil)
            #expect(mcp.last?.headers["authorization"] == "Bearer access-a")
            #expect(await host.browserURLs.count == 1)
        }
    }

    @Test(arguments: [OAuthDiscoveryCase.marchMetadata, .marchMetadataRedirect])
    fileprivate func marchAuthorizationMetadataRequestAdvertisesPinnedProtocolVersion(
        _ discovery: OAuthDiscoveryCase
    ) async throws {
        try await withOAuthFixture(discovery) { fixture, peer, host, session in
            let failure = try await session.challenge()
            _ = try await session.recover(with: failure)
            let metadata = peer.requests.filter { $0.method == "GET" }
            var expectedPaths = ["/.well-known/oauth-authorization-server"]
            if discovery == .marchMetadataRedirect { expectedPaths.append("/metadata/march-as") }
            #expect(metadata.map(\.target) == expectedPaths)
            #expect(metadata.allSatisfy { $0.headers["mcp-protocol-version"] == "2025-03-26" })
            #expect(await host.browserURLs.map(\.path) == ["/authorize-meta"])
            #expect(peer.tokenRequests.map(\.target) == ["/token"])
            fixture.requireChallenge(false)
            try await session.connect()
            #expect(peer.mcpRequests.map { $0.headers["authorization"] } == [nil, "Bearer access-a", "Bearer access-a"])
        }
    }

    @Test(arguments: [false, true])
    func oidcFallbackRequiresAbsentAuthorizationMetadata(_ temporarilyUnavailable: Bool) async throws {
        let fault: OAuthMetadataFault = temporarilyUnavailable ? .unavailableAS : .none
        try await withOAuthFixture(.november, fault: fault) { _, peer, host, session in
            let failure = try await session.challenge()
            let initialPaths = [
                "/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-protected-resource",
                "/.well-known/oauth-authorization-server/issuer-a",
            ]
            if temporarilyUnavailable {
                await #expect(throws: (any Error).self) { try await session.recover(with: failure) }
                #expect(peer.metadataPaths == initialPaths)
                #expect(await host.browserURLs.isEmpty)
                #expect(peer.tokenRequests.isEmpty)
            } else {
                _ = try await session.recover(with: failure)
                #expect(peer.metadataPaths == initialPaths + [
                    "/.well-known/openid-configuration/issuer-a", "/issuer-a/.well-known/openid-configuration",
                ])
                #expect(await host.browserURLs.map(\.path) == ["/authorize-a"])
                #expect(peer.tokenRequests.map(\.target) == ["/tokens/a"])
            }
        }
    }

    @Test
    func modernRecoveryIsExplicitAndUsesSelectedIssuerAndExactResource() async throws {
        try await withOAuthFixture(consent: [.grant(access: "access-a", refresh: "refresh-a", scope: "tools.read")]) {
            fixture, peer, host, session in
            let failure = try await session.challenge()
            #expect(peer.mcpRequests.count == 1)
            #expect(peer.mcpRequests.first?.headers["authorization"] == nil)
            #expect(peer.metadataPaths.isEmpty)
            #expect(peer.tokenRequests.isEmpty)
            let outcome = try await session.recover(with: failure)
            #expect(outcome.requestedScopes == ["tools.read", "tools.write"])
            #expect(outcome.grantedScopes == ["tools.read"])
            #expect(peer.mcpRequests.count == 1)
            #expect(peer.metadataPaths.first == "/metadata/prm")
            #expect(Set(peer.metadataPaths.dropFirst()) == [
                "/.well-known/oauth-authorization-server/issuer-a",
                "/.well-known/oauth-authorization-server/issuer-b",
            ])
            #expect(peer.metadataPaths.count == 3)
            #expect(peer.tokenRequests.map(\.target) == ["/tokens/b"])
            #expect(await host.registrations == [.issuer(host.origin + "/issuer-b")])
            let urls = await host.browserURLs
            #expect(urls.map(\.path) == ["/authorize-b"])
            let url = try #require(urls.only)
            #expect(oauthScope(oauthQuery(url, "scope").only) == ["tools.read", "tools.write"])

            fixture.requireChallenge(false)
            try await session.connect()
            let sent = peer.mcpRequests
            #expect(sent.count == 2)
            #expect(sent.map { $0.headers["authorization"] } == [nil, "Bearer access-a"])
            #expect(sent.map { $0.headers["mcp-protocol-version"] } == ["2026-07-28", "2026-07-28"])
            #expect(sent.map { $0.headers["mcp-method"] } == ["server/discover", "server/discover"])
        }
    }

    @Test(arguments: [OAuthDiscoveryCase.marchMetadata, .marchDefaults, .june, .november, .novemberPathWithoutScopes])
    fileprivate func pinnedProfilesUseTheirOwnDiscoveryRules(_ discovery: OAuthDiscoveryCase) async throws {
        try await withOAuthFixture(discovery) { fixture, peer, host, session in
            let failure = try await session.challenge()
            let outcome = try await session.recover(with: failure)
            #expect(peer.mcpRequests.count == 1)
            switch discovery {
            case .marchMetadata:
                #expect(peer.metadataPaths == ["/.well-known/oauth-authorization-server"])
                #expect(await host.browserURLs.map(\.path) == ["/authorize-meta"])
                #expect(peer.tokenRequests.map(\.target) == ["/token"])
            case .marchDefaults:
                #expect(peer.metadataPaths == ["/.well-known/oauth-authorization-server"])
                #expect(await host.registrations == [.legacyOrigin(host.origin)])
                #expect(await host.browserURLs.map(\.path) == ["/authorize"])
                #expect(peer.tokenRequests.map(\.target) == ["/token"])
            case .june:
                #expect(peer.metadataPaths == ["/metadata/prm", "/.well-known/oauth-authorization-server/issuer-a"])
                #expect(peer.tokenRequests.map(\.target) == ["/tokens/a"])
            case .november:
                #expect(peer.metadataPaths == [
                    "/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-protected-resource",
                    "/.well-known/oauth-authorization-server/issuer-a", "/.well-known/openid-configuration/issuer-a",
                    "/issuer-a/.well-known/openid-configuration",
                ])
                #expect(peer.tokenRequests.map(\.target) == ["/tokens/a"])
                #expect(outcome.requestedScopes == ["prm.default"])
                #expect(outcome.grantedScopes == ["prm.default"])
                let urls = await host.browserURLs
                let url = try #require(urls.only)
                #expect(oauthQuery(url, "scope") == ["prm.default"])
            case .novemberPathWithoutScopes:
                #expect(peer.metadataPaths == [
                    "/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-authorization-server/issuer-a",
                ])
                #expect(peer.tokenRequests.map(\.target) == ["/tokens/a"])
                #expect(outcome.requestedScopes == nil)
                #expect(outcome.grantedScopes == nil)
                let urls = await host.browserURLs
                let url = try #require(urls.only)
                #expect(oauthQuery(url, "scope").isEmpty)
            default:
                Issue.record("Invalid pin test parameter")
            }
            fixture.requireChallenge(false)
            try await session.connect()
            let initialized = try peer.mcpRequests.map { try JSON.parse($0.body) }
            #expect(initialized.map { $0["method"]?.stringValue } == [
                "initialize", "initialize", "notifications/initialized",
            ])
            #expect(initialized[1]["params"]?["protocolVersion"]?.stringValue == discovery.legacy?.rawValue)
            #expect(peer.mcpRequests.map { $0.headers["authorization"] } == [nil, "Bearer access-a", "Bearer access-a"])
        }
    }

    @Test
    func juneRequiresResourceMetadataInTheChallenge() async throws {
        try await withOAuthFixture(.juneMissingChallenge) { _, peer, host, session in
            let failure = try await session.challenge()
            await #expect(throws: (any Error).self) { try await session.recover(with: failure) }
            #expect(peer.requests.count == 1)
            #expect(await host.browserURLs.isEmpty)
        }
    }

    @Test(arguments: [
        OAuthMetadataFault.wrongResource, .wrongIssuer, .denyPRM, .denyAS, .denyRoot,
        .denyRedirectHop, .unavailablePRM, .denyBrowser, .denyToken,
    ])
    fileprivate func metadataValidationAndTrustStopBeforeAffectedNetworkAction(_ fault: OAuthMetadataFault) async throws {
        let discovery: OAuthDiscoveryCase = [.denyRoot, .unavailablePRM].contains(fault) ? .november : .modern
        try await withOAuthFixture(discovery, fault: fault) { _, peer, host, session in
            let failure = try await session.challenge()
            await #expect(throws: (any Error).self) { try await session.recover(with: failure) }
            #expect(peer.mcpRequests.count == 1)
            #expect(peer.tokenRequests.isEmpty)
            if fault != .denyToken { #expect(await host.browserURLs.isEmpty) }
            switch fault {
            case .denyPRM: #expect(peer.metadataPaths.isEmpty)
            case .wrongResource, .denyAS: #expect(peer.metadataPaths == ["/metadata/prm"])
            case .denyRoot, .unavailablePRM:
                #expect(peer.metadataPaths == ["/.well-known/oauth-protected-resource/mcp"])
            case .denyRedirectHop:
                #expect(peer.metadataPaths == ["/metadata/prm", "/metadata/redirect-allowed"])
            case .wrongIssuer:
                #expect(peer.metadataPaths.first == "/metadata/prm")
                #expect(peer.metadataPaths.dropFirst().allSatisfy { $0.hasPrefix("/.well-known/oauth-authorization-server/") })
                #expect(peer.metadataPaths.count >= 2)
            default: break
            }
        }
    }

    @Test(arguments: OAuthCallbackCase.allCases.filter { $0 != .valid })
    fileprivate func invalidBrowserCallbackCannotReachTokenEndpoint(_ callback: OAuthCallbackCase) async throws {
        try await withOAuthFixture(callback: callback) { _, peer, host, session in
            let failure = try await session.challenge()
            await #expect(throws: (any Error).self) { try await session.recover(with: failure) }
            #expect(await host.browserURLs.count == 1)
            #expect(peer.tokenRequests.isEmpty)
            #expect(peer.mcpRequests.count == 1)
        }
    }

    @Test
    func tokenRedirectAndLostCodeExchangeDoNotReplay() async throws {
        for reply in [OAuthTokenReply.redirect, .lost] {
            try await withOAuthFixture(consent: [reply]) { _, peer, host, session in
                let failure = try await session.challenge()
                await #expect(throws: (any Error).self) { try await session.recover(with: failure) }
                #expect(peer.tokenRequests.count == 1)
                #expect(peer.requests.filter { $0.target == "/redirected-token" }.isEmpty)
                #expect(peer.mcpRequests.count == 1)
                #expect(await host.browserURLs.count == 1)
            }
        }
    }

    @Test
    func refreshRetainsOmittedTokenAndPublishesRotatedToken() async throws {
        try await withOAuthFixture(refresh: [
            .grant(access: "access-refreshed-1", refresh: nil),
            .grant(access: "access-refreshed-2", refresh: "refresh-rotated"),
            .grant(access: "access-refreshed-3", refresh: nil),
        ]) { fixture, peer, host, session in
            let failure = try await session.challenge()
            _ = try await session.recover(with: failure)
            for access in ["access-refreshed-1", "access-refreshed-2", "access-refreshed-3"] {
                fixture.requireChallenge(true)
                let refreshFailure = try await session.challenge()
                let mcpCount = peer.mcpRequests.count
                _ = try await session.recover(.refresh, with: refreshFailure)
                #expect(peer.mcpRequests.count == mcpCount)
                fixture.requireChallenge(false)
                try await session.connect()
                #expect(peer.mcpRequests.last?.headers["authorization"] == "Bearer \(access)")
            }
            #expect(peer.refreshTokens == ["refresh-a", "refresh-a", "refresh-rotated"])
            #expect(peer.tokenRequests.map(\.target) == Array(repeating: "/tokens/b", count: 4))
            #expect(await host.browserURLs.count == 1)
        }
    }

    @Test
    func rejectedAmbiguousAndRedirectedRefreshCannotResendTheOldToken() async throws {
        for reply in [OAuthTokenReply.rejected, .lost, .redirect] {
            try await withOAuthFixture(refresh: [reply]) { _, peer, host, session in
                let failure = try await session.challenge()
                _ = try await session.recover(with: failure)
                let refreshFailure = try await session.challenge()
                await #expect(throws: (any Error).self) { try await session.recover(.refresh, with: refreshFailure) }
                #expect(peer.mcpRequests.count == 2)
                #expect(peer.refreshTokens == ["refresh-a"])

                let freshFailure = try await session.challenge()
                await #expect(throws: (any Error).self) { try await session.recover(.refresh, with: freshFailure) }
                #expect(peer.mcpRequests.count == 3)
                #expect(peer.refreshTokens == ["refresh-a"])
                #expect(peer.requests.filter { $0.target == "/redirected-token" }.isEmpty)
                #expect(await host.browserURLs.count == 1)
            }
        }
    }

    @Test
    func lateRefreshAfterInvalidationCannotReplaceNewBearerOrRefreshToken() async throws {
        try await withOAuthFixture(
            consent: [
                .grant(access: "access-a", refresh: "refresh-a"),
                .grant(access: "access-b", refresh: "refresh-b"),
            ],
            refresh: [
                .held(access: "late-access-a", refresh: "late-refresh-a"),
                .grant(access: "refreshed-access-b", refresh: nil),
            ]
        ) { fixture, peer, host, session in
            let first = try await session.challenge()
            _ = try await session.recover(with: first)
            let refreshA = try await session.challenge()
            let coordinator = session.coordinator
            let pending = Task {
                try await coordinator.authorize(
                    refreshA, selector: nil, action: .refresh, deadline: ContinuousClock.now + .seconds(10)
                )
            }
            defer {
                fixture.releaseHeldReply()
                pending.cancel()
            }
            try await waitForPeer { peer.refreshTokens == ["refresh-a"] }

            await session.coordinator.invalidate()
            await host.selectAuthority(.issuer(host.origin + "/issuer-a"))
            let next = try await session.challenge()
            #expect(peer.mcpRequests.last?.headers["authorization"] == nil)
            _ = try await session.recover(with: next)
            fixture.releaseHeldReply()
            switch await pending.result {
            case .failure: break
            case .success: Issue.record("Invalidated refresh reported success")
            }

            fixture.requireChallenge(false)
            try await session.connect()
            #expect(peer.mcpRequests.last?.headers["authorization"] == "Bearer access-b")
            fixture.requireChallenge(true)
            let refreshB = try await session.challenge()
            _ = try await session.recover(.refresh, with: refreshB)
            fixture.requireChallenge(false)
            try await session.connect()
            #expect(peer.mcpRequests.last?.headers["authorization"] == "Bearer refreshed-access-b")
            #expect(peer.refreshTokens == ["refresh-a", "refresh-b"])
            #expect(peer.tokenRequests.map(\.target) == ["/tokens/b", "/tokens/b", "/tokens/a", "/tokens/a"])
            let browserURLs = await host.browserURLs
            #expect(Set(browserURLs.flatMap { oauthQuery($0, "state") }).count == 2)
            #expect(Set(browserURLs.flatMap { oauthQuery($0, "code_challenge") }).count == 2)
        }
    }
}

extension BuiltinOAuthWireContractTests {
    @Test
    func verifiedSubjectMustKeepTheSameIssuerAndSubject() async throws {
        let wrongIssuer = OAuthFixtureSubjectVerifier(subjects: ["person-a"], issuerSuffix: "/")
        try await withOAuthFixture(subjectPolicy: .requireVerifier(wrongIssuer)) { _, peer, _, session in
            let initial = try await session.challenge()
            await #expect(throws: (any Error).self) { try await session.recover(with: initial) }
            #expect(await wrongIssuer.calls == 1)
            #expect(peer.tokenRequests.map(\.target) == ["/tokens/b"])
            _ = try await session.challenge()
            #expect(peer.mcpRequests.last?.headers["authorization"] == nil)
        }

        let changedSubject = OAuthFixtureSubjectVerifier(subjects: ["person-a", "person-b"])
        try await withOAuthFixture(
            refresh: [.grant(access: "wrong-subject-access", refresh: "wrong-subject-refresh")],
            subjectPolicy: .requireVerifier(changedSubject)
        ) { _, peer, _, session in
            let initial = try await session.challenge()
            _ = try await session.recover(with: initial)
            let denied = try await session.challenge()
            #expect(peer.mcpRequests.last?.headers["authorization"] == "Bearer access-a")
            await #expect(throws: (any Error).self) { try await session.recover(.refresh, with: denied) }
            #expect(await changedSubject.calls == 2)
            #expect(peer.refreshTokens == ["refresh-a"])

            let fresh = try await session.challenge()
            #expect(peer.mcpRequests.last?.headers["authorization"] != "Bearer wrong-subject-access")
            await #expect(throws: (any Error).self) { try await session.recover(.refresh, with: fresh) }
            #expect(peer.refreshTokens == ["refresh-a"])
        }
    }

    @Test
    func modernStepUpUsesPreviousRequestedScopesAndTheFullChallenge() async throws {
        try await withOAuthFixture(consent: [
            .grant(access: "access-a", refresh: "refresh-a", scope: "tools.write"),
            .grant(access: "access-b", refresh: nil, scope: "tools.write tools.admin"),
        ]) { fixture, peer, host, session in
            let initial = try await session.challenge()
            let first = try await session.recover(with: initial)
            #expect(first.requestedScopes == ["tools.read", "tools.write"])
            #expect(first.grantedScopes == ["tools.write"])
            fixture.requireChallenge(false)

            let denied = try await session.stepUpChallenge()
            let wireCount = peer.requests.count
            await #expect(throws: (any Error).self) {
                try await session.recover(.authorize(scopes: ["tools.write", "tools.admin"]), with: denied)
            }
            #expect(peer.requests.count == wireCount)
            #expect(await host.browserURLs.count == 1)

            let fresh = try await session.stepUpChallenge()
            let required: Set<String> = ["tools.read", "tools.write", "tools.admin"]
            let next = try await session.recover(.authorize(scopes: required), with: fresh)
            #expect(next.requestedScopes == required)
            #expect(next.grantedScopes == ["tools.write", "tools.admin"])
            let urls = await host.browserURLs
            #expect(urls.count == 2)
            let steppedUp = try #require(urls.last)
            #expect(oauthScope(oauthQuery(steppedUp, "scope").only) == required)
            #expect(peer.tokenRequests.map(\.target) == ["/tokens/b", "/tokens/b"])
            #expect(peer.mcpRequests.filter { $0.headers["mcp-method"] == "tools/list" }.count == 2)
        }
    }

    @Test
    func lateConsentCannotReplaceTheNewGrantAfterInvalidation() async throws {
        try await withOAuthFixture(
            consent: [
                .held(access: "late-access-a", refresh: "late-refresh-a"),
                .grant(access: "access-b", refresh: "refresh-b"),
            ],
            refresh: [.grant(access: "refreshed-access-b", refresh: nil)]
        ) { fixture, peer, host, session in
            let initial = try await session.challenge()
            let coordinator = session.coordinator
            let pending = Task {
                try await coordinator.authorize(
                    initial, selector: nil, action: .authorize(scopes: nil),
                    deadline: ContinuousClock.now + .seconds(10)
                )
            }
            defer {
                fixture.releaseHeldReply()
                pending.cancel()
            }
            try await waitForPeer { fixture.enteredHeldReply }
            #expect(peer.tokenRequests.map(\.target) == ["/tokens/b"])

            await coordinator.invalidate()
            await host.selectAuthority(.issuer(host.origin + "/issuer-a"))
            let fresh = try await session.challenge()
            #expect(peer.mcpRequests.last?.headers["authorization"] == nil)
            _ = try await session.recover(with: fresh)

            fixture.releaseHeldReply()
            switch await pending.result {
            case .failure: break
            case .success: Issue.record("Invalidated consent reported success")
            }

            fixture.requireChallenge(false)
            try await session.connect()
            #expect(peer.mcpRequests.last?.headers["authorization"] == "Bearer access-b")
            fixture.requireChallenge(true)
            let refresh = try await session.challenge()
            _ = try await session.recover(.refresh, with: refresh)
            fixture.requireChallenge(false)
            try await session.connect()
            #expect(peer.mcpRequests.last?.headers["authorization"] == "Bearer refreshed-access-b")
            #expect(peer.refreshTokens == ["refresh-b"])
            #expect(peer.tokenRequests.map(\.target) == ["/tokens/b", "/tokens/a", "/tokens/a"])
        }
    }

    @Test
    func refreshDeniedBeforeSendCanUseTheSameTokenOnAFreshChallenge() async throws {
        try await withOAuthFixture(refresh: [.grant(access: "refreshed-access", refresh: nil)]) {
            fixture, peer, host, session in
            let initial = try await session.challenge()
            _ = try await session.recover(with: initial)

            let denied = try await session.challenge()
            await host.denyNextTokenEndpoint()
            await #expect(throws: (any Error).self) { try await session.recover(.refresh, with: denied) }
            #expect(await host.deniedTokenChecks == 1)
            #expect(peer.refreshTokens.isEmpty)

            let fresh = try await session.challenge()
            _ = try await session.recover(.refresh, with: fresh)
            #expect(peer.refreshTokens == ["refresh-a"])
            fixture.requireChallenge(false)
            try await session.connect()
            #expect(peer.mcpRequests.last?.headers["authorization"] == "Bearer refreshed-access")
        }
    }

    @Test
    func lostCodeExchangeOnlyAllowsAnotherCodeInAFreshExplicitFlow() async throws {
        _ = try await exerciseLostOAuthCodeExchange()
    }
}

func exerciseLostOAuthCodeExchange() async throws -> any Error {
    var exchangeError: (any Error)?
    try await withOAuthFixture(consent: [.lost, .grant(access: "access-b", refresh: nil)]) {
        fixture, peer, host, session in
        let first = try await session.challenge()
        do {
            _ = try await session.recover(with: first)
            Issue.record("Lost authorization code exchange reported success")
        } catch {
            exchangeError = error
        }
        #expect(peer.tokenRequests.count == 1)
        #expect(peer.mcpRequests.count == 1)
        #expect(await host.browserURLs.count == 1)

        let fresh = try await session.challenge()
        #expect(peer.mcpRequests.last?.headers["authorization"] == nil)
        _ = try await session.recover(with: fresh)
        #expect(peer.tokenRequests.map { $0.form.first { $0.name == "code" }?.value }
            == ["fixture-code-1", "fixture-code-2"])
        fixture.requireChallenge(false)
        try await session.connect()
        #expect(peer.mcpRequests.last?.headers["authorization"] == "Bearer access-b")
    }
    return try #require(exchangeError)
}

extension BuiltinOAuthWireContractTests {
    @Test(arguments: [false, true])
    func modernOfflineAccessDependsOnSelectedIssuerMetadata(_ selectedIssuerAdvertisesIt: Bool) async throws {
        try await withOAuthFixture(
            consent: [.grant(access: "offline-consent-access", refresh: nil)],
            selectedIssuerSupportsOfflineAccess: selectedIssuerAdvertisesIt
        ) { fixture, peer, host, session in
            let initial = try await session.challenge()
            let scopes: Set<String> = ["tools.read", "tools.write", "offline_access"]
            let action: AuthorizationAction = .authorize(scopes: scopes)
            if !selectedIssuerAdvertisesIt {
                await #expect(throws: (any Error).self) { try await session.recover(action, with: initial) }
                #expect(peer.metadataPaths.contains("/.well-known/oauth-authorization-server/issuer-a"))
                #expect(peer.metadataPaths.contains("/.well-known/oauth-authorization-server/issuer-b"))
                #expect(await host.browserURLs.isEmpty)
                #expect(peer.tokenRequests.isEmpty)
                return
            }

            let outcome = try await session.recover(action, with: initial)
            #expect(outcome.requestedScopes == scopes)
            let browserURLs = await host.browserURLs
            let authorization = try #require(browserURLs.only)
            #expect(oauthScope(oauthQuery(authorization, "scope").only) == scopes)
            let exchange = try #require(peer.tokenRequests.only)
            #expect(exchange.target == "/tokens/b")
            let tokenScope = try #require(exchange.form.filter { $0.name == "scope" }.only)
            #expect(oauthScope(tokenScope.value)?.contains("offline_access") == true)
            fixture.requireChallenge(false)
            try await session.connect()
            #expect(peer.mcpRequests.last?.headers["authorization"] == "Bearer offline-consent-access")
        }
    }
}

extension BuiltinOAuthWireContractTests {
    @Test(arguments: [OAuthDiscoveryCase.modern, .november])
    fileprivate func scopeStepUpReplaysAndPreservesOldPermission(_ discovery: OAuthDiscoveryCase) async throws {
        let required: Set<String> = discovery == .modern
            ? ["tools.read", "tools.write", "old.permission", "new.permission"]
            : ["old.permission", "new.permission"]
        try await withOAuthFixture(discovery, consent: [
            .grant(access: "original", refresh: nil, scope: "old.permission"),
            .grantRequestedScopes(access: "expanded"),
        ]) { fixture, peer, host, session in
            let client = try await authorizedClient(fixture, session)
            do {
                fixture.serveProtectedOperation { envelope, origin, scopes in
                    let requiredScope = envelope["params"]?["cursor"]?.stringValue == "old"
                        ? "old.permission" : "new.permission"
                    guard scopes.contains(requiredScope) else { return scopeStepUpDenial(origin, scope: requiredScope) }
                    return scopeStepUpSuccess(envelope, profile: discovery.profile)
                }

                // A normal Client operation exposes the 403 to its caller without replaying.
                let original = try await scopeStepUpFailure { try await client.listTools() }
                #expect(original.challenges.first?.parameters["scope"] == "new.permission")
                #expect(peer.scopeOperationRequests.map { $0.headers["authorization"] } == ["Bearer original"])
                #expect(await host.browserURLs.count == 1)

                let deadline = ContinuousClock.now + .seconds(5)
                let attempts = Mutex<[ContinuousClock.Instant]>([])
                let result = try await session.coordinator.performWithOAuthScopeStepUp(deadline: deadline) { instant in
                    attempts.withLock { $0.append(instant) }
                    _ = try await client.listTools()
                    return "result from the protected operation"
                }
                #expect(result == "result from the protected operation")
                #expect(attempts.withLock { $0 } == [deadline, deadline])
                let urls = await host.browserURLs
                #expect(urls.count == 2)
                #expect(oauthScope(oauthQuery(try #require(urls.last), "scope").only) == required)
                #expect(await host.browserDeadlines.last == deadline)
                #expect(peer.tokenRequests.count == 2)

                _ = try await client.listTools(cursor: "old")
                #expect(peer.scopeOperationRequests.map { $0.headers["authorization"] } ==
                    ["Bearer original", "Bearer original", "Bearer expanded", "Bearer expanded"])
            } catch {
                await client.close()
                throw error
            }
            await client.close()
        }
    }

    @Test(arguments: [OAuthDiscoveryCase.modern, .november], [0, 1, 2])
    fileprivate func persistentScopeDenialStopsAtPolicyLimit(_ discovery: OAuthDiscoveryCase, _ limit: Int) async throws {
        try await withOAuthFixture(discovery, consent: (0...limit).map {
            .grant(access: "token-\($0)", refresh: nil, scope: "old.permission new.permission")
        }) { fixture, peer, host, session in
            let client = try await authorizedClient(fixture, session)
            do {
                let visits = Mutex(0)
                fixture.serveProtectedOperation { _, origin, _ in
                    let ordinal = visits.withLock { value in
                        value += 1
                        return value
                    }
                    return scopeStepUpDenial(origin, scope: "permission-\(ordinal)")
                }
                let deadline = ContinuousClock.now + .seconds(5)
                let failure = try await scopeStepUpFailure {
                    let operation: @Sendable (ContinuousClock.Instant) async throws -> Void = { instant in
                        #expect(instant == deadline)
                        _ = try await client.listTools()
                    }
                    switch limit {
                    case 0:
                        try await session.coordinator.performWithOAuthScopeStepUp(
                            policy: .disabled, deadline: deadline, operation: operation
                        )
                    case 1:
                        try await session.coordinator.performWithOAuthScopeStepUp(deadline: deadline, operation: operation)
                    default:
                        try await session.coordinator.performWithOAuthScopeStepUp(
                            policy: .twice, deadline: deadline, operation: operation
                        )
                    }
                }
                #expect(failure.challenges.first?.parameters["scope"] == "permission-\(limit + 1)")
                #expect(visits.withLock { $0 } == limit + 1)
                #expect(await host.browserURLs.count == limit + 1)
                #expect(peer.tokenRequests.count == limit + 1)
                #expect(peer.scopeOperationRequests.map { $0.headers["authorization"] } ==
                    (0...limit).map { "Bearer token-\($0)" })
            } catch {
                await client.close()
                throw error
            }
            await client.close()
        }
    }

    @Test
    func novemberManualScopeSelectionRequiresPreviouslyGrantedPermission() async throws {
        try await withOAuthFixture(.november, consent: [
            .grant(access: "original", refresh: nil, scope: "old.permission"),
            .grant(access: "expanded", refresh: nil, scope: "old.permission new.permission"),
        ]) { fixture, peer, host, session in
            let client = try await authorizedClient(fixture, session)
            do {
                fixture.serveProtectedOperation { _, origin, _ in scopeStepUpDenial(origin) }
                let failure = try await scopeStepUpFailure { try await client.listTools() }
                do {
                    _ = try await session.recover(.authorize(scopes: ["new.permission"]), with: failure)
                    Issue.record("November accepted an explicit selection that omitted a previously granted scope")
                } catch {
                    expectScopeOAuthError(error, .invalidScope)
                }
                #expect(await host.browserURLs.count == 1)
                let fresh = try await scopeStepUpFailure { try await client.listTools() }
                let outcome = try await session.recover(with: fresh)
                #expect(outcome.requestedScopes == ["old.permission", "new.permission"])
                #expect(outcome.grantedScopes == ["old.permission", "new.permission"])
                #expect(peer.tokenRequests.count == 2)
            } catch {
                await client.close()
                throw error
            }
            await client.close()
        }
    }
}

private func authorizedClient(_ fixture: OAuthFixture, _ session: OAuthSession) async throws -> Client {
    _ = try await session.recover(with: session.challenge())
    fixture.requireChallenge(false)
    return try await Client.connect(http: .init(session.url), options: session.options)
}

private func scopeStepUpFailure<Value>(_ operation: () async throws -> Value) async throws -> HTTPAuthorizationFailure {
    do {
        _ = try await operation()
    } catch let failure as HTTPAuthorizationFailure {
        #expect(failure.status == 403)
        return failure
    }
    throw HTTPFixtureError("Protected operation unexpectedly succeeded")
}

private func scopeStepUpDenial(_ origin: String, scope: String = "new.permission") -> RawReply {
    .fixed(status: 403, fields: [
        "WWW-Authenticate: Bearer error=\"insufficient_scope\", scope=\"\(scope)\", "
            + "resource_metadata=\"\(origin)/metadata/prm\"",
    ])
}

private func scopeStepUpSuccess(_ request: JSONValue, profile: OAuthProfile) -> RawReply {
    let result: JSONValue = profile == .r2026_07_28 ? emptyTools : ["tools": []]
    let response: JSONValue = ["jsonrpc": "2.0", "id": request["id"] ?? .null, "result": result]
    return .fixed(response.description)
}

private func expectScopeOAuthError(_ error: any Error, _ expected: OAuthError) {
    if case HTTPAuthorizationError.providerFailure(let cause) = error {
        #expect(cause as? OAuthError == expected)
    } else {
        #expect(error as? OAuthError == expected)
    }
}

private extension OAuthWirePeer {
    var scopeOperationRequests: [OAuthWireRequest] {
        mcpRequests.filter { (try? JSON.parse($0.body))?["method"]?.stringValue == "tools/list" }
    }
}

extension BuiltinOAuthWireContractTests {
    @Test(arguments: [OAuthDiscoveryCase.modern, .november], [false, true])
    fileprivate func scopeStepUpStopsAfterConsentRefusalOrTaskCancellation(
        _ discovery: OAuthDiscoveryCase, _ cancel: Bool
    ) async throws {
        try await withOAuthFixture(discovery) { fixture, peer, host, session in
            try await withAuthorizedClient(fixture, session) { client in
                fixture.serveProtectedOperation { _, origin, _ in scopeStepUpDenial(origin) }
                if cancel { await host.waitForCancellationOnNextConsent() }
                else { await host.denyNextConsent() }

                let deadline = ContinuousClock.now + .seconds(5)
                let operation = Task {
                    try await session.coordinator.performWithOAuthScopeStepUp(policy: .twice, deadline: deadline) { _ in
                        _ = try await client.listTools()
                    }
                }
                defer { operation.cancel() }
                if cancel {
                    let startLimit = deadline - .seconds(1)
                    while !(await host.waitingForBrowserCancellation), ContinuousClock.now < startLimit {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    try #require(await host.waitingForBrowserCancellation)
                    operation.cancel()
                }
                switch await operation.result {
                case .success:
                    Issue.record("Recovery returned a result after interrupted consent")
                case .failure(let error):
                    if cancel { expectScopeCancellation(error) }
                    else { expectScopeOAuthError(error, .consentDenied) }
                }
                #expect(await host.browserURLs.count == 2)
                #expect(peer.tokenRequests.count == 1)
                #expect(peer.scopeOperationRequests.count == 1)
            }
        }
    }

    @Test
    func scopeStepUpChecksDeadlineBeforeOperationAndBeforeReportingSuccess() async throws {
        try await withOAuthFixture { _, _, host, session in
            await #expect {
                try await session.coordinator.performWithOAuthScopeStepUp(deadline: .now - .seconds(1)) { _ in
                    Issue.record("An already expired operation started")
                }
            } throws: { error in
                if case HTTPAuthorizationError.timeout = error { return true }
                return false
            }

            let deadline = ContinuousClock.now + .milliseconds(100)
            await #expect {
                try await session.coordinator.performWithOAuthScopeStepUp(deadline: deadline) { instant in
                    #expect(instant == deadline)
                    try await Task.sleep(until: instant + .milliseconds(10))
                    return 1
                }
            } throws: { error in
                if case HTTPAuthorizationError.timeout = error { return true }
                return false
            }
            #expect(await host.browserURLs.isEmpty)
        }
    }

    @Test
    func scopeStepUpDoesNotStartAuthorizationAfter401() async throws {
        try await withOAuthFixture { _, peer, host, session in
            do {
                try await session.coordinator.performWithOAuthScopeStepUp(deadline: .now + .seconds(5)) { _ in
                    try await session.connect()
                }
                Issue.record("Initial operation unexpectedly succeeded")
            } catch let failure as HTTPAuthorizationFailure {
                #expect(failure.status == 401)
            }
            #expect(peer.mcpRequests.count == 1)
            #expect(await host.browserURLs.isEmpty)
            #expect(peer.tokenRequests.isEmpty)
        }
    }

    @Test(arguments: [OAuthDiscoveryCase.modern, .november])
    fileprivate func scopeStepUpSkipsForeignOwnerAndIneligibleChallenges(_ discovery: OAuthDiscoveryCase) async throws {
        try await withOAuthFixture(discovery) { fixture, peer, host, session in
            try await withAuthorizedClient(fixture, session) { client in
                let settings = try OAuthProviderSettings(
                    endpoint: host.endpoint, resourceIdentifier: host.resource, profile: discovery.profile,
                    accountKey: oauthAccount, timeout: .seconds(10)
                )
                let foreign = try HTTPAuthorizationCoordinator.oauth(
                    settings: settings, authoritySelector: host, browser: host, subjectPolicy: .acceptUnverified
                )
                fixture.serveProtectedOperation { _, origin, _ in scopeStepUpDenial(origin) }
                let failure = try await scopeStepUpFailure { try await client.listTools() }
                do {
                    let foreignFailure = try await scopeStepUpFailure {
                        try await foreign.performWithOAuthScopeStepUp(deadline: .now + .seconds(5)) { _ in
                            throw failure
                        }
                    }
                    #expect(foreignFailure.challenges.first?.selector == failure.challenges.first?.selector)
                } catch {
                    await foreign.close()
                    throw error
                }
                await foreign.close()

                let invalidHeaders = [
                    "Bearer error=\"insufficient_scope\"",
                    "Bearer error=\"insufficient_scope\", scope=\"scope  with-double-space\"",
                    "Bearer error=\"insufficient_scope\", scope=\"\"",
                    "Bearer error=\"invalid_token\", scope=\"new.permission\"",
                    "Bearer error=\"insufficient_scope\", scope=\"new.permission\", Bearer realm=\"another\"",
                    "Bearer error=\"insufficient_scope\", scope=\"\(String(repeating: "s", count: 1_025))\"",
                ]
                for header in invalidHeaders {
                    fixture.serveProtectedOperation { _, _, _ in
                        .fixed(status: 403, fields: ["WWW-Authenticate: \(header)"])
                    }
                    let preserved = try await scopeStepUpFailure {
                        try await session.coordinator.performWithOAuthScopeStepUp(deadline: .now + .seconds(5)) { _ in
                            try await client.listTools()
                        }
                    }
                    #expect(preserved.rawWWWAuthenticate == [header])
                }
                #expect(await host.browserURLs.count == 1)
                #expect(peer.tokenRequests.count == 1)
                #expect(peer.scopeOperationRequests.count == invalidHeaders.count + 1)
            }
        }
    }
}

private func withAuthorizedClient(
    _ fixture: OAuthFixture, _ session: OAuthSession, operation: (Client) async throws -> Void
) async throws {
    let client = try await authorizedClient(fixture, session)
    do {
        try await operation(client)
    } catch {
        await client.close()
        throw error
    }
    await client.close()
}

private func expectScopeCancellation(_ error: any Error) {
    if case HTTPAuthorizationError.cancelled = error { return }
    #expect(error is CancellationError)
}
