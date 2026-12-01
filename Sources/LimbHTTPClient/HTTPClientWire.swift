import AsyncHTTPClient
import Foundation
import LimbClient
import LimbCore
import NIOCore
import NIOHTTP1
import Synchronization

struct HTTPClientConfiguration: Sendable {
    let url: String
    let serverIdentity: String
    let maxPending: Int
    let maxFrameBytes: Int
    let bytes: HTTPBufferBudget
    let backgroundBytes: HTTPBufferBudget
    let reverseReplayBytes: HTTPBufferBudget
    let timeout: Duration
    let identity: JSONValue
    let clientInfo: Implementation
    let legacyOffer: RevisionProfile?
    var legacyProfile: RevisionProfile?
    let bearerToken: String?
    let authorizationCoordinator: HTTPAuthorizationCoordinator?
    let authorizationProfile: OAuthProfile
    var authorizationPhase: AuthorizationPhase = .bootstrap
    let inputHandlers: ClientInputHandlers?

    init(endpoint: HTTPServerEndpoint, options: HTTPClientOptions) throws {
        let url = endpoint.url
        guard url.baseURL == nil, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host(percentEncoded: false), !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil,
              url.port.map({ (1...65_535).contains($0) }) ?? true else {
            throw HTTPClientConnectionError.invalidEndpoint
        }
        let legacyOffer = options.legacyVersion.flatMap { RevisionProfile.profile(for: $0) }
        guard options.timeout > .zero, options.timeout <= .seconds(Int32.max),
              options.maxPending > 0, options.maxPending <= Int.max / 2,
              options.maxFrameBytes > 0, options.maxBufferedBytes > 0, options.inputHandlers?.hasValidLimits != false,
              options.legacyVersion == nil || legacyOffer?.era == .legacy,
              !options.negotiateLegacy || options.legacyVersion == nil,
              !options.clientInfo.name.isEmpty, !options.clientInfo.version.isEmpty else {
            throw HTTPClientConnectionError.invalidOptions
        }
        guard options.bearerToken == nil || options.authorizationCoordinator == nil else { throw HTTPClientConnectionError.invalidOptions }
        let selectedProfile = OAuthProfile(rawValue: options.legacyVersion?.rawValue ?? "2026-07-28")!
        if let coordinator = options.authorizationCoordinator {
            guard coordinator.binding.endpoint == url.absoluteString else { throw HTTPAuthorizationError.bindingMismatch }
            guard (options.authorizationProfile ?? coordinator.binding.profile) == selectedProfile, coordinator.binding.profile == selectedProfile else { throw HTTPAuthorizationError.profileMismatch }
        }
        if let token = options.bearerToken {
            let literalHost = url.host(percentEncoded: true)
            guard scheme == "https" || literalHost == "127.0.0.1" || literalHost == "::1" || literalHost == "[::1]",
                  !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw HTTPClientConnectionError.invalidOptions
            }
        }
        self.url = url.absoluteString
        var visibleURL = URLComponents(url: url, resolvingAgainstBaseURL: false)
        visibleURL?.percentEncodedQuery = nil
        self.serverIdentity = visibleURL?.string ?? "\(scheme)://\(host)"
        maxPending = options.maxPending
        maxFrameBytes = options.maxFrameBytes
        bytes = HTTPBufferBudget(limit: options.maxBufferedBytes)
        backgroundBytes = HTTPBufferBudget(limit: options.maxBufferedBytes)
        reverseReplayBytes = HTTPBufferBudget(limit: options.maxBufferedBytes)
        timeout = options.timeout
        bearerToken = options.bearerToken
        authorizationCoordinator = options.authorizationCoordinator
        authorizationProfile = options.authorizationProfile ?? selectedProfile
        inputHandlers = options.inputHandlers
        clientInfo = options.clientInfo
        self.legacyOffer = legacyOffer
        identity = try Self.identity(for: options.clientInfo, profile: .r2026_07_28)
    }

    static func identity(for info: Implementation, profile: RevisionProfile) throws -> JSONValue {
        var identity = JSONWriter()
        info.encode(to: &identity, profile: profile)
        let bytes = identity.bytes[...]
        return try JSON.parseStrict(bytes.span)
    }

    func prepare(
        id: RequestID, method: String, params: JSONObject, toolHeaders: HTTPHeaders = [:]
    ) throws -> HTTPClientRequest {
        let profile = ProtocolVersion.v2026_07_28.rawValue
        var params = params
        var meta = params["_meta"]?.objectValue ?? [:]
        meta[MetaKey.protocolVersion] = .string(profile)
        meta[MetaKey.clientInfo] = identity
        if meta[MetaKey.clientCapabilities] == nil { meta[MetaKey.clientCapabilities] = .object([:]) }
        params["_meta"] = .object(meta)

        var headers = postHeaders
        headers.add(name: "MCP-Protocol-Version", value: profile)
        headers.add(name: "Mcp-Method", value: method)
        let name: String? =
            switch method {
            case "tools/call", "prompts/get": "name"
            case "resources/read": "uri"
            default: nil
            }
        if let name {
            guard let value = params[name]?.stringValue else {
                throw HTTPExchangeFailure.preparation(.invalidHeaderValue)
            }
            headers.add(name: "Mcp-Name", value: encodeHTTPText(value))
        }
        headers.add(contentsOf: toolHeaders)

        return try prepare(
            method: .POST, headers: headers, payload: Frame.request(id: id, method: method) { $0.write(params) })
    }

    var authorizationHeaders: HTTPHeaders {
        if let bearerToken { return ["Authorization": "Bearer " + bearerToken] }
        return [:]
    }

    var postHeaders: HTTPHeaders {
        var headers = authorizationHeaders
        headers.add(name: "Content-Type", value: "application/json")
        headers.add(name: "Accept", value: "application/json, text/event-stream")
        return headers
    }

    func prepare(method: HTTPMethod, headers: HTTPHeaders, payload: [UInt8]) throws -> HTTPClientRequest {
        guard payload.count <= maxFrameBytes else {
            throw HTTPExchangeFailure.requestTooLarge(payload.count, maxFrameBytes)
        }
        var headers = headers
        // Preserve the known length even when a caller replaces the body with a stream.
        headers.replaceOrAdd(name: "Content-Length", value: String(payload.count))
        try validateHead(headers)

        var request = HTTPClientRequest(url: url)
        request.method = method
        request.headers = headers
        if !payload.isEmpty { request.body = .bytes(payload) }
        return request
    }

    private func validateHead(_ headers: HTTPHeaders) throws {
        var accounted = headers
        let components = URLComponents(string: url)
        if !accounted.contains(name: "Host") {
            let host = components?.percentEncodedHost ?? ""
            let port = components?.port.map { ":" + String($0) } ?? ""
            accounted.add(name: "Host", value: host + port)
        }
        guard HTTPHead.fits(accounted) else { throw HTTPExchangeFailure.preparation(.headersTooLarge) }
    }

    func discover(
        in pool: HTTPPool, until deadline: ContinuousClock.Instant, allowingLegacy: Bool
    ) async throws -> HTTPDiscovery? {
        do {
            var terminal = try await discoveryPost(
                id: "limb-http-discovery", in: pool, until: deadline, inspectBadRequest: allowingLegacy)
            if case .reply(.failure(let error), status: 400, correlated: true) = terminal,
               Self.canRetryDiscovery(after: error) {
                terminal = try await discoveryPost(
                    id: "limb-http-discovery-retry", in: pool, until: deadline, inspectBadRequest: allowingLegacy)
            } else if terminal == nil {
                return nil
            }
            switch terminal {
            case .reply(let result, _, _): return try HTTPDiscovery(result.get())
            case .subscriptionEnded: throw HTTPClientConnectionError.invalidDiscovery
            case .rejected(let status): throw ClientError.httpRejected(status: status, delivery: .unknown)
            case .authorization(let status, let challenges):
                throw ClientError.httpAuthorizationRejected(status: status, challenges: challenges, delivery: .unknown)
            case nil: throw ClientError.httpRejected(status: 400, delivery: .unknown)
            }
        } catch let failure as HTTPExchangeFailure {
            switch failure {
            case .protocolViolation: throw HTTPClientConnectionError.invalidDiscovery
            case .lost: throw ClientError.exchangeLost(.unknown)
            case .preparation(let reason): throw ClientError.httpPreparationFailed(reason: reason, delivery: .notSent)
            case .requestTooLarge(let size, let limit): throw ClientError.requestTooLarge(bytes: size, limit: limit)
            case .authorization(let status, let challenges):
                throw ClientError.httpAuthorizationRejected(
                    status: status, challenges: challenges, delivery: .unknown)
            }
        }
    }

    private func discoveryPost(
        id: RequestID, in pool: HTTPPool, until deadline: ContinuousClock.Instant, inspectBadRequest: Bool
    ) async throws -> HTTPTerminal? {
        try Task.checkCancellation()
        let request = try prepare(id: id, method: "server/discover", params: [:])
        guard inspectBadRequest else {
            return try await post(request, id: id, in: pool, until: deadline).terminal
        }

        let response: HTTPClientResponse
        do {
            response = try await execute(request, in: pool, until: deadline)
        } catch let failure as HTTPExchangeFailure {
            throw failure
        } catch let error as HTTPAuthorizationFailure {
            throw error
        } catch let error as HTTPAuthorizationError {
            throw error
        } catch {
            throw HTTPExchangeFailure.lost
        }
        try Task.checkCancellation()
        guard response.status.code == 400 else { return try await decodePost(response, id: id).terminal }
        return try await inspectDiscoveryRejection(response, id: id)
    }

    /// A complete 400 may permit initialize, but ambiguous modern evidence never does.
    @concurrent
    private func inspectDiscoveryRejection(_ response: HTTPClientResponse, id: RequestID) async throws -> HTTPTerminal? {
        let headers = response.headers
        guard HTTPHead.fits(headers) else { throw HTTPExchangeFailure.protocolViolation }
        let encodings = headers["Content-Encoding"].map(Self.normalizedCoding)
        let transfers = headers["Transfer-Encoding"].map(Self.normalizedCoding)
        guard encodings.isEmpty || encodings == ["identity"],
              transfers.isEmpty || transfers == ["chunked"] else {
            throw HTTPExchangeFailure.protocolViolation
        }
        let lengths = headers["Content-Length"]
        var length: Int?
        if let declared = lengths.first {
            let field = declared.trimmingCharacters(in: .whitespaces)
            guard lengths.count == 1, transfers.isEmpty, !field.isEmpty,
                  field.utf8.allSatisfy({ (48...57).contains($0) }),
                  let parsed = Int(field), parsed <= maxFrameBytes else {
                throw HTTPExchangeFailure.protocolViolation
            }
            length = parsed
        }

        var payload: [UInt8] = []
        defer { bytes.release(payload.count) }
        try await readPostPayload(response.body, into: &payload)
        guard length == nil || length == payload.count else { throw HTTPExchangeFailure.lost }
        let frame = payload[...]
        let value: JSONValue
        do {
            value = try JSON.parseStrict(frame.span)
        } catch {
            switch error.kind {
            case .duplicateKey, .depthLimitExceeded, .nodeLimitExceeded:
                // A parser cannot safely establish which error a duplicated or
                // over-budget document declares.
                throw HTTPExchangeFailure.protocolViolation
            case .trailingData:
                // A complete JSON prefix can still identify a malformed modern response.
                let prefixBytes = frame[..<error.offset]
                if let prefix = try? JSON.parseStrict(prefixBytes.span),
                   Self.hasDiscoveryErrorCode(prefix) {
                    throw HTTPExchangeFailure.protocolViolation
                }
            default:
                break
            }
            return nil
        }

        guard Self.hasDiscoveryErrorCode(value) else { return nil }
        guard case .response(let wireID, .failure(let error)) = try? ClientMessage.classify(value),
              wireID == id,
              error.code != MCPError.Code.unsupportedProtocolVersion || Self.discoveryVersions(error) != nil else {
            throw HTTPExchangeFailure.protocolViolation
        }
        return .reply(.failure(error), status: 400, correlated: true)
    }

    private static func normalizedCoding(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet(charactersIn: " \t")).lowercased()
    }

    private static func hasDiscoveryErrorCode(_ value: JSONValue) -> Bool {
        if let entries = value.arrayValue { return entries.contains(where: hasDiscoveryErrorCode) }
        guard let code = value["error"]?["code"] else { return false }
        let number = code.intValue ?? code.stringValue.flatMap(Int.init)
        return number == MCPError.Code.headerMismatch || number == MCPError.Code.missingRequiredClientCapability
            || number == MCPError.Code.unsupportedProtocolVersion
    }

    private static func canRetryDiscovery(after error: MCPError) -> Bool {
        discoveryVersions(error)?.contains(.string(ProtocolVersion.v2026_07_28.rawValue)) == true
    }

    private static func discoveryVersions(_ error: MCPError) -> [JSONValue]? {
        guard error.code == MCPError.Code.unsupportedProtocolVersion,
              error.data?["requested"]?.stringValue == ProtocolVersion.v2026_07_28.rawValue,
              let supported = error.data?["supported"]?.arrayValue, !supported.isEmpty,
              supported.allSatisfy(Self.isVersionIdentifier) else { return nil }
        return supported
    }

    private static func isVersionIdentifier(_ value: JSONValue) -> Bool {
        guard let bytes = value.stringValue?.utf8, bytes.count == 10 else { return false }
        return bytes.enumerated().allSatisfy { offset, byte in
            offset == 4 || offset == 7 ? byte == 45 : (48...57).contains(byte)
        }
    }
}

