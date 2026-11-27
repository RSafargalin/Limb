import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient
import Synchronization
import Testing

private let s5Revisions: [ProtocolVersion] = [.v2025_03_26, .v2025_06_18, .v2025_11_25]
private let s5Cursor = "opaque/+cursor:=a@b"
private let s5Bearer = "replay-fixture/+="
private let s5Path = "/rpc/legacy?tenant=west&trace=a%2Fb"
private let s5Session = "client-replay-fixture"
private let s5CallbackID: JSONValue = "peer-roots"
private let s5Result: JSONValue = ["content": [["type": "text", "text": "terminal"]]]

private extension RecordedPost {
    var s5GET: Bool { requestLine.hasPrefix("GET ") }
    var s5Control: Bool { requestLine.hasPrefix("POST ") && id == s5CallbackID && body["method"] == nil }
}

private func s5BasicReply(
    _ request: RecordedPost, version: ProtocolVersion, session: String? = nil
) -> RawReply {
    switch request.method {
    case "initialize":
        return .fixed(request.result([
            "protocolVersion": .string(version.rawValue),
            "capabilities": ["tools": [:]],
            "serverInfo": ["name": "s5-replay-peer", "version": "1"],
        ]), fields: session.map { ["Mcp-Session-Id: \($0)"] } ?? [])
    case "notifications/initialized", "notifications/cancelled":
        return .fixed(status: 202)
    default:
        return .fixed(status: request.s5Control ? 202 : 204)
    }
}

private func s5Endpoint(_ fixtureURL: URL) throws -> URL {
    try #require(URL(string: s5Path, relativeTo: fixtureURL)?.absoluteURL)
}

private func s5Frame(_ json: String, id: String? = nil) -> String {
    (id.map { "id: \($0)\n" } ?? "") + "data: \(json)\n\n"
}

private func s5Priming(_ id: String = s5Cursor, retry: Int = 0) -> String {
    "retry: \(retry)\nid: \(id)\ndata:\n\n"
}

private func s5CheckRoute(
    _ peer: RawHTTPPeer, version: ProtocolVersion, session: String?, calls: Int = 1
) {
    let traffic = peer.posts
    #expect(traffic.filter { $0.method == "tools/call" }.count == calls)
    #expect(traffic.filter { $0.method == "initialize" }.count == 1)
    for request in traffic {
        let method = request.requestLine.split(separator: " ").first
        #expect(request.requestLine == "\(method ?? "") \(s5Path) HTTP/1.1")
        #expect(request.headers["authorization"] == "Bearer \(s5Bearer)")
        if request.method != "initialize" {
            #expect(request.headers["mcp-session-id"] == session)
            let header = request.headers["mcp-protocol-version"]
            if version == .v2025_03_26 {
                #expect(header == nil || header == version.rawValue)
            } else {
                #expect(header == version.rawValue)
            }
        }
        if request.s5GET {
            #expect(request.headers["accept"] == "text/event-stream")
        }
    }
}

private enum S5CursorTail: CaseIterable, Sendable {
    case completeIDOnly
    case incompleteIDOnly
    case incompleteUTF8
    case emptyIDReset

    var cursor: String? {
        switch self {
        case .completeIDOnly: "changed@cursor/+"
        case .incompleteIDOnly, .incompleteUTF8: s5Cursor
        case .emptyIDReset: nil
        }
    }

    var wireBytes: [UInt8] {
        let priming = s5Priming()
        switch self {
        case .completeIDOnly:
            return Array((priming + "id: changed@cursor/+\r\n\r\n").utf8)
        case .incompleteIDOnly:
            return Array((priming + "id: partial@cursor\n").utf8)
        case .incompleteUTF8:
            return Array((priming + "id: partial@cursor\ndata: ").utf8) + [0xE2, 0x82]
        case .emptyIDReset:
            return Array((priming + "id:\r\n\r\n").utf8)
        }
    }
}

