import Foundation
import LimbClient
import LimbCore
@testable import LimbHTTPClient
import NIOCore
import Synchronization
import Testing

private let version = "2025-11-25"
private let options = HTTPClientOptions(
    timeout: .seconds(3), maxPending: 1, bearerToken: "background-fixture", legacyVersion: .v2025_11_25
)

private extension RecordedPost {
    var isGET: Bool { requestLine.hasPrefix("GET ") }
    var isDELETE: Bool { requestLine.hasPrefix("DELETE ") }
}

private extension RawHTTPPeer {
    var gets: [RecordedPost] { posts.filter(\.isGET) }

    func awaitGET(_ index: Int = 0) async throws -> RecordedPost {
        try await waitForPeer { self.gets.count > index }
        return try #require(gets.dropFirst(index).first)
    }
}

private func legacyReply(
    _ request: RecordedPost, session: String? = "background", fields: [String] = []
) -> RawReply {
    switch request.method {
    case "initialize":
        return .fixed(request.result([
            "protocolVersion": .string(version),
            "capabilities": ["tools": [:], "logging": [:]],
            "serverInfo": ["name": "background-peer", "version": "1"],
        ]), fields: fields + (session.map { ["Mcp-Session-Id: \($0)"] } ?? []))
    case "notifications/initialized": return .fixed(status: 202, fields: fields)
    case "tools/list": return .fixed(request.result(["tools": []]))
    default: return .fixed(status: 204)
    }
}

private func frame(_ json: JSONValue, id: String? = nil) -> String {
    (id.map { "id: \($0)\n" } ?? "") + "data: \(json.description)\n\n"
}

private func notice(_ method: String, params: JSONObject = [:], id: String? = nil) -> String {
    frame(["jsonrpc": "2.0", "method": .string(method), "params": .object(params)], id: id)
}

private func chunk(_ payload: String) -> RawReply {
    RawReply("\(String(payload.utf8.count, radix: 16))\r\n\(payload)\r\n")
}

private func assertGET(_ request: RecordedPost, session: String?, cursor: String? = nil) {
    #expect(request.requestLine == "GET /mcp?route=fixture HTTP/1.1")
    #expect(request.headers["accept"] == "text/event-stream")
    #expect(request.headers["authorization"] == "Bearer background-fixture")
    #expect(request.headers["mcp-protocol-version"] == version)
    #expect(request.headers["mcp-session-id"] == session)
    #expect(request.headers["last-event-id"] == cursor)
    #expect(request.headers["content-type"] == nil)
    #expect(request.body == .null)
}

@Suite(.timeLimit(.minutes(1)))
struct HTTPBackgroundContractTests {
    @Test(arguments: [201, 204, 302, 401, 403, 404, 405, 429, 503])
    func terminalStatusIsReportedByIteratorAndDoesNotRetry(_ status: Int) async throws {
        let challenge = "Bearer realm=\"background\""
        try await withRawPeer(route: { request, _ in
            if request.isGET {
                return .fixed(status: status, fields: ["WWW-Authenticate: \(challenge)"])
            }
            return legacyReply(request, session: nil)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                #expect(try await client.listTools().value.items.isEmpty)
                #expect(peer.posts.map(\.method) == ["initialize", "notifications/initialized", "tools/list"])
                for size in [0, 129] {
                    await #expect(throws: HTTPBackgroundEventsError.invalidBufferSize) {
                        try await client.backgroundEvents(bufferSize: size)
                    }
                }
                #expect(peer.gets.isEmpty)
                let handle = try await client.backgroundEvents()
                var iterator = handle.makeAsyncIterator()
                switch status {
                case 204: #expect(try await iterator.next() == nil)
                case 201:
                    await #expect(throws: HTTPBackgroundEventsError.protocolViolation) { try await iterator.next() }
                case 401, 403:
                    await #expect(throws: HTTPBackgroundEventsError.authorization(status: status, challenges: [challenge])) {
                        try await iterator.next()
                    }
                case 405:
                    await #expect(throws: HTTPBackgroundEventsError.unavailable) { try await iterator.next() }
                default:
                    await #expect(throws: HTTPBackgroundEventsError.rejected(status: status)) { try await iterator.next() }
                }
                #expect(try await iterator.next() == nil)
                await handle.cancel()
                try #require(peer.gets.count == 1)
                assertGET(try #require(peer.gets.first), session: nil)
            }
            #expect(peer.gets.count == 1)
            #expect(peer.posts.filter(\.isDELETE).isEmpty)
        }
    }

    @Test func modernRejectsWithoutOpeningGET() async throws {
        try await withRawPeer(route: { request, _ in
            .fixed(request.result(modernDiscovery))
        }) { peer, url in
            try await withClient(url) { client in
                await #expect(throws: HTTPBackgroundEventsError.unsupportedTransport) {
                    try await client.backgroundEvents()
                }
                #expect(peer.posts.count == 1)
                #expect(peer.gets.isEmpty)
            }
        }
    }

    @Test func oneAdmissionBeforeHeadAndCancellationReleasesSocketAndSlot() async throws {
        try await withRawPeer(route: { request, _ in
            request.isGET ? RawReply("") : legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let handles = try await withThrowingTaskGroup(of: HTTPBackgroundEvents?.self) { group in
                    for _ in 0..<8 {
                        group.addTask {
                            do { return try await client.backgroundEvents() }
                            catch HTTPBackgroundEventsError.alreadyListening { return nil }
                        }
                    }
                    var accepted: [HTTPBackgroundEvents] = []
                    for try await handle in group {
                        if let handle { accepted.append(handle) }
                    }
                    return accepted
                }
                try #require(handles.count == 1)
                let handle = try #require(handles.first)
                let get = try await peer.awaitGET()
                assertGET(get, session: "background")
                var iterator = handle.makeAsyncIterator()
                var duplicate = handle.makeAsyncIterator()
                await #expect(throws: HTTPBackgroundEventsError.alreadyIterating) { try await duplicate.next() }
                await handle.cancel()
                await handle.cancel()
                #expect(try await iterator.next() == nil)
                try await waitForPeer { !peer.openConnections.contains(get.connection) }
                let next = try await client.backgroundEvents()
                let second = try await peer.awaitGET(1)
                assertGET(second, session: "background")
                await next.cancel()
                #expect(peer.posts.filter(\.isDELETE).isEmpty)
                #expect(peer.posts.filter { $0.method == "notifications/cancelled" }.isEmpty)
            }
            #expect(peer.posts.filter(\.isDELETE).count == 1)
        }
    }

    @Test func droppedHandleAndDroppedIteratorRetireTheGET() async throws {
        try await withRawPeer(route: { request, _ in
            request.isGET ? .stream(notice("notifications/custom")) : legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                var unused: HTTPBackgroundEvents? = try await client.backgroundEvents()
                let first = try await peer.awaitGET()
                #expect(unused != nil)
                unused = nil
                try await waitForPeer { !peer.openConnections.contains(first.connection) }
                let deadline = ContinuousClock.now + .seconds(3)
                while true {
                    do {
                        let handle = try await client.backgroundEvents()
                        for try await event in handle {
                            #expect(event.method == "notifications/custom")
                            break
                        }
                        break
                    } catch HTTPBackgroundEventsError.alreadyListening where ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
                let second = try await peer.awaitGET(1)
                try await waitForPeer { !peer.openConnections.contains(second.connection) }
                #expect(peer.posts.filter(\.isDELETE).isEmpty)
            }
        }
    }
}

