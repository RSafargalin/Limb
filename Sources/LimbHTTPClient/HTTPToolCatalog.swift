import LimbClient
import LimbCore
import Logging
import NIOHTTP1

enum HTTPToolCatalog {
    private static let pageLimit = 32
    private static let byteLimit = 32 * 1024 * 1024
    private static let logger = Logger(label: "LimbHTTPClient")

    static func filter(_ tools: [JSONValue]) -> [JSONValue] {
        tools.filter { mappings(for: $0) != nil }
    }

    private static func mappings(for tool: JSONValue) -> [HTTPToolHeader]? {
        guard let schema = tool["inputSchema"], schema["type"] == "object" else {
            warnTool(tool, reason: "input schema is not an object schema")
            return nil
        }
        do {
            let compiled = try JSONSchema.compiling(
                schema, registeredSchemas: [:], collectingAnnotation: HTTPToolHeader.annotation)
            if let output = tool["outputSchema"] {
                guard output.objectValue != nil else {
                    warnTool(tool, reason: "output schema is malformed")
                    return nil
                }
                _ = try JSONSchema(output)
            }
            if let mappings = HTTPToolHeader.mappings(at: compiled.sites) { return mappings }
            warnTool(tool, reason: "x-mcp-header annotations are invalid")
        } catch {
            warnTool(tool, reason: "schema compilation failed")
        }
        return nil
    }

    private static func warnTool(_ tool: JSONValue, reason: String) {
        let name = tool["name"]?.stringValue
        let prefix = String(decoding: name?.utf8.prefix(128) ?? "".utf8.prefix(0), as: UTF8.self)
        let label = name == nil ? "<missing name>" : String(reflecting: prefix)
        let truncated = name.map { $0.utf8.count > 128 } == true ? "…" : ""
        logger.warning("Ignoring tool \(label)\(truncated): \(reason)")
    }

    static func headers(
        for request: ClientRequest, submission: ClientSubmission, refresh: Bool, configuration: HTTPClientConfiguration, in pool: HTTPPool
    ) async throws -> HTTPHeaders {
        guard let name = request.params["name"]?.stringValue else {
            throw HTTPExchangeFailure.preparation(.invalidHeaderValue)
        }
        var cursor: String?
        var visited: Set<ExactString> = []
        var remaining = byteLimit
        for page in 0..<pageLimit {
            try Task.checkCancellation()
            let id = RequestID("limb-http-\(request.id)-catalog-\(refresh ? 1 : 0)-\(page)")
            var params: JSONObject = [:]
            if let cursor { params["cursor"] = .string(cursor) }
            let outcome: HTTPPostResult
            do {
                let outgoing = try configuration.prepare(id: id, method: "tools/list", params: params)
                outcome = try await configuration.post(
                    outgoing, id: id, in: pool, until: request.deadline, byteLimit: remaining,
                    admission: {
                        guard submission.permitsHTTPSend(allowQueued: !refresh) else { throw CancellationError() }
                    })
            } catch HTTPExchangeFailure.requestTooLarge {
                throw HTTPExchangeFailure.preparation(.catalogLimit)
            } catch HTTPExchangeFailure.lost {
                throw HTTPExchangeFailure.preparation(.catalogLost)
            } catch HTTPExchangeFailure.protocolViolation {
                throw HTTPExchangeFailure.preparation(.invalidCatalog)
            }
            try Task.checkCancellation()
            remaining -= outcome.wireBytes
            let body: JSONValue
            switch outcome.terminal {
            case .reply(.success(let result), _, _): body = result
            case .reply(.failure(let error), _, _): throw HTTPExchangeFailure.preparation(.catalogRPCError(error))
            case .rejected(let status): throw HTTPExchangeFailure.preparation(.catalogRejected(status: status))
            case .authorization(let status, let challenges): throw HTTPExchangeFailure.authorization(status, challenges)
            case .subscriptionEnded: throw HTTPExchangeFailure.preparation(.invalidCatalog)
            }
            guard body["resultType"] == "complete", let tools = body["tools"]?.arrayValue,
                  let ttl = body["ttlMs"]?.numberValue, ttl.isInteger,
                  body["cacheScope"] == "public" || body["cacheScope"] == "private" else {
                throw HTTPExchangeFailure.preparation(.invalidCatalog)
            }
            if let metadata = body["_meta"], metadata.objectValue == nil {
                throw HTTPExchangeFailure.preparation(.invalidCatalog)
            }
            if let next = body["nextCursor"], next.stringValue == nil {
                throw HTTPExchangeFailure.preparation(.invalidCatalog)
            }
            if let tool = tools.first(where: { $0["name"]?.stringValue?.isBytewiseEqual(to: name) == true }) {
                guard let mappings = mappings(for: tool) else {
                    throw HTTPExchangeFailure.preparation(.unavailableTool)
                }
                return try headers(for: request.params["arguments"], mappings: mappings)
            }
            guard let next = body["nextCursor"]?.stringValue else {
                throw HTTPExchangeFailure.preparation(.unavailableTool)
            }
            guard visited.insert(ExactString(next)).inserted, remaining > 0 else {
                throw HTTPExchangeFailure.preparation(.catalogLimit)
            }
            cursor = next
        }
        throw HTTPExchangeFailure.preparation(.catalogLimit)
    }

    private static func headers(for arguments: JSONValue?, mappings: [HTTPToolHeader]) throws -> HTTPHeaders {
        var headers: HTTPHeaders = [:]
        for mapping in mappings {
            let value = mapping.path.reduce(arguments) { object, key in object?.objectValue?[key] }
            guard let value, !value.isNull else { continue }
            let text: String?
            switch mapping.type {
            case .string:
                text = value.stringValue.map(encodeHTTPText)
            case .boolean:
                text = value.boolValue.map { $0 ? "true" : "false" }
            case .integer:
                text = value.numberValue?.int64Value.flatMap { HTTPToolHeader.safeInteger.contains($0) ? String($0) : nil }
            }
            guard let text else { throw HTTPExchangeFailure.preparation(.invalidHeaderValue) }
            headers.add(name: mapping.name, value: text)
        }
        return headers
    }

    static func matches(_ old: HTTPHeaders, _ new: HTTPHeaders) -> Bool {
        let prior = Dictionary(uniqueKeysWithValues: old.map { ($0.name.lowercased(), ExactString($0.value)) })
        return prior.count == new.count && new.allSatisfy { prior[$0.name.lowercased()] == ExactString($0.value) }
    }
}
