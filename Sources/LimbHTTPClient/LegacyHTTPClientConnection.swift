import AsyncHTTPClient
import Foundation
import LimbClient
import LimbCore
import NIOCore
import NIOHTTP1

struct LegacyHTTPPeer: Sendable {
    let sessionID: String?
    let profile: RevisionProfile
    let info: Implementation
    let capabilities: JSONObject

    init(_ body: JSONValue, sessionID: String?, pinned: RevisionProfile? = nil) throws {
        guard let version = body["protocolVersion"]?.stringValue,
              let capabilities = body["capabilities"]?.objectValue,
              let server = body["serverInfo"],
              server["name"]?.stringValue != nil, server["version"]?.stringValue != nil else {
            throw HTTPExchangeFailure.protocolViolation
        }
        guard let profile = RevisionProfile.profile(for: ProtocolVersion(rawValue: version)), profile.hasInitialize,
              pinned == nil || pinned == profile else {
            throw HTTPClientConnectionError.unsupportedVersions([version])
        }
        try Self.validateCapabilities(capabilities, profile: profile)
        let identityFields = profile.implementationDetails ? ["title", "description", "websiteUrl"]
            : profile.structuredOutput ? ["title"] : []
        for key in identityFields {
            if let field = server[key], field.stringValue == nil { throw HTTPExchangeFailure.protocolViolation }
        }
        if let instructions = body["instructions"], instructions.stringValue == nil {
            throw HTTPExchangeFailure.protocolViolation
        }
        if let metadata = body["_meta"], metadata.objectValue == nil { throw HTTPExchangeFailure.protocolViolation }
        var info = Implementation(lenient: server)
        if profile.icons, let icons = server["icons"] {
            guard let entries = icons.arrayValue else { throw HTTPExchangeFailure.protocolViolation }
            do { info.icons = try entries.map { try Icon(wire: $0) } }
            catch { throw HTTPExchangeFailure.protocolViolation }
        }

        self.sessionID = sessionID
        self.profile = profile
        self.info = info
        self.capabilities = capabilities
    }

    private static func validateCapabilities(_ capabilities: JSONObject, profile: RevisionProfile) throws {
        for key in ["logging", "completions", "prompts", "resources", "tools", "experimental"] {
            guard let value = capabilities[key] else { continue }
            guard let capability = value.objectValue else { throw HTTPExchangeFailure.protocolViolation }
            if key == "experimental" {
                guard capability.allSatisfy({ $0.1.objectValue != nil }) else {
                    throw HTTPExchangeFailure.protocolViolation
                }
            }
            if ["prompts", "resources", "tools"].contains(key),
               let listChanged = capability["listChanged"], listChanged.boolValue == nil {
                throw HTTPExchangeFailure.protocolViolation
            }
            if key == "resources", let subscribe = capability["subscribe"], subscribe.boolValue == nil {
                throw HTTPExchangeFailure.protocolViolation
            }
        }

        if profile.version == .v2025_11_25, let tasks = capabilities["tasks"] {
            guard tasks.objectValue != nil,
                  tasks["list"].map({ $0.objectValue != nil }) != false,
                  tasks["cancel"].map({ $0.objectValue != nil }) != false,
                  tasks["requests"].map({ $0.objectValue != nil }) != false,
                  tasks["requests"]?["tools"].map({ $0.objectValue != nil }) != false,
                  tasks["requests"]?["tools"]?["call"].map({ $0.objectValue != nil }) != false else {
                throw HTTPExchangeFailure.protocolViolation
            }
        }
    }

    static func sessionID(in headers: HTTPHeaders) throws -> String? {
        let fields = headers["Mcp-Session-Id"]
        guard let field = fields.first else { return nil }
        let id = field.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        guard fields.count == 1, !id.isEmpty, id.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw HTTPExchangeFailure.protocolViolation
        }
        return id
    }
}

extension Client {
    static func connectLegacyHTTP(
        _ configuration: HTTPClientConfiguration, timeout: Duration, deadline: ContinuousClock.Instant,
        http1ConnectionInitializer: (@Sendable (any Channel) -> EventLoopFuture<Void>)?
    ) async throws -> Client {
        let quotas = ClientExecutionQuotas(limit: configuration.maxPending)
        let session = try await configuration.openLegacySession(
            until: deadline, quotas: quotas, floor: 0, http1ConnectionInitializer: http1ConnectionInitializer)
        // Recovery keeps the physical profile the client already accepted.
        let selected = RevisionProfile.profile(for: session.protocolVersion)!
        do {
            return try await withSessionRecovery(session, limit: configuration.maxPending, backoff: .zero) { floor in
                try await configuration.openLegacySession(
                    until: .now + timeout, quotas: quotas, floor: floor, requiredProfile: selected,
                    http1ConnectionInitializer: http1ConnectionInitializer)
            }
        } catch is CancellationError {
            throw ClientError.cancelled(.unknown)
        }
    }
}

