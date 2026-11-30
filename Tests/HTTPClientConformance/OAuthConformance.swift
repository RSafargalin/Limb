import AsyncHTTPClient
import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient
import NIOCore
import NIOHTTP1

private enum AdapterFailure: String, Error {
    case unsupportedScenario, unsupportedRevision, invalidRunnerInput
    case unexpectedAnonymousSuccess, unexpectedChallenge, authorizationFailure
    case unexpectedAuthority, browserFailure, authenticatedConnectFailure
    case listFailure, unexpectedToolList, toolCallFailure, unexpectedToolResult
    case unexpectedScopeAttempts, unexpectedScopeFailure, invalidRegistration
}

private struct RunnerRegistration: Decodable {
    let clientID: String
    let clientSecret: String
    let issuer: String

    enum CodingKeys: String, CodingKey {
        case issuer
        case clientID = "client_id"
        case clientSecret = "client_secret"
    }
}

private enum FixtureAuthenticationMethod: String {
    case basic = "client_secret_basic"
    case post = "client_secret_post"
    case publicClient = "none"
}

private enum ModernPositiveScenario: String {
    case offlineAccess = "auth/offline-access-scope"
    case withoutOfflineAccess = "auth/offline-access-not-supported"
    case issuerSupported = "auth/iss-supported"
    case issuerNotAdvertised = "auth/iss-not-advertised"

    var scopes: Set<String>? {
        self == .offlineAccess ? ["mcp:basic", "offline_access"] : nil
    }
}

private enum ModernRejectionScenario: String {
    case resourceMismatch = "auth/resource-mismatch"
    case metadataIssuerMismatch = "auth/metadata-issuer-mismatch"
    case missingIssuer = "auth/iss-supported-missing"
    case wrongIssuer = "auth/iss-wrong-issuer"
    case unexpectedIssuer = "auth/iss-unexpected"
    case normalizedIssuer = "auth/iss-normalized"

    var expectedError: OAuthError {
        switch self {
        case .resourceMismatch, .metadataIssuerMismatch: .invalidMetadata
        case .missingIssuer, .wrongIssuer, .unexpectedIssuer, .normalizedIssuer: .invalidCallback
        }
    }

    func report(requestedRevision: String) throws {
        let error = expectedError == .invalidMetadata ? "invalidMetadata" : "invalidCallback"
        let marker = try JSONEncoder().encode([
            "scenario": rawValue, "requestedProtocolVersion": requestedRevision, "error": error,
        ])
        print("limb-client-expected-oauth-rejection \(String(decoding: marker, as: UTF8.self))")
    }
}