enum HTTPExchangeFailure: Error {
    case protocolViolation
    case lost
    case preparation(ClientHTTPPreparationError)
    case requestTooLarge(Int, Int)
    case authorization(Int, [String])
}

enum HTTPTerminal: Sendable {
    case subscriptionEnded
    case reply(Result<JSONValue, MCPError>, status: Int, correlated: Bool)
    case rejected(Int)
    case authorization(Int, [String])
}

struct HTTPPostResult: Sendable {
    let terminal: HTTPTerminal
    let wireBytes: Int
    let receivedAt: ContinuousClock.Instant?

    init(terminal: HTTPTerminal, wireBytes: Int, receivedAt: ContinuousClock.Instant? = nil) {
        self.terminal = terminal
        self.wireBytes = wireBytes
        self.receivedAt = receivedAt
    }
}

enum HTTPHead {
    static func fits(_ headers: HTTPHeaders) -> Bool {
        var bytes = 0
        var fields = 0
        for (name, value) in headers {
            fields += 1
            bytes += name.utf8.count + value.utf8.count + 4
            if fields > 128 || bytes > 64 * 1024 { return false }
        }
        return true
    }

    enum Media {
        case json, events

        private static let ows = CharacterSet(charactersIn: " \t")

        init?(_ headers: HTTPHeaders) {
            let types = headers["Content-Type"]
            let encodings = headers["Content-Encoding"]
            guard types.count == 1,
                  encodings.isEmpty || (encodings.count == 1 && encodings[0].trimmingCharacters(in: Self.ows).lowercased() == "identity")
            else { return nil }
            let parts = types[0].split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            guard let media = parts.first else { return nil }
            if parts.count == 2, !Self.validParameters(parts[1]) { return nil }
            let type = media.trimmingCharacters(in: Self.ows).lowercased()
            switch type {
            case "application/json": self = .json
            case "text/event-stream": self = .events
            default: return nil
            }
        }

