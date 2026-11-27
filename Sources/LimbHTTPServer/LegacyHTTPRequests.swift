import LimbCore
import LimbServer
import NIOHTTP1

/// Selects the wire profile and applies the legacy HTTP lifecycle before core dispatch.
extension LegacyHTTPRegistry {
    static let versionHeader = "mcp-protocol-version"
    static let sessionHeader = "mcp-session-id"

    static func selectsLegacy(
        headers: HTTPHeaders, parsed: Result<JSONValue, HTTPRequestError>, modernEnabled: Bool
    ) -> Bool {
        guard modernEnabled else { return true }
        let versions = headers[versionHeader]
        let object = (try? parsed.get())?.objectValue
        let meta = object?["params"]?.objectValue?["_meta"]?.objectValue
        if versions.contains(ProtocolVersion.v2026_07_28.rawValue) || meta?[MetaKey.protocolVersion] != nil {
            return false
        }
        return !headers[sessionHeader].isEmpty || versions.contains(where: Self.isLegacyVersion)
            || object?["method"]?.stringValue == "initialize"
    }

    enum PostPreflight {
        case invalidVersion
        case session(id: String, version: String?)
    }

    func preflightPost(_ headers: HTTPHeaders, modernEnabled: Bool) -> PostPreflight? {
        let versions = headers[Self.versionHeader]
        let ids = headers[Self.sessionHeader]
        guard let id = ids.first, Self.validSessionIDs(ids),
            !modernEnabled || !versions.contains(ProtocolVersion.v2026_07_28.rawValue)
        else {
            return nil
        }
        guard validVersion(versions) else { return .invalidVersion }
        return .session(id: id, version: versions.first)
    }

    /// Valid controls receive an empty, fully framed body before acting on the session.
    func prepareControl(
        _ head: HTTPHead, modernEnabled: Bool, identity: LegacySessionIdentity = .anonymousLoopback
    ) -> Result<LegacyHTTPSession, HTTPHeadError> {
        let versions = head.headers[Self.versionHeader]
        if modernEnabled, versions == [ProtocolVersion.v2026_07_28.rawValue] {
            return .failure(.init(.methodNotAllowed))
        }
        guard validVersion(versions) else { return .failure(.init(.badRequest)) }

        let isResume = head.method == .GET && enableReplay
            && head.headers["last-event-id"].contains { !$0.isEmpty }
        let ids = head.headers[Self.sessionHeader]
        guard let id = ids.first else {
            let rejectsGET = head.method == .GET && !isResume && (!enableBackgroundSSE || modernEnabled && versions.isEmpty)
            return .failure(.init(rejectsGET ? .methodNotAllowed : .badRequest))
        }
        guard Self.validSessionIDs(ids) else { return .failure(.init(.badRequest)) }
        return lookup(id, version: versions.first, identity: identity, retireExpired: identity == .anonymousLoopback).flatMap { owner in
            if head.method == .GET, !enableBackgroundSSE, !isResume { return .failure(.init(.methodNotAllowed)) }
            return .success(owner)
        }
    }

