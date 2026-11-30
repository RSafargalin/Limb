import Foundation
import LimbCore
#if os(Linux)
import Crypto
#else
import CryptoKit
#endif

enum OAuthScope {
    static func parse(_ value: String) throws -> Set<String> {
        try validate(Set(value.split(separator: " ", omittingEmptySubsequences: false).map(String.init)))
    }

    static func validate(_ scopes: Set<String>) throws -> Set<String> {
        guard !scopes.isEmpty, scopes.count <= 128,
              scopes.allSatisfy({ scope in
                  !scope.isEmpty && scope.utf8.count <= 1_024 && scope.utf8.allSatisfy { byte in
                      byte == 0x21 || (0x23...0x5B).contains(byte) || (0x5D...0x7E).contains(byte)
                  }
              })
        else { throw OAuthError.invalidScope }
        return scopes
    }

    static func wireValue(_ scopes: Set<String>) -> String { scopes.sorted().joined(separator: " ") }
}

struct OAuthGrantIdentity: Sendable {
    let binding: HTTPAuthorizationBinding
    let accountKey: String
    let authority: OAuthAuthorityConfiguration
    let registration: OAuthRegistration

    func matches(_ settings: OAuthProviderSettings) -> Bool {
        binding.endpoint == settings.endpoint && binding.resourceIdentifier == settings.resourceIdentifier
            && binding.profile == settings.profile && accountKey.utf8.elementsEqual(settings.accountKey.utf8)
            && registration.authority == authority.authority
    }

    func hasSameRegistration(as other: Self) -> Bool {
        authority.authority == other.authority.authority
            && registration.registrationIdentity == other.registration.registrationIdentity
    }
}

enum OAuthVerifiedSubject: Sendable {
    case unverified
    case verified(issuer: String, subject: String)
}

struct BuiltInOAuthGrant: Sendable {
    let identity: OAuthGrantIdentity
    let credential: BearerCredential
    let expiry: ContinuousClock.Instant?
    let refreshToken: Secret?
    let requestedScopes: Set<String>?
    let grantedScopes: Set<String>?
    let originalGrantScopes: Set<String>?
    let subject: OAuthVerifiedSubject
    let allowsAccessWithoutExpiry: Bool

    var usableCredential: BearerCredential? {
        let valid = expiry.map { $0 > ContinuousClock.now } ?? allowsAccessWithoutExpiry
        return valid ? credential : nil
    }

    func removingRefreshToken() -> Self {
        Self(identity: identity, credential: credential, expiry: expiry, refreshToken: nil,
             requestedScopes: requestedScopes, grantedScopes: grantedScopes, originalGrantScopes: originalGrantScopes,
             subject: subject, allowsAccessWithoutExpiry: false)
    }
}

struct BuiltInGrantResult: Sendable {
    let grant: BuiltInOAuthGrant
    let generation: UInt64
    let flowID: UUID
}

struct BuiltInOAuthClient: Sendable {
    let settings: OAuthProviderSettings
    let authoritySelector: any OAuthAuthoritySelector
    let browser: any OAuthBrowser
    let subjectPolicy: OAuthSubjectPolicy
    let http = OAuthHTTP()

    private struct Token: Sendable {
        let credential: BearerCredential
        let expiry: ContinuousClock.Instant?
        let refreshToken: Secret?
        let scope: Set<String>?
        let idToken: Secret?

        init(_ document: JSONObject, time: ContinuousClock.Instant) throws {
            guard document["error"] == nil, let access = document["access_token"]?.stringValue,
                  access.utf8.count <= OAuthLimits.secret, let credential = try? BearerCredential(access),
                  let type = document["token_type"]?.stringValue, type.lowercased() == "bearer"
            else { throw OAuthError.invalidTokenResponse }
            self.credential = credential
            if let expires = document["expires_in"] {
                guard let seconds = expires.numberValue?.int64Value, (1...Int64(Int32.max)).contains(seconds)
                else { throw OAuthError.invalidTokenResponse }
                expiry = time + .seconds(seconds)
            } else {
                expiry = nil
            }
            refreshToken = try Self.secret("refresh_token", in: document)
            idToken = try Self.secret("id_token", in: document)
            if let scope = document["scope"] {
                guard let value = scope.stringValue, let scope = try? OAuthScope.parse(value)
                else { throw OAuthError.invalidTokenResponse }
                self.scope = scope
            } else {
                scope = nil
            }
        }

