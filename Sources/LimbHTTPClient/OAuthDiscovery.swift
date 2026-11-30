import LimbCore

extension OAuthProfile {
    var usesLateDiscovery: Bool {
        self == .r2025_11_25 || self == .r2026_07_28
    }

    var sendsResource: Bool { self != .r2025_03_26 }
}

struct OAuthAuthorityConfiguration: Sendable {
    let authority: OAuthAuthority
    let provenance: OAuthDiscoveryProvenance?
    let resourceProvenance: OAuthDiscoveryProvenance?
    let authorization: OAuthNetworkURL
    let token: OAuthNetworkURL
    let registration: OAuthNetworkURL?
    let clientAuthenticationMethods: Set<String>?
    let scopes: Set<String>?
    let supportsClientIDMetadataDocument: Bool
    let requiresIssuerInCallback: Bool

    var candidate: OAuthAuthorityCandidate {
        OAuthAuthorityCandidate(
            authority: authority, provenance: provenance, resourceProvenance: resourceProvenance,
            authorizationEndpoint: authorization.original,
            tokenEndpoint: token.original, registrationEndpoint: registration?.original, error: nil)
    }

    func allows(_ authentication: OAuthClientAuthentication) -> Bool {
        if let methods = clientAuthenticationMethods { return methods.contains(authentication.method) }
        if case .legacyOrigin = authority { return true }
        // The default confidential method in RFC 8414 is Basic. A public client does not authenticate.
        return authentication.method == "none" || authentication.method == "client_secret_basic"
    }
}

struct OAuthDiscovery: Sendable {
    let http: OAuthHTTP
    let selector: any OAuthAuthoritySelector

    private struct ResourceMetadata {
        let issuers: [String]
        let scopes: Set<String>?
        let provenance: OAuthDiscoveryProvenance
    }

    func discover(
        _ context: AuthorizationRecoveryContext, flow: OAuthFlowAdmission
    ) async throws -> (OAuthAuthorityConfiguration, Set<String>?) {
        guard let request = OAuthNetworkURL(context.requestURL) else { throw HTTPAuthorizationError.invalidBinding }
        if context.profile == .r2025_03_26 {
            let authority: OAuthAuthorityConfiguration
            if let metadata = try await issuerConfiguration(request.origin, profile: context.profile, resourceProvenance: nil, flow: flow) {
                authority = metadata
            } else {
                authority = try legacyConfiguration(for: request.origin)
            }
            let selected = try await select([authority.candidate], context: context, flow: flow)
            guard selected == authority.authority else { throw OAuthError.authoritySelectionFailed }
            return (authority, nil)
        }

        let resource = try await resourceMetadata(request: request, context: context, flow: flow)
        var candidates: [OAuthAuthorityCandidate] = []
        var configurations: [OAuthAuthority: OAuthAuthorityConfiguration] = [:]
        var issuers: Set<ExactString> = []
        for issuer in resource.issuers where issuers.insert(ExactString(issuer)).inserted {
            let authority = OAuthAuthority.issuer(issuer)
            do {
                guard let configuration = try await issuerConfiguration(
                    issuer, profile: context.profile, resourceProvenance: resource.provenance, flow: flow)
                else { throw OAuthError.metadataAbsent }
                candidates.append(configuration.candidate)
                configurations[authority] = configuration
            } catch let error as OAuthError {
                candidates.append(OAuthAuthorityCandidate(
                    authority: authority, provenance: .authorityMetadata(expectedIdentifier: issuer),
                    resourceProvenance: resource.provenance, authorizationEndpoint: nil, tokenEndpoint: nil, registrationEndpoint: nil, error: error))
            }
        }
        let selected: OAuthAuthority
        do {
            selected = try await select(candidates, context: context, flow: flow)
        } catch OAuthError.authoritySelectionFailed where configurations.isEmpty {
            throw candidates.first?.error ?? .authoritySelectionFailed
        }
        guard let configuration = configurations[selected] else {
            throw candidates.first(where: { $0.authority == selected })?.error ?? .authoritySelectionFailed
        }
        return (configuration, resource.scopes)
    }

    private func select(
        _ candidates: [OAuthAuthorityCandidate], context: AuthorizationRecoveryContext, flow: OAuthFlowAdmission
    ) async throws -> OAuthAuthority {
        try OAuthTime.check(flow.deadline)
        do {
            return try await selector.select(
                resource: context.resourceIdentifier, profile: context.profile, candidates: candidates,
                deadline: flow.deadline)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OAuthError.authoritySelectionFailed
        }
    }

    private func resourceMetadata(
        request: OAuthNetworkURL, context: AuthorizationRecoveryContext, flow: OAuthFlowAdmission
    ) async throws -> ResourceMetadata {
        let purpose = OAuthEndpointPurpose.protectedResourceMetadata
        let path = "oauth-protected-resource"
        let expected: String
        let provenance: OAuthDiscoveryProvenance
        let document: JSONObject?
        if let challengeURI = context.selectedChallenge.parameters["resource_metadata"] {
            expected = request.original
            provenance = .challenge(requestURL: expected)
            document = try await http.metadata(
                challengeURI, provenance: provenance, purpose: purpose,
                expectedAuthority: nil, selector: selector, flow: flow)
        } else if context.profile == .r2025_06_18 {
            throw HTTPAuthorizationError.unsupportedChallenge
        } else if let specific = try await http.metadata(
            request.wellKnown(path), provenance: .wellKnown(identifier: request.original),
            purpose: purpose, expectedAuthority: nil, selector: selector, flow: flow
        ) {
            expected = request.original
            provenance = .wellKnown(identifier: expected)
            document = specific
        } else if request.original != request.origin {
            expected = request.origin
            provenance = .wellKnown(identifier: expected)
            document = try await http.metadata(
                expected + "/.well-known/" + path, provenance: provenance,
                purpose: purpose, expectedAuthority: nil, selector: selector, flow: flow)
        } else {
            throw OAuthError.metadataAbsent
        }

        guard let document else { throw OAuthError.metadataAbsent }
        guard let advertisedResource = document["resource"]?.stringValue, advertisedResource.utf8.elementsEqual(expected.utf8),
              let issuers = try document.oauthStrings("authorization_servers"),
              (1...OAuthLimits.issuerCount).contains(issuers.count) else { throw OAuthError.invalidMetadata }
        return ResourceMetadata(issuers: issuers, scopes: try document.oauthScopes(), provenance: provenance)
    }