private actor FixtureDynamicRegistration {
    private struct Response: Decodable {
        let clientID: String
        let clientSecret: String?
        let authenticationMethod: String?
        let redirectURIs: [String]?

        enum CodingKeys: String, CodingKey {
            case clientID = "client_id"
            case clientSecret = "client_secret"
            case authenticationMethod = "token_endpoint_auth_method"
            case redirectURIs = "redirect_uris"
        }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            clientID = try fields.decode(String.self, forKey: .clientID)
            clientSecret = fields.contains(.clientSecret)
                ? try fields.decode(String.self, forKey: .clientSecret) : nil
            authenticationMethod = fields.contains(.authenticationMethod)
                ? try fields.decode(String.self, forKey: .authenticationMethod) : nil
            redirectURIs = fields.contains(.redirectURIs)
                ? try fields.decode([String].self, forKey: .redirectURIs) : nil
        }
    }

    private let method: FixtureAuthenticationMethod
    private let acceptsGenericPublicResponse: Bool
    private let requestsRefreshToken: Bool
    private var endpoint: URL?

    init(
        method: FixtureAuthenticationMethod,
        acceptsGenericPublicResponse: Bool = false,
        requestsRefreshToken: Bool = false
    ) {
        self.method = method
        self.acceptsGenericPublicResponse = acceptsGenericPublicResponse
        self.requestsRefreshToken = requestsRefreshToken
    }

    func select(
        _ candidate: OAuthAuthorityCandidate, origin: FixtureOrigin, expectedPath: String?
    ) throws {
        guard candidate.isAvailable, let uri = candidate.registrationEndpoint,
              let url = URL(string: uri), origin.matches(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.percentEncodedPath.hasPrefix("/"), components.percentEncodedQuery == nil,
              expectedPath.map({ $0 == components.percentEncodedPath }) != false
        else { throw AdapterFailure.unexpectedAuthority }
        endpoint = url
    }

    func register(
        authority: OAuthAuthority, origin: FixtureOrigin, callback: URL, deadline: ContinuousClock.Instant
    ) async throws -> OAuthRegistration {
        try Task.checkCancellation()
        guard let endpoint, deadline > .now else { throw AdapterFailure.invalidRegistration }

        var request = HTTPClientRequest(url: endpoint.absoluteString)
        request.method = .POST
        request.headers.add(name: "Content-Type", value: "application/json")
        var body: [String: Any] = [
            "client_name": "Limb Conformance",
            "redirect_uris": [callback.absoluteString],
            "application_type": "native",
            "token_endpoint_auth_method": method.rawValue,
        ]
        if requestsRefreshToken {
            body["grant_types"] = ["authorization_code", "refresh_token"]
        }
        let encoded = try JSONSerialization.data(withJSONObject: body)
        request.body = .bytes(ByteBuffer(bytes: encoded))

        var configuration = HTTPClient.Configuration(redirectConfiguration: .disallow)
        if origin.host == "localhost" {
            configuration.dnsOverride = ["localhost": "127.0.0.1"]
        }
        let http = HTTPClient(configuration: configuration)
        let response: Response
        do {
            let remaining = min(ContinuousClock.now.duration(to: deadline), .seconds(5))
            guard remaining > .zero else { throw AdapterFailure.invalidRegistration }
            let time = remaining.components
            let timeout = TimeAmount.nanoseconds(time.seconds * 1_000_000_000 + time.attoseconds / 1_000_000_000)
            let reply = try await http.execute(request, timeout: timeout)
            guard reply.status.code == 201 else { throw AdapterFailure.invalidRegistration }
            let bytes = try await reply.body.collect(upTo: 64 * 1024)
            response = try JSONDecoder().decode(Response.self, from: Data(bytes.readableBytesView))
        } catch {
            try? await http.shutdown()
            throw error
        }
        try await http.shutdown()
        try Task.checkCancellation()
        let genericPublicResponse = acceptsGenericPublicResponse && method == .publicClient
            && response.authenticationMethod == nil
        guard deadline > .now, response.authenticationMethod == method.rawValue || genericPublicResponse,
              response.redirectURIs.map({ $0 == [callback.absoluteString] }) != false
        else { throw AdapterFailure.invalidRegistration }

        let authentication: OAuthClientAuthentication
        switch (method, response.clientSecret) {
        case (.basic, let secret?):
            authentication = .clientSecretBasic(try Secret(secret))
        case (.post, let secret?):
            authentication = .clientSecretPost(try Secret(secret))
        case (.publicClient, _) where genericPublicResponse || response.clientSecret == nil:
            authentication = .none
        default:
            throw AdapterFailure.invalidRegistration
        }
        return try OAuthRegistration(
            id: "conformance-dynamic-registration", authority: authority, clientID: response.clientID,
            authentication: authentication, redirectURI: callback.absoluteString
        )
    }
}

private let protectedResourceMetadataPath = "/.well-known/oauth-protected-resource/mcp"

private enum FixtureDiscovery: String, Sendable {
    case standard
    case metadataDefault = "auth/metadata-default"
    case metadataVar1 = "auth/metadata-var1"
    case metadataVar2 = "auth/metadata-var2"
    case metadataVar3 = "auth/metadata-var3"

    private static let rootResourceMetadata = "/.well-known/oauth-protected-resource"
    private static let rootAuthorizationMetadata = "/.well-known/oauth-authorization-server"
    private static let rootOpenIDConfiguration = "/.well-known/openid-configuration"

    var resourceMetadataPath: String {
        switch self {
        case .metadataVar2: Self.rootResourceMetadata
        case .metadataVar3: "/custom/metadata/location.json"
        default: protectedResourceMetadataPath
        }
    }

    var routePrefix: String {
        switch self {
        case .metadataVar2, .metadataVar3: "/tenant1"
        default: ""
        }
    }

    var authorityMetadataPaths: [String] {
        let rfc8414 = Self.rootAuthorizationMetadata + routePrefix
        return switch self {
        case .metadataVar1: [rfc8414, Self.rootOpenIDConfiguration]
        case .metadataVar3: [rfc8414, Self.rootOpenIDConfiguration + routePrefix, routePrefix + Self.rootOpenIDConfiguration]
        default: [rfc8414]
        }
    }

    func trustsResourceMetadata(
        path: String, provenance: OAuthDiscoveryProvenance, endpoint: String, resource: String
    ) -> Bool {
        switch (self, provenance) {
        case (.standard, .challenge(let identifier)), (.standard, .wellKnown(let identifier)),
             (.metadataDefault, .challenge(let identifier)), (.metadataVar3, .challenge(let identifier)),
             (.metadataVar1, .wellKnown(let identifier)):
            return identifier == endpoint && path == resourceMetadataPath
        case (.metadataVar2, .wellKnown(let identifier)):
            return (identifier == endpoint && path == protectedResourceMetadataPath)
                || (identifier == resource && path == resourceMetadataPath)
        default:
            return false
        }
    }

