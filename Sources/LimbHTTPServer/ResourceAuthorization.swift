public import Foundation
public import LimbCore
import NIOCore
import LimbServer
import NIOHTTP1
import Synchronization

public struct ResourceVerificationContext: Sendable {
    public let expectedResource: String
    public let revisionHint: ProtocolVersion?
}

public struct VerifiedAccess: Sendable {
    public let issuer: String
    public let audiences: Set<String>
    public let expiresAt: Date
    public let principal: VerifiedPrincipal
    public let scopes: Set<String>
    public let claims: JSONValue?

    public init(
        issuer: String, audiences: Set<String>, expiresAt: Date,
        principal: VerifiedPrincipal, scopes: Set<String>, claims: JSONValue?
    ) throws {
        guard !issuer.isEmpty, issuer.isBytewiseEqual(to: principal.issuer),
              !audiences.isEmpty, audiences.allSatisfy({ !$0.isEmpty }),
              expiresAt.timeIntervalSinceReferenceDate.isFinite,
              scopes.allSatisfy(isOAuthScope), Self.claimsFit(claims)
        else { throw InvalidResourceAuthorization.invalidAccess }
        self.issuer = issuer
        self.audiences = audiences
        self.expiresAt = expiresAt
        self.principal = principal
        self.scopes = scopes
        self.claims = claims
    }

    private static func claimsFit(_ claims: JSONValue?) -> Bool {
        var remaining = 16 * 1024
        func visit(_ value: JSONValue, depth: Int) -> Bool {
            remaining -= 1
            guard remaining >= 0, depth <= 32 else { return false }
            switch value {
            case .null, .bool: break
            case .number(let number): remaining -= number.description.utf8.count
            case .string(let text): remaining -= text.utf8.count
            case .array(let values):
                return values.allSatisfy { visit($0, depth: depth + 1) }
            case .object(let object):
                return object.allSatisfy { name, entry in
                    remaining -= name.utf8.count
                    return visit(entry, depth: depth + 1)
                }
            }
            return remaining >= 0
        }
        return claims.map { visit($0, depth: 0) } ?? true
    }

    var requestContext: RequestAccessContext {
        RequestAccessContext(principal: principal, grantedScopes: scopes, claims: claims)
    }
}

public protocol HTTPResourceVerifier: Sendable {
    func verify(_ credential: BearerCredential, context: ResourceVerificationContext) async throws -> VerificationResult
}

public enum VerificationResult: Sendable {
    case valid(VerifiedAccess)
    case invalidToken
}

public protocol MCPOperationPolicy: Sendable {
    func authorize(_ operation: VerifiedOperation, access: VerifiedAccess) async throws -> OperationDecision
    func authorizeTransport(_ action: VerifiedTransportAction, access: VerifiedAccess) async throws -> OperationDecision
}

public enum OperationDecision: Sendable {
    case allow
    case insufficientScope(required: Set<String>)
    case deny
}

public struct VerifiedOperation: Sendable {
    let snapshot: OperationSnapshot

    public var method: String { snapshot.method }
    public var resolvedNameOrURI: String? { snapshot.resolvedNameOrURI }
    public var arguments: JSONValue? { snapshot.arguments }
    public var isNotification: Bool { snapshot.isNotification }
}

public struct VerifiedTransportAction: Sendable {
    public enum Kind: Sendable { case openStream, resume, deleteSession, reverseReply }
    public let kind: Kind
    public let originatingOperation: VerifiedOperation?
    public let originatingTransportKind: Kind?
}

public struct ProtectedResourcePublication: Sendable {
    public let resourceIdentifier: String
    public let authorizationServers: [String]
    public let challengeMetadataURL: String?

    let wellKnownPath: String
    let wellKnownURL: String

    public init(
        resourceIdentifier: String, authorizationServers: [String], challengeMetadataURL: String? = nil
    ) throws {
        guard let resource = AuthorizationURL(resourceIdentifier, allowsLoopbackHTTP: true),
              !authorizationServers.isEmpty,
              authorizationServers.allSatisfy({ AuthorizationURL($0) != nil }),
              challengeMetadataURL.map({ AuthorizationURL($0, allowsLoopbackHTTP: true, allowsQuery: true) != nil }) != false
        else { throw InvalidResourceAuthorization.invalidConfiguration }
        self.resourceIdentifier = resourceIdentifier
        self.authorizationServers = authorizationServers
        self.challengeMetadataURL = challengeMetadataURL
        wellKnownPath = "/.well-known/oauth-protected-resource" + (resource.path == "/" ? "" : resource.path)
        wellKnownURL = resource.origin + wellKnownPath
    }
}

