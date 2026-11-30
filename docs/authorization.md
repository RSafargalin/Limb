# Configure HTTP authorization

**English** · [Русский](authorization.ru.md) · [Guide index](README.md)

Use this guide with `LimbHTTPClient` for outbound connections and `LimbHTTPServer` for inbound authorization. The examples use reserved domains. Substitute the URLs, credentials, local account and policies supplied by your application.

## Fixed bearer token

Use a fixed token when the host already has a credential. The client sends it over HTTPS or HTTP to a numeric loopback address. Pass the token from your credential store. A fixed token and `authorizationCoordinator` are mutually exclusive.


```swift
import Foundation
import Limb
import LimbHTTPClient

func connectWithToken(endpoint: URL, token: String) async throws -> Client {
    try await Client.connect(http: .init(endpoint), options: .init(bearerToken: token))
}
```

## Built-in OAuth adapters

The application supplies `OAuthAuthoritySelector` for discovery trust and registration, `OAuthBrowser` for an interactive browser and callback, and a subject policy. This selector shows the pre-registered case with exact app-configured URI allowlists. Populate those lists with the metadata and endpoint URLs approved for the selected deployment. The transport destination and provenance arguments allow finer policies. For example, an app can restrict the expected issuer and reject a new redirect destination. The browser callback adapter must open the authorization URL, listen at the registered redirect URI, return the full callback, and release its listener on completion, cancellation or timeout. On Apple platforms, bridge your authentication UI to the closure below.


```swift
import Foundation
import Limb
import LimbHTTPClient

struct AppBrowser: OAuthBrowser {
    let openAndAwaitCallback: @Sendable (URL, URL, ContinuousClock.Instant) async throws -> URL

    func authorize(url: URL, redirectURI: URL, deadline: ContinuousClock.Instant) async throws -> URL {
        try await openAndAwaitCallback(url, redirectURI, deadline)
    }
}

struct PreRegisteredAuthority: OAuthAuthoritySelector {
    let appRegistration: OAuthRegistration
    let account: String
    let discoveryURLs: Set<String>
    let endpoints: Set<String>

    func select(
        resource: String, profile: OAuthProfile, candidates: [OAuthAuthorityCandidate],
        deadline: ContinuousClock.Instant
    ) async throws -> OAuthAuthority {
        guard candidates.contains(where: { $0.authority == appRegistration.authority && $0.isAvailable }) else {
            throw OAuthError.authoritySelectionFailed
        }
        return appRegistration.authority
    }

    func registration(
        for authority: OAuthAuthority, accountKey: String, deadline: ContinuousClock.Instant
    ) async throws -> OAuthRegistration {
        guard authority == appRegistration.authority, accountKey == account else {
            throw OAuthError.registrationUnavailable
        }
        return appRegistration
    }

    func trustDiscovery(
        destination: OAuthTransportDestination, originalURI: String, provenance: OAuthDiscoveryProvenance,
        purpose: OAuthEndpointPurpose, expectedAuthority: String?, deadline: ContinuousClock.Instant
    ) async throws -> Bool {
        discoveryURLs.contains(originalURI)
    }

    func trustVerifiedEndpoint(
        destination: OAuthTransportDestination, originalURI: String, purpose: OAuthEndpointPurpose,
        authority: OAuthAuthority, deadline: ContinuousClock.Instant
    ) async throws -> Bool {
        authority == appRegistration.authority && endpoints.contains(originalURI)
    }
}

struct AppSubjectVerifier: OAuthSubjectVerifier {
    let check: @Sendable (OAuthGrantForSubjectVerification, OAuthAuthority, String, ContinuousClock.Instant)
        async throws -> OAuthSubjectDecision

    func verify(
        _ grant: OAuthGrantForSubjectVerification, authority: OAuthAuthority, accountKey: String,
        deadline: ContinuousClock.Instant
    ) async throws -> OAuthSubjectDecision {
        try await check(grant, authority, accountKey, deadline)
    }
}
```

The verifier uses the credential, issuer, resource, expiry and optional ID token to check the host account. Implement that check with the identity provider's validation interface and return `.verified(issuer:subject:)` or `.reject`. `.requireVerifier` binds the flow to that policy. Choose `.acceptUnverified` only when the app does not need a verified subject. The coordinator stores credentials in memory. Retain it for one endpoint, resource, profile and account.

## Discovery, consent, refresh, and scope step-up

Use the expected peer revision in `OAuthProviderSettings.profile` and in the client's handshake options. The March 2025 profile uses same-origin authorization discovery with legacy defaults as applicable. The June profile expects resource metadata from the bearer challenge. The November and modern profiles can use path-derived protected resource metadata. Set `legacyVersion` for a pinned legacy connection. Match the resource identifier to the server's published value even when it differs from the connect URL.

The example authorizes the bootstrap after a recoverable 401, then connects again within the remaining deadline. If several eligible bearer challenges are present, choose the challenge through an application policy and pass its `selector`. `nil` selects a single eligible challenge. `.authorize(scopes: nil)` uses the profile's scope rules. Pass a set of scope strings when the application has an explicit selection. Use `.refresh` after an eligible challenge when the grant has a usable refresh token. Decide whether the original operation can be repeated after credentials change. The helper below opts a listing into bounded scope step-up, which is available for `2025-11-25` and `2026-07-28`. Policies `.disabled`, `.once` and `.twice` allow zero, one or two repeats after an eligible insufficient-scope response.