private func s5ClosedSSE(_ bytes: [UInt8]) -> RawReply {
    // Embed each byte in its own HTTP chunk to separate UTF-8 and SSE boundaries
    // from the HTTP framing. The terminating HTTP chunk is not an SSE delimiter.
    let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n"
    var wire = Array(header.utf8)
    for byte in bytes {
        wire += [49, 13, 10, byte, 13, 10]
    }
    wire += Array("0\r\n\r\n".utf8)
    return RawReply(bytes: wire, closes: true)
}

@Suite(.timeLimit(.minutes(1)))
struct HTTPLegacyReplayS5ClientContractTests {
    @Test(arguments: s5Revisions, S5CursorTail.allCases)
    fileprivate func onlyCompleteBlocksUpdateStatelessResumeCursor(
        _ revision: ProtocolVersion, _ tail: S5CursorTail
    ) async throws {
        let origin = Mutex<RecordedPost?>(nil)
        try await withRawPeer(route: { request, _ in
            if request.method == "tools/call" {
                origin.withLock { $0 = request }
                return s5ClosedSSE(tail.wireBytes)
            }
            if request.s5GET, let call = origin.withLock({ $0 }) {
                return .fragmentedSSE(s5Frame(call.result(s5Result)), end: true)
            }
            return s5BasicReply(request, version: revision)
        }) { peer, fixtureURL in
            try await withClient(s5Endpoint(fixtureURL), options: .init(
                timeout: .seconds(3), bearerToken: s5Bearer, legacyVersion: revision
            )) { client in
                if tail == .emptyIDReset {
                    await #expect(throws: ClientError.self) { try await client.callTool("cursor") }
                } else {
                    let response = try await client.callTool("cursor")
                    #expect(response.value.content == [.text("terminal")])
                }
            }
            let gets = peer.posts.filter(\.s5GET)
            if let cursor = tail.cursor {
                try #require(gets.count == 1)
                #expect(gets[0].headers["last-event-id"] == cursor)
            } else {
                #expect(gets.isEmpty)
            }
            s5CheckRoute(peer, version: revision, session: nil)
        }
    }

    @Test(arguments: s5Revisions)
    func distinctAssociatedProgressSurvivesInheritedAndRepeatedCursor(_ revision: ProtocolVersion) async throws {
        let origin = Mutex<RecordedPost?>(nil)
        let progress = Mutex<[String]>([])
        try await withRawPeer(route: { request, _ in
            if request.method == "tools/call" {
                origin.withLock { $0 = request }
                return .fragmentedSSE(s5Priming() + progressFrame(
                    for: request, step: 1, message: "original", id: s5Cursor
                ), end: true)
            }
            if request.s5GET, let call = origin.withLock({ $0 }) {
                return .fragmentedSSE(
                    progressFrame(for: call, step: 2, message: "explicit", id: s5Cursor)
                        + progressFrame(for: call, step: 3, message: "inherited")
                        + s5Frame(call.result(s5Result)), end: true
                )
            }
            return s5BasicReply(request, version: revision)
        }) { peer, fixtureURL in
            try await withClient(s5Endpoint(fixtureURL), options: .init(
                timeout: .seconds(3), bearerToken: s5Bearer, legacyVersion: revision
            )) { client in
                let response = try await client.callTool("progress", options: .init(
                    timeout: .seconds(3), onProgress: { update in
                        progress.withLock { $0.append(update.message ?? "") }
                    }
                ))
                #expect(response.value.content == [.text("terminal")])
                try await waitForPeer { progress.withLock { $0.count >= 3 } }
                #expect(progress.withLock { $0 } == ["original", "explicit", "inherited"])
            }
            let gets = peer.posts.filter(\.s5GET)
            try #require(gets.count == 1)
            #expect(gets[0].headers["last-event-id"] == s5Cursor)
            s5CheckRoute(peer, version: revision, session: nil)
        }
    }