    func validatesCandidate(
        _ candidate: OAuthAuthorityCandidate, issuer: String, endpoint: String, resource: String
    ) -> Bool {
        guard candidate.authority == .issuer(issuer),
              case .authorityMetadata(let expectedIdentifier) = candidate.provenance,
              expectedIdentifier == issuer, let provenance = candidate.resourceProvenance
        else { return false }
        return trustsResourceMetadata(path: resourceMetadataPath, provenance: provenance, endpoint: endpoint, resource: resource)
    }
}

private struct RunnerResourceMetadata: Decodable {
    let resource: String
    let authorizationServers: [String]

    enum CodingKeys: String, CodingKey {
        case resource
        case authorizationServers = "authorization_servers"
    }
}

private struct FixtureOrigin: Sendable {
    let host: String
    let port: Int

    init?(_ url: URL) {
        // The pinned runner emits "localhost". Retain the original URI on wire.
        guard url.scheme == "http", url.user == nil, url.password == nil,
              let host = url.host, ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host),
              let port = url.port, (1...65535).contains(port), url.fragment == nil
        else { return nil }
        self.host = host
        self.port = port
    }

    func matches(_ url: URL) -> Bool {
        guard let origin = FixtureOrigin(url) else { return false }
        return origin.host == host && origin.port == port
    }

    func matches(_ destination: OAuthTransportDestination) -> Bool {
        destination.scheme == "http" && destination.asciiHost == host && destination.effectivePort == port
    }
}

private actor FixtureScopeObservations {
    private(set) var authorizations = 0
    private(set) var operations = 0
    private(set) var failures: [HTTPAuthorizationFailure] = []

    func authorize() { authorizations += 1 }
    func beginOperation() { operations += 1 }
    func record(_ failure: HTTPAuthorizationFailure) { failures.append(failure) }
}