private final class ProgressMessages: Sendable {
    let values = Mutex<[String]>([])
}

extension HTTPBackgroundContractTests {
    @Test(arguments: [false, true])
    func backgroundCannotCompleteOrCancelPendingPOST(_ rejectHead: Bool) async throws {
        let progress = ProgressMessages()
        try await withRawPeer(route: { request, _ in
            if request.params["name"] == "completed" {
                return .fixed(request.result(["content": [["type": "text", "text": "completed"]]]))
            }
            if request.isGET || request.method == "tools/call" { return RawReply("") }
            return legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let logs = await client.logMessages(bufferSize: 4)
                _ = try await client.callTool("completed", options: .init(onProgress: { update in
                    progress.values.withLock { $0.append(update.message ?? "") }
                }))
                let finished = try #require(peer.posts.first { $0.params["name"] == "completed" })
                let staleToken = try #require(finished.params["_meta"]?["progressToken"])
                let handle = try await client.backgroundEvents()
                let get = try await peer.awaitGET()
                let call = Task {
                    let deadline = ContinuousClock.now + .seconds(3)
                    while true {
                        do {
                            return try await client.callTool("hold", options: .init(timeout: .seconds(3), onProgress: { update in
                                progress.values.withLock { $0.append(update.message ?? "") }
                            }))
                        } catch ClientError.overloaded where ContinuousClock.now < deadline {
                            try await Task.sleep(for: .milliseconds(5))
                        }
                    }
                }
                defer { call.cancel() }
                try await waitForPeer { peer.posts.contains { $0.params["name"] == "hold" } }
                let post = try #require(peer.posts.first { $0.params["name"] == "hold" })
                var iterator = handle.makeAsyncIterator()
                if rejectHead {
                    try await peer.send(.fixed(status: 405), on: get)
                    await #expect(throws: HTTPBackgroundEventsError.unavailable) { try await iterator.next() }
                } else {
                    let token = try #require(post.params["_meta"]?["progressToken"])
                    #expect(token != staleToken)
                    let events = notice("notifications/progress", params: [
                        "progressToken": "foreign", "progress": 8, "message": "foreign",
                    ]) + notice("notifications/progress", params: [
                        "progressToken": staleToken, "progress": 9, "message": "stale",
                    ]) + notice("notifications/progress", params: [
                        "progressToken": token, "progress": 1, "message": "active",
                    ]) + notice("notifications/cancelled", params: ["requestId": post.id])
                        + notice("notifications/message", params: ["level": "warning", "data": "background log"])
                        + notice("notifications/unknown_fixture", params: ["value": "café"])
                    try await peer.send(.stream(events), on: get)
                    let log = try #require(try await iterator.next())
                    #expect(log.method == "notifications/message")
                    let event = try #require(try await iterator.next())
                    #expect(event.method == "notifications/unknown_fixture")
                    #expect(event.params == ["value": "café"])
                    try await waitForPeer { progress.values.withLock { !$0.isEmpty } }
                    let spoofed = "data: " + post.result(["content": [["type": "text", "text": "spoofed"]]]) + "\n\n"
                    try await peer.send(chunk(spoofed), on: get)
                    await #expect(throws: HTTPBackgroundEventsError.protocolViolation) { try await iterator.next() }
                }
                try await peer.send(.fixed(post.result(["content": [["type": "text", "text": "foreground"]]])), on: post)
                #expect(try await call.value.value.content == [.text("foreground")])
                if !rejectHead {
                    #expect(progress.values.withLock { $0 } == ["active"])
                    await client.close()
                    var logIterator = logs.makeAsyncIterator()
                    #expect(await logIterator.next()?.data == "background log")
                }
            }
            #expect(peer.gets.count == 1)
            #expect(peer.posts.filter { $0.method == "tools/call" }.compactMap {
                $0.params["name"]?.stringValue
            } == ["completed", "hold"])
        }
    }

    @Test func backgroundAndForegroundResumeTheirOwnCursor() async throws {
        let foreground = BackgroundRecordedPost()
        try await withRawPeer(route: { request, _ in
            if request.isGET {
                switch request.headers["last-event-id"] {
                case "foreground-cursor":
                    guard let post = foreground.request.withLock({ $0 }) else { return .fixed(status: 500) }
                    return .stream("data: " + post.result(["tools": []]) + "\n\n")
                case "background-cursor":
                    return .stream(notice("notifications/duplicate", id: "background-cursor")
                        + notice("notifications/next"))
                case nil:
                    return .stream(notice("notifications/first", id: "background-cursor") + "retry: 50\n\n", end: true)
                default: return .fixed(status: 500)
                }
            }
            if request.method == "tools/list" {
                foreground.request.withLock { $0 = request }
                return .stream("retry: 10\nid: foreground-cursor\n\n", end: true)
            }
            return legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let handle = try await client.backgroundEvents()
                var iterator = handle.makeAsyncIterator()
                #expect(try await iterator.next()?.method == "notifications/first")
                async let result = client.listTools()
                #expect(try await iterator.next()?.method == "notifications/duplicate")
                #expect(try await iterator.next()?.method == "notifications/next")
                #expect(try await result.value.items.isEmpty)
                await handle.cancel()
            }
            let initial = try #require(peer.gets.first)
            let background = try #require(peer.gets.first { $0.headers["last-event-id"] == "background-cursor" })
            let resumed = try #require(peer.gets.first { $0.headers["last-event-id"] == "foreground-cursor" })
            assertGET(initial, session: "background")
            assertGET(background, session: "background", cursor: "background-cursor")
            assertGET(resumed, session: "background", cursor: "foreground-cursor")
            #expect(initial.receivedAt.duration(to: background.receivedAt) >= .milliseconds(50))
            #expect(peer.gets.count == 3)
            #expect(peer.posts.filter { $0.method == "tools/list" }.count == 1)
        }
    }

    @Test func cleanEmptyStreamsAndRetryOnlyMetadataDoNotConsumeFailureAllowance() async throws {
        try await withRawPeer(route: { request, count in
            if request.isGET {
                if count <= 6 { return .stream(count == 1 ? "retry: 35\n\n" : "", end: true) }
                if count == 7 { return .stream(notice("notifications/after_empty"), end: true) }
                return .fixed(status: 204)
            }
            return legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let handle = try await client.backgroundEvents()
                var iterator = handle.makeAsyncIterator()
                #expect(try await iterator.next()?.method == "notifications/after_empty")
                #expect(try await iterator.next() == nil)
            }
            let requests = peer.gets
            try #require(requests.count == 8)
            for (previous, next) in zip(requests, requests.dropFirst()) {
                #expect(previous.receivedAt.duration(to: next.receivedAt) >= .milliseconds(35))
            }
            #expect(requests.allSatisfy { $0.headers["last-event-id"] == nil })
        }
    }

    @Test(arguments: [false, true])
    func consecutiveFailuresAreBoundedAndDoNotRetryImmediately(_ headTimeout: Bool) async throws {
        let policy = HTTPClientOptions(timeout: .milliseconds(350), legacyVersion: .v2025_11_25)
        try await withRawPeer(route: { request, _ in
            request.isGET ? (headTimeout ? RawReply("") : .lost) : legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: policy) { client in
                let handle = try await client.backgroundEvents()
                var iterator = handle.makeAsyncIterator()
                let error: HTTPBackgroundEventsError = headTimeout ? .timedOut : .connectionLost
                await #expect(throws: error) { try await iterator.next() }
            }
            let requests = peer.gets
            try #require(requests.count == 4)
            for (previous, next) in zip(requests, requests.dropFirst()) {
                #expect(previous.receivedAt.duration(to: next.receivedAt) >= .milliseconds(250))
            }
        }
    }

    @Test func cancelInterruptsServerBackoffAndCloseReleasesAnIdleBody() async throws {
        let policy = HTTPClientOptions(timeout: .milliseconds(350), legacyVersion: .v2025_11_25)
        try await withRawPeer(route: { request, count in
            if request.isGET {
                return count == 1 ? .stream("retry: 86400000\n" + notice("notifications/retry_armed"), end: true) : .stream()
            }
            return legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: policy) { client in
                let backingOff = try await client.backgroundEvents()
                var backingOffIterator = backingOff.makeAsyncIterator()
                #expect(try await backingOffIterator.next()?.method == "notifications/retry_armed")
                let start = ContinuousClock.now
                await backingOff.cancel()
                #expect(start.duration(to: .now) < .seconds(2))
                #expect(peer.gets.count == 1)
                let idle = try await client.backgroundEvents()
                let request = try await peer.awaitGET(1)
                // The body remains usable past the configured head timeout.
                try await Task.sleep(for: .milliseconds(500))
                try await peer.send(chunk(notice("notifications/after_idle")), on: request)
                var iterator = idle.makeAsyncIterator()
                #expect(try await iterator.next()?.method == "notifications/after_idle")
                await client.close()
                #expect(try await iterator.next() == nil)
                try await waitForPeer { !peer.openConnections.contains(request.connection) }
            }
            #expect(peer.gets.count == 2)
            #expect(peer.posts.filter(\.isDELETE).count == 1)
        }
    }
}