        private static func validParameters(_ text: Substring) -> Bool {
            var bytes = Array(text.utf8)[...]

            func consumeOWS() {
                while bytes.first == 32 || bytes.first == 9 { bytes.removeFirst() }
            }

            func consumeToken() -> Bool {
                let count = bytes.prefix { byte in
                    (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                        || "!#$%&'*+-.^_`|~".utf8.contains(byte)
                }.count
                bytes = bytes.dropFirst(count)
                return count > 0
            }

            func consumeQuotedString() -> Bool {
                bytes.removeFirst()
                while let byte = bytes.popFirst() {
                    if byte == 34 { return true }
                    let literal = byte == 92 ? bytes.popFirst() : byte
                    guard let literal, literal == 9 || literal >= 32 && literal != 127 else { return false }
                }
                return false
            }

            // Each semicolon can introduce an empty parameter. A present parameter
            // requires an equals sign directly between its name and value (RFC 9110).
            repeat {
                consumeOWS()
                if bytes.isEmpty { return true }
                if bytes.first == 59 { continue }
                guard consumeToken(), bytes.popFirst() == 61 else { return false }
                guard bytes.first == 34 ? consumeQuotedString() : consumeToken() else { return false }
                consumeOWS()
                if bytes.isEmpty { return true }
            } while bytes.popFirst() == 59
            return false
        }
    }
}

func encodeHTTPText(_ text: String) -> String {
    let ascii = text.utf8.allSatisfy { (32...126).contains($0) }
    let sentinel = text.hasPrefix("=?base64?") && text.hasSuffix("?=")
    if ascii && !sentinel && text.utf8.first != 32 && text.utf8.last != 32 { return text }
    return "=?base64?" + Base64.encode(Array(text.utf8)) + "?="
}

final class HTTPBufferBudget: Sendable {
    private let limit: Int
    private let used = Mutex(0)

