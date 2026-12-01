import LimbCore
import LimbServer
import NIOHTTP1

struct HTTPReply: Sendable {
    let status: HTTPResponseStatus
    let body: [UInt8]
    let sessionID: String?
    let challenge: String?

    init(_ status: HTTPResponseStatus, body: [UInt8] = [], sessionID: String? = nil, challenge: String? = nil) {
        self.status = status
        self.body = body
        self.sessionID = sessionID
        self.challenge = challenge
    }

    init(_ status: HTTPResponseStatus, id: RequestID?, error: MCPError) {
        self.init(status, body: Frame.error(id: id, error))
    }
}

struct HTTPHead {
    let method: HTTPMethod
    let headers: HTTPHeaders
    let length: Int?
    var publication: ProtectedResourcePublication? = nil

    static func validate(
        _ head: HTTPRequestHead, port: Int?, configuration: HTTPServerConfiguration, legacyEnabled: Bool
    ) -> Result<HTTPHead, HTTPHeadError> {
        let headers = normalizedHeaders(head.headers)
        guard head.version == .http1_1, let port, let target = HTTPRequestTarget(
            head.uri, hosts: headers["host"], boundPort: port
        ) else { return .failure(.init(.badRequest)) }

        let lengths = headers["content-length"]
        let encodings = headers["transfer-encoding"]
        let length: Int?
        if !encodings.isEmpty {
            guard lengths.isEmpty, encodings.count == 1, encodings[0].lowercased() == "chunked" else {
                return .failure(.init(.badRequest))
            }
            length = nil
        } else if let raw = lengths.first {
            guard lengths.count == 1, !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }),
                let parsed = UInt64(raw)
            else { return .failure(.init(.badRequest)) }
            length = Int(exactly: parsed) ?? .max
        } else {
            length = 0
        }

        let origins = headers["origin"]
        guard origins.count <= 1 else { return .failure(.init(.badRequest)) }
        if let origin = origins.first,
            !configuration.allowedOrigins.contains(where: { $0.utf8.elementsEqual(origin.utf8) })
        {
            return .failure(.init(.forbidden))
        }
        guard let path = target.path else { return .failure(.init(.badRequest)) }
        if let publication = configuration.authorization?.publication,
            path.utf8.elementsEqual(publication.wellKnownPath.utf8)
        {
            guard head.method == .GET else { return .failure(.init(.methodNotAllowed, allowedMethods: "GET")) }
            return .success(HTTPHead(method: head.method, headers: headers, length: length, publication: publication))
        }
        guard path.utf8.elementsEqual(configuration.path.utf8) else { return .failure(.init(.notFound)) }
        if head.method != .POST {
            guard legacyEnabled, head.method == .GET || head.method == .DELETE else {
                return .failure(.init(.methodNotAllowed))
            }
            return .success(HTTPHead(method: head.method, headers: headers, length: length))
        }

        let contentTypes = headers["content-type"]
        guard contentTypes.count <= 1 else { return .failure(.init(.badRequest)) }
        guard let contentType = contentTypes.first, isJSONContentType(contentType) else {
            return .failure(.init(.unsupportedMediaType))
        }
        let accept = headers["accept"]
        guard allows("application", "json", accept), allows("text", "event-stream", accept) else {
            return .failure(.init(.notAcceptable))
        }
        return .success(HTTPHead(method: head.method, headers: headers, length: length))
    }

    private static func normalizedHeaders(_ headers: HTTPHeaders) -> HTTPHeaders {
        // RFC 9110 §5.5 excludes outer whitespace from each field-line value.
        // Keep the decoder's storage when every field is already normalized.
        guard headers.contains(where: { hasOuterOWS($0.value) }) else { return headers }
        return HTTPHeaders(headers.map { name, value in
            (name, hasOuterOWS(value) ? String(trimOWS(value[...])) : value)
        })
    }

    private static func hasOuterOWS(_ value: String) -> Bool {
        isOWS(value.utf8.first) || isOWS(value.utf8.last)
    }

    private static func isOWS(_ byte: UInt8?) -> Bool {
        byte == 32 || byte == 9
    }

    private static func isJSONContentType(_ value: String) -> Bool {
        let pieces = value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
        guard let type = pieces.first, trimOWS(type).lowercased() == "application/json" else { return false }
        guard pieces.count == 2 else { return true }
        var bytes = Array(pieces[1].utf8)[...]
        let punctuation = Set("!#$%&'*+-.^_`|~".utf8)

        func consumeOWS() {
            while bytes.first == 32 || bytes.first == 9 { bytes.removeFirst() }
        }

        func consumeToken() -> Bool {
            let length = bytes.prefix { byte in
                (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                    || punctuation.contains(byte)
            }.count
            bytes = bytes.dropFirst(length)
            return length > 0
        }

        repeat {
            consumeOWS()
            guard consumeToken() else { return false }
            consumeOWS()
            guard bytes.popFirst() == 61 else { return false }
            consumeOWS()
            if bytes.first == 34 {
                bytes.removeFirst()
                var closed = false
                while let byte = bytes.popFirst() {
                    if byte == 34 {
                        closed = true
                        break
                    }
                    let literal = byte == 92 ? bytes.popFirst() : byte
                    guard let literal, literal == 9 || literal >= 32 && literal != 127 else { return false }
                }
                guard closed else { return false }
            } else if !consumeToken() {
                return false
            }
            consumeOWS()
            if bytes.isEmpty { return true }
        } while bytes.popFirst() == 59
        return false
    }

    /// The most specific matching range supplies the quality, so a wildcard cannot
    /// override an explicit rejection of JSON or event streams.
    static func allows(_ type: String, _ subtype: String, _ headers: [String]) -> Bool {
        var specificity = -1
        var quality = 0
        for header in headers {
            for range in header.split(separator: ",") {
                let segments = range.split(separator: ";", omittingEmptySubsequences: false)
                guard let media = segments.first else { continue }
                let match: Int
                switch trimOWS(media).lowercased() {
                case type + "/" + subtype: match = 2
                case type + "/*": match = 1
                case "*/*": match = 0
                default: continue
                }
                guard match >= specificity else { continue }
                var rangeQuality = 1000
                var seenQuality = false
                var matchesParameters = true
                for parameter in segments.dropFirst() {
                    let pair = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    if pair.count == 2, trimOWS(pair[0]).lowercased() == "q" {
                        rangeQuality = seenQuality ? 0 : parseQuality(trimOWS(pair[1]))
                        seenQuality = true
                    } else if !seenQuality {
                        matchesParameters = false
                    }
                }
                guard matchesParameters else { continue }
                quality = match == specificity ? max(quality, rangeQuality) : rangeQuality
                specificity = match
            }
        }
        return quality > 0
    }

    private static func parseQuality(_ text: Substring) -> Int {
        let bytes = Array(text.utf8)
        guard let first = bytes.first, first == 48 || first == 49 else { return 0 }
        if bytes.count == 1 { return first == 49 ? 1000 : 0 }
        guard bytes.count <= 5, bytes[1] == 46 else { return 0 }
        var fraction = 0
        var multiplier = 100
        for byte in bytes.dropFirst(2) {
            guard (48...57).contains(byte) else { return 0 }
            fraction += Int(byte - 48) * multiplier
            multiplier /= 10
        }
        guard first == 48 || fraction == 0 else { return 0 }
        return first == 49 ? 1000 : fraction
    }

    static func trimOWS(_ value: Substring) -> Substring {
        let bytes = value.utf8
        guard let first = bytes.firstIndex(where: { !isOWS($0) }),
            let last = bytes.lastIndex(where: { !isOWS($0) })
        else { return "" }
        return value[first..<bytes.index(after: last)]
    }
}