    func handlePost(
        _ parsed: Result<JSONValue, HTTPRequestError>, headers: HTTPHeaders, bytes: Int,
        server: Server, output: HTTPOutput, controlOnly: Bool, admission: OperationAdmission? = nil
    ) async {
        let versions = headers[Self.versionHeader]
        let ids = headers[Self.sessionHeader]
        guard versions.count <= 1, Self.validSessionIDs(ids) else {
            return output.reject(HTTPReply(.badRequest))
        }
        let owner: LegacyHTTPSession?
        if let id = ids.first {
            guard validVersion(versions) else { return output.reject(HTTPReply(.badRequest)) }
            let identity = admission.map { LegacySessionIdentity.verified($0.request.access.principal) } ?? .anonymousLoopback
            switch lookup(id, version: versions.first, identity: identity, retireExpired: admission == nil) {
            case .success(let session): owner = session
            case .failure(let error): return output.reject(HTTPReply(error.status))
            }
        } else {
            owner = nil
        }

        let value: JSONValue
        switch parsed {
        case .failure(let error): return output.reject(error.reply)
        case .success(let parsed): value = parsed
        }
        if case .array(let items) = value {
            guard let owner, owner.connection.acceptsLegacyHTTPBatch else {
                return output.reject(Self.invalidEnvelope(id: nil, "JSON-RPC batches are not supported by this protocol revision"))
            }
            return await handleBatch(items, owner: owner, configuration: server.configuration, output: output, controlOnly: controlOnly, admission: admission)
        }
        let message: IncomingMessage
        do {
            message = try IncomingMessage.classify(value)
        } catch {
            let correlation = error.isNotification || error.isReply || error.isAmbiguous ? nil : error.id
            let id = HTTPRequest.bounded(correlation, server.configuration)
            if let id, value["method"]?.stringValue == "initialize", error.error.code == MCPError.Code.invalidParams {
                return output.reject(HTTPReply(.badRequest, id: id, error: error.error))
            }
            return output.reject(Self.invalidEnvelope(id: id, error.error.message))
        }
        if case .response(let id, let outcome) = message {
            // Response IDs belong to the server-issued namespace.
            guard let owner, (try? outcome.get()).map({ $0.objectValue != nil }) != false
            else { return output.reject(HTTPReply(.badRequest)) }
            return await handleAuthorizedResponses([(id, outcome)], owner: owner, output: output, admission: admission)
        }
        let object = value.objectValue
        guard object?["result"] == nil, object?["error"] == nil else {
            let id = object?["id"].flatMap(RequestID.init(json:))
            return output.reject(Self.invalidEnvelope(
                id: HTTPRequest.bounded(id, server.configuration), "expected one JSON-RPC message"))
        }

        if controlOnly {
            guard case .notification("notifications/cancelled", _) = message else {
                return output.reject(HTTPReply(.serviceUnavailable))
            }
        }

        switch message {
        case .request(let id, let method, let params):
            guard HTTPRequest.bounded(id, server.configuration) != nil else {
                return output.reject(Self.invalidEnvelope(id: nil, "request ID exceeds the server limit"))
            }
            if method == "initialize" {
                guard owner == nil else {
                    return output.reject(Self.invalidEnvelope(id: id, "initialize must be sent without a session ID"))
                }
                await initialize(id: id, params: params, version: versions.first, bytes: bytes, server: server, output: output, admission: admission)
            } else {
                guard let owner else { return output.reject(HTTPReply(.badRequest)) }
                let exchange = LegacyHTTPExchange(
                    registry: self, session: owner, requestIDs: [id], usesEvents: owner.connection.usesLegacyPostSSE)
                let operation = VerifiedOperation(method: method, params: params, isNotification: false, registry: admission?.registry)
                if let rejection = await admission?.authorize([operation]) { return output.reject(rejection) }
                guard !output.isClosed else { return }
                output.configureOrigin([operation], session: owner)
                dispatch(exchange, id: id, method: method, params: params, bytes: bytes, output: output, admission: admission)
            }
        case .notification(let method, let params):
            guard let owner else { return output.reject(HTTPReply(.badRequest)) }
            var cancelledID: RequestID?
            if method == "notifications/cancelled" {
                guard let id = params["requestId"].flatMap(RequestID.init(json:)),
                    params["reason"].map({ $0.stringValue != nil }) != false
                else {
                    return output.reject(Self.invalidEnvelope(id: nil, "invalid cancellation notification"))
                }
                cancelledID = id
            }
            if let rejection = await admission?.authorize([.init(method: method, params: params, isNotification: true)]) {
                return output.reject(rejection)
            }
            guard !output.isClosed else { return }
            let status = notify(owner, method: method, cancelledID: cancelledID, request: admission?.request)
            output.reject(status == .badRequest
                ? Self.invalidEnvelope(id: nil, "session not initialized") : HTTPReply(status))
        case .response:
            break
        }
    }

    private enum BatchItem {
        case member(Connection.LegacyBatchMember)
        case notification(String, cancelledID: RequestID?)
    }