    init(limit: Int) { self.limit = limit }

    func reserve(_ bytes: Int) throws(HTTPExchangeFailure) {
        try replace(0, with: bytes)
    }

    /// Change a reservation without releasing capacity for another reader to claim.
    func replace(_ reserved: Int, with bytes: Int) throws(HTTPExchangeFailure) {
        try used.withLock { used throws(HTTPExchangeFailure) in
            let other = used - reserved
            guard bytes <= limit - other else { throw .protocolViolation }
            used = other + bytes
        }
    }

    func release(_ bytes: Int) {
        used.withLock { $0 -= bytes }
    }
}

extension HTTPClientConfiguration {
    func post(
        _ request: HTTPClientRequest, id: RequestID, in pool: HTTPPool,
        until deadline: ContinuousClock.Instant, events: HTTPPostEvents = .none, byteLimit: Int? = nil,
        admission: (@Sendable () throws -> Void)? = nil
    ) async throws -> HTTPPostResult {
        try Task.checkCancellation()
        let response: HTTPClientResponse
        do {
            response = try await execute(request, in: pool, until: deadline, admission: admission)
        } catch let failure as HTTPExchangeFailure {
            throw failure
        } catch let error as HTTPAuthorizationFailure {
            throw error
        } catch let error as HTTPAuthorizationError {
            throw error
        } catch {
            throw HTTPExchangeFailure.lost
        }
        try Task.checkCancellation()
        return try await decodePost(response, id: id, events: events, byteLimit: byteLimit)
    }

