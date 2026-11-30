/// An RFC 6750 bearer token. Use `withValue` only when passing it to a verifier or transport.
public struct BearerCredential: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let value: String

    public init(_ value: String) throws {
        let token = value.utf8.prefix(while: { byte in
            switch byte {
            case 48...57, 65...90, 97...122, 45, 46, 95, 126, 43, 47: true
            default: false
            }
        })
        guard !token.isEmpty, value.utf8.dropFirst(token.count).allSatisfy({ $0 == 61 }) else {
            throw InvalidResourceAuthorization.invalidCredential
        }
        self.value = value
    }

    public func withValue<T>(_ body: (String) throws -> T) rethrows -> T {
        try body(value)
    }

    public var description: String { "BearerCredential(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

package enum InvalidResourceAuthorization: Error {
    case invalidCredential
    case invalidPrincipal
    case invalidAccess
    case invalidConfiguration
}

/// A stable identity established by an HTTP resource verifier.
public struct VerifiedPrincipal: Sendable, Hashable {
    public let verifierNamespace: String
    public let issuer: String
    public let resource: String
    public let tenant: String?
    public let subject: String

    public init(verifierNamespace: String, issuer: String, resource: String, tenant: String?, subject: String) throws {
        guard !verifierNamespace.isEmpty, !issuer.isEmpty, !resource.isEmpty, !subject.isEmpty,
              tenant?.isEmpty != true else { throw InvalidResourceAuthorization.invalidPrincipal }
        self.verifierNamespace = verifierNamespace
        self.issuer = issuer
        self.resource = resource
        self.tenant = tenant
        self.subject = subject
    }

    private var identity: [ExactString?] {
        [ExactString(verifierNamespace), ExactString(issuer), ExactString(resource), tenant.map(ExactString.init), ExactString(subject)]
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }

    public func hash(into hasher: inout Hasher) { hasher.combine(identity) }
}

/// Verified access attached to a single handler invocation.
public struct RequestAccessContext: Sendable {
    public let principal: VerifiedPrincipal
    public let grantedScopes: Set<String>
    public let claims: JSONValue?

    package init(principal: VerifiedPrincipal, grantedScopes: Set<String>, claims: JSONValue?) {
        self.principal = principal
        self.grantedScopes = grantedScopes
        self.claims = claims
    }
}