struct HTTPHeadError: Error {
    let status: HTTPResponseStatus
    let allowedMethods: String?
    init(_ status: HTTPResponseStatus, allowedMethods: String? = nil) {
        self.status = status
        self.allowedMethods = allowedMethods
    }
}

struct HTTPRequest {
    let id: RequestID
    let method: String
    let params: JSONObject

    var isSubscription: Bool { method == "subscriptions/listen" }

    var usesEvents: Bool {
        guard let meta = params["_meta"]?.objectValue else { return false }
        return RequestContext.progressToken(in: meta) != nil || meta[MetaKey.logLevel] != nil
    }

    static func parse(body: [UInt8], configuration: ServerConfiguration) -> Result<JSONValue, HTTPRequestError> {
        do {
            var options = configuration.parseOptions
            options.rejectDuplicateKeys = true
            let bytes = body[...]
            return .success(try JSON.parseStrict(bytes.span, options: options))
        } catch {
            return .failure(.init(.badRequest, id: nil, error: .parseError(error.description)))
        }
    }

    static func validate(
        _ value: JSONValue, headers: HTTPHeaders, configuration: ServerConfiguration
    ) -> Result<HTTPRequest, HTTPRequestError> {
        let message: IncomingMessage
        do {
            message = try IncomingMessage.classify(value)
        } catch {
            let id = error.isNotification || error.isReply || error.isAmbiguous ? nil : error.id
            return .failure(.init(.badRequest, id: bounded(id, configuration), error: error.error))
        }
        guard case .request(let id, let method, let params) = message,
            value.objectValue?["result"] == nil, value.objectValue?["error"] == nil
        else { return .failure(.init(.badRequest, id: nil, error: .invalidRequest("expected one JSON-RPC request"))) }
        guard bounded(id, configuration) != nil else {
            return .failure(.init(.badRequest, id: nil, error: .invalidRequest("request ID exceeds the server limit")))
        }

        guard let wireVersion = singleton("mcp-protocol-version", in: headers), safeHeader(wireVersion)
        else { return mismatch("MCP-Protocol-Version", id: id) }
        guard let meta = params["_meta"]?.objectValue, let version = meta[MetaKey.protocolVersion]?.stringValue else {
            return .failure(.init(.badRequest, id: id, error: .invalidParams(
                "missing or invalid _meta field \"\(MetaKey.protocolVersion)\"")))
        }
        guard version.utf8.elementsEqual(wireVersion.utf8)
        else { return mismatch("MCP-Protocol-Version", id: id) }
        guard let wireMethod = singleton("mcp-method", in: headers),
            safeHeader(wireMethod), method.utf8.elementsEqual(wireMethod.utf8)
        else { return mismatch("Mcp-Method", id: id) }

        let nameField: String?
        switch method {
        case "tools/call", "prompts/get": nameField = "name"
        case "resources/read": nameField = "uri"
        default: nameField = nil
        }
        if let nameField {
            guard let name = params[nameField]?.stringValue,
                let wireName = singleton("mcp-name", in: headers),
                safeHeader(wireName), let decoded = decodeText(wireName), name.utf8.elementsEqual(decoded.utf8)
            else { return mismatch("Mcp-Name", id: id) }
        } else if !headers["mcp-name"].isEmpty {
            return mismatch("Mcp-Name", id: id)
        }

        guard version == ProtocolVersion.v2026_07_28.rawValue,
            configuration.supportedVersions.contains(.v2026_07_28) else {
            return .failure(.init(.badRequest, id: id, error: .unsupportedProtocolVersion(
                requested: version, supported: configuration.supportedVersions)))
        }
        guard meta[MetaKey.clientCapabilities]?.objectValue != nil else {
            return .failure(.init(.badRequest, id: id, error: .invalidParams(
                "missing or invalid _meta field \"\(MetaKey.clientCapabilities)\"")))
        }
        if let value = meta[MetaKey.clientInfo],
            value.objectValue?["name"]?.stringValue == nil || value.objectValue?["version"]?.stringValue == nil
        {
            return .failure(.init(.badRequest, id: id, error: .invalidParams(
                "_meta field \"\(MetaKey.clientInfo)\" must contain a name and version")))
        }
        if let value = meta[MetaKey.logLevel], value.stringValue.flatMap(LoggingLevel.init(rawValue:)) == nil {
            return .failure(.init(.badRequest, id: id, error: .invalidParams(
                "_meta field \"\(MetaKey.logLevel)\" must be a recognized log level")))
        }

        switch method {
        case "server/discover", "ping", "tools/list", "tools/call", "resources/list", "resources/templates/list",
            "resources/read", "prompts/list", "prompts/get", "completion/complete", "subscriptions/listen":
            return .success(HTTPRequest(id: id, method: method, params: params))
        default:
            return .failure(.init(.notFound, id: id, error: .methodNotFound(method)))
        }
    }

