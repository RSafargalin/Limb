#if os(Linux)
import Glibc
#else
import Darwin
#endif
import Dispatch
import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Synchronization
import Testing

private let revision = "2026-07-28"

struct PeerFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// One owner per socket. Reads have both an absolute deadline and a size limit,
/// so an unexpected streaming response cannot keep the test alive indefinitely.
final class HTTPPeer {
    private var descriptor: Int32

    init(port: UInt16, smallReceiveBuffer: Bool = false) throws {
        #if os(Linux)
        descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard descriptor >= 0 else { throw PeerFailure("socket: \(errno)") }
        do {
            #if !os(Linux)
            var one: Int32 = 1
            try setOption(SO_NOSIGPIPE, &one)
            #endif
            if smallReceiveBuffer {
                var size: Int32 = 4096
                try setOption(SO_RCVBUF, &size)
            }
            var address = sockaddr_in()
            #if !os(Linux)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
                throw PeerFailure("fcntl: \(errno)")
            }
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result != 0 {
                guard errno == EINPROGRESS else { throw PeerFailure("connect: \(errno)") }
                try Self.poll(descriptor, for: Int16(POLLOUT), until: ContinuousClock.now + .seconds(3))
                var error: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else {
                    throw PeerFailure("connect: \(error)")
                }
            }
        } catch {
            disconnect()
            throw error
        }
    }

    deinit { disconnect() }

    private func setOption(_ option: Int32, _ value: inout Int32) throws {
        let result = setsockopt(descriptor, SOL_SOCKET, option, &value, socklen_t(MemoryLayout<Int32>.size))
        guard result == 0 else { throw PeerFailure("setsockopt: \(errno)") }
    }

    func disconnect() {
        guard descriptor >= 0 else { return }
        _ = close(descriptor)
        descriptor = -1
    }

    func finishSending() throws {
        guard shutdown(descriptor, Int32(SHUT_WR)) == 0 else { throw PeerFailure("shutdown: \(errno)") }
    }

    func resetConnection() throws {
        var option = linger(l_onoff: 1, l_linger: 0)
        let result = setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &option, socklen_t(MemoryLayout<linger>.size))
        guard result == 0 else { throw PeerFailure("abortive SO_LINGER: \(errno)") }
        disconnect()
    }

    private static func poll(_ descriptor: Int32, for events: Int16, until deadline: ContinuousClock.Instant) throws {
        var event = pollfd(fd: descriptor, events: events, revents: 0)
        while ContinuousClock.now < deadline {
            #if os(Linux)
            let result = Glibc.poll(&event, 1, 20)
            #else
            let result = Darwin.poll(&event, 1, 20)
            #endif
            if result > 0 { return }
            if result < 0, errno != EINTR { throw PeerFailure("poll: \(errno)") }
        }
        throw PeerFailure("socket deadline expired")
    }

    // POSIX poll blocks its thread. Leave Swift's cooperative workers available
    // to run the MCP handler while the peer waits for socket readiness.
    private func waitFor(_ events: Int16, until deadline: ContinuousClock.Instant) async throws {
        let fd = descriptor
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global().async {
                continuation.resume(with: Result {
                    try Self.poll(fd, for: events, until: deadline)
                })
            }
        }
    }

    func write(_ message: String) async throws {
        let bytes = Array(message.utf8)
        let deadline = ContinuousClock.now + .seconds(4)
        var offset = 0
        while offset < bytes.count {
            try await waitFor(Int16(POLLOUT), until: deadline)
            let count = bytes.withUnsafeBufferPointer { buffer in
                #if os(Linux)
                let flags = Int32(MSG_NOSIGNAL)
                #else
                let flags: Int32 = 0
                #endif
                return send(descriptor, buffer.baseAddress! + offset, buffer.count - offset, flags)
            }
            if count > 0 { offset += count }
            else if count == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
                throw PeerFailure("send: \(errno)")
            }
        }
    }

    func awaitReadable(within timeout: Duration) async throws {
        try await waitFor(Int16(POLLIN), until: ContinuousClock.now + timeout)
    }

    func readSlice(until deadline: ContinuousClock.Instant) async throws -> Data? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            try await waitFor(Int16(POLLIN), until: deadline)
            let count = buffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
            if count > 0 { return Data(buffer.prefix(count)) }
            if count == 0 { return nil }
            if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
            throw PeerFailure("recv: \(errno)")
        }
    }

    func readToClose(within timeout: Duration = .seconds(5), limit: Int = 64 << 10) async throws -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let deadline = ContinuousClock.now + timeout
        while true {
            try await waitFor(Int16(POLLIN), until: deadline)
            let count = buffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
            if count == 0 || (count < 0 && errno == ECONNRESET) { return result }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                throw PeerFailure("recv: \(errno)")
            }
            result.append(contentsOf: buffer.prefix(count))
            guard result.count <= limit else { throw PeerFailure("response exceeds peer's byte limit") }
        }
    }
}

struct HTTPReply {
    let status: Int
    let headers: [String: String]
    let body: Data