    @Test(arguments: s5Revisions)
    func retryPastOriginalDeadlineDoesNotSendResume(_ revision: ProtocolVersion) async throws {
        let callTimeout: Duration = .milliseconds(900)
        try await withRawPeer(route: { request, _ in
            if request.method == "tools/call" {
                // The retry line is complete even though its SSE block is not.
                return .fragmentedSSE(s5Priming() + "retry: 4000\n", end: true)
            }
            if request.s5GET { return .fixed(status: 204) }
            return s5BasicReply(request, version: revision)
        }) { peer, fixtureURL in
            try await withClient(s5Endpoint(fixtureURL), options: .init(
                timeout: .seconds(3), bearerToken: s5Bearer, legacyVersion: revision
            )) { client in
                let start = ContinuousClock.now
                await #expect(throws: ClientError.self) {
                    try await client.callTool("retry", options: .init(timeout: callTimeout))
                }
                #expect(start.duration(to: .now) < .seconds(3))
            }
            let hasResume = peer.posts.contains { $0.s5GET }
            #expect(!hasResume)
            s5CheckRoute(peer, version: revision, session: nil)
        }
    }

    @Test(arguments: s5Revisions, S5PrematureEnd.allCases)
    fileprivate func prematureResumeNeverReportsToolSuccess(
        _ revision: ProtocolVersion, _ ending: S5PrematureEnd
    ) async throws {
        let origin = Mutex<RecordedPost?>(nil)
        try await withRawPeer(route: { request, count in
            if request.method == "tools/call" {
                origin.withLock { $0 = request }
                return .fragmentedSSE(s5Priming(), end: true)
            }
            if request.s5GET {
                guard count == 1 else { return .fixed(status: 204) }
                switch ending {
                case .noContent:
                    return .fixed(status: 204)
                case .emptyEOF:
                    return .fragmentedSSE(": closed\n\n", end: true)
                case .foreignTerminal:
                    guard let call = origin.withLock({ $0 }) else { return .fixed(status: 500) }
                    return .fragmentedSSE(s5Frame(call.result(s5Result, id: "foreign-id")), end: true)
                }
            }
            return s5BasicReply(request, version: revision)
        }) { peer, fixtureURL in
            try await withClient(s5Endpoint(fixtureURL), options: .init(
                timeout: .seconds(3), bearerToken: s5Bearer, legacyVersion: revision
            )) { client in
                await #expect(throws: ClientError.self) { try await client.callTool("premature") }
            }
            let resume = peer.posts.first { $0.s5GET }
            let get = try #require(resume)
            #expect(get.headers["last-event-id"] == s5Cursor)
            s5CheckRoute(peer, version: revision, session: nil)
        }
    }
}

private enum S5PrematureEnd: CaseIterable, Sendable {
    case noContent
    case emptyEOF
    case foreignTerminal
}

private func progressFrame(for call: RecordedPost, step: Int, message: String, id: String? = nil) -> String {
    let notice: JSONValue = [
        "jsonrpc": "2.0", "method": "notifications/progress",
        "params": [
            "progressToken": call.params["_meta"]?["progressToken"] ?? .null,
            "progress": .number(JSONNumber(Int64(step))), "message": .string(message),
        ],
    ]
    return s5Frame(notice.description, id: id)
}

private enum S5CallbackReplay: CaseIterable, Sendable {
    case identicalResumed
    case changedResumed
    case identicalDistinctOwner
}

private func s5RootsRequest(metadata: String = "original") -> String {
    let rpc: JSONValue = [
        "jsonrpc": "2.0", "id": s5CallbackID, "method": "roots/list",
        "params": ["_meta": ["fixture": .string(metadata)]],
    ]
    return s5Frame(rpc.description, id: s5Cursor)
}

private func s5Chunk(_ frame: String, end: Bool = false) -> RawReply {
    RawReply("\(String(frame.utf8.count, radix: 16))\r\n\(frame)\r\n" + (end ? "0\r\n\r\n" : ""))
}