private struct LegacyHTTPOpeningFailure: Error {
    let original: any Error
    let sessionID: String
    let profile: RevisionProfile
}

private enum LegacyHTTPAcknowledgement {
    case accepted
    case expired
}

extension HTTPClientConfiguration {
    func prepareLegacy(
        payload: [UInt8], sessionID: String?, bootstrap: Bool = false, closeConnection: Bool = false
    ) throws -> HTTPClientRequest {
        var headers = postHeaders
        if closeConnection { headers.add(name: "Connection", value: "close") }
        if !bootstrap { addLegacyHeaders(to: &headers, sessionID: sessionID) }
        return try prepare(method: .POST, headers: headers, payload: payload)
    }

    func addLegacyHeaders(to headers: inout HTTPHeaders, sessionID: String?) {
        if let profile = legacyProfile ?? legacyOffer, profile.version >= .v2025_06_18 {
            headers.add(name: "MCP-Protocol-Version", value: profile.version.rawValue)
        }
        if let sessionID { headers.add(name: "Mcp-Session-Id", value: sessionID) }
    }

    func deleteLegacySession(_ sessionID: String, in pool: HTTPPool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        var headers = authorizationHeaders
        addLegacyHeaders(to: &headers, sessionID: sessionID)
        guard let request = try? prepare(method: .DELETE, headers: headers, payload: []) else { return }
        _ = try? await execute(request, in: pool, until: deadline)
    }

    fileprivate func openLegacySession(
        until deadline: ContinuousClock.Instant, quotas: ClientExecutionQuotas, floor: Int,
        requiredProfile: RevisionProfile? = nil,
        http1ConnectionInitializer: (@Sendable (any Channel) -> EventLoopFuture<Void>)?
    ) async throws -> Client {
        let pool = HTTPPool(
            maxPending: maxPending, cleanupSlot: true, http1ConnectionInitializer: http1ConnectionInitializer)
        // AHC bounds the response head. Keep the same opening deadline during
        // body reads and the initialized POST, including a possible second bootstrap.
        let pinned = requiredProfile ?? legacyOffer
        let offer = pinned ?? .r2025_11_25
        let capabilities = inputHandlers?.legacyCapabilities(offer: offer, pinned: legacyOffer != nil) ?? [:]
        let opening = Task {
            try await negotiateLegacy(
                offer: offer, pinned: pinned, capabilities: capabilities, in: pool, until: deadline)
        }
        let timer = Task {
            do {
                try await ContinuousClock().sleep(until: deadline)
                opening.cancel()
            } catch {}
        }
        defer { timer.cancel() }
        do {
            let (peer, reverseLedger) = try await withTaskCancellationHandler {
                try await opening.value
            } onCancel: {
                opening.cancel()
            }
            var negotiated = self
            negotiated.legacyProfile = peer.profile
            let legacyInput = inputHandlers.map { handlers in
                ClientLegacyInput(
                    profile: peer.profile, serverIdentity: serverIdentity, serverInfo: peer.info, handlers: handlers,
                    capabilities: capabilities, timeout: timeout, maxPending: maxPending, maxIDBytes: maxFrameBytes,
                    executionQuotas: quotas)
            }
            let transport = LegacyHTTPClientTransport(
                configuration: negotiated, pool: pool, sessionID: peer.sessionID, legacyInput: legacyInput,
                reverseLedger: reverseLedger, http1ConnectionInitializer: http1ConnectionInitializer)
            guard !Task.isCancelled, ContinuousClock.now < deadline else {
                await transport.close()
                throw Task.isCancelled ? ClientError.cancelled(.unknown) : ClientError.timedOut(.unknown)
            }
            return Client(
                transport: transport, profile: peer.profile, routing: .legacySession, maxPending: maxPending,
                lastIssuedRequestID: floor, serverInfo: peer.info, serverCapabilities: peer.capabilities,
                serverIdentity: serverIdentity, legacyInput: legacyInput, executionQuotas: quotas)
        } catch {
            let openingFailure = error as? LegacyHTTPOpeningFailure
            let outcome = Self.legacyOpeningError(openingFailure?.original ?? error, until: deadline)
            timer.cancel()
            if let openingFailure {
                var cleanup = self
                cleanup.legacyProfile = openingFailure.profile
                await Task { [cleanup] in await cleanup.deleteLegacySession(openingFailure.sessionID, in: pool) }.value
            }
            await pool.beginShutdown().value
            if Task.isCancelled { throw ClientError.cancelled(.unknown) }
            throw outcome
        }
    }

