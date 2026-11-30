import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient
import NIOCore
import Synchronization
import Testing

private let metadataClientID = "https://publisher.invalid:8443/Client/%7e%2b.json"
private let registeredClientID = "https://other-publisher.invalid/Registered/%7e.json"
private let metadataRedirect = "http://127.0.0.1:49191/Client/Callback?channel=fixture%2Bquery"
private let registeredRedirect = "http://127.0.0.1:49192/registered"
private let metadataAccount = "cimd-wire-account"

private enum CIMDRevision: Sendable {
    case june, november, modern

    var profile: OAuthProfile {
        switch self {
        case .june: .r2025_06_18
        case .november: .r2025_11_25
        case .modern: .r2026_07_28
        }
    }

    var legacy: ProtocolVersion? {
        switch self {
        case .june: .v2025_06_18
        case .november: .v2025_11_25
        case .modern: nil
        }
    }
}

private enum CIMDSelectorResult: Sendable {
    case unavailable, registered, mismatchedAuthority, failed, cancelled
}

private enum CIMDProbeFailure: Error {
    case selector
}

private enum CIMDRejection: String, CaseIterable, Sendable {
    case falseSignal, missingSignal, stringSignal, numericSignal, noConfig, oldRevision
    case selectorFailure, selectorCancelled, mismatchedAuthority, unsupportedNone, unsupportedRegistered
}

private func cimdFields(_ url: URL) -> [URLQueryItem] {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
}

private extension Array where Element == URLQueryItem {
    func values(_ field: String) -> [String] {
        filter { $0.name == field }.compactMap(\.value)
    }
}

private actor CIMDHost: OAuthAuthoritySelector, OAuthBrowser {
    let origin: String
    let resource: String
    let revision: CIMDRevision
    let selectorResult: CIMDSelectorResult
    let badCallback: Bool
    private(set) var browserCalls = 0
    private(set) var registrationCalls = 0

    init(origin: String, revision: CIMDRevision, selectorResult: CIMDSelectorResult, badCallback: Bool) {
        self.origin = origin
        self.resource = origin + "/mcp"
        self.revision = revision
        self.selectorResult = selectorResult
        self.badCallback = badCallback
    }

    var issuer: String { origin + "/issuer" }
    var registered: Bool { selectorResult == .registered }

    func select(
        resource: String, profile: OAuthProfile, candidates: [OAuthAuthorityCandidate],
        deadline: ContinuousClock.Instant
    ) async throws -> OAuthAuthority {
        #expect(resource == self.resource)
        #expect(profile == revision.profile)
        #expect(candidates.count == 1)
        return .issuer(issuer)
    }

    func registration(
        for authority: OAuthAuthority, accountKey: String, deadline: ContinuousClock.Instant
    ) async throws -> OAuthRegistration {
        #expect(authority == .issuer(issuer))
        #expect(accountKey == metadataAccount)
        registrationCalls += 1
        switch selectorResult {
        case .unavailable: throw OAuthError.registrationUnavailable
        case .failed: throw CIMDProbeFailure.selector
        case .cancelled: throw CancellationError()
        case .registered, .mismatchedAuthority:
            let boundAuthority: OAuthAuthority = selectorResult == .registered ? authority : .issuer(origin + "/other")
            return try OAuthRegistration(
                id: "existing-registration", authority: boundAuthority, clientID: registeredClientID,
                authentication: .none, redirectURI: registeredRedirect
            )
        }
    }

    func trustDiscovery(
        destination: OAuthTransportDestination, originalURI: String,
        provenance: OAuthDiscoveryProvenance, purpose: OAuthEndpointPurpose,
        expectedAuthority: String?, deadline: ContinuousClock.Instant
    ) async throws -> Bool {
        isLocal(destination)
    }

    func trustVerifiedEndpoint(
        destination: OAuthTransportDestination, originalURI: String,
        purpose: OAuthEndpointPurpose, authority: OAuthAuthority, deadline: ContinuousClock.Instant
    ) async throws -> Bool {
        #expect(authority == .issuer(issuer))
        return isLocal(destination)
    }

    private func isLocal(_ destination: OAuthTransportDestination) -> Bool {
        destination.scheme == "http" && destination.asciiHost == "127.0.0.1"
            && destination.effectivePort == URLComponents(string: origin)?.port
    }

    func authorize(url: URL, redirectURI: URL, deadline: ContinuousClock.Instant) async throws -> URL {
        browserCalls += 1
        let expectedRedirect = registered ? registeredRedirect : metadataRedirect
        let expectedClientID = registered ? registeredClientID : metadataClientID
        let request = cimdFields(url)
        #expect(url.path == "/authorize")
        #expect(redirectURI.absoluteString == expectedRedirect)
        #expect(request.values("client_id") == [expectedClientID])
        #expect(request.values("redirect_uri") == [expectedRedirect])
        #expect(request.values("resource") == [resource])
        #expect(request.values("response_type") == ["code"])
        #expect(request.values("code_challenge_method") == ["S256"])
        #expect(request.values("code_challenge").count == 1)
        let state = try #require(request.values("state").first)
        #expect(request.values("state").count == 1)
        var callback = URLComponents()
        callback.queryItems = [
            .init(name: "code", value: "peer-code"),
            .init(name: "state", value: state),
            .init(name: "iss", value: badCallback ? issuer + "/wrong" : issuer),
        ]
        let query = try #require(callback.percentEncodedQuery)
        let separator = redirectURI.query == nil ? "?" : "&"
        return try #require(URL(string: expectedRedirect + separator + query))
    }
}