extension HTTPLegacyReplayS5ClientContractTests {
    @Test(arguments: s5Revisions, S5CallbackReplay.allCases)
    fileprivate func reverseCallbackReplayStaysWithinExactRequestAndResumedOwner(
        _ version: ProtocolVersion, _ replay: S5CallbackReplay
    ) async throws {
        let callbackCount = Mutex(0)
        let handlers = ClientInputHandlers(roots: { context in
            callbackCount.withLock { $0 += 1 }
            #expect(context.legacyRequestID == RequestID("peer-roots"))
            return [.init(uri: "file:///fixture")]
        })
        let original = Mutex<RecordedPost?>(nil)
        // Capture the frame once so byte representation cannot vary between segments.
        let callback = s5RootsRequest()
        let changed = s5RootsRequest(metadata: "changed")
        try await withRawPeer(route: { request, count in
            if request.method == "tools/call" {
                if count == 1 {
                    original.withLock { $0 = request }
                    return .fragmentedSSE("retry: 0\n" + callback)
                }
                return .fragmentedSSE(callback + s5Frame(request.result(s5Result)), end: true)
            }
            if request.s5GET, let call = original.withLock({ $0 }) {
                let resumed = replay == .changedResumed ? changed : callback
                return .fragmentedSSE(resumed + s5Frame(call.result(s5Result)), end: true)
            }
            return s5BasicReply(request, version: version, session: s5Session)
        }) { peer, fixtureURL in
            try await withClient(s5Endpoint(fixtureURL), options: .init(
                timeout: .seconds(4), maxPending: 2, inputHandlers: handlers,
                bearerToken: s5Bearer, legacyVersion: version
            )) { client in
                let call = Task { try await client.callTool("callback") }
                defer { call.cancel() }
                try await waitForPeer { peer.hasWritten(s5CallbackID) }
                let source = try #require(peer.posts.first { $0.method == "tools/call" })
                let callbackResponse = peer.posts.first { $0.s5Control }
                let control = try #require(callbackResponse)
                #expect(control.connection != source.connection)
                #expect(control.body == [
                    "jsonrpc": "2.0", "id": s5CallbackID, "result": ["roots": [["uri": "file:///fixture"]]],
                ])
                switch replay {
                case .identicalResumed, .changedResumed:
                    try await peer.send(RawReply("0\r\n\r\n"), on: source)
                    if replay == .identicalResumed {
                        let response = try await call.value
                        #expect(response.value.content == [.text("terminal")])
                    } else {
                        await #expect(throws: ClientError.self) { try await call.value }
                    }
                    let gets = peer.posts.filter(\.s5GET)
                    try #require(gets.count == 1)
                    #expect(gets[0].headers["last-event-id"] == s5Cursor)
                case .identicalDistinctOwner:
                    try await peer.send(s5Chunk(s5Frame(source.result(s5Result)), end: true), on: source)
                    let response = try await call.value
                    #expect(response.value.content == [.text("terminal")])
                    await #expect(throws: ClientError.self) { try await client.callTool("other-owner") }
                    let hasResume = peer.posts.contains { $0.s5GET }
                    #expect(!hasResume)
                }
            }
            #expect(callbackCount.withLock { $0 } == 1)
            #expect(peer.posts.filter(\.s5Control).count == 1)
            s5CheckRoute(peer, version: version, session: s5Session,
                         calls: replay == .identicalDistinctOwner ? 2 : 1)
        }
    }
}

private enum S5EmptyDataPolicy: CaseIterable, Sendable {
    case validDefault
    case validExplicitMessage
    case missingID
    case inheritedID
    case emptyID
    case nonMessageType
    case afterJSON
    case afterJSONOnResume

    var acceptsControl: Bool { self == .validDefault || self == .validExplicitMessage }
    var resumes: Bool { self == .afterJSONOnResume }

    func frame(after json: String) -> String {
        switch self {
        case .validDefault:
            return "id: \(s5Cursor)\ndata:\n\n"
        case .validExplicitMessage:
            return "event: message\nid: \(s5Cursor)\ndata:\n\n"
        case .missingID:
            return "data:\n\n"
        case .inheritedID:
            return "id: \(s5Cursor)\n\ndata:\n\n"
        case .emptyID:
            return "id:\ndata:\n\n"
        case .nonMessageType:
            return "event: other\nid: \(s5Cursor)\ndata:\n\n"
        case .afterJSON:
            return json + "id: late-control\ndata:\n\n"
        case .afterJSONOnResume:
            return "id: late-control\ndata:\n\n"
        }
    }
}

private func s5Notice(id: String, method: String) -> String {
    let notice: JSONValue = ["jsonrpc": "2.0", "method": .string(method)]
    return s5Frame(notice.description, id: id)
}