private actor FixtureHost: OAuthAuthoritySelector, OAuthBrowser {
    let endpoint: String
    let resource: String
    let discovery: FixtureDiscovery
    let requiresExactRegistrationPath: Bool
    let resourceOrigin: FixtureOrigin
    private var issuerOrigin: FixtureOrigin
    private var issuer: String
    let registeredClient: OAuthRegistration?
    let dynamicRegistration: FixtureDynamicRegistration?
    let callback: URL
    let scopeObservations: FixtureScopeObservations?

    init(
        endpoint: String, resource: String, discovery: FixtureDiscovery, requiresExactRegistrationPath: Bool,
        resourceOrigin: FixtureOrigin, issuerOrigin: FixtureOrigin, issuer: String,
        registeredClient: OAuthRegistration?, dynamicRegistration: FixtureDynamicRegistration?,
        callback: URL, scopeObservations: FixtureScopeObservations?
    ) {
        self.endpoint = endpoint
        self.resource = resource
        self.discovery = discovery
        self.requiresExactRegistrationPath = requiresExactRegistrationPath
        self.resourceOrigin = resourceOrigin
        self.issuerOrigin = issuerOrigin
        self.issuer = issuer
        self.registeredClient = registeredClient
        self.dynamicRegistration = dynamicRegistration
        self.callback = callback
        self.scopeObservations = scopeObservations
    }

    #if LIMB_OAUTH_CONFORMANCE
    func migrate(to newIssuer: String) throws {
        guard registeredClient == nil, dynamicRegistration != nil, resource == endpoint,
              let newURL = URL(string: newIssuer), let newOrigin = FixtureOrigin(newURL),
              OAuthConformanceOrigins.allowMigratedIssuer(resource: endpoint, previousIssuer: issuer, issuer: newIssuer)
        else { throw AdapterFailure.unexpectedAuthority }
        issuer = newIssuer
        issuerOrigin = newOrigin
    }
    #endif

    func select(
        resource: String, profile: OAuthProfile, candidates: [OAuthAuthorityCandidate],
        deadline: ContinuousClock.Instant
    ) async throws -> OAuthAuthority {
        guard resource == self.resource, candidates.count == 1 else { throw AdapterFailure.unexpectedAuthority }
        if let dynamicRegistration {
            guard let candidate = candidates.first,
                  discovery.validatesCandidate(candidate, issuer: issuer, endpoint: endpoint, resource: resource)
            else {
                throw AdapterFailure.unexpectedAuthority
            }
            try await dynamicRegistration.select(
                candidate, origin: issuerOrigin,
                expectedPath: discovery == .standard && !requiresExactRegistrationPath
                    ? nil : discovery.routePrefix + "/register"
            )
        }
        return .issuer(issuer)
    }

    func registration(
        for authority: OAuthAuthority, accountKey: String, deadline: ContinuousClock.Instant
    ) async throws -> OAuthRegistration {
        guard authority == .issuer(issuer), accountKey == "conformance-local" else {
            throw AdapterFailure.unexpectedAuthority
        }
        if let dynamicRegistration {
            return try await dynamicRegistration.register(
                authority: authority, origin: issuerOrigin, callback: callback, deadline: deadline
            )
        }
        guard let registeredClient else { throw OAuthError.registrationUnavailable }
        return registeredClient
    }

    func trustDiscovery(
        destination: OAuthTransportDestination, originalURI: String,
        provenance: OAuthDiscoveryProvenance, purpose: OAuthEndpointPurpose,
        expectedAuthority: String?, deadline: ContinuousClock.Instant
    ) async throws -> Bool {
        guard let url = URL(string: originalURI) else { return false }
        switch purpose {
        case .protectedResourceMetadata:
            return resourceOrigin.matches(destination) && resourceOrigin.matches(url)
                && discovery.trustsResourceMetadata(
                    path: destination.pathAndQuery, provenance: provenance, endpoint: endpoint, resource: resource
                )
        case .authorizationServerMetadata:
            guard case .authorityMetadata(let identifier) = provenance, identifier == issuer else { return false }
            return expectedAuthority == issuer && issuerOrigin.matches(destination) && issuerOrigin.matches(url)
                && discovery.authorityMetadataPaths.contains(destination.pathAndQuery)
        default:
            return false
        }
    }

    func trustVerifiedEndpoint(
        destination: OAuthTransportDestination, originalURI: String, purpose: OAuthEndpointPurpose,
        authority: OAuthAuthority, deadline: ContinuousClock.Instant
    ) async throws -> Bool {
        guard authority == .issuer(issuer), let url = URL(string: originalURI),
              issuerOrigin.matches(destination), issuerOrigin.matches(url)
        else { return false }
        switch purpose {
        case .authorization:
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath
                == discovery.routePrefix + "/authorize"
        case .token: return destination.pathAndQuery == discovery.routePrefix + "/token"
        default: return false
        }
    }

    func authorize(url: URL, redirectURI: URL, deadline: ContinuousClock.Instant) async throws -> URL {
        guard deadline > .now, redirectURI == callback, issuerOrigin.matches(url),
              URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath
                == discovery.routePrefix + "/authorize"
        else { throw AdapterFailure.browserFailure }
        var configuration = HTTPClient.Configuration(redirectConfiguration: .disallow)
        if issuerOrigin.host == "localhost" {
            // Connect to loopback without changing the original URL or Host header.
            configuration.dnsOverride = ["localhost": "127.0.0.1"]
        }
        let browser = HTTPClient(configuration: configuration)
        await scopeObservations?.authorize()
        let target: URL
        do {
            let request = HTTPClientRequest(url: url.absoluteString)
            let response = try await browser.execute(request, timeout: .seconds(5))
            let locations = response.headers["Location"]
            guard deadline > .now, [301, 302, 303, 307, 308].contains(response.status.code),
                  locations.count == 1, let location = locations.first,
                  let redirect = URL(string: location, relativeTo: url)?.absoluteURL
            else { throw AdapterFailure.browserFailure }
            _ = try await response.body.collect(upTo: 64 * 1024)
            target = redirect
        } catch {
            try? await browser.shutdown()
            throw AdapterFailure.browserFailure
        }
        try await browser.shutdown()
        // OAuthBrowser returns the redirect for SDK validation without fetching it.
        return target
    }
}

func runOAuthConformance() async throws {
    try await OAuthConformanceAdapter.run()
}

private enum OAuthConformanceAdapter {
    private static let migrationScenario = "auth/authorization-server-migration"