    private func negotiateLegacy(
        offer: RevisionProfile, pinned: RevisionProfile?, capabilities: JSONObject,
        in pool: HTTPPool, until deadline: ContinuousClock.Instant
    ) async throws -> (LegacyHTTPPeer, LegacyHTTPReverseLedger) {
        // A pinned revision is already known if the initialize response needs SSE resumption.
        // The initial POST still omits legacy headers; a resumed GET uses the known profile.
        var bootstrap = self
        bootstrap.legacyProfile = pinned
        let params: JSONObject = [
            "protocolVersion": .string(offer.version.rawValue),
            "capabilities": .object(capabilities),
            "clientInfo": try Self.identity(for: clientInfo, profile: offer)
        ]
        for attempt in 1...2 {
            let id = RequestID("limb-http-initialize-\(attempt)")
            let request = try prepareLegacy(
                payload: Frame.request(id: id, method: "initialize") { $0.write(params) },
                sessionID: nil, bootstrap: true)
            let reverse = LegacyHTTPBootstrapReverse()
            let result: LegacyHTTPPostResult
            do {
                result = try await bootstrap.legacyPost(
                    request, id: id, sessionID: nil, bootstrap: true, in: pool, until: deadline, bootstrapReverse: reverse)
            } catch LegacyHTTPExchangeFailure.sessionExpired {
                try Task.checkCancellation()
                if attempt == 1 { continue }
                throw ClientError.httpRejected(status: 404, delivery: .unknown)
            }
            switch result.terminal {
            case .reply(.success(let body), status: 200, correlated: true):
                if authorizationCoordinator != nil, body["protocolVersion"]?.stringValue != authorizationProfile.rawValue {
                    throw HTTPAuthorizationError.profileMismatch
                }
                let peer = try LegacyHTTPPeer(body, sessionID: result.sessionID, pinned: pinned)
                let acknowledgement: LegacyHTTPAcknowledgement
                do {
                    var negotiated = self
                    negotiated.legacyProfile = peer.profile
                    acknowledgement = try await negotiated.acknowledgeLegacy(peer, in: pool, until: deadline)
                    if acknowledgement == .accepted { try Task.checkCancellation() }
                } catch {
                    // Only a validated initialize result establishes a session we can retire.
                    if let sessionID = peer.sessionID {
                        throw LegacyHTTPOpeningFailure(original: error, sessionID: sessionID, profile: peer.profile)
                    }
                    throw error
                }
                if acknowledgement == .accepted { return (peer, reverse.takeLedger()) }
                // HTTP 404 has already retired the issued ID.
                if peer.sessionID == nil || attempt == 2 {
                    throw ClientError.httpRejected(status: 404, delivery: .unknown)
                }
            case .reply(.failure(let error), _, _):
                throw error
            case .rejected(let status):
                throw ClientError.httpRejected(status: status, delivery: .unknown)
            case .authorization(let status, let challenges):
                throw ClientError.httpAuthorizationRejected(status: status, challenges: challenges, delivery: .unknown)
            default:
                throw HTTPExchangeFailure.protocolViolation
            }
        }
        throw ClientError.httpRejected(status: 404, delivery: .unknown)
    }

    private func acknowledgeLegacy(
        _ peer: LegacyHTTPPeer, in pool: HTTPPool, until deadline: ContinuousClock.Instant
    ) async throws -> LegacyHTTPAcknowledgement {
        let request = try prepareLegacy(
            payload: Frame.notification(method: "notifications/initialized"), sessionID: peer.sessionID)
        let response = try await execute(request, in: pool, until: deadline)
        let status = Int(response.status.code)
        if status == 404 { return .expired }
        let headersFit = HTTPHead.fits(response.headers)
        if (status == 401 || status == 403), headersFit {
            throw ClientError.httpAuthorizationRejected(
                status: status, challenges: response.headers["WWW-Authenticate"], delivery: .unknown)
        }
        guard (200...299).contains(status) else {
            throw ClientError.httpRejected(status: status, delivery: .unknown)
        }
        try await Self.requireEmptyLegacyAccepted(response)
        return .accepted
    }

    private static func legacyOpeningError(_ error: any Error, until deadline: ContinuousClock.Instant) -> any Error {
        if ContinuousClock.now >= deadline || error as? HTTPClientError == .deadlineExceeded {
            return ClientError.timedOut(.unknown)
        }
        guard let failure = error as? HTTPExchangeFailure else {
            if error is HTTPAuthorizationFailure || error is HTTPAuthorizationError || error is ClientError || error is HTTPClientConnectionError || error is MCPError { return error }
            return ClientError.exchangeLost(.unknown)
        }
        let result: ClientError = switch failure {
        case .protocolViolation: .protocolViolation(.unknown)
        case .lost: .exchangeLost(.unknown)
        case .preparation(let reason): .httpPreparationFailed(reason: reason, delivery: .notSent)
        case .requestTooLarge(let size, let limit): .requestTooLarge(bytes: size, limit: limit)
        case .authorization(let status, let challenges):
            .httpAuthorizationRejected(status: status, challenges: challenges, delivery: .unknown)
        }
        return result
    }
}