    static func bounded(_ id: RequestID?, _ configuration: ServerConfiguration) -> RequestID? {
        guard let id, id.fitsEncodedByteLimit(configuration.budgets.maxRequestIDBytes) else { return nil }
        return id
    }

    private static func singleton(_ name: String, in headers: HTTPHeaders) -> String? {
        let values = headers[name]
        return values.count == 1 ? values[0] : nil
    }

    private static func mismatch(_ header: String, id: RequestID) -> Result<HTTPRequest, HTTPRequestError> {
        .failure(.init(.badRequest, id: id, error: headerMismatch(header)))
    }

    private static func headerMismatch(_ header: String) -> MCPError {
        MCPError(code: MCPError.Code.headerMismatch, message: "Header mismatch: \(header)")
    }

    func validateToolHeaders(_ mappings: [HTTPToolHeader], in headers: HTTPHeaders) -> MCPError? {
        for mapping in mappings {
            let value = mapping.path.reduce(params["arguments"]) { object, key in object?.objectValue?[key] }
            let values = headers[mapping.name]
            if let value, !value.isNull {
                guard values.count == 1, let text = Self.decodeText(values[0]),
                    Self.matches(text, value: value, type: mapping.type)
                else { return Self.headerMismatch(mapping.name) }
            } else if !values.isEmpty {
                return Self.headerMismatch(mapping.name)
            }
        }
        return nil
    }