private struct CIMDPublisher: Decodable {
    let client_id: String
    let client_name: String
    let redirect_uris: [String]
    let token_endpoint_auth_method: String
    let grant_types: [String]
    let response_types: [String]
}

private final class CIMDWireServer: Sendable {
    private let origin = Mutex("")
    private let revision: CIMDRevision
    private let advertised: JSONValue?
    private let methods: [String]?
    private let oidc: Bool
    private let publisher: Data
    private let registered: Bool
    private let challenge = Mutex(true)

    init(
        revision: CIMDRevision, advertised: JSONValue?, methods: [String]?, oidc: Bool,
        publisher: Data, registered: Bool
    ) {
        self.revision = revision
        self.advertised = advertised
        self.methods = methods
        self.oidc = oidc
        self.publisher = publisher
        self.registered = registered
    }

    func configure(origin: String) { self.origin.withLock { $0 = origin } }
    func acceptProtectedRequests() { challenge.withLock { $0 = false } }

    func route(_ request: OAuthWireRequest) -> RawReply {
        let base = origin.withLock { $0 }
        switch (request.method, request.target) {
        case ("POST", "/mcp"):
            if challenge.withLock({ $0 }) {
                return .fixed(status: 401, fields: [
                    "WWW-Authenticate: Bearer resource_metadata=\"\(base)/.well-known/oauth-protected-resource/mcp\"",
                ])
            }
            guard request.headers["authorization"] == "Bearer refresh-access",
                  let envelope = try? JSON.parse(request.body)
            else { return .fixed(status: 401) }
            if envelope["method"]?.stringValue == "notifications/initialized" { return .fixed(status: 202) }
            let result: JSONValue
            if let legacy = revision.legacy {
                result = [
                    "protocolVersion": .string(legacy.rawValue), "capabilities": ["tools": [:]],
                    "serverInfo": ["name": "cimd-peer", "version": "1"],
                ]
            } else {
                result = modernDiscovery
            }
            let reply: JSONValue = ["jsonrpc": "2.0", "id": envelope["id"] ?? .null, "result": result]
            return .fixed(reply.description)
        case ("GET", "/.well-known/oauth-protected-resource/mcp"):
            let reply: JSONValue = [
                "resource": .string(base + "/mcp"), "authorization_servers": [.string(base + "/issuer")],
            ]
            return .fixed(reply.description)
        case ("GET", "/.well-known/oauth-authorization-server/issuer") where !oidc,
             ("GET", "/issuer/.well-known/openid-configuration") where oidc:
            var metadata: JSONObject = [
                "issuer": .string(base + "/issuer"), "authorization_endpoint": .string(base + "/authorize"),
                "token_endpoint": .string(base + "/token"), "registration_endpoint": .string(base + "/register"),
                "response_types_supported": ["code"],
                "grant_types_supported": ["authorization_code", "refresh_token"],
                "code_challenge_methods_supported": ["S256"],
                "authorization_response_iss_parameter_supported": true,
                "jwks_uri": .string(base + "/issuer/jwks"),
                "subject_types_supported": ["public"],
                "id_token_signing_alg_values_supported": ["RS256"],
            ]
            metadata["client_id_metadata_document_supported"] = advertised
            metadata["token_endpoint_auth_methods_supported"] = methods.map { .array($0.map(JSONValue.string)) }
            return .fixed(JSONValue.object(metadata).description)
        case ("GET", "/.well-known/oauth-authorization-server/issuer") where oidc,
             ("GET", "/.well-known/openid-configuration/issuer") where oidc:
            return .fixed(status: 404)
        case ("POST", "/token"):
            return tokenResponse(request, base: base)
        default:
            Issue.record("Unexpected CIMD peer request: \(request.method) \(request.target)")
            return .fixed(status: 404)
        }
    }