        private static func secret(_ field: String, in document: JSONObject) throws -> Secret? {
            guard let supplied = document[field] else { return nil }
            guard let value = supplied.stringValue, let secret = try? Secret(value) else {
                throw OAuthError.invalidTokenResponse
            }
            return secret
        }
    }

    func consent(
        _ context: AuthorizationRecoveryContext, requested: Set<String>?, previous: BuiltInOAuthGrant?,
        flow: OAuthFlowAdmission
    ) async throws -> BuiltInOAuthGrant {
        let challenge = try context.selectedChallenge.parameters["scope"].map(OAuthScope.parse)
        let defaultScopes = try defaultScopes(context: context, challenge: challenge, requested: requested,
                                              previous: previous)
        let discovery = OAuthDiscovery(http: http, selector: authoritySelector)
        let (authority, resourceScope) = try await discovery.discover(context, flow: flow)
        let proposedScopes = requested ?? defaultScopes ?? (settings.profile.usesLateDiscovery ? resourceScope : nil)
        let scopes = try proposedScopes.map(OAuthScope.validate)
        let offlineAccess = settings.profile == .r2026_07_28 && scopes?.contains("offline_access") == true
        if offlineAccess, authority.scopes?.contains("offline_access") != true { throw OAuthError.invalidScope }
        let registration = try await registration(for: authority, flow: flow)
        if case .requireVerifier = subjectPolicy, case .legacyOrigin = authority.authority {
            throw OAuthError.subjectRejected
        }
        let identity = OAuthGrantIdentity(
            binding: settings.binding, accountKey: settings.accountKey, authority: authority, registration: registration)

        let verifier = Self.nonce()
        let state = Self.nonce()
        let digest = SHA256.hash(data: Data(verifier.utf8))
        var parameters = [
            ("response_type", "code"), ("client_id", registration.clientID), ("redirect_uri", registration.redirectURI),
            ("code_challenge_method", "S256"), ("code_challenge", Base64.encode(Array(digest), urlSafe: true)),
            ("state", state),
        ]
        addResource(to: &parameters)
        if let scopes { parameters.append(("scope", OAuthScope.wireValue(scopes))) }
        let authorizationURL = try Self.authorizationURL(authority.authorization, parameters: parameters)
        try await trust(authorizationURL, authority: authority.authority, purpose: .authorization, flow: flow)
        try await flow.admit(.authorization)

        let callback: URL
        do {
            callback = try await browser.authorize(
                url: authorizationURL.url, redirectURI: registration.redirect.url, deadline: flow.deadline)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OAuthError.browserFailed
        }
        try OAuthTime.check(flow.deadline)
        let code = try Self.authorizationCode(callback, redirect: registration.redirect, state: state, authority: authority)
        var tokenParameters = [
            ("grant_type", "authorization_code"), ("code", code), ("redirect_uri", registration.redirectURI),
            ("code_verifier", verifier),
        ]
        addResource(to: &tokenParameters)
        if offlineAccess, let scopes { tokenParameters.append(("scope", OAuthScope.wireValue(scopes))) }
        let token = try await exchange(identity: identity, parameters: tokenParameters, purpose: .token, flow: flow)
        let priorSubject = previous.flatMap { $0.identity.authority.authority == authority.authority ? $0.subject : nil }
        let subject = try await verifySubject(token, authority: authority.authority, previous: priorSubject, flow: flow)
        let granted = token.scope ?? scopes
        return BuiltInOAuthGrant(
            identity: identity, credential: token.credential, expiry: token.expiry, refreshToken: token.refreshToken,
            requestedScopes: scopes, grantedScopes: granted, originalGrantScopes: granted, subject: subject,
            allowsAccessWithoutExpiry: true)
    }

