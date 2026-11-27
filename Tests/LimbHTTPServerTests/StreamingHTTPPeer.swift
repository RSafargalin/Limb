import CoreFoundation
import Foundation
import Testing

struct ModernHTTPPost {
    var method: String
    var id: Any = 17
    var params: [String: Any] = [:]
    var meta: [String: Any] = [:]
    var capabilities: [String: Any] = [:]

    func wire(port: UInt16, fields: [(String, String)] = []) throws -> String {
        var params = params
        params["_meta"] = [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientInfo": ["name": "http-wire-test", "version": "1"],
            "io.modelcontextprotocol/clientCapabilities": capabilities,
        ].merging(meta) { _, override in override }
        let object: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        let payload = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let name = (params["name"] ?? params["uri"]) as? String
        let legacy = MCPPost(method: method, name: name)
        return legacy.wire(port: port, body: String(decoding: payload, as: UTF8.self), fields: fields)
    }
}

struct StreamingHTTPHead {
    let status: Int
    let headers: [String: String]

    init(_ bytes: Data) throws {
        let lines = String(decoding: bytes, as: UTF8.self).components(separatedBy: "\r\n")
        let start = try #require(lines.first).split(separator: " ")
        try #require(start.count >= 2)
        #expect(start[0] == "HTTP/1.1")
        status = try #require(Int(start[1]))
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let colon = try #require(line.firstIndex(of: ":"))
            let field = line[..<colon].lowercased()
            try #require(headers[field] == nil, "duplicate response field: \(field)")
            headers[field] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        self.headers = headers
    }

    func checkSSE() {
        #expect(status == 200)
        #expect(headers["content-type"]?.lowercased().hasPrefix("text/event-stream") == true)
        #expect(headers["x-accel-buffering"] == "no")
        #expect(headers["connection"]?.lowercased() == "close")
        #expect(headers["mcp-session-id"] == nil)
    }
}

/// Parse incrementally across TCP reads and independently of HTTP chunk boundaries.
/// An incomplete declared body is rejected when the socket closes.
private struct StreamingHTTPDecoder {
    private enum Framing {
        case unparsed
        case contentLength(Int)
        case closeDelimited
        case chunkSize
        case chunkBody(Int)
        case chunkSeparator
        case trailers
        case complete
    }

    private static let crlf = Data("\r\n".utf8)
    private static let headersEnd = Data("\r\n\r\n".utf8)
    private var buffer = Data()
    private var framing = Framing.unparsed
    private(set) var head: StreamingHTTPHead?

    mutating func append(_ bytes: Data) throws -> Data {
        buffer.append(bytes)
        var body = Data()
        while true {
            switch framing {
            case .unparsed:
                guard let end = buffer.range(of: Self.headersEnd) else { return body }
                let head = try StreamingHTTPHead(Data(buffer[..<end.lowerBound]))
                buffer.removeSubrange(..<end.upperBound)
                self.head = head
                if let codings = head.headers["transfer-encoding"] {
                    try #require(codings.lowercased() == "chunked")
                    try #require(head.headers["content-length"] == nil)
                    framing = .chunkSize
                } else if let length = head.headers["content-length"] {
                    let count = try #require(Int(length))
                    try #require(count >= 0)
                    framing = .contentLength(count)
                } else {
                    framing = .closeDelimited
                }
            case .contentLength(let remaining):
                let count = min(remaining, buffer.count)
                body.append(buffer.prefix(count))
                buffer.removeFirst(count)
                framing = count == remaining ? .complete : .contentLength(remaining - count)
                if count != remaining { return body }
            case .closeDelimited:
                body.append(buffer)
                buffer.removeAll()
                return body
            case .chunkSize:
                guard let line = takeLine() else { return body }
                let sizeText = String(decoding: line, as: UTF8.self).split(separator: ";", maxSplits: 1).first
                let size = try #require(sizeText.flatMap { Int($0, radix: 16) })
                try #require(size >= 0)
                framing = size == 0 ? .trailers : .chunkBody(size)
            case .chunkBody(let remaining):
                let count = min(remaining, buffer.count)
                body.append(buffer.prefix(count))
                buffer.removeFirst(count)
                framing = count == remaining ? .chunkSeparator : .chunkBody(remaining - count)
                if count != remaining { return body }
            case .chunkSeparator:
                guard buffer.count >= 2 else { return body }
                try #require(buffer.prefix(2) == Self.crlf)
                buffer.removeFirst(2)
                framing = .chunkSize
            case .trailers:
                guard let line = takeLine() else { return body }
                if line.isEmpty { framing = .complete }
            case .complete:
                try #require(buffer.isEmpty, "bytes after HTTP message end")
                return body
            }
        }
    }

    private mutating func takeLine() -> Data? {
        guard let end = buffer.range(of: Self.crlf) else { return nil }
        let line = Data(buffer[..<end.lowerBound])
        buffer.removeSubrange(..<end.upperBound)
        return line
    }

    func checkEOF(allowMissingTerminalChunk: Bool = false) throws {
        switch framing {
        case .closeDelimited, .complete: break
        case .chunkSize where allowMissingTerminalChunk && buffer.isEmpty: break
        default: throw PeerFailure("TCP EOF before HTTP message end")
        }
    }
}

/// Lines are assembled from body bytes before UTF-8 decoding, including when a
/// scalar or newline straddles two chunks. Comments do not produce JSON events.
private struct SSEDataDecoder {
    private var partialLine = Data()
    private var dataLines: [Data] = []