    private func tokenResponse(_ request: OAuthWireRequest, base: String) -> RawReply {
        let form = request.form
        let clientID = registered ? registeredClientID : metadataClientID
        #expect(form.values("client_id") == [clientID])
        #expect(form.values("resource") == [base + "/mcp"])
        #expect(form.values("client_secret").isEmpty)
        #expect(request.headers["authorization"] == nil)
        switch form.values("grant_type") {
        case ["authorization_code"]:
            #expect(form.values("code") == ["peer-code"])
            #expect(form.values("redirect_uri") == [registered ? registeredRedirect : metadataRedirect])
            #expect(form.values("code_verifier").count == 1)
            return .fixed(#"{"access_token":"code-access","refresh_token":"issuing-peer-refresh","token_type":"Bearer","expires_in":3600}"#)
        case ["refresh_token"]:
            guard let published = try? JSONDecoder().decode(CIMDPublisher.self, from: publisher),
                  published.client_id == clientID,
                  published.grant_types.contains("refresh_token"),
                  form.values("refresh_token") == ["issuing-peer-refresh"]
            else {
                Issue.record("The published client document or token did not authorize refresh")
                return .fixed(#"{"error":"invalid_grant"}"#, status: 400)
            }
            return .fixed(#"{"access_token":"refresh-access","token_type":"Bearer","expires_in":3600}"#)
        default:
            Issue.record("Unexpected grant sent to CIMD peer")
            return .fixed(status: 400)
        }
    }
}

private struct CIMDSession {
    let peer: OAuthWirePeer
    let server: CIMDWireServer
    let host: CIMDHost
    let endpoint: URL
    let options: HTTPClientOptions
    let coordinator: HTTPAuthorizationCoordinator

    var tokenRequests: [OAuthWireRequest] { peer.requests.filter { $0.target == "/token" } }

    func issueChallenge() async throws -> HTTPAuthorizationFailure {
        do {
            let client = try await Client.connect(http: .init(endpoint), options: options)
            await client.close()
            throw HTTPFixtureError("Expected a bearer challenge")
        } catch let failure as HTTPAuthorizationFailure {
            #expect(failure.status == 401)
            return failure
        }
    }

    func recover(_ action: AuthorizationAction = .authorize(scopes: nil)) async throws {
        let failure = try await issueChallenge()
        _ = try await coordinator.authorize(
            failure, selector: nil, action: action, deadline: ContinuousClock.now + .seconds(8)
        )
    }
}

private func withCIMDSession(
    revision: CIMDRevision = .modern, advertised: JSONValue? = .bool(true),
    methods: [String]? = ["none"], oidc: Bool = false, configured: Bool = true,
    selector: CIMDSelectorResult = .unavailable, badCallback: Bool = false,
    test: (CIMDSession) async throws -> Void
) async throws {
    let document = try OAuthClientIDMetadataDocument(
        clientID: metadataClientID, clientName: "Published Client", redirectURI: metadataRedirect
    )
    let server = CIMDWireServer(
        revision: revision, advertised: advertised, methods: methods, oidc: oidc,
        publisher: try JSONEncoder().encode(document), registered: selector == .registered
    )
    let peer = OAuthWirePeer { server.route($0) }
    let listener = try await peer.listen()
    do {
        let port = try #require(listener.localAddress?.port)
        let origin = "http://127.0.0.1:\(port)"
        let endpoint = origin + "/mcp"
        server.configure(origin: origin)
        let host = CIMDHost(origin: origin, revision: revision, selectorResult: selector, badCallback: badCallback)
        let settings = try configured
            ? OAuthProviderSettings(
                endpoint: endpoint, resourceIdentifier: endpoint, profile: revision.profile,
                accountKey: metadataAccount, timeout: .seconds(8), clientMetadataDocument: document
            )
            : OAuthProviderSettings(
                endpoint: endpoint, resourceIdentifier: endpoint, profile: revision.profile,
                accountKey: metadataAccount, timeout: .seconds(8)
            )
        let coordinator = try HTTPAuthorizationCoordinator.oauth(
            settings: settings, authoritySelector: host, browser: host, subjectPolicy: .acceptUnverified
        )
        var options = HTTPClientOptions(timeout: .seconds(4), legacyVersion: revision.legacy)
        options.authorizationCoordinator = coordinator
        options.authorizationProfile = revision.profile
        let session = CIMDSession(
            peer: peer, server: server, host: host, endpoint: try #require(URL(string: endpoint)),
            options: options, coordinator: coordinator
        )
        do {
            try await test(session)
        } catch {
            await coordinator.close()
            throw error
        }
        await coordinator.close()
        try await listener.close().get()
    } catch {
        try? await listener.close().get()
        throw error
    }
    #expect(peer.requests.filter { $0.target == "/register" }.isEmpty)
}

@Suite(.timeLimit(.minutes(1)))
struct BuiltinOAuthClientMetadataDocumentTests {
    @Test
    func encodesPublicClientMetadataForPublication() throws {
        let document = try OAuthClientIDMetadataDocument(
            clientID: metadataClientID, clientName: "Published Client", redirectURI: metadataRedirect
        )
        #expect(document.clientID == metadataClientID)
        #expect(document.clientName == "Published Client")
        #expect(document.redirectURI == metadataRedirect)
        let data = try JSONEncoder().encode(document)
        let published = try JSONDecoder().decode(CIMDPublisher.self, from: data)
        #expect(published.client_id == metadataClientID)
        #expect(published.client_name == "Published Client")
        #expect(published.redirect_uris == [metadataRedirect])
        #expect(published.token_endpoint_auth_method == "none")
        #expect(published.grant_types.count == 2)
        #expect(Set(published.grant_types) == ["authorization_code", "refresh_token"])
        #expect(published.response_types == ["code"])
    }

    @Test(arguments: [
        "http://publisher.invalid/client", "https://publisher.invalid", "/client",
        "https://publisher.invalid/client#fragment", "https://publisher.invalid/client?query=1",
        "https://user@publisher.invalid/client", "https://user:password@publisher.invalid/client",
        "https://publisher.invalid/./client", "https://publisher.invalid/a/../client",
        "https://publisher.invalid/%2E/client", "https://publisher.invalid/a/.%2e/client",
        "https://publisher.invalid/a/%2e%2E/client",
    ])
    func invalidClientIdentifierIsRejected(_ clientID: String) {
        #expect(throws: OAuthError.invalidRegistration) {
            try OAuthClientIDMetadataDocument(clientID: clientID, clientName: "Client", redirectURI: metadataRedirect)
        }
    }

    @Test(arguments: ["", "  ", "\u{00A0}\u{2003}", "\u{200D}\u{200C}", " \u{2060} ", "bad\u{000A}name"])
    func invalidClientNameIsRejected(_ name: String) {
        #expect(throws: OAuthError.invalidRegistration) {
            try OAuthClientIDMetadataDocument(clientID: metadataClientID, clientName: name, redirectURI: metadataRedirect)
        }
    }

    @Test
    func internationalClientNamePreservesJoiner() throws {
        let name = "می\u{200C}توان"
        let document = try OAuthClientIDMetadataDocument(
            clientID: metadataClientID, clientName: name, redirectURI: metadataRedirect
        )
        let data = try JSONEncoder().encode(document)
        let published = try JSONDecoder().decode(CIMDPublisher.self, from: data)
        #expect(published.client_name.utf8.elementsEqual(name.utf8))
    }

    @Test(arguments: ["", "relative/callback", "https://publisher.invalid/callback#fragment"])
    func invalidRedirectIsRejected(_ redirect: String) {
        #expect(throws: OAuthError.invalidRegistration) {
            try OAuthClientIDMetadataDocument(clientID: metadataClientID, clientName: "Client", redirectURI: redirect)
        }
    }

