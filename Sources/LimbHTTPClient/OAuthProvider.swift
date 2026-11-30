public import Foundation
public import LimbCore

/// The host confirms that the exact resource identifier describes the configured endpoint.
public struct OAuthProviderSettings: Sendable {
    public let endpoint: String
    public let resourceIdentifier: String
    public let profile: OAuthProfile
    public let accountKey: String
    public let timeout: Duration
    /// Maximum number of active, queued, and retiring flows. Valid values are 1 through 32.
    public let maxConcurrentFlows: Int
    /// A public client metadata document hosted by the application at its client ID URL.
    public let clientMetadataDocument: OAuthClientIDMetadataDocument?

    let binding: HTTPAuthorizationBinding

    public init(
        endpoint: String, resourceIdentifier: String, profile: OAuthProfile, accountKey: String,
        timeout: Duration = .seconds(60), maxConcurrentFlows: Int = 4
    ) throws {
        try self.init(
            endpoint: endpoint, resourceIdentifier: resourceIdentifier, profile: profile, accountKey: accountKey,
            timeout: timeout, maxConcurrentFlows: maxConcurrentFlows, clientMetadataDocument: nil)
    }

    public init(
        endpoint: String, resourceIdentifier: String, profile: OAuthProfile, accountKey: String,
        timeout: Duration = .seconds(60), maxConcurrentFlows: Int = 4,
        clientMetadataDocument: OAuthClientIDMetadataDocument
    ) throws {
        try self.init(
            endpoint: endpoint, resourceIdentifier: resourceIdentifier, profile: profile, accountKey: accountKey,
            timeout: timeout, maxConcurrentFlows: maxConcurrentFlows,
            clientMetadataDocument: Optional(clientMetadataDocument))
    }

    private init(
        endpoint: String, resourceIdentifier: String, profile: OAuthProfile, accountKey: String,
        timeout: Duration, maxConcurrentFlows: Int, clientMetadataDocument: OAuthClientIDMetadataDocument?
    ) throws {
        let binding = try HTTPAuthorizationBinding(endpoint: endpoint, resourceIdentifier: resourceIdentifier, profile: profile)
        guard OAuthLimits.validIdentifier(accountKey), timeout > .zero, timeout <= .seconds(Int32.max),
              (1...32).contains(maxConcurrentFlows) else { throw OAuthError.invalidSettings }
        self.binding = binding
        self.endpoint = endpoint
        self.resourceIdentifier = resourceIdentifier
        self.profile = profile
        self.accountKey = accountKey
        self.timeout = timeout
        self.maxConcurrentFlows = maxConcurrentFlows
        self.clientMetadataDocument = clientMetadataDocument
    }
}

public enum OAuthAuthority: Sendable, Hashable {
    case issuer(String)
    case legacyOrigin(String)

    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.issuer(let lhs), .issuer(let rhs)), (.legacyOrigin(let lhs), .legacyOrigin(let rhs)):
            lhs.utf8.elementsEqual(rhs.utf8)
        default:
            false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .issuer(let value):
            hasher.combine(0)
            hasher.combine(ExactString(value))
        case .legacyOrigin(let value):
            hasher.combine(1)
            hasher.combine(ExactString(value))
        }
    }
}

/// Sensitive OAuth material for explicit exchange with a transport or verifier.
public struct Secret: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let value: String

    public init(_ value: String) throws {
        guard !value.isEmpty, value.utf8.count <= OAuthLimits.secret,
              !value.utf8.contains(where: { $0 < 32 || $0 == 127 }) else {
            throw OAuthError.invalidSecret
        }
        self.value = value
    }

    public func withValue<T>(_ body: (String) throws -> T) rethrows -> T { try body(value) }

    public var description: String { "Secret(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public enum OAuthClientAuthentication: Sendable {
    case none
    case clientSecretBasic(Secret)
    case clientSecretPost(Secret)

    var method: String {
        switch self {
        case .none: "none"
        case .clientSecretBasic: "client_secret_basic"
        case .clientSecretPost: "client_secret_post"
        }
    }
}

/// Client registration bound to one verified issuer or explicitly trusted legacy origin.
public struct OAuthRegistration: Sendable {
    public let id: String
    public let authority: OAuthAuthority
    public let clientID: String
    public let authentication: OAuthClientAuthentication
    public let redirectURI: String

    let redirect: OAuthRedirect
    let registrationIdentity = UUID()