    private func issuerConfiguration(
        _ issuer: String, profile: OAuthProfile, resourceProvenance: OAuthDiscoveryProvenance?, flow: OAuthFlowAdmission
    ) async throws -> OAuthAuthorityConfiguration? {
        guard let identifier = OAuthNetworkURL(issuer), identifier.query == nil else { throw OAuthError.invalidMetadata }
        var locations = [identifier.wellKnown("oauth-authorization-server", trimTrailingPathSlash: true)]
        if profile.usesLateDiscovery {
            locations.append(identifier.wellKnown("openid-configuration", trimTrailingPathSlash: true))
            if identifier.path != "", identifier.path != "/" {
                let prefix = issuer.hasSuffix("/") ? String(issuer.dropLast()) : issuer
                locations.append(prefix + "/.well-known/openid-configuration")
            }
        }
        let provenance = OAuthDiscoveryProvenance.authorityMetadata(expectedIdentifier: issuer)
        let protocolVersion = profile == .r2025_03_26 ? profile.rawValue : nil
        for location in locations {
            guard let object = try await http.metadata(
                location, provenance: provenance, purpose: .authorizationServerMetadata,
                expectedAuthority: issuer, protocolVersion: protocolVersion, selector: selector, flow: flow)
            else { continue }

            guard let declaredIssuer = object["issuer"]?.stringValue, issuer.utf8.elementsEqual(declaredIssuer.utf8),
                  let authorization = object["authorization_endpoint"]?.stringValue.flatMap({ OAuthNetworkURL($0) }),
                  let token = object["token_endpoint"]?.stringValue.flatMap({ OAuthNetworkURL($0) })
            else { throw OAuthError.invalidMetadata }
            let methods = try object.oauthStrings("token_endpoint_auth_methods_supported").map(Set.init)
            let pkce = try object.oauthStrings("code_challenge_methods_supported")
            if profile.usesLateDiscovery || pkce != nil {
                guard pkce?.contains("S256") == true else { throw OAuthError.unsupportedPKCE }
            }
            if let responseTypes = try object.oauthStrings("response_types_supported"), !responseTypes.contains("code") {
                throw OAuthError.invalidMetadata
            }
            if let grantTypes = try object.oauthStrings("grant_types_supported"), !grantTypes.contains("authorization_code") {
                throw OAuthError.invalidMetadata
            }
            let registration: OAuthNetworkURL?
            if let value = object["registration_endpoint"] {
                guard let url = value.stringValue.flatMap({ OAuthNetworkURL($0) }) else { throw OAuthError.invalidMetadata }
                registration = url
            } else {
                registration = nil
            }
            let advertisedIssuerParameter: Bool
            if let value = object["authorization_response_iss_parameter_supported"] {
                guard let supported = value.boolValue else { throw OAuthError.invalidMetadata }
                advertisedIssuerParameter = supported
            } else {
                advertisedIssuerParameter = false
            }
            let scopes = try object.oauthScopes()
            return OAuthAuthorityConfiguration(
                authority: .issuer(issuer), provenance: provenance, resourceProvenance: resourceProvenance,
                authorization: authorization, token: token,
                registration: registration, clientAuthenticationMethods: methods, scopes: scopes,
                supportsClientIDMetadataDocument: object["client_id_metadata_document_supported"]?.boolValue == true,
                requiresIssuerInCallback: advertisedIssuerParameter)
        }
        return nil
    }

    private func legacyConfiguration(for origin: String) throws -> OAuthAuthorityConfiguration {
        guard let authorization = OAuthNetworkURL(origin + "/authorize"),
              let token = OAuthNetworkURL(origin + "/token"),
              let registration = OAuthNetworkURL(origin + "/register") else {
            throw OAuthError.invalidMetadata
        }
        return OAuthAuthorityConfiguration(
            authority: .legacyOrigin(origin), provenance: nil, resourceProvenance: nil,
            authorization: authorization, token: token,
            registration: registration, clientAuthenticationMethods: nil, scopes: nil,
            supportsClientIDMetadataDocument: false,
            requiresIssuerInCallback: false)
    }
}

private extension JSONObject {
    func oauthScopes() throws -> Set<String>? {
        guard let scopes = try oauthStrings("scopes_supported") else { return nil }
        guard let validated = try? OAuthScope.validate(Set(scopes)) else { throw OAuthError.invalidMetadata }
        return validated
    }

    func oauthStrings(_ key: String) throws -> [String]? {
        guard let value = self[key] else { return nil }
        guard let array = value.arrayValue, array.allSatisfy({ $0.stringValue != nil }) else {
            throw OAuthError.invalidMetadata
        }
        return array.compactMap(\.stringValue)
    }
}