    @Test
    func clientIdentifierLimitIsInclusive() throws {
        let prefix = "https://publisher.invalid/"
        let boundary = prefix + String(repeating: "x", count: 1024 - prefix.utf8.count)
        #expect(boundary.utf8.count == 1024)
        let document = try OAuthClientIDMetadataDocument(
            clientID: boundary, clientName: "Client", redirectURI: metadataRedirect
        )
        #expect(document.clientID == boundary)
        #expect(throws: OAuthError.invalidRegistration) {
            try OAuthClientIDMetadataDocument(
                clientID: boundary + "x", clientName: "Client", redirectURI: metadataRedirect
            )
        }
    }

    @Test(arguments: [CIMDRevision.november, .modern], [false, true])
    fileprivate func hostedClientCompletesAuthorizationAndRefresh(_ revision: CIMDRevision, oidc: Bool) async throws {
        try await withCIMDSession(revision: revision, methods: oidc ? nil : ["none"], oidc: oidc) { session in
            try await session.recover()
            try await session.recover(.refresh)
            session.server.acceptProtectedRequests()
            let client = try await Client.connect(http: .init(session.endpoint), options: session.options)
            await client.close()
            #expect(session.tokenRequests.map { $0.form.values("grant_type") } == [
                ["authorization_code"], ["refresh_token"],
            ])
            #expect(await session.host.registrationCalls == 1)
            #expect(await session.host.browserCalls == 1)
            let attempts = session.peer.requests.filter { $0.target == "/mcp" }
            #expect(attempts.count >= 3)
            #expect(attempts.first?.headers["authorization"] == nil)
            #expect(attempts.contains { $0.headers["authorization"] == "Bearer code-access" })
            #expect(attempts.last?.headers["authorization"] == "Bearer refresh-access")
        }
    }

    @Test
    func existingURLClientRegistrationWinsOverAdvertisedDocument() async throws {
        try await withCIMDSession(selector: .registered) { session in
            try await session.recover()
            #expect(await session.host.registrationCalls == 1)
            #expect(await session.host.browserCalls == 1)
            #expect(session.tokenRequests.count == 1)
        }
    }

    @Test
    func wrongIssuerInCIMDCallbackStopsBeforeCodeExchange() async throws {
        try await withCIMDSession(badCallback: true) { session in
            await #expect(throws: (any Error).self) { try await session.recover() }
            #expect(await session.host.browserCalls == 1)
            #expect(session.tokenRequests.isEmpty)
        }
    }

    @Test(arguments: CIMDRejection.allCases)
    fileprivate func unsuitableSelectionCannotReachBrowserOrToken(_ rejection: CIMDRejection) async throws {
        let signal: JSONValue?
        switch rejection {
        case .falseSignal: signal = .bool(false)
        case .missingSignal: signal = nil
        case .stringSignal: signal = .string("true")
        case .numericSignal: signal = try JSON.parse("1")
        default: signal = .bool(true)
        }
        let selector: CIMDSelectorResult
        switch rejection {
        case .selectorFailure: selector = .failed
        case .selectorCancelled: selector = .cancelled
        case .mismatchedAuthority: selector = .mismatchedAuthority
        case .unsupportedRegistered: selector = .registered
        default: selector = .unavailable
        }
        let methods = [.unsupportedNone, .unsupportedRegistered].contains(rejection) ? ["client_secret_basic"] : ["none"]
        try await withCIMDSession(
            revision: rejection == .oldRevision ? .june : .modern, advertised: signal,
            methods: methods, configured: rejection != .noConfig, selector: selector
        ) { session in
            switch rejection {
            case .falseSignal, .missingSignal, .stringSignal, .numericSignal, .noConfig, .oldRevision:
                await #expect(throws: OAuthError.registrationUnavailable) { try await session.recover() }
            case .unsupportedNone, .unsupportedRegistered:
                await #expect(throws: OAuthError.unsupportedClientAuthentication) { try await session.recover() }
            case .selectorCancelled:
                await #expect(throws: CancellationError.self) { try await session.recover() }
            case .selectorFailure:
                await #expect(throws: OAuthError.registrationUnavailable) { try await session.recover() }
            case .mismatchedAuthority:
                await #expect(throws: OAuthError.invalidRegistration) { try await session.recover() }
            }
            #expect(await session.host.browserCalls == 0)
            #expect(await session.host.registrationCalls == 1)
            #expect(session.tokenRequests.isEmpty)
        }
    }
}