public struct ResourceAuthorizationConfiguration: Sendable {
    let resource: String
    let publication: ProtectedResourcePublication?
    let verifier: any HTTPResourceVerifier
    let policy: any MCPOperationPolicy
    let maxConcurrentAdmissions: Int
    let admissionTimeout: Duration

    public init(
        resource: String, publication: ProtectedResourcePublication?,
        verifier: any HTTPResourceVerifier, policy: any MCPOperationPolicy,
        maxConcurrentAdmissions: Int, admissionTimeout: Duration
    ) throws {
        guard AuthorizationURL(resource, allowsLoopbackHTTP: true) != nil,
              publication.map({ $0.resourceIdentifier.isBytewiseEqual(to: resource) }) != false,
              maxConcurrentAdmissions > 0, admissionTimeout > .zero
        else { throw InvalidResourceAuthorization.invalidConfiguration }
        self.resource = resource
        self.publication = publication
        self.verifier = verifier
        self.policy = policy
        self.maxConcurrentAdmissions = maxConcurrentAdmissions
        self.admissionTimeout = admissionTimeout
    }

    func isValid(path: String, versions: [ProtocolVersion]) -> Bool {
        if let publication {
            return !publication.wellKnownPath.isBytewiseEqual(to: path)
        }
        return versions.allSatisfy { $0 == .v2025_03_26 }
    }
}

private struct AuthorizationURL {
    let origin: String
    let path: String

    init?(_ text: String, allowsLoopbackHTTP: Bool = false, allowsQuery: Bool = false) {
        guard text.utf8.allSatisfy({ (33...126).contains($0) }),
              let components = URLComponents(string: text),
              let host = components.host, !host.isEmpty, let scheme = components.scheme?.lowercased(),
              scheme == "https" || allowsLoopbackHTTP && scheme == "http" && (host == "127.0.0.1" || host == "[::1]"),
              components.user == nil, components.password == nil, components.fragment == nil,
              allowsQuery || components.query == nil,
              components.port.map({ (1...65535).contains($0) }) != false,
              let separator = text.range(of: "://")
        else { return nil }
        let authorityAndPath = text[separator.upperBound...]
        let endOfAuthority = authorityAndPath.firstIndex(where: { $0 == "/" || $0 == "?" }) ?? text.endIndex
        let endOfPath = text[endOfAuthority...].firstIndex(of: "?") ?? text.endIndex
        let rawPath = String(text[endOfAuthority..<endOfPath])
        guard rawPath == components.percentEncodedPath,
              rawPath.isEmpty || HTTPRequestTarget.validEndpoint(rawPath)
        else { return nil }
        origin = String(text[..<endOfAuthority])
        path = rawPath
    }
}

private func isOAuthScope(_ scope: String) -> Bool {
    !scope.isEmpty && scope.utf8.allSatisfy { $0 == 33 || (35...91).contains($0) || (93...126).contains($0) }
}

final class AuthorizedRequest: Sendable {
    let access: VerifiedAccess
    let deadline: ContinuousClock.Instant
    private let expired = Atomic(false)

    init(access: VerifiedAccess, now: Date = Date(), clock: ContinuousClock = .init()) {
        self.access = access
        let remaining = access.expiresAt.timeIntervalSince(now)
        // Clamping also avoids overflow when a verifier returns a distant expiry.
        deadline = clock.now + .seconds(max(0, min(remaining, 1_000_000_000)))
    }

    var isCurrent: Bool {
        guard !expired.load(ordering: .acquiring) else { return false }
        if ContinuousClock.now >= deadline || Date() >= access.expiresAt {
            expired.store(true, ordering: .releasing)
            return false
        }
        return !expired.load(ordering: .acquiring)
    }
}

enum AuthorizationFailure: Error {
    case absent
    case malformed
    case invalidToken
    case insufficientScope(Set<String>)
    case denied
    case unavailable
}

final class ResourceAuthorization: Sendable {
    private let configuration: ResourceAuthorizationConfiguration
    private let activeCalls = Mutex(0)

    init(_ configuration: ResourceAuthorizationConfiguration) {
        self.configuration = configuration
    }

    func deadline() -> ContinuousClock.Instant { .now + configuration.admissionTimeout }