    private static func matches(_ text: String, value: JSONValue, type: HTTPToolHeader.ValueType) -> Bool {
        switch type {
        case .string:
            guard let body = value.stringValue else { return false }
            return body.utf8.elementsEqual(text.utf8)
        case .integer:
            guard case .number(let number) = value, let body = number.int64Value, HTTPToolHeader.safeInteger.contains(body),
                let header = JSONNumber(lexeme: text)?.int64Value
            else { return false }
            return body == header
        case .boolean:
            guard let body = value.boolValue else { return false }
            return text == (body ? "true" : "false")
        }
    }

    private static func safeHeader(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (32...126).contains($0) || $0 == 9 }
    }

    private static func decodeText(_ value: String) -> String? {
        guard value.isEmpty || safeHeader(value) else { return nil }
        let prefix = "=?base64?"
        let suffix = "?="
        guard value.hasPrefix(prefix), value.hasSuffix(suffix) else { return value }
        guard value.utf8.count >= prefix.utf8.count + suffix.utf8.count else { return nil }
        let encoded = String(value.dropFirst(prefix.count).dropLast(suffix.count))
        guard let bytes = Base64.decode(encoded), Base64.encode(bytes) == encoded else { return nil }
        return String(validating: bytes, as: UTF8.self)
    }
}

struct HTTPRequestError: Error {
    let reply: HTTPReply

    init(_ status: HTTPResponseStatus, id: RequestID?, error: MCPError) {
        reply = HTTPReply(status, id: id, error: error)
    }
}