    static func run() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let scenario = env["MCP_CONFORMANCE_SCENARIO"] else { throw AdapterFailure.unsupportedScenario }
        let discovery = FixtureDiscovery(rawValue: scenario) ?? .standard
        let modernPositive = ModernPositiveScenario(rawValue: scenario)
        let modernRejection = ModernRejectionScenario(rawValue: scenario)
        let dynamicRegistration: FixtureDynamicRegistration?
        let usesPublicRegistration: Bool
        let scopeObservations: FixtureScopeObservations?
        switch scenario {
        case ModernPositiveScenario.offlineAccess.rawValue:
            dynamicRegistration = FixtureDynamicRegistration(method: .publicClient, requestsRefreshToken: true)
            usesPublicRegistration = false
            scopeObservations = nil
        case ModernPositiveScenario.withoutOfflineAccess.rawValue, ModernPositiveScenario.issuerSupported.rawValue,
             ModernPositiveScenario.issuerNotAdvertised.rawValue, migrationScenario:
            dynamicRegistration = FixtureDynamicRegistration(method: .publicClient, acceptsGenericPublicResponse: true)
            usesPublicRegistration = false
            scopeObservations = nil
        case "auth/pre-registration", "auth/basic-cimd":
            dynamicRegistration = nil
            usesPublicRegistration = false
            scopeObservations = nil
        case "auth/scope-from-www-authenticate", "auth/scope-from-scopes-supported", "auth/scope-omitted-when-undefined":
            dynamicRegistration = nil
            usesPublicRegistration = true
            scopeObservations = nil
        case "auth/scope-step-up", "auth/scope-retry-limit":
            dynamicRegistration = nil
            usesPublicRegistration = true
            scopeObservations = FixtureScopeObservations()
        case "auth/token-endpoint-auth-basic":
            dynamicRegistration = FixtureDynamicRegistration(method: .basic)
            usesPublicRegistration = false
            scopeObservations = nil
        case "auth/token-endpoint-auth-post":
            dynamicRegistration = FixtureDynamicRegistration(method: .post)
            usesPublicRegistration = false
            scopeObservations = nil
        case "auth/token-endpoint-auth-none":
            dynamicRegistration = FixtureDynamicRegistration(method: .publicClient)
            usesPublicRegistration = false
            scopeObservations = nil
        case FixtureDiscovery.metadataDefault.rawValue, FixtureDiscovery.metadataVar1.rawValue,
             FixtureDiscovery.metadataVar2.rawValue, FixtureDiscovery.metadataVar3.rawValue:
            dynamicRegistration = FixtureDynamicRegistration(method: .publicClient, acceptsGenericPublicResponse: true)
            usesPublicRegistration = false
            scopeObservations = nil
        case _ where modernRejection != nil:
            dynamicRegistration = FixtureDynamicRegistration(method: .publicClient, acceptsGenericPublicResponse: true)
            usesPublicRegistration = false
            scopeObservations = nil
        default:
            throw AdapterFailure.unsupportedScenario
        }
        let profile: OAuthProfile
        let legacy: ProtocolVersion?
        let requestedRevision = env["MCP_CONFORMANCE_PROTOCOL_VERSION"] ?? ""
        switch requestedRevision {
        case "2025-11-25" where modernPositive == nil && modernRejection == nil && scenario != migrationScenario:
            profile = .r2025_11_25
            legacy = .v2025_11_25
        case "2026-07-28":
            profile = .r2026_07_28
            legacy = nil
        default:
            throw AdapterFailure.unsupportedRevision
        }

        guard CommandLine.arguments.count == 2,
              let endpoint = CommandLine.arguments.last,
              let url = URL(string: endpoint),
              let endpointComponents = URLComponents(url: url, resolvingAgainstBaseURL: false),
              endpointComponents.percentEncodedPath == "/mcp", endpointComponents.percentEncodedQuery == nil,
              let resourceOrigin = FixtureOrigin(url),
              let callback = URL(string: "http://127.0.0.1:8765/callback")
        else { throw AdapterFailure.invalidRunnerInput }

        let resource = discovery == .metadataVar2 ? String(endpoint.dropLast("/mcp".count)) : endpoint
        let issuer: String
        let preregistration: RunnerRegistration?
        if scenario != "auth/pre-registration" {
            issuer = try await discoverFixtureIssuer(
                matchingResource: modernRejection == .resourceMismatch ? nil : resource,
                url: url, resourceOrigin: resourceOrigin, path: discovery.resourceMetadataPath
            )
            preregistration = nil
        } else {
            guard let context = env["MCP_CONFORMANCE_CONTEXT"],
                  let fixture = try? JSONDecoder().decode(RunnerRegistration.self, from: Data(context.utf8))
            else { throw AdapterFailure.invalidRunnerInput }
            issuer = fixture.issuer
            preregistration = fixture
        }
        guard let issuerURL = URL(string: issuer),
              let issuerComponents = URLComponents(url: issuerURL, resolvingAgainstBaseURL: false),
              issuerComponents.percentEncodedPath == discovery.routePrefix, issuerComponents.percentEncodedQuery == nil,
              let issuerOrigin = FixtureOrigin(issuerURL)
        else { throw AdapterFailure.invalidRunnerInput }

        #if LIMB_OAUTH_CONFORMANCE
        OAuthConformanceOrigins.install(resource: endpoint, issuer: issuer)
        #endif