    func refresh(_ previous: BuiltInOAuthGrant, flow: OAuthFlowAdmission) async throws -> BuiltInOAuthGrant {
        guard previous.identity.matches(settings), let refreshToken = previous.refreshToken else {
            throw OAuthError.refreshUnavailable
        }
        var parameters = [("grant_type", "refresh_token"), ("refresh_token", refreshToken.withValue { $0 })]
        addResource(to: &parameters)
        let identity = previous.identity
        let token = try await exchange(identity: identity, parameters: parameters, purpose: .refresh, flow: flow)
        let subject = try await verifySubject(token, authority: identity.authority.authority, previous: previous.subject, flow: flow)
        return BuiltInOAuthGrant(
            identity: identity, credential: token.credential, expiry: token.expiry,
            refreshToken: token.refreshToken ?? previous.refreshToken, requestedScopes: previous.requestedScopes,
            grantedScopes: token.scope ?? previous.originalGrantScopes, originalGrantScopes: previous.originalGrantScopes,
            subject: subject, allowsAccessWithoutExpiry: true)
    }

    private func defaultScopes(
        context: AuthorizationRecoveryContext, challenge: Set<String>?, requested: Set<String>?,
        previous: BuiltInOAuthGrant?
    ) throws -> Set<String>? {
        var required = challenge ?? []
        var preferred = required
        if settings.profile == .r2026_07_28, challenge != nil, let previous {
            required.formUnion(previous.requestedScopes ?? [])
            preferred = required.union(previous.grantedScopes ?? [])
        } else if settings.profile == .r2025_11_25, challenge != nil, let previous,
                  context.status == 403, context.selectedChallenge.parameters["error"] == "insufficient_scope" {
            required.formUnion(previous.grantedScopes ?? previous.requestedScopes ?? [])
            preferred = required
        }
        if let requested {
            guard try OAuthScope.validate(requested).isSuperset(of: required) else { throw OAuthError.invalidScope }
        }
        return preferred.isEmpty ? nil : preferred
    }

    private func registration(for authority: OAuthAuthorityConfiguration, flow: OAuthFlowAdmission) async throws -> OAuthRegistration {
        try OAuthTime.check(flow.deadline)
        let registration: OAuthRegistration
        do {
            registration = try await authoritySelector.registration(
                for: authority.authority, accountKey: settings.accountKey, deadline: flow.deadline)
        } catch is CancellationError {
            throw CancellationError()
        } catch OAuthError.registrationUnavailable {
            guard settings.profile == .r2025_11_25 || settings.profile == .r2026_07_28,
                  case .issuer = authority.authority, authority.supportsClientIDMetadataDocument,
                  let document = settings.clientMetadataDocument
            else { throw OAuthError.registrationUnavailable }
            try OAuthTime.check(flow.deadline)
            registration = try OAuthRegistration(
                id: document.clientID, authority: authority.authority, clientID: document.clientID,
                authentication: .none, redirectURI: document.redirectURI)
        } catch {
            throw OAuthError.registrationUnavailable
        }
        guard registration.authority == authority.authority else { throw OAuthError.invalidRegistration }
        guard authority.allows(registration.authentication) else { throw OAuthError.unsupportedClientAuthentication }
        return registration
    }

    private func addResource(to fields: inout [(String, String)]) {
        if settings.profile.sendsResource { fields.append(("resource", settings.resourceIdentifier)) }
    }

    private func exchange(
        identity: OAuthGrantIdentity, parameters: [(String, String)], purpose: OAuthEndpointPurpose, flow: OAuthFlowAdmission
    ) async throws -> Token {
        let endpoint = identity.authority.token
        try await trust(endpoint, authority: identity.authority.authority, purpose: purpose, flow: flow)
        let (object, time) = try await http.token(
            endpoint: endpoint, registration: identity.registration, parameters: parameters, purpose: purpose, flow: flow)
        return try Token(object, time: time)
    }