    private func handleBatch(
        _ items: [JSONValue], owner: LegacyHTTPSession, configuration: ServerConfiguration,
        output: HTTPOutput, controlOnly: Bool, admission: OperationAdmission?
    ) async {
        guard !items.isEmpty, items.count <= configuration.budgets.maxBatchItems else {
            return output.reject(Self.invalidEnvelope(id: nil, "invalid JSON-RPC batch size"))
        }

        if items.contains(where: { $0["result"] != nil || $0["error"] != nil }) {
            return await handleBatchResponses(items, owner: owner, output: output, admission: admission)
        }

        var ids: Set<RequestID> = []
        var seenRequestIDs: Set<RequestID> = []
        var batch: [BatchItem] = []
        var operations: [VerifiedOperation] = []
        var memberOperations: [RequestID: VerifiedOperation] = [:]
        var slots = 0
        var allowsControlLease = true
        for value in items {
            let message: IncomingMessage
            do {
                message = try IncomingMessage.classify(value)
            } catch {
                if error.isNotification { continue }
                // Malformed params do not obscure an otherwise recognizable request ID.
                // Check duplicates before imposing the byte limit for retained and echoed IDs.
                let hasRequestShape = value["jsonrpc"] == "2.0" && value["method"]?.stringValue != nil
                let recognizedID = hasRequestShape ? error.id : nil
                if let recognizedID, !seenRequestIDs.insert(recognizedID).inserted {
                    return output.reject(Self.invalidEnvelope(id: nil, "duplicate request ID in JSON-RPC batch"))
                }
                let id = HTTPRequest.bounded(recognizedID, configuration)
                if let id { ids.insert(id) }
                batch.append(.member(.invalid(id: id, error: id == nil
                    ? .invalidRequest("invalid JSON-RPC batch member") : error.error)))
                slots += 1
                allowsControlLease = false
                continue
            }
            switch message {
            case .response:
                return output.reject(HTTPReply(.badRequest))
            case .request(let id, let method, let params):
                guard seenRequestIDs.insert(id).inserted else {
                    return output.reject(Self.invalidEnvelope(id: nil, "duplicate request ID in JSON-RPC batch"))
                }
                allowsControlLease = false
                slots += 1
                if HTTPRequest.bounded(id, configuration) == nil {
                    batch.append(.member(.invalid(id: nil, error: .invalidRequest("request ID exceeds the server limit"))))
                } else {
                    ids.insert(id)
                    if admission != nil {
                        let operation = VerifiedOperation(method: method, params: params, isNotification: false, registry: admission?.registry)
                        operations.append(operation)
                        memberOperations[id] = operation
                    }
                    var writer = JSONWriter()
                    writer.write(value)
                    batch.append(.member(.request(id: id, method: method, params: params, bytes: writer.bytes.count)))
                }
            case .notification(let method, let params):
                var cancelledID: RequestID?
                if method == "notifications/cancelled" {
                    guard let id = params["requestId"].flatMap(RequestID.init(json:)),
                        params["reason"].map({ $0.stringValue != nil }) != false
                    else { continue }
                    cancelledID = id
                } else {
                    allowsControlLease = false
                }
                if admission != nil { operations.append(.init(method: method, params: params, isNotification: true)) }
                batch.append(.notification(method, cancelledID: cancelledID))
            }
        }
        guard !controlOnly || allowsControlLease else { return output.reject(HTTPReply(.serviceUnavailable)) }
        if let rejection = await admission?.authorize(operations) { return output.reject(rejection) }
        guard !output.isClosed else { return }
        if slots == 0 {
            let notifications = batch.compactMap { item -> (String, RequestID?)? in
                guard case .notification(let method, let id) = item else { return nil }
                return (method, id)
            }
            return output.reject(HTTPReply(notifyBatch(owner, notifications: notifications, request: admission?.request)))
        }

        output.configureOrigin(operations, session: owner, members: memberOperations)
        let exchange = LegacyHTTPExchange(
            registry: self, session: owner, requestIDs: Array(ids), usesEvents: true, isBatch: true)
        switch output.attachLegacy(exchange, admit: { admit(exchange, method: nil, output: output) }) {
        case .closed: return
        case .rejected(let status, let retirement):
            retirement?.terminate()
            return output.reject(status == .badRequest
                ? Self.invalidEnvelope(id: nil, "request ID already used or session not initialized") : HTTPReply(status))
        case .accepted: break
        }
        let collector = owner.connection.legacyHTTPBatch(
            slots: slots, responder: output, registry: admission?.registry, access: admission?.request.access.requestContext)
        var index = 0
        for item in batch {
            switch item {
            case .member(let member):
                collector.submit(member, at: index)
                index += 1
            case .notification(let method, let id):
                _ = notify(owner, method: method, cancelledID: id, request: admission?.request)
            }
        }
    }