    func execute(
        _ request: HTTPClientRequest, in pool: HTTPPool, until deadline: ContinuousClock.Instant,
        admission: (@Sendable () throws -> Void)? = nil
    ) async throws -> HTTPClientResponse {
        try Task.checkCancellation()
        var request = request
        var authorizationAdmission: (generation: UInt64, grantRevision: UInt64)?
        if let coordinator = authorizationCoordinator {
            let (credential, generation, grantRevision) = try await coordinator.admit(url: request.url, profile: authorizationProfile, deadline: deadline)
            request.headers.remove(name: "Authorization")
            if let credential { credential.withValue { request.headers.add(name: "Authorization", value: "Bearer " + $0) } }
            try validateHead(request.headers)
            try await coordinator.validateSend(url: request.url, generation: generation, grantRevision: grantRevision, deadline: deadline, admission: admission)
            authorizationAdmission = (generation, grantRevision)
        } else {
            try validateHead(request.headers)
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw HTTPExchangeFailure.lost }
            try admission?()
        }
        let now = ContinuousClock.now
        guard now < deadline else { throw HTTPExchangeFailure.lost }
        let remaining = now.duration(to: deadline).components
        let seconds = min(remaining.seconds, Int64(Int32.max))
        let nanoseconds = max(1, seconds * 1_000_000_000 + remaining.attoseconds / 1_000_000_000)
        do {
            let response = try await pool.client.execute(request, timeout: .nanoseconds(nanoseconds))
            if let coordinator = authorizationCoordinator, let admission = authorizationAdmission,
               response.status.code == 401 || response.status.code == 403, HTTPHead.fits(response.headers) {
                throw await coordinator.failure(status: Int(response.status.code), headers: response.headers["WWW-Authenticate"], generation: admission.generation, grantRevision: admission.grantRevision, phase: authorizationPhase)
            }
            return response
        } catch let parserError as HTTPParserError {
            switch parserError {
            case .invalidEOFState, .closedConnection: throw HTTPExchangeFailure.lost
            default: throw HTTPExchangeFailure.protocolViolation
            }
        }
    }