    func verify(_ headers: HTTPHeaders, deadline: ContinuousClock.Instant) async throws -> AuthorizedRequest {
        let values = headers["authorization"]
        guard !values.isEmpty else { throw AuthorizationFailure.absent }
        guard values.count == 1, let field = values.first else { throw AuthorizationFailure.malformed }
        let schemeEnd = field.firstIndex(where: { $0 == " " || $0 == "\t" }) ?? field.endIndex
        guard field[..<schemeEnd].lowercased() == "bearer" else { throw AuthorizationFailure.absent }
        guard schemeEnd < field.endIndex, field[schemeEnd] == " " else { throw AuthorizationFailure.malformed }
        let token = field[schemeEnd...].drop(while: { $0 == " " })
        guard let credential = try? BearerCredential(String(token)) else { throw AuthorizationFailure.malformed }

        let revisions = headers[LegacyHTTPRegistry.versionHeader]
        let context = ResourceVerificationContext(
            expectedResource: configuration.resource,
            revisionHint: revisions.count == 1 ? ProtocolVersion(rawValue: revisions[0]) : nil
        )
        let result = try await call(deadline: deadline) { [configuration] in
            try await configuration.verifier.verify(credential, context: context)
        }
        guard case .valid(let access) = result,
              access.issuer.isBytewiseEqual(to: access.principal.issuer),
              access.principal.resource.isBytewiseEqual(to: configuration.resource),
              access.audiences.contains(where: { $0.isBytewiseEqual(to: configuration.resource) })
        else { throw AuthorizationFailure.invalidToken }
        let request = AuthorizedRequest(access: access)
        guard request.isCurrent else { throw AuthorizationFailure.invalidToken }
        return request
    }

    func authorize(
        _ operations: [VerifiedOperation], request: AuthorizedRequest, deadline: ContinuousClock.Instant
    ) async throws {
        try check(request)
        let decisions = try await call(deadline: min(deadline, request.deadline)) { [configuration] in
            var decisions: [OperationDecision] = []
            for operation in operations {
                try Task.checkCancellation()
                decisions.append(try await configuration.policy.authorize(operation, access: request.access))
            }
            return decisions
        }
        try check(request)
        try validate(decisions)
    }

    func authorize(
        _ actions: [VerifiedTransportAction], request: AuthorizedRequest, deadline: ContinuousClock.Instant
    ) async throws {
        try check(request)
        let decisions = try await call(deadline: min(deadline, request.deadline)) { [configuration] in
            var decisions: [OperationDecision] = []
            for action in actions {
                try Task.checkCancellation()
                decisions.append(try await configuration.policy.authorizeTransport(action, access: request.access))
            }
            return decisions
        }
        try check(request)
        try validate(decisions)
    }

    private func check(_ request: AuthorizedRequest) throws {
        guard request.isCurrent else { throw AuthorizationFailure.invalidToken }
    }

    private func validate(_ decisions: [OperationDecision]) throws {
        var scopes: Set<String> = []
        for decision in decisions {
            switch decision {
            case .allow: break
            case .deny: throw AuthorizationFailure.denied
            case .insufficientScope(let required):
                guard !required.isEmpty, required.allSatisfy(isOAuthScope) else {
                    throw AuthorizationFailure.denied
                }
                scopes.formUnion(required)
            }
        }
        if !scopes.isEmpty {
            var remaining = 8 * 1024
            for scope in scopes {
                remaining -= scope.utf8.count + 1
                guard remaining >= 0 else { throw AuthorizationFailure.denied }
            }
            throw AuthorizationFailure.insufficientScope(scopes)
        }
    }

    private func call<Value: Sendable>(
        deadline: ContinuousClock.Instant, _ operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        guard !Task.isCancelled, .now < deadline,
              activeCalls.withLock({ count in
                  guard count < configuration.maxConcurrentAdmissions else { return false }
                  count += 1
                  return true
              })
        else { throw AuthorizationFailure.unavailable }

        // A timed out host callback keeps its slot until it returns. The HTTP
        // request stops waiting immediately, even if the host ignores cancellation.
        let (results, completion) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let worker = Task.detached { [self] in
            let value = !Task.isCancelled && .now < deadline ? try? await operation() : nil
            activeCalls.withLock { $0 -= 1 }
            if let value { completion.yield(value) }
            completion.finish()
        }
        let timer = Task.detached {
            do {
                try await ContinuousClock().sleep(until: deadline)
                completion.finish()
            } catch {}
        }
        defer { timer.cancel() }
        var pending = results.makeAsyncIterator()
        guard let value = await pending.next(), !Task.isCancelled, .now < deadline else {
            // Task.cancel runs host cancellation handlers synchronously. Keep
            // those off the HTTP caller and Swift cooperative executor; the
            // worker still owns its admission slot until the callback returns.
            DispatchQueue.global().async { worker.cancel() }
            throw AuthorizationFailure.unavailable
        }
        return value
    }