    private func handleBatchResponses(
        _ items: [JSONValue], owner: LegacyHTTPSession, output: HTTPOutput, admission: OperationAdmission?
    ) async {
        var ids: Set<RequestID> = []
        var responses: [(RequestID, Result<JSONValue, MCPError>)] = []
        for value in items {
            guard case .response(let id, let result) = try? IncomingMessage.classify(value),
                (try? result.get()).map({ $0.objectValue != nil }) != false, ids.insert(id).inserted
            else { return output.reject(HTTPReply(.badRequest)) }
            responses.append((id, result))
        }
        await handleAuthorizedResponses(responses, owner: owner, output: output, admission: admission)
    }

    private func handleAuthorizedResponses(
        _ responses: [(RequestID, Result<JSONValue, MCPError>)], owner: LegacyHTTPSession,
        output: HTTPOutput, admission: OperationAdmission?
    ) async {
        guard let admission else { return output.reject(HTTPReply(respond(owner, responses: responses))) }
        guard let tickets = owner.connection.prepareLegacyHTTPResponses(responses.map { $0.0 }) else {
            return output.reject(HTTPReply(.notFound))
        }
        let actions = responses.compactMap { id, _ in
            tickets[id].map { VerifiedTransportAction(.reverseReply, originatingOperation: .init(snapshot: $0.operation)) }
        }
        if let rejection = await admission.authorize(actions) { return output.reject(rejection) }
        guard !output.isClosed else { return }
        output.reject(HTTPReply(respond(owner, responses: responses, authorized: tickets, request: admission.request)))
    }

    private func initialize(
        id: RequestID, params: JSONObject, version: String?, bytes: Int, server: Server, output: HTTPOutput,
        admission: OperationAdmission?
    ) async {
        guard let offered = params["protocolVersion"]?.stringValue, Self.isLegacyOffer(offered),
            let capabilities = params["capabilities"]?.objectValue,
            let info = params["clientInfo"]?.objectValue, info["name"]?.stringValue != nil,
            info["version"]?.stringValue != nil
        else {
            return output.reject(HTTPReply(.badRequest, id: id, error: .invalidParams(
                "initialize requires a legacy protocolVersion, capabilities and clientInfo")))
        }

        if let version, version != offered {
            return output.reject(HTTPReply(.badRequest))
        }

        let requested = ProtocolVersion(rawValue: offered)
        // Check the known fields of both the advertised and selected revisions.
        let selected = server.configuration.legacyProfile(offered: requested)
        let advertised = RevisionProfile.profile(for: requested)
        let applicable = [advertised, selected].compactMap { $0 }.max { $0.version < $1.version }
        let metadata = params["_meta"]
        let progress = metadata?[MetaKey.progressToken]
        guard metadata.map({ $0.objectValue != nil }) != false,
              progress.map({ $0.stringValue != nil || $0.numberValue != nil }) != false,
              Self.validClientInfo(info, profile: applicable),
              Self.validClientCapabilities(capabilities, profile: applicable)
        else {
            return output.reject(HTTPReply(.badRequest, id: id, error: .invalidParams("invalid initialize parameters")))
        }

        let operation = VerifiedOperation(method: "initialize", params: params, isNotification: false)
        if let rejection = await admission?.authorize([operation]) {
            return output.reject(rejection)
        }
        guard !output.isClosed else { return }
        expireIdle()
        let identity = admission.map { LegacySessionIdentity.verified($0.request.access.principal) } ?? .anonymousLoopback
        let owner = LegacyHTTPSession(server: server, registry: self, identity: identity)
        output.configureOrigin([operation], session: owner)
        let exchange = LegacyHTTPExchange(registry: self, session: owner, requestIDs: [id], initialize: true)
        dispatch(exchange, id: id, method: "initialize", params: params, bytes: bytes, output: output, admission: admission)
    }