        let registration: OAuthRegistration?
        let clientMetadataDocument: OAuthClientIDMetadataDocument?
        if let fixture = preregistration {
            registration = try OAuthRegistration(
                id: "conformance-registration", authority: .issuer(issuer),
                clientID: fixture.clientID, authentication: .clientSecretBasic(Secret(fixture.clientSecret)),
                redirectURI: callback.absoluteString
            )
            clientMetadataDocument = nil
        } else if usesPublicRegistration {
            registration = try OAuthRegistration(
                id: "conformance-scope-registration", authority: .issuer(issuer),
                clientID: "test-client-id", authentication: .none, redirectURI: callback.absoluteString
            )
            clientMetadataDocument = nil
        } else if dynamicRegistration != nil {
            registration = nil
            clientMetadataDocument = nil
        } else {
            registration = nil
            clientMetadataDocument = try OAuthClientIDMetadataDocument(
                clientID: "https://conformance-test.local/client-metadata.json",
                clientName: "Limb Conformance", redirectURI: callback.absoluteString
            )
        }
        let settings: OAuthProviderSettings
        if let clientMetadataDocument {
            settings = try OAuthProviderSettings(
                endpoint: endpoint, resourceIdentifier: resource, profile: profile,
                accountKey: "conformance-local", timeout: .seconds(15), clientMetadataDocument: clientMetadataDocument
            )
        } else {
            settings = try OAuthProviderSettings(
                endpoint: endpoint, resourceIdentifier: resource, profile: profile,
                accountKey: "conformance-local", timeout: .seconds(15)
            )
        }
        let host = FixtureHost(
            endpoint: endpoint, resource: resource, discovery: discovery,
            requiresExactRegistrationPath: modernPositive != nil || scenario == migrationScenario,
            resourceOrigin: resourceOrigin, issuerOrigin: issuerOrigin,
            issuer: issuer, registeredClient: registration, dynamicRegistration: dynamicRegistration,
            callback: callback, scopeObservations: scopeObservations
        )
        let coordinator = try HTTPAuthorizationCoordinator.oauth(
            settings: settings, authoritySelector: host, browser: host, subjectPolicy: .acceptUnverified
        )
        var options = HTTPClientOptions(timeout: .seconds(5), legacyVersion: legacy)
        options.authorizationCoordinator = coordinator
        options.authorizationProfile = profile
        do {
            if scenario == migrationScenario {
                try await exerciseMigration(
                    url, options: options, coordinator: coordinator, host: host,
                    endpoint: endpoint, resourceOrigin: resourceOrigin, expectedRevision: requestedRevision
                )
            } else if let modernRejection {
                try await exerciseRejection(url, options: options, coordinator: coordinator, scenario: modernRejection)
            } else if let scopeObservations {
                try await exerciseScope(
                    url, options: options, coordinator: coordinator, scenario: scenario,
                    expectedRevision: requestedRevision, observations: scopeObservations
                )
            } else {
                try await connectAndCall(
                    url, options: options, coordinator: coordinator, scopes: modernPositive?.scopes
                )
            }
        } catch {
            await coordinator.close()
            throw error
        }
        await coordinator.close()
        try modernRejection?.report(requestedRevision: requestedRevision)
    }

    // Pin the runner's assigned issuer origin before the real MCP challenge.
    // This setup read does not feed metadata documents into the SDK.
    private static func discoverFixtureIssuer(
        matchingResource: String?, url: URL, resourceOrigin: FixtureOrigin, path: String
    ) async throws -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.percentEncodedPath == "/mcp"
        else { throw AdapterFailure.invalidRunnerInput }
        components.path = path
        guard let metadataURL = components.url, resourceOrigin.matches(metadataURL)
        else { throw AdapterFailure.invalidRunnerInput }

        var configuration = HTTPClient.Configuration(redirectConfiguration: .disallow)
        if resourceOrigin.host == "localhost" {
            configuration.dnsOverride = ["localhost": "127.0.0.1"]
        }
        let client = HTTPClient(configuration: configuration)
        let issuer: String
        do {
            let request = HTTPClientRequest(url: metadataURL.absoluteString)
            let response = try await client.execute(request, timeout: .seconds(5))
            guard response.status.code == 200 else { throw AdapterFailure.invalidRunnerInput }
            let body = try await response.body.collect(upTo: 64 * 1024)
            let metadata = try JSONDecoder().decode(RunnerResourceMetadata.self, from: Data(body.readableBytesView))
            // The resource-mismatch fixture pins only the issuer and leaves resource validation to the SDK.
            guard matchingResource.map({ metadata.resource.utf8.elementsEqual($0.utf8) }) != false,
                  metadata.authorizationServers.count == 1, let value = metadata.authorizationServers.first
            else { throw AdapterFailure.invalidRunnerInput }
            issuer = value
        } catch {
            try? await client.shutdown()
            throw error
        }
        try await client.shutdown()
        return issuer
    }

    private static func exerciseMigration(
        _ url: URL, options: HTTPClientOptions, coordinator: HTTPAuthorizationCoordinator,
        host: FixtureHost, endpoint: String, resourceOrigin: FixtureOrigin, expectedRevision: String
    ) async throws {
        #if LIMB_OAUTH_CONFORMANCE
        let first = try await requireChallenge(url, options: options)
        try checkMigrationChallenge(first, endpoint: endpoint, phase: .bootstrap)
        _ = try await coordinator.authorize(
            first, selector: nil, action: .authorize(scopes: nil), deadline: .now + .seconds(15)
        )
        let client = try await Client.connect(http: .init(url), options: options)
        do {
            try reportScopeNegotiation(client, scenario: migrationScenario, expectedRevision: expectedRevision)
            let second: HTTPAuthorizationFailure
            do {
                _ = try await client.listTools()
                throw AdapterFailure.unexpectedAnonymousSuccess
            } catch let failure as HTTPAuthorizationFailure {
                try checkMigrationChallenge(failure, endpoint: endpoint, phase: .operation)
                second = failure
            }
            let nextIssuer = try await discoverFixtureIssuer(
                matchingResource: endpoint, url: url, resourceOrigin: resourceOrigin, path: protectedResourceMetadataPath
            )
            try await host.migrate(to: nextIssuer)
            _ = try await coordinator.authorize(
                second, selector: nil, action: .authorize(scopes: nil), deadline: .now + .seconds(15)
            )
            try await invokeFixtureTool(client)
        } catch {
            await client.close()
            throw error
        }
        await client.close()
        #else
        throw AdapterFailure.unsupportedScenario
        #endif
    }

    private static func checkMigrationChallenge(
        _ failure: HTTPAuthorizationFailure, endpoint: String, phase: AuthorizationPhase
    ) throws {
        let metadata = String(endpoint.dropLast("/mcp".count)) + protectedResourceMetadataPath
        let expected = "Bearer scope=\"mcp:basic\", resource_metadata=\"\(metadata)\""
        guard failure.status == 401, !failure.challengesTruncated, failure.rawWWWAuthenticate == [expected],
              failure.recovery?.phase == phase, failure.recovery?.requestURL == endpoint,
              failure.recovery?.profile == .r2026_07_28
        else { throw AdapterFailure.unexpectedChallenge }
    }

    private static func exerciseScope(
        _ url: URL, options: HTTPClientOptions, coordinator: HTTPAuthorizationCoordinator,
        scenario: String, expectedRevision: String, observations: FixtureScopeObservations
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        var client: Client?
        do {
            do {
                let anonymous = try await Client.connect(http: .init(url), options: options)
                client = anonymous
                try reportScopeNegotiation(anonymous, scenario: scenario, expectedRevision: expectedRevision)
                _ = try await anonymous.listTools()
                throw AdapterFailure.unexpectedAnonymousSuccess
            } catch let failure as HTTPAuthorizationFailure where failure.status == 401 {
                _ = try await coordinator.authorize(
                    failure, selector: nil, action: .authorize(scopes: nil), deadline: deadline
                )
            }

            if scenario == "auth/scope-retry-limit" {
                try await exerciseRetryLimit(
                    url, client: client, options: options, coordinator: coordinator, deadline: deadline,
                    expectedRevision: expectedRevision, observations: observations
                )
            } else {
                let authenticated: Client
                if let client {
                    authenticated = client
                } else {
                    let connected = try await Client.connect(http: .init(url), options: options)
                    client = connected
                    try reportScopeNegotiation(connected, scenario: scenario, expectedRevision: expectedRevision)
                    authenticated = connected
                }
                try await exerciseSuccessfulStepUp(
                    authenticated, coordinator: coordinator, deadline: deadline, observations: observations
                )
            }
        } catch {
            await client?.close()
            throw error
        }
        await client?.close()
    }

    private static func reportScopeNegotiation(
        _ client: Client, scenario: String, expectedRevision: String
    ) throws {
        try reportNegotiation(scenario: scenario, requested: expectedRevision, client: client)
        guard client.protocolVersion.rawValue == expectedRevision else { throw AdapterFailure.unsupportedRevision }
    }

    private static func exerciseSuccessfulStepUp(
        _ client: Client, coordinator: HTTPAuthorizationCoordinator, deadline: ContinuousClock.Instant,
        observations: FixtureScopeObservations
    ) async throws {
        try await requireFixtureTool(client)
        let result = try await coordinator.performWithOAuthScopeStepUp(deadline: deadline) { attemptDeadline in
            await observations.beginOperation()
            do {
                return try await client.callTool(
                    "test-tool", options: .init(timeout: ContinuousClock.now.duration(to: attemptDeadline))
                ).value
            } catch let failure as HTTPAuthorizationFailure {
                await observations.record(failure)
                throw failure
            }
        }
        guard !result.isError, result.content == [.text("test")] else { throw AdapterFailure.unexpectedToolResult }
        guard await observations.authorizations == 2, await observations.operations == 2,
              await observations.failures.map(\.status) == [403]
        else { throw AdapterFailure.unexpectedScopeAttempts }
        try await requireFixtureTool(client)
        print("Scope step-up completed with two authorization requests and preserved access to tools/list")
    }

    private static func exerciseRetryLimit(
        _ url: URL, client: Client?, options: HTTPClientOptions, coordinator: HTTPAuthorizationCoordinator,
        deadline: ContinuousClock.Instant, expectedRevision: String, observations: FixtureScopeObservations
    ) async throws {
        do {
            try await coordinator.performWithOAuthScopeStepUp(policy: .twice, deadline: deadline) { attemptDeadline in
                await observations.beginOperation()
                let timeout = ContinuousClock.now.duration(to: attemptDeadline)
                do {
                    if let client {
                        _ = try await client.listTools(options: .init(timeout: timeout))
                    } else {
                        var attemptOptions = options
                        attemptOptions.timeout = timeout
                        let connected = try await Client.connect(http: .init(url), options: attemptOptions)
                        await connected.close()
                        try reportScopeNegotiation(
                            connected, scenario: "auth/scope-retry-limit", expectedRevision: expectedRevision
                        )
                    }
                } catch let failure as HTTPAuthorizationFailure {
                    await observations.record(failure)
                    throw failure
                }
            }
            throw AdapterFailure.unexpectedScopeFailure
        } catch let failure as HTTPAuthorizationFailure {
            let denials = await observations.failures
            guard await observations.authorizations == 3, await observations.operations == 3,
                  denials.map(\.status) == [403, 403, 403]
            else { throw AdapterFailure.unexpectedScopeAttempts }
            guard failure.status == 403, let challenge = denials.last?.challenges.first,
                  failure.challenges.first?.selector == challenge.selector
            else { throw AdapterFailure.unexpectedScopeFailure }
        }
        print("Scope retry limit stopped after three protected operation visits and three authorization requests with HTTP 403")
    }

    private static func requireChallenge(_ url: URL, options: HTTPClientOptions) async throws -> HTTPAuthorizationFailure {
        do {
            let anonymous = try await Client.connect(http: .init(url), options: options)
            await anonymous.close()
            throw AdapterFailure.unexpectedAnonymousSuccess
        } catch let challenge as HTTPAuthorizationFailure where challenge.status == 401 {
            return challenge
        } catch let failure as AdapterFailure {
            throw failure
        } catch {
            throw AdapterFailure.unexpectedChallenge
        }
    }

    private static func exerciseRejection(
        _ url: URL, options: HTTPClientOptions, coordinator: HTTPAuthorizationCoordinator, scenario: ModernRejectionScenario
    ) async throws {
        let challenge = try await requireChallenge(url, options: options)
        do {
            _ = try await coordinator.authorize(
                challenge, selector: nil, action: .authorize(scopes: nil), deadline: .now + .seconds(15)
            )
        } catch let error as OAuthError where error == scenario.expectedError {
            return
        }
        throw AdapterFailure.authorizationFailure
    }

    private static func connectAndCall(
        _ url: URL, options: HTTPClientOptions, coordinator: HTTPAuthorizationCoordinator, scopes: Set<String>?
    ) async throws {
        let failure = try await requireChallenge(url, options: options)
        do {
            _ = try await coordinator.authorize(
                failure, selector: nil, action: .authorize(scopes: scopes), deadline: .now + .seconds(15)
            )
        } catch {
            throw AdapterFailure.authorizationFailure
        }

        let client: Client
        do {
            client = try await Client.connect(http: .init(url), options: options)
        } catch {
            throw AdapterFailure.authenticatedConnectFailure
        }
        do {
            let env = ProcessInfo.processInfo.environment
            let expected = env["MCP_CONFORMANCE_PROTOCOL_VERSION"] ?? ""
            try reportNegotiation(scenario: env["MCP_CONFORMANCE_SCENARIO"] ?? "", requested: expected, client: client)
            guard client.protocolVersion.rawValue == expected else { throw AdapterFailure.unsupportedRevision }
            try await invokeFixtureTool(client)
        } catch {
            await client.close()
            throw error
        }
        await client.close()
    }

    private static func requireFixtureTool(_ client: Client) async throws {
        let names: [String]
        do {
            names = try await client.listTools().value.items.map(\.name)
        } catch {
            throw AdapterFailure.listFailure
        }
        guard names.contains("test-tool") else { throw AdapterFailure.unexpectedToolList }
    }

    private static func invokeFixtureTool(_ client: Client) async throws {
        try await requireFixtureTool(client)
        let expectedContent: Bool
        do {
            let result = try await client.callTool("test-tool").value
            expectedContent = !result.isError && result.content == [.text("test")]
        } catch {
            throw AdapterFailure.toolCallFailure
        }
        guard expectedContent else { throw AdapterFailure.unexpectedToolResult }
    }
}