private func s5CheckEmptyDataResume(_ peer: RawHTTPPeer, _ policy: S5EmptyDataPolicy, background: Bool) throws {
    let gets = peer.posts.filter(\.s5GET)
    let initialGets = background ? 1 : 0
    try #require(gets.count == initialGets + (policy.resumes ? 1 : 0))
    if policy.resumes {
        #expect(gets.last?.headers["last-event-id"] == s5Cursor)
    }
}

extension HTTPLegacyReplayS5ClientContractTests {
    @Test(arguments: s5Revisions, S5EmptyDataPolicy.allCases)
    fileprivate func postEmptyDataControlRequiresExplicitIDAndPrecedesJSON(
        _ revision: ProtocolVersion, _ policy: S5EmptyDataPolicy
    ) async throws {
        let origin = Mutex<RecordedPost?>(nil)
        try await withRawPeer(route: { request, _ in
            if request.method == "tools/call" {
                origin.withLock { $0 = request }
                let progress = progressFrame(for: request, step: 1, message: "first", id: s5Cursor)
                let frames = policy.resumes
                    ? "retry: 0\n" + progress
                    : policy.frame(after: progress) + s5Frame(request.result(s5Result))
                return .fragmentedSSE(frames, end: true)
            }
            if request.s5GET, policy.resumes, request.headers["last-event-id"] == s5Cursor,
               let call = origin.withLock({ $0 }) {
                return .fragmentedSSE(policy.frame(after: "") + s5Frame(call.result(s5Result)), end: true)
            }
            return s5BasicReply(request, version: revision, session: s5Session)
        }) { peer, fixtureURL in
            try await withClient(s5Endpoint(fixtureURL), options: .init(
                timeout: .seconds(3), bearerToken: s5Bearer, legacyVersion: revision
            )) { client in
                let options = ClientRequestOptions(timeout: .seconds(3), onProgress: { _ in })
                if policy.acceptsControl {
                    let response = try await client.callTool("empty-control", options: options)
                    #expect(response.value.content == [.text("terminal")])
                } else {
                    await #expect(throws: ClientError.protocolViolation(.unknown)) {
                        try await client.callTool("empty-control", options: options)
                    }
                }
            }
            try s5CheckEmptyDataResume(peer, policy, background: false)
            s5CheckRoute(peer, version: revision, session: s5Session)
        }
    }

    @Test(arguments: s5Revisions, S5EmptyDataPolicy.allCases)
    fileprivate func backgroundEmptyDataControlRequiresExplicitIDAndPrecedesJSON(
        _ revision: ProtocolVersion, _ policy: S5EmptyDataPolicy
    ) async throws {
        let first = s5Notice(id: s5Cursor, method: "notifications/resources/list_changed")
        let last = s5Notice(id: "later-notification", method: "notifications/tools/list_changed")
        try await withRawPeer(route: { request, count in
            if request.s5GET {
                if count == 1 {
                    let waitsForFirst = policy == .afterJSON || policy.resumes
                    let frames = waitsForFirst ? "retry: 0\n" + first : policy.frame(after: first) + last
                    return .fragmentedSSE(frames, end: !waitsForFirst && !policy.acceptsControl)
                }
                if count == 2, policy.resumes, request.headers["last-event-id"] == s5Cursor {
                    return .fragmentedSSE(policy.frame(after: "") + last, end: true)
                }
            }
            return s5BasicReply(request, version: revision, session: s5Session)
        }) { peer, fixtureURL in
            try await withClient(s5Endpoint(fixtureURL), options: .init(
                timeout: .seconds(3), bearerToken: s5Bearer, legacyVersion: revision
            )) { client in
                let handle = try await client.backgroundEvents()
                var events = handle.makeAsyncIterator()
                if policy == .afterJSON || policy.resumes {
                    let firstNotification = try await events.next()
                    #expect(firstNotification?.method == "notifications/resources/list_changed")
                    let initial = peer.posts.first { $0.s5GET }
                    let get = try #require(initial)
                    let next = policy.resumes
                        ? RawReply("0\r\n\r\n")
                        : s5Chunk(policy.frame(after: "") + last, end: true)
                    try await peer.send(next, on: get)
                }
                if policy.acceptsControl {
                    let lastNotification = try await events.next()
                    #expect(lastNotification?.method == "notifications/tools/list_changed")
                } else {
                    await #expect(throws: HTTPBackgroundEventsError.protocolViolation) { try await events.next() }
                    #expect(try await events.next() == nil)
                }
                await handle.cancel()
            }
            try s5CheckEmptyDataResume(peer, policy, background: true)
            s5CheckRoute(peer, version: revision, session: s5Session, calls: 0)
        }
    }

    @Test
    func zeroRetryStillHonorsMinimumPOSTResumeDelay() async throws {
        let revision = ProtocolVersion.v2025_11_25
        let origin = Mutex<RecordedPost?>(nil)
        try await withRawPeer(route: { request, _ in
            if request.method == "tools/call" {
                origin.withLock { $0 = request }
                return .fragmentedSSE(s5Priming())
            }
            if request.s5GET, let call = origin.withLock({ $0 }) {
                return .fragmentedSSE(s5Frame(call.result(s5Result)), end: true)
            }
            return s5BasicReply(request, version: revision)
        }) { peer, fixtureURL in
            try await withClient(s5Endpoint(fixtureURL), options: .init(
                timeout: .seconds(3), bearerToken: s5Bearer, legacyVersion: revision
            )) { client in
                let call = Task { try await client.callTool("retry-zero") }
                defer { call.cancel() }
                try await waitForPeer {
                    guard let request = origin.withLock({ $0 }) else { return false }
                    return peer.hasWritten(request.id)
                }
                let post = try #require(origin.withLock { $0 })
                // Take the timestamp before allowing EOF. Peer scheduling can add time,
                // but cannot make a conforming reconnect arrive before this lower bound.
                let beforeEOF = ContinuousClock.now
                try await peer.send(RawReply("0\r\n\r\n"), on: post)
                #expect(try await call.value.value.content == [.text("terminal")])
                let observed = peer.posts.first { $0.s5GET }
                let resume = try #require(observed)
                #expect(beforeEOF.duration(to: resume.receivedAt) >= .milliseconds(10))
                #expect(resume.headers["last-event-id"] == s5Cursor)
            }
            #expect(peer.posts.filter(\.s5GET).count == 1)
            s5CheckRoute(peer, version: revision, session: nil)
        }
    }
}