    private static func validClientInfo(_ info: JSONObject, profile: RevisionProfile?) -> Bool {
        if profile?.structuredOutput == true, info["title"].map({ $0.stringValue != nil }) == false {
            return false
        }
        if profile?.implementationDetails == true {
            guard info["description"].map({ $0.stringValue != nil }) != false,
                  info["websiteUrl"].map({ $0.stringValue != nil }) != false else { return false }
        }
        if profile?.icons == true, let icons = info["icons"] {
            guard let entries = icons.arrayValue, entries.allSatisfy({ (try? Icon(wire: $0)) != nil }) else {
                return false
            }
        }
        return true
    }

    private static func validClientCapabilities(_ capabilities: JSONObject, profile: RevisionProfile?) -> Bool {
        func isObject(_ value: JSONValue?) -> Bool { value.map { $0.objectValue != nil } ?? true }
        let roots = capabilities["roots"]
        let sampling = capabilities["sampling"]
        let experimental = capabilities["experimental"]
        guard isObject(roots), roots?["listChanged"].map({ $0.boolValue != nil }) != false,
              isObject(sampling), isObject(experimental),
              experimental?.objectValue?.allSatisfy({ $0.1.objectValue != nil }) != false else { return false }

        if profile?.samplingTools == true {
            guard isObject(sampling?["context"]), isObject(sampling?["tools"]) else { return false }
        }

        let elicitation = capabilities["elicitation"]
        if profile?.elicitationRequests == true {
            guard isObject(elicitation) else { return false }
        }
        if profile?.urlElicitation == true {
            guard isObject(elicitation?["form"]), isObject(elicitation?["url"]) else { return false }
        }
        if profile?.version == .v2025_11_25, let tasks = capabilities["tasks"] {
            let requests = tasks["requests"]
            let sampling = requests?["sampling"]
            let elicitation = requests?["elicitation"]
            guard isObject(tasks), isObject(tasks["list"]), isObject(tasks["cancel"]), isObject(requests),
                  isObject(sampling), isObject(sampling?["createMessage"]),
                  isObject(elicitation), isObject(elicitation?["create"]) else { return false }
        }
        return true
    }

    private func dispatch(
        _ exchange: LegacyHTTPExchange, id: RequestID, method: String, params: JSONObject, bytes: Int, output: HTTPOutput,
        admission: OperationAdmission?
    ) {
        switch output.attachLegacy(exchange, admit: {
            if exchange.initialize { return reserve(exchange, output: output) }
            return admit(exchange, method: method, output: output)
        }) {
        case .closed:
            if exchange.initialize { exchange.session.connection.retireLegacyHTTP() }
            return
        case .rejected(let status, let retirement):
            if exchange.initialize { exchange.session.connection.retireLegacyHTTP() }
            retirement?.terminate()
            let reply = status == .badRequest
                ? Self.invalidEnvelope(id: id, "request ID already used or session not initialized")
                : HTTPReply(status)
            output.reject(reply)
            return
        case .accepted:
            break
        }
        exchange.session.connection.receiveLegacyHTTP(
            id: id, method: method, params: params, bytes: bytes, responder: output,
            registry: admission?.registry, access: admission?.request.access.requestContext)
    }

    private static func invalidEnvelope(id: RequestID?, _ message: String) -> HTTPReply {
        HTTPReply(.badRequest, id: id, error: .invalidRequest(message))
    }

    private func validVersion(_ fields: [String]) -> Bool {
        guard let version = fields.first else { return true }
        return fields.count == 1 && versions.contains(version)
    }

    private static func isLegacyVersion(_ version: String) -> Bool {
        RevisionProfile.profile(for: ProtocolVersion(rawValue: version))?.era == .legacy
    }

    private static func isLegacyOffer(_ version: String) -> Bool {
        let bytes = version.utf8
        return version < ProtocolVersion.v2026_07_28.rawValue && bytes.count == 10
            && bytes.enumerated().allSatisfy { offset, byte in
                offset == 4 || offset == 7 ? byte == 45 : (48...57).contains(byte)
            }
    }

    private static func validSessionIDs(_ ids: [String]) -> Bool {
        guard let id = ids.first else { return true }
        return ids.count == 1 && !id.isEmpty && id.utf8.allSatisfy { (0x21...0x7E).contains($0) }
    }
}