    func reply(_ error: any Error) -> HTTPReply {
        let failure = error as? AuthorizationFailure ?? .unavailable
        var parameters: [(String, String)] = []
        let status: HTTPResponseStatus
        switch failure {
        case .absent: status = .unauthorized
        case .malformed:
            status = .badRequest
            parameters.append(("error", "invalid_request"))
        case .invalidToken:
            status = .unauthorized
            parameters.append(("error", "invalid_token"))
        case .insufficientScope(let required):
            status = .forbidden
            parameters.append(("error", "insufficient_scope"))
            parameters.append(("scope", required.sorted().joined(separator: " ")))
        case .denied: status = .forbidden
        case .unavailable: return HTTPReply(.serviceUnavailable)
        }
        if let publication = configuration.publication {
            parameters.append(("resource_metadata", publication.challengeMetadataURL ?? publication.wellKnownURL))
        }
        let challenge = parameters.map { name, value in
            let escaped = value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            return name + "=\"" + escaped + "\""
        }.joined(separator: ", ")
        return HTTPReply(status, challenge: challenge.isEmpty ? "Bearer" : "Bearer " + challenge)
    }
}

extension ProtectedResourcePublication {
    var reply: HTTPReply {
        var writer = JSONWriter()
        writer.beginObject()
        writer.field("resource", resourceIdentifier)
        writer.field("authorization_servers", authorizationServers)
        writer.endObject()
        return HTTPReply(.ok, body: writer.bytes)
    }
}

struct OperationAdmission: Sendable {
    let authorizer: ResourceAuthorization
    let request: AuthorizedRequest
    let deadline: ContinuousClock.Instant
    let registry: RegistrySnapshot

    func authorize(_ operations: [VerifiedOperation]) async -> HTTPReply? {
        do {
            try await authorizer.authorize(operations, request: request, deadline: deadline)
            return nil
        } catch {
            return authorizer.reply(error)
        }
    }

    func authorize(_ actions: [VerifiedTransportAction]) async -> HTTPReply? {
        do {
            try await authorizer.authorize(actions, request: request, deadline: deadline)
            return nil
        } catch {
            return authorizer.reply(error)
        }
    }
}

extension VerifiedOperation {
    init(method: String, params: JSONObject, isNotification: Bool, registry: RegistrySnapshot? = nil) {
        self.init(snapshot: OperationSnapshot(method: method, params: params,
                                              isNotification: isNotification, registry: registry))
    }
}

extension VerifiedTransportAction {
    init(_ kind: Kind, originatingOperation: VerifiedOperation? = nil, originatingTransportKind: Kind? = nil) {
        self.init(kind: kind, originatingOperation: originatingOperation, originatingTransportKind: originatingTransportKind)
    }
}

final class OutputOrigin: Sendable {
    let principal: VerifiedPrincipal
    let generation: ObjectIdentifier?
    let operations: [VerifiedOperation]
    let transportKind: VerifiedTransportAction.Kind?
    let storageBytes: Int

    init(
        principal: VerifiedPrincipal, generation: ObjectIdentifier?, operations: [VerifiedOperation] = [],
        transportKind: VerifiedTransportAction.Kind? = nil
    ) {
        self.principal = principal
        self.generation = generation
        self.operations = operations
        self.transportKind = transportKind
        storageBytes = operations.reduce(256) { total, operation in
            total + operation.snapshot.storageBytes
        }
    }

    func authorize(_ authority: ResourceAuthorization, request: AuthorizedRequest, kind: VerifiedTransportAction.Kind?) async throws {
        guard principal == request.access.principal else { throw AuthorizationFailure.denied }
        let deadline = authority.deadline()
        if let transportKind {
            try await authority.authorize([.init(kind ?? transportKind, originatingTransportKind: transportKind)],
                                          request: request, deadline: deadline)
        } else if !operations.isEmpty {
            try await authority.authorize(operations, request: request, deadline: deadline)
        } else {
            throw AuthorizationFailure.denied
        }
    }
}