    @concurrent
    func decodePost(
        _ response: HTTPClientResponse, id: RequestID, events: HTTPPostEvents = .none,
        byteLimit: Int? = nil, unary: Bool = false, acceptsBatch: Bool = false
    ) async throws -> HTTPPostResult {
        let status = Int(response.status.code)
        guard HTTPHead.fits(response.headers) else {
            if (200...299).contains(status) { throw HTTPExchangeFailure.protocolViolation }
            return HTTPPostResult(terminal: .rejected(status), wireBytes: 0)
        }
        if status == 401 || status == 403 {
            return HTTPPostResult(terminal: .authorization(status, response.headers["WWW-Authenticate"]), wireBytes: 0)
        }
        if status == 200 {
            switch HTTPHead.Media(response.headers) {
            case .events:
                guard !unary else { throw HTTPExchangeFailure.protocolViolation }
                return try await readEvents(response.body, id: id, events: events, byteLimit: byteLimit)
            case .json: break
            case nil: throw HTTPExchangeFailure.protocolViolation
            }
            let (message, size, receivedAt) = try await readJSON(
                response.body, byteLimit: byteLimit, emptyIsMalformed: unary, batchResponseID: acceptsBatch ? id : nil)
            switch message {
            case .response(let wireID, let result) where wireID == id:
                return HTTPPostResult(terminal: .reply(result, status: status, correlated: true), wireBytes: size, receivedAt: receivedAt)
            default: throw HTTPExchangeFailure.protocolViolation
            }
        }
        if (200...299).contains(status) { throw HTTPExchangeFailure.protocolViolation }
        if (400...499).contains(status), status != 429, HTTPHead.Media(response.headers) == .json {
            do {
                let (message, size, _) = try await readJSON(response.body, byteLimit: byteLimit)
                switch message {
                case .response(let wireID, .failure(let error)) where wireID == id:
                    return HTTPPostResult(terminal: .reply(.failure(error), status: status, correlated: true), wireBytes: size)
                case .uncorrelatedError(let error):
                    return HTTPPostResult(terminal: .reply(.failure(error), status: status, correlated: false), wireBytes: size)
                default: break
                }
            } catch HTTPExchangeFailure.preparation(.catalogLimit) {
                throw HTTPExchangeFailure.preparation(.catalogLimit)
            } catch {
                // A malformed or truncated body cannot replace the HTTP status.
            }
        }
        return HTTPPostResult(terminal: .rejected(status), wireBytes: 0)
    }

    private func readJSON(
        _ body: HTTPClientResponse.Body, byteLimit: Int?, emptyIsMalformed: Bool = false,
        batchResponseID: RequestID? = nil
    ) async throws -> (ClientMessage, Int, ContinuousClock.Instant?) {
        var payload: [UInt8] = []
        defer { bytes.release(payload.count) }
        try await readPostPayload(body, into: &payload, byteLimit: byteLimit)
        let receivedAt = byteLimit == nil ? nil : ContinuousClock.now
        guard !payload.isEmpty else { throw emptyIsMalformed ? HTTPExchangeFailure.protocolViolation : .lost }
        let frame = payload[...]
        do {
            if let batchResponseID {
                let messages = try Self.decodeLegacyFrame(frame.span, acceptsBatch: true, responseID: batchResponseID)
                guard messages.count == 1, case .response = messages[0] else {
                    throw HTTPExchangeFailure.protocolViolation
                }
                return (messages[0], payload.count, receivedAt)
            }
            return (try ClientMessage.decode(frame.span), payload.count, receivedAt)
        } catch {
            throw HTTPExchangeFailure.protocolViolation
        }
    }

    private func readPostPayload(
        _ body: HTTPClientResponse.Body, into payload: inout [UInt8], byteLimit: Int? = nil
    ) async throws {
        do {
            for try await buffer in body {
                try Task.checkCancellation()
                let count = buffer.readableBytes
                if let byteLimit, count > byteLimit - payload.count {
                    throw HTTPExchangeFailure.preparation(.catalogLimit)
                }
                guard count <= maxFrameBytes - payload.count else { throw HTTPExchangeFailure.protocolViolation }
                try bytes.reserve(count)
                payload.append(contentsOf: buffer.readableBytesView)
            }
        } catch let failure as HTTPExchangeFailure {
            throw failure
        } catch let error as HTTPAuthorizationFailure {
            throw error
        } catch let error as HTTPAuthorizationError {
            throw error
        } catch {
            throw HTTPExchangeFailure.lost
        }
    }
}