```swift
import Foundation
import Limb
import LimbHTTPClient

func makeOAuth(
    endpoint: URL, accountKey: String, selector: any OAuthAuthoritySelector,
    browser: any OAuthBrowser, verifier: any OAuthSubjectVerifier
) throws -> HTTPAuthorizationCoordinator {
    let settings = try OAuthProviderSettings(
        endpoint: endpoint.absoluteString, resourceIdentifier: endpoint.absoluteString,
        profile: .r2026_07_28, accountKey: accountKey,
        timeout: .seconds(90), maxConcurrentFlows: 2
    )
    return try HTTPAuthorizationCoordinator.oauth(
        settings: settings, authoritySelector: selector, browser: browser,
        subjectPolicy: .requireVerifier(verifier)
    )
}

func connectAfterConsent(endpoint: URL, coordinator: HTTPAuthorizationCoordinator) async throws -> Client {
    let deadline = ContinuousClock.now + .seconds(90)
    let target = HTTPServerEndpoint(endpoint)
    let initial = HTTPClientOptions(
        timeout: .seconds(10), authorizationCoordinator: coordinator,
        authorizationProfile: .r2026_07_28
    )
    do {
        return try await Client.connect(http: target, options: initial)
    } catch let failure as HTTPAuthorizationFailure where failure.status == 401 && failure.recovery != nil {
        _ = try await coordinator.authorize(
            failure, selector: nil, action: .authorize(scopes: nil), deadline: deadline
        )
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw HTTPAuthorizationError.timeout }
        var retry = initial
        retry.timeout = remaining
        return try await Client.connect(http: target, options: retry)
    }
}

func refreshCredential(
    for failure: HTTPAuthorizationFailure, using coordinator: HTTPAuthorizationCoordinator
) async throws {
    _ = try await coordinator.authorize(
        failure, selector: nil, action: .refresh, deadline: .now + .seconds(15)
    )
}

func listWithAdditionalScopes(
    client: Client, coordinator: HTTPAuthorizationCoordinator
) async throws -> ClientResult<ClientPage<ToolDefinition>> {
    try await coordinator.performWithOAuthScopeStepUp(policy: .once, deadline: .now + .seconds(45)) { deadline in
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw HTTPAuthorizationError.timeout }
        return try await client.listTools(options: .init(timeout: remaining))
    }
}
```

Call `await coordinator.invalidate()` when the app retires its current credentials. When the coordinator has no remaining clients, call `await coordinator.close()`. Close each `Client` when it finishes using its connection.

## Registration options

Use `.none` for a pre-registered public client. For a confidential client, choose `.clientSecretBasic` or `.clientSecretPost` to match the issuer's token endpoint. Read the secret from the application's store and wrap it with `Secret`. `OAuthAuthority.issuer` uses the verified issuer identifier, while `.legacyOrigin` is available for an explicitly trusted legacy origin.


```swift
import Foundation
import LimbHTTPClient

func publicRegistration() throws -> OAuthRegistration {
    try OAuthRegistration(
        id: "planner-web", authority: .issuer("https://login.example.com"),
        clientID: "trip-planner", authentication: .none,
        redirectURI: "http://127.0.0.1:8765/callback"
    )
}

func confidentialRegistration(secret: Secret, useFormBody: Bool = false) throws -> OAuthRegistration {
    let authentication: OAuthClientAuthentication = useFormBody ? .clientSecretPost(secret) : .clientSecretBasic(secret)
    return try OAuthRegistration(
        id: "planner-backend", authority: .issuer("https://login.example.com"),
        clientID: "trip-planner-backend", authentication: authentication,
        redirectURI: "https://app.example.com/oauth/callback"
    )
}

func metadataDocument(endpoint: String) throws -> (OAuthProviderSettings, Data) {
    let document = try OAuthClientIDMetadataDocument(
        clientID: "https://app.example.com/oauth/client.json",
        clientName: "Trip Planner", redirectURI: "http://127.0.0.1:8765/callback"
    )
    let settings = try OAuthProviderSettings(
        endpoint: endpoint, resourceIdentifier: endpoint, profile: .r2026_07_28,
        accountKey: "local-profile", clientMetadataDocument: document
    )
    return (settings, try JSONEncoder().encode(document))
}
```

The client metadata document option uses an HTTPS client ID URL. Serve the encoded document at that exact URL and register the callback in your application. For MCP `2025-11-25` and `2026-07-28`, the built-in client can use the document when pre-registration is unavailable and the issuer advertises support. The app still owns browser, issuer trust, and subject policy.

## Custom credential provider

If your host already performs login and refresh, implement `HTTPAuthorizationProvider` and supply it to the coordinator. `initialCredential` can fetch a credential from the host. `recover` receives the selected challenge and explicit action. Return `AuthorizationCandidate(credential:requestedScopes:grantedScopes:)` with the scopes the host requested and received. Keep any wallet or provider resources in your host implementation and release them in `close`.