    init(_ wire: Data) throws {
        let separator = try #require(wire.range(of: Data("\r\n\r\n".utf8)))
        let lines = String(decoding: wire[..<separator.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let statusLine = try #require(lines.first).split(separator: " ")
        try #require(statusLine.count >= 2)
        #expect(statusLine[0] == "HTTP/1.1")
        status = try #require(Int(statusLine[1]))
        var parsed: [String: String] = [:]
        for line in lines.dropFirst() {
            let colon = try #require(line.firstIndex(of: ":"))
            let key = line[..<colon].lowercased()
            parsed[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        headers = parsed
        #expect(headers["connection"]?.lowercased() == "close")
        body = Data(wire[separator.upperBound...])
        if let length = headers["content-length"].flatMap(Int.init) { #expect(body.count == length) }
    }

    func json() throws -> [String: Any] {
        #expect(headers["content-type"]?.lowercased().hasPrefix("application/json") == true)
        let value = try JSONSerialization.jsonObject(with: body)
        let object = try #require(value as? [String: Any])
        #expect(object["jsonrpc"] as? String == "2.0")
        return object
    }

    @discardableResult func checkError(_ code: Int, id: Int? = nil) throws -> String? {
        let envelope = try json()
        if let id { #expect(envelope["id"] as? Int == id) }
        #expect(envelope["result"] == nil)
        let error = try #require(envelope["error"] as? [String: Any])
        #expect(error["code"] as? Int == code)
        return error["message"] as? String
    }
}

struct MCPPost {
    let method: String
    var name: String? = nil
    var id: Int? = 17
    var argument: String? = nil
    var version = revision

    var body: String {
        let idMember = id.map { "\"id\":\($0)," } ?? ""
        let nameMember = name.map { "\"name\":\"\($0)\"," } ?? ""
        let arguments = argument.map { "\"arguments\":{\"value\":\"\($0)\"}," } ?? ""
        return #"{"jsonrpc":"2.0",\#(idMember)"method":"\#(method)","params":{\#(nameMember)\#(arguments)"_meta":{"io.modelcontextprotocol/protocolVersion":"\#(version)","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/clientInfo":{"name":"s1-test","version":"1"}}}}"#
    }

    var metadata: [(String, String)] {
        var fields = [("MCP-Protocol-Version", version), ("Mcp-Method", method)]
        if let name { fields.append(("Mcp-Name", name)) }
        return fields
    }

    func wire(port: UInt16, path: String = "/mcp", verb: String = "POST", body override: String? = nil,
              length: Int? = nil, host: String? = nil, accept: String = "application/json, text/event-stream",
              contentType: String = "application/json", fields: [(String, String)] = [],
              metadata: [(String, String)]? = nil) -> String {
        let payload = override ?? body
        let headers = [
            ("Host", host ?? "127.0.0.1:\(port)"), ("Content-Type", contentType), ("Accept", accept),
            ("Content-Length", String(length ?? payload.utf8.count)),
        ] + (metadata ?? self.metadata) + fields
        return "\(verb) \(path) HTTP/1.1\r\n" + headers.map { "\($0.0): \($0.1)\r\n" }.joined() + "\r\n" + payload
    }
}

func exchange(_ port: UInt16, _ wire: String) async throws -> Data {
    let peer = try HTTPPeer(port: port)
    try await peer.write(wire)
    return try await peer.readToClose()
}

func post(_ port: UInt16, _ request: MCPPost) async throws -> HTTPReply {
    try await HTTPReply(exchange(port, request.wire(port: port)))
}

func modernServer(configure: (inout ServerConfiguration) -> Void = { _ in }) -> Server {
    Server(name: "http-test", version: "1") {
        $0.supportedVersions = [.v2026_07_28]
        $0.diagnostics = { _ in }
        configure(&$0)
    }
}

final class Observation<Value: Sendable>: Sendable {
    private let value: Mutex<Value>
    init(_ value: Value) { self.value = Mutex(value) }
    var current: Value { value.withLock { $0 } }
    func update(_ change: (inout Value) -> Void) { value.withLock { change(&$0) } }
}

func observe(within timeout: Duration = .seconds(3), _ predicate: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !predicate() {
        if ContinuousClock.now >= deadline || Task.isCancelled { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

func boundedStart(_ server: HTTPServer, port: UInt16 = 0) async throws -> UInt16 {
    let result = Observation<Result<UInt16, any Error>?>(nil)
    let start = Task.detached {
        let outcome: Result<UInt16, any Error>
        do { outcome = .success(try await server.start(port: port)) }
        catch { outcome = .failure(error) }
        result.update { $0 = outcome }
    }
    guard await observe(within: .seconds(5), { result.current != nil }) else {
        start.cancel()
        throw PeerFailure("start did not return within 5 seconds")
    }
    return try #require(result.current).get()
}

func boundedStop(_ server: HTTPServer, within timeout: Duration = .seconds(3)) async -> Bool {
    let done = Observation(false)
    Task.detached { await server.stop(); done.update { $0 = true } }
    return await observe(within: timeout) { done.current }
}

func withHTTPServer(
    _ core: Server, configuration: HTTPServerConfiguration = .init(),
    _ test: (UInt16, HTTPServer) async throws -> Void
) async throws {
    let server = try HTTPServer(server: core, configuration: configuration)
    do {
        let port = try await boundedStart(server)
        try #require(port > 0)
        try await test(port, server)
    } catch {
        _ = await boundedStop(server)
        throw error
    }
    #expect(await boundedStop(server))
}