    private func trust(
        _ endpoint: OAuthNetworkURL, authority: OAuthAuthority, purpose: OAuthEndpointPurpose, flow: OAuthFlowAdmission
    ) async throws {
        try OAuthTime.check(flow.deadline)
        let trusted: Bool
        do {
            trusted = try await authoritySelector.trustVerifiedEndpoint(
                destination: endpoint.destination, originalURI: endpoint.original, purpose: purpose,
                authority: authority, deadline: flow.deadline)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OAuthError.untrustedEndpoint
        }
        guard trusted else { throw OAuthError.untrustedEndpoint }
    }

    private func verifySubject(
        _ token: Token, authority: OAuthAuthority, previous: OAuthVerifiedSubject?, flow: OAuthFlowAdmission
    ) async throws -> OAuthVerifiedSubject {
        try OAuthTime.check(flow.deadline)
        guard case .requireVerifier(let verifier) = subjectPolicy else { return .unverified }
        guard case .issuer(let expected) = authority else { throw OAuthError.subjectRejected }
        let evidence = OAuthGrantForSubjectVerification(
            resourceIdentifier: settings.resourceIdentifier, credential: token.credential,
            expiry: token.expiry, idToken: token.idToken)
        let decision: OAuthSubjectDecision
        do {
            decision = try await verifier.verify(evidence, authority: authority, accountKey: settings.accountKey, deadline: flow.deadline)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OAuthError.subjectRejected
        }
        guard case .verified(let issuer, let subject) = decision, issuer.utf8.elementsEqual(expected.utf8),
              OAuthLimits.validIdentifier(subject) else { throw OAuthError.subjectRejected }
        if case .verified(let priorIssuer, let priorSubject) = previous,
           (!priorIssuer.utf8.elementsEqual(issuer.utf8) || !priorSubject.utf8.elementsEqual(subject.utf8)) {
            throw OAuthError.subjectRejected
        }
        return .verified(issuer: issuer, subject: subject)
    }

    private static func nonce() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Base64.encode(bytes, urlSafe: true)
    }

    private static func authorizationURL(_ endpoint: OAuthNetworkURL, parameters: [(String, String)]) throws -> OAuthNetworkURL {
        guard let existing = OAuthForm.decode(endpoint.query ?? "") else { throw OAuthError.invalidMetadata }
        let reserved = Set(parameters.map { $0.0 }).union(["scope", "resource", "response_mode", "client_secret", "code_verifier"])
        guard existing.allSatisfy({ !reserved.contains($0.0) }) else { throw OAuthError.invalidMetadata }
        let connector = endpoint.query.map { $0.isEmpty ? "" : "&" } ?? "?"
        guard let url = OAuthNetworkURL(endpoint.original + connector + OAuthForm.encode(parameters)) else {
            throw OAuthError.invalidMetadata
        }
        return url
    }

    private static func authorizationCode(
        _ callback: URL, redirect: OAuthRedirect, state: String, authority: OAuthAuthorityConfiguration
    ) throws -> String {
        let parameters = try redirect.responseParameters(from: callback)
        guard let returnedState = parameters["state"], returnedState.utf8.elementsEqual(state.utf8) else {
            throw OAuthError.invalidCallback
        }
        if let issuer = parameters["iss"] {
            guard case .issuer(let expected) = authority.authority, issuer.utf8.elementsEqual(expected.utf8) else {
                throw OAuthError.invalidCallback
            }
        } else if authority.requiresIssuerInCallback {
            throw OAuthError.invalidCallback
        }
        switch (parameters["code"], parameters["error"]) {
        case (.some(let code), nil):
            guard OAuthLimits.validIdentifier(code), code.utf8.allSatisfy({ (32...126).contains($0) }) else {
                throw OAuthError.invalidCallback
            }
            return code
        case (nil, .some(let error)) where !error.isEmpty:
            throw error == "access_denied" ? OAuthError.consentDenied : OAuthError.authorizationRejected
        default:
            throw OAuthError.invalidCallback
        }
    }
}