    public init(
        id: String, authority: OAuthAuthority, clientID: String,
        authentication: OAuthClientAuthentication, redirectURI: String
    ) throws {
        guard OAuthLimits.validIdentifier(id), OAuthLimits.validIdentifier(clientID),
              let redirect = OAuthRedirect(redirectURI) else { throw OAuthError.invalidRegistration }
        switch authority {
        case .issuer(let issuer):
            guard let url = OAuthNetworkURL(issuer), url.query == nil else { throw OAuthError.invalidRegistration }
        case .legacyOrigin(let origin):
            guard let url = OAuthNetworkURL(origin), url.original == url.origin else { throw OAuthError.invalidRegistration }
        }
        self.id = id
        self.authority = authority
        self.clientID = clientID
        self.authentication = authentication
        self.redirectURI = redirectURI
        self.redirect = redirect
    }
}

public struct OAuthTransportDestination: Sendable {
    public let scheme: String
    public let asciiHost: String
    public let effectivePort: Int
    public let pathAndQuery: String
}

public enum OAuthDiscoveryProvenance: Sendable {
    case challenge(requestURL: String)
    case wellKnown(identifier: String)
    case authorityMetadata(expectedIdentifier: String)
}

public enum OAuthEndpointPurpose: Sendable, Equatable {
    case protectedResourceMetadata
    case authorizationServerMetadata
    case authorization
    case token
    case refresh
}

/// An issuer evaluated for this resource. Legacy defaults have a legacy origin and no metadata provenance.
public struct OAuthAuthorityCandidate: Sendable {
    public let authority: OAuthAuthority
    public let provenance: OAuthDiscoveryProvenance?
    public let resourceProvenance: OAuthDiscoveryProvenance?
    public let authorizationEndpoint: String?
    public let tokenEndpoint: String?
    public let registrationEndpoint: String?
    public let error: OAuthError?

    public var isAvailable: Bool { error == nil }
}

public protocol OAuthAuthoritySelector: Sendable {
    func select(
        resource: String, profile: OAuthProfile, candidates: [OAuthAuthorityCandidate],
        deadline: ContinuousClock.Instant
    ) async throws -> OAuthAuthority

    /// Returns a pre-registered client. Throw `OAuthError.registrationUnavailable` when the host
    /// has no pre-registration for the selected authority and account.
    func registration(
        for authority: OAuthAuthority, accountKey: String, deadline: ContinuousClock.Instant
    ) async throws -> OAuthRegistration

    func trustDiscovery(
        destination: OAuthTransportDestination, originalURI: String, provenance: OAuthDiscoveryProvenance,
        purpose: OAuthEndpointPurpose, expectedAuthority: String?, deadline: ContinuousClock.Instant
    ) async throws -> Bool

    func trustVerifiedEndpoint(
        destination: OAuthTransportDestination, originalURI: String, purpose: OAuthEndpointPurpose,
        authority: OAuthAuthority, deadline: ContinuousClock.Instant
    ) async throws -> Bool
}

/// The adapter owns its listener and releases it on return, cancellation, or deadline.
public protocol OAuthBrowser: Sendable {
    func authorize(url: URL, redirectURI: URL, deadline: ContinuousClock.Instant) async throws -> URL
}

public struct OAuthGrantForSubjectVerification: Sendable {
    public let resourceIdentifier: String
    public let credential: BearerCredential
    public let expiry: ContinuousClock.Instant?
    public let idToken: Secret?
}

public protocol OAuthSubjectVerifier: Sendable {
    func verify(
        _ grant: OAuthGrantForSubjectVerification, authority: OAuthAuthority, accountKey: String,
        deadline: ContinuousClock.Instant
    ) async throws -> OAuthSubjectDecision
}

public enum OAuthSubjectDecision: Sendable {
    case verified(issuer: String, subject: String)
    case reject
}

public enum OAuthSubjectPolicy: Sendable {
    case acceptUnverified
    case requireVerifier(any OAuthSubjectVerifier)
}

/// Errors contain fixed classifications so OAuth responses, codes and secrets stay out of diagnostics.
public enum OAuthError: Error, Sendable, Equatable {
    case invalidSettings, invalidRegistration, invalidSecret
    case untrustedDiscovery, untrustedEndpoint, invalidMetadata, metadataAbsent, transport
    case authoritySelectionFailed, registrationUnavailable, unsupportedClientAuthentication, unsupportedPKCE
    case invalidScope, consentDenied, authorizationRejected, browserFailed, invalidCallback
    case invalidTokenResponse, invalidGrant, tokenRejected, subjectRejected
    /// The authorization code may have been redeemed. Start a fresh authorization flow.
    case unknownCodeExchangeOutcome
    case refreshUnavailable, unknownRefreshOutcome, flowLimitReached
}