extension HTTPLegacyReplayS5ClientContractTests {
    @Test(arguments: s5Revisions)
    func identicalLogWithOpaqueIDIsDeliveredAgainOnResume(_ revision: ProtocolVersion) async throws {
        let original = Mutex<(call: RecordedPost, frame: String)?>(nil)
        try await withRawPeer(route: { request, _ in
            if request.method == "tools/call" {
                let message: JSONValue = [
                    "jsonrpc": "2.0", "method": "notifications/message",
                    "params": ["level": "info", "data": "same bytes"],
                ]
                let frame = s5Frame(message.description, id: s5Cursor)
                original.withLock { $0 = (request, frame) }
                return .fragmentedSSE("retry: 0\n" + frame, end: true)
            }
            if request.s5GET, let accepted = original.withLock({ $0 }) {
                return .fragmentedSSE(accepted.frame + s5Frame(accepted.call.result(s5Result)), end: true)
            }
            return s5BasicReply(request, version: revision)
        }) { peer, fixtureURL in
            try await withClient(s5Endpoint(fixtureURL), options: .init(
                timeout: .seconds(3), bearerToken: s5Bearer, legacyVersion: revision
            )) { client in
                let logs = await client.logMessages(bufferSize: 4)
                let result = try await client.callTool("repeated-notification")
                #expect(result.value.content == [.text("terminal")])
                await client.close()
                var iterator = logs.makeAsyncIterator()
                #expect(await iterator.next()?.data == "same bytes")
                #expect(await iterator.next()?.data == "same bytes")
                #expect(await iterator.next() == nil)
            }
            let gets = peer.posts.filter { $0.s5GET }
            try #require(gets.count == 1)
            #expect(gets[0].headers["last-event-id"] == s5Cursor)
            s5CheckRoute(peer, version: revision, session: nil)
        }
    }
}