private final class BackgroundRecordedPost: Sendable {
    let request = Mutex<RecordedPost?>(nil)
}

private func serverRequest(_ method: String, id: String) -> String {
    frame(["jsonrpc": "2.0", "method": .string(method), "id": .string(id)])
}

extension HTTPBackgroundContractTests {
    @Test(arguments: ["accepted", "nonempty", "wrong-success", "authorization", "timeout", "cancel"])
    func reverseControlsAreSequentialAndRequireEmpty202(_ outcome: String) async throws {
        let challenge = "Bearer realm=\"reverse\""
        try await withRawPeer(route: { request, _ in
            if request.isGET {
                return .stream(serverRequest("ping", id: "ping-id")
                    + serverRequest("fixture/unsupported", id: "unknown-id")
                    + notice("notifications/after_reverse"))
            }
            if request.id == "ping-id" { return RawReply("") }
            if request.id == "unknown-id" { return .fixed(status: 202) }
            return legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let handle = try await client.backgroundEvents()
                try await waitForPeer { peer.posts.contains { $0.id == "ping-id" } }
                let ping = try #require(peer.posts.first { $0.id == "ping-id" })
                let get = try await peer.awaitGET()
                #expect(ping.connection != get.connection)
                #expect(ping.requestLine == "POST /mcp?route=fixture HTTP/1.1")
                #expect(ping.headers["mcp-session-id"] == "background")
                #expect(ping.headers["mcp-protocol-version"] == version)
                #expect(ping.headers["authorization"] == "Bearer background-fixture")
                #expect(ping.body == ["jsonrpc": "2.0", "id": "ping-id", "result": [:]])
                let initialize = try #require(peer.posts.first)
                #expect(initialize.params["capabilities"] == [:])
                #expect(peer.posts.filter { $0.id == "unknown-id" }.isEmpty)
                #expect(try await client.listTools().value.items.isEmpty)

                var iterator = handle.makeAsyncIterator()
                switch outcome {
                case "accepted":
                    try await peer.send(.fixed(status: 202), on: ping)
                    #expect(try await iterator.next()?.method == "notifications/after_reverse")
                    let unknown = try #require(peer.posts.first { $0.id == "unknown-id" })
                    #expect(unknown.body["error"]?["code"] == -32601)
                    #expect(unknown.body["result"] == nil)
                    #expect(unknown.headers["mcp-session-id"] == "background")
                    await handle.cancel()
                case "cancel":
                    await handle.cancel()
                    #expect(try await iterator.next() == nil)
                case "timeout":
                    await #expect(throws: HTTPBackgroundEventsError.timedOut) { try await iterator.next() }
                case "authorization":
                    try await peer.send(.fixed(status: 401, fields: ["WWW-Authenticate: \(challenge)"]), on: ping)
                    await #expect(throws: HTTPBackgroundEventsError.authorization(status: 401, challenges: [challenge])) {
                        try await iterator.next()
                    }
                default:
                    let reply = outcome == "nonempty" ? RawReply.fixed("x", status: 202) : .fixed(status: 200)
                    try await peer.send(reply, on: ping)
                    await #expect(throws: HTTPBackgroundEventsError.protocolViolation) { try await iterator.next() }
                }
                try await waitForPeer {
                    !peer.openConnections.contains(get.connection) && !peer.openConnections.contains(ping.connection)
                }
            }
            #expect(peer.gets.count == 1)
            #expect(peer.posts.filter { $0.id == "ping-id" }.count == 1)
            #expect(peer.posts.filter { $0.id == "unknown-id" }.count == (outcome == "accepted" ? 1 : 0))
        }
    }

    @Test(arguments: [false, true])
    func stateful404ExpiresGenerationWithoutReplayingPendingPOST(_ reverse: Bool) async throws {
        try await withRawPeer(route: { request, count in
            if request.method == "initialize" { return legacyReply(request, session: "generation-\(count)") }
            if request.isGET, request.headers["mcp-session-id"] == "generation-1" {
                if request.headers["last-event-id"] == "old-cursor" { return RawReply("") }
                return .stream(notice("notifications/old", id: "old-cursor")
                    + (reverse ? serverRequest("ping", id: "expire") : ""), end: !reverse)
            }
            if request.id == "expire" || request.method == "tools/call" { return RawReply("") }
            return request.isGET ? .fixed(status: 204) : legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let handle = try await client.backgroundEvents()
                var iterator = handle.makeAsyncIterator()
                #expect(try await iterator.next()?.method == "notifications/old")
                let pending = Task { try await client.callTool("held") }
                defer { pending.cancel() }
                try await waitForPeer { peer.posts.contains { $0.method == "tools/call" } }
                let fault: RecordedPost
                if reverse {
                    try await waitForPeer { peer.posts.contains { $0.id == "expire" } }
                    fault = try #require(peer.posts.first { $0.id == "expire" })
                } else {
                    fault = try await peer.awaitGET(1)
                    assertGET(fault, session: "generation-1", cursor: "old-cursor")
                }
                try await peer.send(.fixed(status: 404), on: fault)
                await #expect(throws: HTTPBackgroundEventsError.sessionExpired) { try await iterator.next() }
                await #expect(throws: ClientError.connectionLost(.unknown)) { try await pending.value }
                let deadline = ContinuousClock.now + .seconds(3)
                while true {
                    do {
                        #expect(try await client.listTools().value.items.isEmpty)
                        break
                    } catch ClientError.recovering where ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
                #expect(try await iterator.next() == nil)
                #expect(peer.gets.count == (reverse ? 1 : 2))
                let next = try await client.backgroundEvents()
                var nextIterator = next.makeAsyncIterator()
                #expect(try await nextIterator.next() == nil)
                assertGET(try #require(peer.gets.last), session: "generation-2")
            }
            #expect(peer.posts.filter { $0.method == "initialize" }.count == 2)
            #expect(peer.posts.filter { $0.method == "tools/call" }.count == 1)
            #expect(peer.posts.filter(\.isDELETE).compactMap { $0.headers["mcp-session-id"] } == ["generation-2"])
        }
    }

    @Test(arguments: ["count", "partial-bytes", "frame"])
    func oversizedBackgroundMaintainsItsOldestPrefix(_ boundary: String) async throws {
        let policy = HTTPClientOptions(
            timeout: .seconds(3), maxFrameBytes: boundary == "frame" ? 1024 : 4096,
            maxBufferedBytes: 2048, legacyVersion: .v2025_11_25
        )
        try await withRawPeer(route: { request, _ in
            if request.isGET { return .stream(notice("notifications/first") + serverRequest("ping", id: "prefix")) }
            if request.id == "prefix" { return .fixed(status: 202) }
            return legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: policy) { client in
                let handle = try await client.backgroundEvents(bufferSize: boundary == "count" ? 1 : 32)
                let get = try await peer.awaitGET()
                try await waitForPeer { peer.posts.contains { $0.id == "prefix" } }
                let body = boundary == "count" ? notice("notifications/overflow")
                    : "data: " + String(repeating: "a", count: boundary == "frame" ? 1200 : 3000)
                try await peer.send(chunk(body), on: get)
                try await waitForPeer { !peer.openConnections.contains(get.connection) }
                #expect(try await client.listTools().value.items.isEmpty)
                var iterator = handle.makeAsyncIterator()
                #expect(try await iterator.next()?.method == "notifications/first")
                let error: HTTPBackgroundEventsError = boundary == "frame" ? .protocolViolation : .bufferOverflow
                await #expect(throws: error) { try await iterator.next() }
                #expect(try await iterator.next() == nil)
            }
            #expect(peer.gets.count == 1)
        }
    }

    @Test func heldTerminalPrefixChargesNextHandleButNotPOSTAndDropFreesBudget() async throws {
        let policy = HTTPClientOptions(
            timeout: .seconds(3), maxFrameBytes: 4096, maxBufferedBytes: 2048, legacyVersion: .v2025_11_25
        )
        let event = notice("notifications/large", params: ["bytes": .string(String(repeating: "x", count: 1050))])
        try await withRawPeer(route: { request, _ in
            if request.isGET { return .stream(event + serverRequest("ping", id: "held-prefix")) }
            if request.id == "held-prefix" { return .fixed(status: 202) }
            return legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: policy) { client in
                var held: HTTPBackgroundEvents? = try await client.backgroundEvents()
                try await waitForPeer { peer.posts.contains { $0.id == "held-prefix" } }
                await held?.cancel()
                let blocked = try await client.backgroundEvents()
                var blockedIterator = blocked.makeAsyncIterator()
                await #expect(throws: HTTPBackgroundEventsError.bufferOverflow) { try await blockedIterator.next() }
                #expect(try await client.listTools().value.items.isEmpty)
                #expect(held != nil)
                held = nil
                let fresh = try await client.backgroundEvents()
                var freshIterator = fresh.makeAsyncIterator()
                #expect(try await freshIterator.next()?.method == "notifications/large")
                await fresh.cancel()
            }
            #expect(peer.gets.count == 3)
            #expect(peer.posts.filter { $0.id == "held-prefix" }.count >= 1)
        }
    }
}

extension HTTPBackgroundContractTests {
    @Test func noGETBeforeInitializedAcknowledgmentOrWithoutExplicitAdmission() async throws {
        try await withRawPeer(route: { request, _ in
            if request.method == "notifications/initialized" { return RawReply("") }
            return request.isGET ? .fixed(status: 204) : legacyReply(request)
        }) { peer, url in
            let connecting = Task { try await Client.connect(http: .init(url), options: options) }
            defer { connecting.cancel() }
            try await waitForPeer { peer.posts.contains { $0.method == "notifications/initialized" } }
            let notification = try #require(peer.posts.first { $0.method == "notifications/initialized" })
            #expect(peer.posts.map(\.method) == ["initialize", "notifications/initialized"])
            try await peer.send(.fixed(status: 202), on: notification)
            let client = try await connecting.value
            do {
                #expect(try await client.listTools().value.items.isEmpty)
                #expect(peer.gets.isEmpty)
                let handle = try await client.backgroundEvents()
                var iterator = handle.makeAsyncIterator()
                #expect(try await iterator.next() == nil)
                let get = try await peer.awaitGET()
                #expect(get.receivedAt > notification.receivedAt)
            } catch {
                await client.close()
                throw error
            }
            await client.close()
            #expect(peer.gets.count == 1)
        }
    }

    @Test(arguments: ["media", "JSON", "batch"])
    func malformedBackgroundResponseTerminatesWithoutRetry(_ fault: String) async throws {
        try await withRawPeer(route: { request, _ in
            guard request.isGET else { return legacyReply(request) }
            switch fault {
            case "media": return .fixed("{}", media: "application/json")
            case "JSON": return .stream("id: bad\ndata: {\n\n", end: true)
            default: return .stream("data: [{\"jsonrpc\":\"2.0\",\"method\":\"notifications/batch\"}]\n\n", end: true)
            }
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let handle = try await client.backgroundEvents()
                var iterator = handle.makeAsyncIterator()
                await #expect(throws: HTTPBackgroundEventsError.protocolViolation) { try await iterator.next() }
                #expect(try await iterator.next() == nil)
                #expect(try await client.listTools().value.items.isEmpty)
            }
            #expect(peer.gets.count == 1)
        }
    }

    @Test func cancellingIteratorTaskReleasesTheGETWithoutClosingClient() async throws {
        try await withRawPeer(route: { request, _ in
            request.isGET ? .stream(notice("notifications/ready")) : legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let handle = try await client.backgroundEvents()
                let ready = ProgressMessages()
                let consumer = Task {
                    var iterator = handle.makeAsyncIterator()
                    let first = try await iterator.next()
                    ready.values.withLock { $0.append(first?.method ?? "") }
                    return try await iterator.next()
                }
                defer { consumer.cancel() }
                try await waitForPeer { ready.values.withLock { !$0.isEmpty } }
                #expect(ready.values.withLock { $0 } == ["notifications/ready"])
                let get = try await peer.awaitGET()
                consumer.cancel()
                await #expect(throws: CancellationError.self) { try await consumer.value }
                try await waitForPeer { !peer.openConnections.contains(get.connection) }
                let next = try await client.backgroundEvents()
                let reopenedGET = try await peer.awaitGET(1)
                assertGET(reopenedGET, session: "background")
                #expect(try await client.listTools().value.items.isEmpty)
                await next.cancel()
                #expect(peer.posts.filter(\.isDELETE).isEmpty)
            }
            #expect(peer.gets.count == 2)
            #expect(peer.posts.filter { $0.method == "notifications/cancelled" }.isEmpty)
        }
    }
}

extension HTTPBackgroundContractTests {
    @Test func unreadLogMirrorRetainsBackgroundBytesAfterRawConsumption() async throws {
        let policy = HTTPClientOptions(
            timeout: .seconds(3), maxFrameBytes: 4096, maxBufferedBytes: 2048, legacyVersion: .v2025_11_25
        )
        let payloads = (1...4).map { index in
            "log-\(index)-" + String(repeating: "x", count: 535)
        }
        let messages = payloads.map { notice("notifications/message", params: ["level": "info", "data": .string($0)]) }
        try #require(messages.allSatisfy { (600...650).contains($0.utf8.count) })
        try await withRawPeer(route: { request, _ in
            request.isGET ? .stream() : legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: policy) { client in
                let logs = await client.logMessages(bufferSize: 8)
                let handle = try await client.backgroundEvents()
                var raw = handle.makeAsyncIterator()
                let request = try await peer.awaitGET()
                for (message, payload) in zip(messages.prefix(3), payloads.prefix(3)) {
                    try await peer.send(chunk(message), on: request)
                    let event = try #require(try await raw.next())
                    #expect(event.method == "notifications/message")
                    #expect(event.params["data"] == .string(payload))
                }
                try await peer.send(chunk(try #require(messages.last)), on: request)
                await #expect(throws: HTTPBackgroundEventsError.bufferOverflow) { try await raw.next() }
                await handle.cancel()
                #expect(try await client.listTools().value.items.isEmpty)
                await client.close()
                var logIterator = logs.makeAsyncIterator()
                var retained: [JSONValue] = []
                while let log = await logIterator.next() {
                    retained.append(log.data)
                }
                #expect(retained == payloads.prefix(3).map { .string($0) })
            }
            #expect(peer.gets.count == 1)
        }
    }

    @Test(arguments: ["cancel", "foreign-progress"])
    func ignoredNotificationsDoNotResetInterruptedAttemptCount(_ ignored: String) async throws {
        let message = ignored == "cancel"
            ? notice("notifications/cancelled", params: ["requestId": 987])
            : notice("notifications/progress", params: ["progressToken": "foreign", "progress": 1])
        try await withRawPeer(route: { request, count in
            guard request.isGET else { return legacyReply(request) }
            if count > 4 { return .fixed(status: 204) }
            // Missing chunked terminator makes the body interruption observably different from clean EOF.
            return .fragmentedSSE("retry: 10\n\n" + message, closes: true)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let handle = try await client.backgroundEvents()
                var raw = handle.makeAsyncIterator()
                await #expect(throws: HTTPBackgroundEventsError.connectionLost) { try await raw.next() }
                #expect(try await raw.next() == nil)
            }
            try #require(peer.gets.count == 4)
            #expect(peer.gets.allSatisfy { $0.headers["last-event-id"] == nil })
        }
    }

    @Test func progressBeforeOriginalPOSTWriterDemandIsIgnored() async throws {
        let gate = NextHTTPConnectionGate()
        let progress = ProgressMessages()
        let predictedToken: JSONValue = 1
        try await withRawPeer(route: { request, _ in
            if request.isGET { return .stream() }
            if request.id == "progress-barrier" { return .fixed(status: 202) }
            if request.method == "tools/call" {
                let token = request.params["_meta"]?["progressToken"] ?? .null
                return .stream(notice("notifications/progress", params: [
                    "progressToken": token, "progress": 1, "message": "written",
                ]) + "data: " + request.result(["content": [["type": "text", "text": "ok"]]]) + "\n\n")
            }
            return legacyReply(request, fields: ["Connection: close"])
        }) { peer, url in
            let client = try await Client.connectHTTP(.init(url), options: options, http1ConnectionInitializer: { channel in
                gate.initialize(channel)
            })
            do {
                let handle = try await client.backgroundEvents()
                let get = try await peer.awaitGET()
                gate.arm()
                let call = Task {
                    try await client.callTool("writer-gate", options: .init(timeout: .seconds(5), onProgress: { update in
                        progress.values.withLock { $0.append(update.message ?? "") }
                    }))
                }
                defer { call.cancel() }
                try await waitForPeer { gate.hasHeldConnection }
                #expect(peer.posts.filter { $0.method == "tools/call" }.isEmpty)
                let early = notice("notifications/progress", params: [
                    "progressToken": predictedToken, "progress": 10, "message": "before-writer",
                ])
                try await peer.send(chunk(early + serverRequest("ping", id: "progress-barrier")), on: get)
                try await waitForPeer { peer.posts.contains { $0.id == "progress-barrier" } }
                #expect(peer.posts.filter { $0.method == "tools/call" }.isEmpty)
                gate.release()
                #expect(try await call.value.value.content == [.text("ok")])
                let post = try #require(peer.posts.first { $0.method == "tools/call" })
                #expect(post.id == 1)
                #expect(post.params["_meta"]?["progressToken"] == predictedToken)
                try await waitForPeer { progress.values.withLock { !$0.isEmpty } }
                await handle.cancel()
                await client.close()
                #expect(progress.values.withLock { $0 } == ["written"])
            } catch {
                gate.release()
                await client.close()
                throw error
            }
            #expect(peer.gets.count == 1)
            #expect(peer.posts.filter { $0.method == "tools/call" }.count == 1)
        }
    }
}

extension HTTPBackgroundContractTests {
    @Test func reverse202WithUnfinishedEmptyBodyUsesControlDeadline() async throws {
        try await withRawPeer(route: { request, _ in
            if request.isGET { return .stream(serverRequest("ping", id: "stalled-body")) }
            if request.id == "stalled-body" {
                return RawReply("HTTP/1.1 202 Accepted\r\nTransfer-Encoding: chunked\r\n\r\n")
            }
            return legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let handle = try await client.backgroundEvents()
                var iterator = handle.makeAsyncIterator()
                try await waitForPeer { peer.hasWritten("stalled-body") }
                let post = try #require(peer.posts.first { $0.id == "stalled-body" })
                await #expect(throws: HTTPBackgroundEventsError.timedOut) { try await iterator.next() }
                #expect(post.receivedAt.duration(to: .now) >= .seconds(1))
                let get = try await peer.awaitGET()
                try await waitForPeer {
                    !peer.openConnections.contains(get.connection) && !peer.openConnections.contains(post.connection)
                }
                #expect(try await client.listTools().value.items.isEmpty)
            }
            #expect(peer.gets.count == 1)
            #expect(peer.posts.filter { $0.id == "stalled-body" }.count == 1)
        }
    }
}

extension HTTPBackgroundContractTests {
    @Test func repeatedBoundaryIsDeliveredAndCursorResetPreventsFreshGet() async throws {
        let event = notice("notifications/boundary", id: "boundary")
        try await withRawPeer(route: { request, count in
            guard request.isGET else { return legacyReply(request) }
            switch count {
            case 1: return .stream("retry: 0\n" + event, end: true)
            case 2: return .fragmentedSSE(event + "id:\n\n", closes: true)
            default: return .fixed(status: 204)
            }
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let handle = try await client.backgroundEvents()
                var iterator = handle.makeAsyncIterator()
                #expect(try await iterator.next()?.method == "notifications/boundary")
                #expect(try await iterator.next()?.method == "notifications/boundary")
                await #expect(throws: HTTPBackgroundEventsError.connectionLost) { try await iterator.next() }
                #expect(try await iterator.next() == nil)
            }
            let gets = peer.gets
            try #require(gets.count == 2)
            assertGET(gets[0], session: "background")
            assertGET(gets[1], session: "background", cursor: "boundary")
        }
    }
}

extension HTTPBackgroundContractTests {
    @Test func cleanResumedSocketsWithoutAdmissionExhaustConsecutiveReconnectAttempts() async throws {
        let cursor = "healthy-before-empty-resumes"
        try await withRawPeer(route: { request, count in
            guard request.isGET else { return legacyReply(request) }
            if count == 1 {
                return .stream("retry: 0\n" + notice("notifications/before_outage", id: cursor))
            }
            if count <= 6 {
                // Headers, comments and retry metadata do not prove the subscription made progress.
                return .stream(count.isMultiple(of: 2) ? ": idle\n\n" : "retry: 0\n\n", end: true)
            }
            return .fixed(status: 204)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let handle = try await client.backgroundEvents()
                var iterator = handle.makeAsyncIterator()
                #expect(try await iterator.next()?.method == "notifications/before_outage")
                let original = try await peer.awaitGET()
                try await peer.send(RawReply("0\r\n\r\n"), on: original)
                await #expect(throws: HTTPBackgroundEventsError.connectionLost) { try await iterator.next() }
                #expect(try await iterator.next() == nil)
                await handle.cancel()
            }
            let gets = peer.gets
            let resumes = gets.dropFirst()
            #expect((1...4).contains(resumes.count))
            #expect(gets.first?.headers["last-event-id"] == nil)
            #expect(resumes.allSatisfy { $0.headers["last-event-id"] == cursor })
        }
    }

    @Test func retryBeyondReconnectEpisodeTimesOutWithoutSendingResume() async throws {
        let policy = HTTPClientOptions(timeout: .milliseconds(350), legacyVersion: .v2025_11_25)
        let cursor = "before-long-retry"
        try await withRawPeer(route: { request, count in
            guard request.isGET else { return legacyReply(request) }
            if count == 1 {
                return .stream(notice("notifications/before_retry", id: cursor))
            }
            return .fixed(status: 204)
        }) { peer, url in
            try await withClient(url, options: policy) { client in
                let handle = try await client.backgroundEvents()
                var iterator = handle.makeAsyncIterator()
                #expect(try await iterator.next()?.method == "notifications/before_retry")
                let original = try await peer.awaitGET()
                try await peer.send(chunk("retry: 86400000\n"), on: original)
                try await peer.send(RawReply("0\r\n\r\n"), on: original)
                let watchdog = Task {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    await handle.cancel()
                }
                defer { watchdog.cancel() }
                await #expect(throws: HTTPBackgroundEventsError.timedOut) { try await iterator.next() }
                #expect(try await iterator.next() == nil)
                #expect(peer.gets.count == 1)
            }
            #expect(peer.gets.count == 1)
        }
    }
}

extension HTTPBackgroundContractTests {
    @Test func admittedReversePingSettlesAfterRecoveryOpeningDeadline() async throws {
        let timeout: Duration = .seconds(4)
        let policy = HTTPClientOptions(
            timeout: timeout, bearerToken: "background-fixture", legacyVersion: .v2025_11_25
        )
        let cursor = "before-reverse-ping"
        let pingID = "admitted-ping"
        try await withRawPeer(route: { request, count in
            if request.isGET {
                switch count {
                case 1: return .stream("retry: 0\n" + notice("notifications/before_ping", id: cursor))
                case 2: return .stream()
                default: return .fixed(status: 204)
                }
            }
            if request.id == .string(pingID) { return RawReply("") }
            return legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: policy) { client in
                let handle = try await client.backgroundEvents()
                let watchdog = Task {
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    await handle.cancel()
                }
                defer { watchdog.cancel() }
                var iterator = handle.makeAsyncIterator()
                #expect(try await iterator.next()?.method == "notifications/before_ping")

                let original = try await peer.awaitGET()
                try await peer.send(RawReply("0\r\n\r\n"), on: original)
                let outage = ContinuousClock.now
                let resumed = try await peer.awaitGET(1)
                assertGET(resumed, session: "background", cursor: cursor)

                // Start a reverse operation well into the recovery episode, then hold its
                // response until the opening timeout has passed.
                try await ContinuousClock().sleep(until: outage + .seconds(3))
                try await peer.send(chunk(serverRequest("ping", id: pingID)), on: resumed)
                try await waitForPeer { peer.posts.contains { $0.id == .string(pingID) } }
                let control = try #require(peer.posts.first { $0.id == .string(pingID) })
                #expect(control.requestLine.hasPrefix("POST "))
                #expect(control.body["result"] == [:])
                try #require(control.receivedAt < outage + timeout)
                try await ContinuousClock().sleep(until: outage + timeout + .milliseconds(200))
                try #require(ContinuousClock.now < control.receivedAt + .seconds(2))
                try await peer.send(.fixed(status: 202), on: control)
                try await peer.send(chunk(notice("notifications/after_ping")), on: resumed)
                #expect(try await iterator.next()?.method == "notifications/after_ping")
                await handle.cancel()
            }
            #expect(peer.gets.count == 2)
            #expect(peer.posts.filter { $0.id == .string(pingID) }.count == 1)
        }
    }
}

extension HTTPBackgroundContractTests {
    @Test func repeatedReverseRequestAfterFreshCursorlessGetIsProtocolViolation() async throws {
        let id = "repeated-ping"
        let getCount = Mutex(0)
        try await withRawPeer(route: { request, _ in
            if request.isGET {
                let ordinal = getCount.withLock { count in
                    count += 1
                    return count
                }
                switch ordinal {
                case 1:
                    return .stream("retry: 0\n\n" + serverRequest("ping", id: id)
                        + notice("notifications/first_get"))
                case 2: return .stream(serverRequest("ping", id: id))
                default: return .fixed(status: 204)
                }
            }
            if request.id == .string(id) { return .fixed(status: 202) }
            return legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let handle = try await client.backgroundEvents()
                let watchdog = Task {
                    do { try await Task.sleep(for: .seconds(6)) } catch { return }
                    await handle.cancel()
                }
                defer { watchdog.cancel() }
                var iterator = handle.makeAsyncIterator()
                #expect(try await iterator.next()?.method == "notifications/first_get")
                let original = try await peer.awaitGET()
                try await peer.send(RawReply("0\r\n\r\n"), on: original)
                await #expect(throws: HTTPBackgroundEventsError.protocolViolation) { try await iterator.next() }
                #expect(try await iterator.next() == nil)
            }
            let gets = peer.gets
            try #require(gets.count == 2)
            for request in gets {
                assertGET(request, session: "background")
            }
            #expect(peer.posts.filter { $0.id == .string(id) }.count == 1)
        }
    }
}

extension HTTPBackgroundContractTests {
    @Test func meaningfulCursorlessEventsResetConsecutiveInterruptedStreamBudget() async throws {
        let meaningful: [Int: String] = [
            1: "notifications/first",
            4: "notifications/fourth",
            7: "notifications/seventh",
        ]
        try await withRawPeer(route: { request, count in
            guard request.isGET else { return legacyReply(request) }
            guard count <= 9 else { return .fixed(status: 204) }
            let event = meaningful[count].map { notice($0) } ?? ""
            // Omit the HTTP chunk terminator on every attempt, including those with an event.
            return .fragmentedSSE("retry: 10\n\n" + event, closes: true)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let handle = try await client.backgroundEvents()
                let watchdog = Task {
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    await handle.cancel()
                }
                defer { watchdog.cancel() }
                var iterator = handle.makeAsyncIterator()
                #expect(try await iterator.next()?.method == "notifications/first")
                #expect(try await iterator.next()?.method == "notifications/fourth")
                #expect(try await iterator.next()?.method == "notifications/seventh")
                #expect(try await iterator.next() == nil)
            }
            let gets = peer.gets
            try #require(gets.count == 10)
            for request in gets {
                assertGET(request, session: "background")
            }
        }
    }
}

private func reopenAfterReadinessFailure(_ client: Client) async throws -> HTTPBackgroundEvents {
    let deadline = ContinuousClock.now + .seconds(2)
    while true {
        do {
            return try await client.backgroundEvents(readyBy: deadline)
        } catch HTTPBackgroundEventsError.alreadyListening where ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

extension HTTPBackgroundContractTests {
    @Test func readyOpenAllowsOneToolCallAfterHeadWithNoEvents() async throws {
        let headReleasedAt = Mutex<ContinuousClock.Instant?>(nil)
        try await withRawPeer(route: { request, _ in
            if request.isGET { return RawReply("") }
            if request.method == "tools/call" {
                guard let released = headReleasedAt.withLock({ $0 }), request.receivedAt >= released else {
                    return .fixed(status: 500)
                }
                return .fixed(request.result(["content": [["type": "text", "text": "ready"]]]))
            }
            return legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let operation = Task {
                    let handle = try await client.backgroundEvents(readyBy: .now + .seconds(2))
                    let returnedAt = ContinuousClock.now
                    let result = try await client.callTool("one")
                    await handle.cancel()
                    return (returnedAt, result.value.content)
                }
                defer { operation.cancel() }
                let get = try await peer.awaitGET()
                assertGET(get, session: "background")
                #expect(peer.posts.allSatisfy { $0.method != "tools/call" })
                let releasedAt = ContinuousClock.now
                headReleasedAt.withLock { $0 = releasedAt }
                try await peer.send(.stream(), on: get)
                let (returnedAt, content) = try await operation.value
                #expect(returnedAt >= releasedAt)
                #expect(content == [.text("ready")])
                #expect(peer.posts.filter { $0.method == "tools/call" }.count == 1)
            }
        }
    }

    @Test func readyOpenUsesCallerDeadlineAndReleasesItsReservation() async throws {
        try await withRawPeer(route: { request, count in
            if request.isGET { return count == 1 ? RawReply("") : .stream() }
            return legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                // Finish initialization before starting the caller's shorter budget.
                _ = try await client.listTools()
                let deadline = ContinuousClock.now + .milliseconds(600)
                let opening = Task { try await client.backgroundEvents(readyBy: deadline) }
                defer { opening.cancel() }
                let first = try await peer.awaitGET()
                try #require(first.receivedAt < deadline)
                await #expect(throws: HTTPBackgroundEventsError.timedOut) { try await opening.value }
                let failedAt = ContinuousClock.now
                #expect(failedAt >= deadline)
                #expect(failedAt < deadline + .seconds(1))
                #expect(peer.gets.count == 1)
                let fresh = try await reopenAfterReadinessFailure(client)
                await fresh.cancel()
                try await waitForPeer { !peer.openConnections.contains(first.connection) }
                #expect(peer.gets.count == 2)
            }
        }
    }

    @Test func cancellingReadyOpenReleasesItsRawReservation() async throws {
        try await withRawPeer(route: { request, count in
            if request.isGET { return count == 1 ? RawReply("") : .stream() }
            return legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                _ = try await client.listTools()
                let opening = Task { try await client.backgroundEvents(readyBy: .now + .seconds(3)) }
                defer { opening.cancel() }
                let first = try await peer.awaitGET()
                opening.cancel()
                await #expect(throws: CancellationError.self) { try await opening.value }

                let fresh = try await reopenAfterReadinessFailure(client)
                await fresh.cancel()
                try await waitForPeer { !peer.openConnections.contains(first.connection) }
                #expect(peer.gets.count == 2)
            }
        }
    }

    @Test(arguments: [405, 200])
    func badReadyHeadReportsExistingErrorAndAllowsAnotherOpen(_ status: Int) async throws {
        try await withRawPeer(route: { request, count in
            if request.isGET { return count == 1 ? .fixed(status: status) : .stream() }
            return legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: options) { client in
                let expected: HTTPBackgroundEventsError = status == 405 ? .unavailable : .protocolViolation
                await #expect(throws: expected) {
                    try await client.backgroundEvents(readyBy: .now + .seconds(2))
                }
                #expect(peer.gets.count == 1)
                let fresh = try await reopenAfterReadinessFailure(client)
                await fresh.cancel()
                #expect(peer.gets.count == 2)
            }
        }
    }

    @Test func clientCloseUnblocksPendingReadyOpen() async throws {
        let policy = HTTPClientOptions(timeout: .seconds(15), legacyVersion: .v2025_11_25)
        try await withRawPeer(route: { request, _ in
            request.isGET ? RawReply("") : legacyReply(request)
        }) { peer, url in
            try await withClient(url, options: policy) { client in
                let completed = Mutex(false)
                let opening = Task {
                    defer { completed.withLock { $0 = true } }
                    return try await client.backgroundEvents(readyBy: .now + .seconds(10))
                }
                defer { opening.cancel() }
                let get = try await peer.awaitGET()
                await client.close()
                try await waitForPeer { completed.withLock { $0 } }
                await #expect(throws: HTTPBackgroundEventsError.unavailable) { try await opening.value }
                try await waitForPeer { !peer.openConnections.contains(get.connection) }
                #expect(peer.gets.count == 1)
            }
        }
    }
}
