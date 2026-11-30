import Foundation

/// Public OAuth client metadata that the application serves at the HTTPS `clientID` URL.
///
/// Encode this value with `JSONEncoder` for publication and pass the same value to
/// `OAuthProviderSettings` to use the exact client identifier and redirect URI.
public struct OAuthClientIDMetadataDocument: Encodable, Sendable {
    public let clientID: String
    public let clientName: String
    public let redirectURI: String

    public init(clientID: String, clientName: String, redirectURI: String) throws {
        guard OAuthLimits.validIdentifier(clientID),
              let url = OAuthNetworkURL(clientID), url.destination.scheme == "https",
              !url.path.isEmpty, url.query == nil,
              !url.path.split(separator: "/").contains(where: Self.isDotSegment),
              OAuthLimits.validIdentifier(clientName),
              !clientName.unicodeScalars.contains(where: CharacterSet.newlines.contains),
              !clientName.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              clientName.unicodeScalars.contains(where: Self.isDisplayCharacter),
              OAuthRedirect(redirectURI) != nil
        else { throw OAuthError.invalidRegistration }
        self.clientID = clientID
        self.clientName = clientName
        self.redirectURI = redirectURI
    }

    private enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case clientName = "client_name"
        case redirectURIs = "redirect_uris"
        case tokenEndpointAuthMethod = "token_endpoint_auth_method"
        case grantTypes = "grant_types"
        case responseTypes = "response_types"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(clientID, forKey: .clientID)
        try container.encode(clientName, forKey: .clientName)
        try container.encode([redirectURI], forKey: .redirectURIs)
        try container.encode(OAuthClientAuthentication.none.method, forKey: .tokenEndpointAuthMethod)
        try container.encode(["authorization_code", "refresh_token"], forKey: .grantTypes)
        try container.encode(["code"], forKey: .responseTypes)
    }

    private static func isDotSegment(_ segment: Substring) -> Bool {
        let decodedDots = segment.replacingOccurrences(of: "%2e", with: ".", options: .caseInsensitive)
        return decodedDots == "." || decodedDots == ".."
    }

    private static func isDisplayCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber,
             .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation,
             .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
            true
        default:
            false
        }
    }
}