    mutating func append(_ body: Data) throws -> [Data] {
        var events: [Data] = []
        var tail = body[...]
        while let newline = tail.firstIndex(of: 0x0A) {
            partialLine.append(tail[..<newline])
            if partialLine.last == 0x0D { partialLine.removeLast() }
            if partialLine.isEmpty {
                if !dataLines.isEmpty {
                    var event = Data()
                    for (index, line) in dataLines.enumerated() {
                        if index > 0 { event.append(0x0A) }
                        event.append(line)
                    }
                    events.append(event)
                    dataLines.removeAll()
                }
            } else if partialLine.first != 0x3A {
                let line = try #require(String(data: partialLine, encoding: .utf8))
                let fields = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                try #require(fields[0] == "data", "unexpected SSE field: \(fields[0])")
                let value = fields.count == 2 ? fields[1] : ""
                dataLines.append(Data((value.first == " " ? value.dropFirst() : value).utf8))
            }
            partialLine.removeAll(keepingCapacity: true)
            tail = tail[tail.index(after: newline)...]
        }
        partialLine.append(tail)
        return events
    }

    func checkEOF() throws {
        guard partialLine.isEmpty, dataLines.isEmpty else {
            throw PeerFailure("TCP EOF inside an SSE event")
        }
    }
}

final class StreamingHTTPPeer {
    private let peer: HTTPPeer
    private let limit: Int
    private var bytesRead = 0
    private var http = StreamingHTTPDecoder()
    private var sse = SSEDataDecoder()
    private var events: [Data] = []
    private var eof = false

    init(port: UInt16, limit: Int = 256 << 10, smallReceiveBuffer: Bool = false) throws {
        peer = try HTTPPeer(port: port, smallReceiveBuffer: smallReceiveBuffer)
        self.limit = limit
    }

    func write(_ wire: String) async throws { try await peer.write(wire) }
    func disconnect() { peer.disconnect() }
    func finishSending() throws { try peer.finishSending() }
    func resetConnection() throws { try peer.resetConnection() }

    func head(within timeout: Duration = .seconds(4)) async throws -> StreamingHTTPHead {
        let deadline = ContinuousClock.now + timeout
        while http.head == nil, !eof { try await read(until: deadline) }
        return try #require(http.head)
    }

    func next(within timeout: Duration = .seconds(4)) async throws -> [String: Any]? {
        let deadline = ContinuousClock.now + timeout
        while events.isEmpty, !eof { try await read(until: deadline) }
        guard !events.isEmpty else { return nil }
        let object = try #require(JSONSerialization.jsonObject(with: events.removeFirst()) as? [String: Any])
        #expect(object["jsonrpc"] as? String == "2.0")
        return object
    }

    func checkEnd(within timeout: Duration = .seconds(4)) async throws {
        let extra = try await next(within: timeout)
        try #require(extra == nil, "unexpected frame after final JSON-RPC response")
        try http.checkEOF()
        try sse.checkEOF()
    }

    /// A forced SSE retirement may close the socket between complete chunks.
    func checkForcedSSEEnd(within timeout: Duration = .seconds(4)) async throws {
        try #require(http.head?.status == 200)
        try #require(http.head?.headers["content-type"]?.lowercased().hasPrefix("text/event-stream") == true)
        let extra = try await next(within: timeout)
        try #require(extra == nil, "unexpected JSON-RPC frame before forced SSE retirement")
        try #require(eof)
        try http.checkEOF(allowMissingTerminalChunk: true)
        try sse.checkEOF()
    }

    private func read(until deadline: ContinuousClock.Instant) async throws {
        guard let bytes = try await peer.readSlice(until: deadline) else { eof = true; return }
        bytesRead += bytes.count
        guard bytesRead <= limit else { throw PeerFailure("response exceeds streaming peer byte limit") }
        let body = try http.append(bytes)
        if http.head?.headers["content-type"]?.lowercased().hasPrefix("text/event-stream") == true {
            events += try sse.append(body)
        }
    }
}

func checkWireID(_ value: Any?, _ expected: Any) {
    if let expected = expected as? String {
        #expect(value as? String == expected)
    } else if let expected = expected as? Int {
        let numeric = value as? NSNumber
        #expect(numeric.map(CFGetTypeID) != CFBooleanGetTypeID())
        #expect(value as? Int == expected)
    } else {
        Issue.record("unsupported wire ID fixture: \(expected)")
    }
}

func wireResult(_ envelope: [String: Any], id: Any = 17) throws -> [String: Any] {
    checkWireID(envelope["id"], id)
    #expect(envelope["method"] == nil)
    #expect(envelope["error"] == nil)
    return try #require(envelope["result"] as? [String: Any])
}

func wireText(_ result: [String: Any]) throws -> String {
    let content = try #require(result["content"] as? [[String: Any]])
    return try #require(content.first?["text"] as? String)
}

@Test func streamingWireDecodersPreserveEventAndHTTPBoundaries() throws {
    var http = StreamingHTTPDecoder()
    var sse = SSEDataDecoder()
    let body = Array(": keepalive\r\ndata: {\"text\":\"café\"}\r\n\r\ndata: {}\n\n".utf8)
    var wire = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: text/event-stream\r\n\r\n".utf8)
    let scalarStart = try #require(body.firstIndex(of: 0xC3))
    for chunk in [body[..<scalarStart], body[scalarStart...scalarStart], body[(scalarStart + 1)...]] {
        wire.append(Data("\(String(chunk.count, radix: 16))\r\n".utf8))
        wire.append(contentsOf: chunk)
        wire.append(Data("\r\n".utf8))
    }
    var frames: [Data] = []
    for byte in wire { frames += try sse.append(http.append(Data([byte]))) }
    #expect(frames.map { String(decoding: $0, as: UTF8.self) } == ["{\"text\":\"café\"}", "{}"])
    #expect(throws: PeerFailure.self) { try http.checkEOF() }
    _ = try http.append(Data("0\r\n\r\n".utf8))
    try http.checkEOF()
    try sse.checkEOF()
}