```swift
import Limb
import LimbHTTPClient

struct AppProvider: HTTPAuthorizationProvider {
    let lookup: @Sendable (CredentialRequest) async throws -> BearerCredential?
    let recoverGrant: @Sendable (AuthorizationRecoveryContext, AuthorizationAction, ContinuousClock.Instant)
        async throws -> AuthorizationCandidate
    let release: @Sendable () async -> Void

    func initialCredential(for request: CredentialRequest) async throws -> BearerCredential? {
        try await lookup(request)
    }

    func recover(
        _ context: AuthorizationRecoveryContext, action: AuthorizationAction, deadline: ContinuousClock.Instant
    ) async throws -> AuthorizationCandidate {
        try await recoverGrant(context, action, deadline)
    }

    func close() async { await release() }
}

func makeProviderCoordinator(
    endpoint: String, resource: String, profile: OAuthProfile, provider: AppProvider
) throws -> HTTPAuthorizationCoordinator {
    let binding = try HTTPAuthorizationBinding(endpoint: endpoint, resourceIdentifier: resource, profile: profile)
    return HTTPAuthorizationCoordinator(binding: binding, provider: provider, timeout: .seconds(30))
}
```

## Protect a listener

Choose a resource identifier and [start the listener](transports.md#http). For the loopback example below, start on port `8080` to match the published resource. The `HTTPResourceVerifier` delegates token validation to a trusted verifier. The factory for `VerifiedAccess` below starts with the issuer, subject, expiry, audience and scopes validated by that verifier. The associated `VerifiedPrincipal` identifies a stable subject for the resource. `MCPOperationPolicy` receives verified access and the resolved operation. Use `authorizeTransport` to decide access to opening or resuming streams, session deletion and reverse replies. Deny or return `.insufficientScope(required:)` when access is missing.


```swift
import Foundation
import Limb
import LimbHTTPServer

struct AppTokenVerifier: HTTPResourceVerifier {
    let check: @Sendable (BearerCredential, ResourceVerificationContext) async throws -> VerifiedAccess?

    func verify(_ credential: BearerCredential, context: ResourceVerificationContext) async throws -> VerificationResult {
        if let access = try await check(credential, context) { return .valid(access) }
        return .invalidToken
    }
}

struct CatalogAccess: MCPOperationPolicy {
    func authorize(_ operation: VerifiedOperation, access: VerifiedAccess) async throws -> OperationDecision {
        let required: String
        switch (operation.method, operation.resolvedNameOrURI) {
        case ("tools/call", "add-entry"): required = "catalog.write"
        case ("tools/call", "city_summary"), ("tools/call", "find-city"),
             ("server/discover", _), ("initialize", _), ("notifications/initialized", _),
             ("tools/list", _), ("resources/read", _), ("resources/list", _),
             ("resources/templates/list", _), ("prompts/list", _), ("prompts/get", _),
             ("completion/complete", _):
            required = "catalog.read"
        default: return .deny
        }
        return access.scopes.contains(required) ? .allow : .insufficientScope(required: [required])
    }

    func authorizeTransport(_ action: VerifiedTransportAction, access: VerifiedAccess) async throws -> OperationDecision {
        if let operation = action.originatingOperation {
            return try await authorize(operation, access: access)
        }
        return access.scopes.contains("catalog.read") ? .allow : .deny
    }
}

func protectedListener(server: Server, verifier: AppTokenVerifier, metadataURL: String? = nil) throws -> HTTPServer {
    let resource = "http://127.0.0.1:8080/mcp"
    let publication = try ProtectedResourcePublication(
        resourceIdentifier: resource, authorizationServers: ["https://login.example.com"],
        challengeMetadataURL: metadataURL
    )
    var options = HTTPServerConfiguration()
    options.authorization = try ResourceAuthorizationConfiguration(
        resource: resource, publication: publication, verifier: verifier, policy: CatalogAccess(),
        maxConcurrentAdmissions: 8, admissionTimeout: .seconds(2)
    )
    return try HTTPServer(server: server, configuration: options)
}

func verifiedAccess(
    issuer: String, subject: String, resource: String, audiences: Set<String>,
    expiresAt: Date, scopes: Set<String>, tenant: String? = nil, claims: JSONValue? = nil
) throws -> VerifiedAccess {
    let principal = try VerifiedPrincipal(
        verifierNamespace: "catalog-issuer", issuer: issuer, resource: resource,
        tenant: tenant, subject: subject
    )
    return try VerifiedAccess(
        issuer: issuer, audiences: audiences, expiresAt: expiresAt,
        principal: principal, scopes: scopes, claims: claims
    )
}
```

For profiles after `2025-03-26` provide `ProtectedResourcePublication`. Its resource identifier must match `resource` and its metadata path must differ from the MCP endpoint. You can provide a `challengeMetadataURL` that your app serves. `maxConcurrentAdmissions` and `admissionTimeout` bound verification and policy work. In a tool handler, use `context.access?.principal` and `context.access?.grantedScopes` when the result depends on the verified caller.
