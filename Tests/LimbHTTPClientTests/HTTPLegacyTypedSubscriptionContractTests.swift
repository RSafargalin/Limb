import LimbClient
import LimbCore
import LimbHTTPClient
import Testing

private let typedHTTPOptions = HTTPClientOptions(
    timeout: .seconds(3), maxPending: 8, legacyVersion: .v2025_11_25
)

private let firstURI = "file:///first"
private let secondURI = "file:///second"
private let resourceSubscribe = "resources/subscribe"
private let resourceUnsubscribe = "resources/unsubscribe"
private let toolsChanged = "notifications/tools/list_changed"
private let resourcesChanged = "notifications/resources/list_changed"
private let resourceUpdated = "notifications/resources/updated"

private func typedFixtureReply(
    _ request: RecordedPost, count: Int, support: Bool = true
) -> RawReply {
    switch request.method {
    case "initialize":
        return .fixed(request.result([
            "protocolVersion": "2025-11-25",
            "capabilities": [
                "tools": ["listChanged": .bool(support)],
                "resources": ["listChanged": .bool(support), "subscribe": .bool(support)],
            ],
            "serverInfo": ["name": "typed-subscription-fixture", "version": "1"],
        ]), fields: ["Mcp-Session-Id: typed-\(count)"])
    case "notifications/initialized":
        return .fixed(status: 202)
    case resourceSubscribe, resourceUnsubscribe:
        return .fixed(request.result([:]))
    case "tools/list":
        return .fixed(request.result(["tools": []]))
    default:
        return .fixed(status: 204)
    }
}

private func typedNotice(_ method: String, uri: String? = nil) -> String {
    var body: JSONObject = ["jsonrpc": "2.0", "method": .string(method)]
    if let uri { body["params"] = ["uri": .string(uri)] }
    return "data: \(JSONValue.object(body).description)\n\n"
}

private func typedPing(_ id: String) -> String {
    let body: JSONValue = ["jsonrpc": "2.0", "method": "ping", "id": .string(id)]
    return "data: \(body.description)\n\n"
}

private func typedChunk(_ body: String) -> RawReply {
    RawReply("\(String(body.utf8.count, radix: 16))\r\n\(body)\r\n")
}

private extension RecordedPost {
    var typedGET: Bool { requestLine.hasPrefix("GET ") }
}

private extension RawHTTPPeer {
    var typedGETs: [RecordedPost] { posts.filter(\.typedGET) }

    func typedRequests(_ method: String) -> [RecordedPost] {
        posts.filter { $0.method == method }
    }

    func typedGET(at index: Int = 0) async throws -> RecordedPost {
        try await waitForPeer { self.typedGETs.count > index }
        return try #require(typedGETs.dropFirst(index).first)
    }

    func typedRequest(_ method: String, at index: Int = 0) async throws -> RecordedPost {
        try await waitForPeer { self.typedRequests(method).count > index }
        return try #require(typedRequests(method).dropFirst(index).first)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct HTTPLegacyTypedSubscriptionContractTests {
    @Test func emptyFilterAndInvalidOptionsHaveNoWireSideEffects() async throws {
        try await withRawPeer(route: { request, count in
            typedFixtureReply(request, count: count, support: false)
        }) { peer, url in
            try await withClient(url, options: typedHTTPOptions) { client in
                let filter = ClientSubscriptionFilter(
                    toolsListChanged: true, promptsListChanged: true, resourcesListChanged: true,
                    resourceSubscriptions: [firstURI]
                )
                for size in [0, 129] {
                    await #expect(throws: ClientSubscriptionError.invalidOptions) {
                        try await client.subscribe(filter: filter, timeout: .seconds(2), bufferSize: size)
                    }
                }
                for size in [1, 128] {
                    let handle = try await client.subscribe(filter: filter, timeout: .seconds(2), bufferSize: size)
                    #expect(handle.confirmedFilter == .init())
                    await handle.cancel()
                    var events = handle.makeAsyncIterator()
                    #expect(try await events.next() == nil)
                }
                let tools = try await client.listTools()
                #expect(tools.value.items.isEmpty)
                #expect(peer.typedGETs.isEmpty)
                #expect(peer.typedRequests(resourceSubscribe).isEmpty)
                #expect(peer.typedRequests(resourceUnsubscribe).isEmpty)
            }
        }
    }

    @Test(arguments: [204, 405, 200])
    func invalidGETHeadPreventsResourceRegistration(_ status: Int) async throws {
        try await withRawPeer(route: { request, count in
            request.typedGET ? .fixed(status: status) : typedFixtureReply(request, count: count)
        }) { peer, url in
            try await withClient(url, options: typedHTTPOptions) { client in
                await #expect(throws: (any Error).self) {
                    try await client.subscribe(
                        filter: .init(resourceSubscriptions: [firstURI]), timeout: .seconds(2)
                    )
                }
                let tools = try await client.listTools()
                #expect(tools.value.items.isEmpty)
                #expect(peer.typedGETs.count == 1)
                #expect(peer.typedRequests(resourceSubscribe).isEmpty)
                #expect(peer.typedRequests(resourceUnsubscribe).isEmpty)
            }
        }
    }

    @Test(arguments: [true, false])
    func openingRetainsOrderedPrefixAcrossResourceAcknowledgments(_ acceptsSecond: Bool) async throws {
        let firstBarrier = "opening-first-ack"
        let secondBarrier = "opening-second-ack"
        try await withRawPeer(route: { request, count in
            if request.typedGET || request.method == resourceSubscribe { return RawReply("") }
            if request.id == .string(firstBarrier) || request.id == .string(secondBarrier) {
                return .fixed(status: 202)
            }
            return typedFixtureReply(request, count: count)
        }) { peer, url in
            try await withClient(url, options: typedHTTPOptions) { client in
                let filter = ClientSubscriptionFilter(
                    toolsListChanged: true, resourcesListChanged: true,
                    resourceSubscriptions: [firstURI, secondURI, firstURI]
                )
                let opening = Task {
                    try await client.subscribe(filter: filter, timeout: .seconds(8))
                }
                defer { opening.cancel() }
                let get = try await peer.typedGET()
                let raw = try await client.backgroundEvents()
                var rawEvents = raw.makeAsyncIterator()
                let tools = try await client.listTools()
                #expect(tools.value.items.isEmpty)
                #expect(peer.typedRequests(resourceSubscribe).isEmpty)
                #expect(peer.typedGETs.count == 1)
                #expect(get.headers["accept"] == "text/event-stream")
                #expect(get.headers["mcp-protocol-version"] == "2025-11-25")
                #expect(get.headers["mcp-session-id"] == "typed-1")

                try await peer.send(.stream(typedNotice(toolsChanged)), on: get)
                #expect(try await rawEvents.next()?.method == toolsChanged)
                let first = try await peer.typedRequest(resourceSubscribe)
                let firstObservedURI = try #require(first.params["uri"]?.stringValue)
                try await peer.send(typedChunk(
                    typedNotice(resourceUpdated, uri: firstObservedURI) + typedNotice(toolsChanged)
                        + typedPing(firstBarrier)
                ), on: get)
                #expect(try await rawEvents.next()?.params["uri"] == .string(firstObservedURI))
                #expect(try await rawEvents.next()?.method == toolsChanged)
                try await waitForPeer { peer.hasWritten(.string(firstBarrier)) }
                try await peer.send(.fixed(first.result([:])), on: first)

                let second = try await peer.typedRequest(resourceSubscribe, at: 1)
                let secondObservedURI = try #require(second.params["uri"]?.stringValue)
                #expect(Set([firstObservedURI, secondObservedURI]) == Set([firstURI, secondURI]))
                try await peer.send(typedChunk(
                    typedNotice(resourceUpdated, uri: secondObservedURI) + typedNotice(resourcesChanged)
                        + typedPing(secondBarrier)
                ), on: get)
                #expect(try await rawEvents.next()?.params["uri"] == .string(secondObservedURI))
                #expect(try await rawEvents.next()?.method == resourcesChanged)
                try await waitForPeer { peer.hasWritten(.string(secondBarrier)) }
                if acceptsSecond {
                    try await peer.send(.fixed(second.result([:])), on: second)
                } else {
                    try await peer.send(.fixed(second.error(-32042, "denied", data: .null)), on: second)
                }

                let handle = try await opening.value
                #expect(handle.confirmedFilter == .init(
                    toolsListChanged: true, resourcesListChanged: true,
                    resourceSubscriptions: acceptsSecond ? [firstURI, secondURI] : [firstObservedURI]
                ))
                // Cancellation leaves already accepted events readable and makes a missing event observable as EOF.
                await handle.cancel()
                var typedEvents = handle.makeAsyncIterator()
                #expect(try await typedEvents.next() == .toolsListChanged)
                var firstBatch: [ClientSubscriptionEvent] = []
                while let event = try await typedEvents.next(), event != .toolsListChanged {
                    firstBatch.append(event)
                }
                let firstUpdate = ClientSubscriptionEvent.resourceUpdated(uri: firstObservedURI)
                let secondInvalidation = ClientSubscriptionEvent.resourceInvalidated(uri: secondObservedURI)
                #expect(firstBatch.filter { $0 == firstUpdate }.count == 1)
                #expect(firstBatch.allSatisfy { $0 == firstUpdate || (acceptsSecond && $0 == secondInvalidation) })
                #expect(firstBatch.count <= (acceptsSecond ? 2 : 1))
                var retained: [ClientSubscriptionEvent] = []
                while let event = try await typedEvents.next() {
                    retained.append(event)
                }
                #expect(retained.last == .resourcesListChanged)
                let middle = retained.dropLast()
                let expected: [ClientSubscriptionEvent] = acceptsSecond
                    ? [.resourceInvalidated(uri: firstObservedURI), .resourceUpdated(uri: secondObservedURI)]
                    : [.resourceInvalidated(uri: firstObservedURI)]
                #expect(middle.count == expected.count)
                #expect(expected.allSatisfy { middle.contains($0) })
                #expect(try await typedEvents.next() == nil)
                #expect(peer.typedRequests(resourceSubscribe).count == 2)
                _ = try await peer.typedRequest(resourceUnsubscribe, at: acceptsSecond ? 1 : 0)
                #expect(peer.typedRequests(resourceUnsubscribe).compactMap {
                    $0.params["uri"]?.stringValue
                }.sorted() == (acceptsSecond ? [firstURI, secondURI] : [firstObservedURI]).sorted())
                await raw.cancel()
                #expect(peer.typedGETs.count == 1)
            }
        }
    }
}

extension HTTPLegacyTypedSubscriptionContractTests {
    @Test func sharedGETOutlivesCanceledReadinessWaiters() async throws {
        try await withRawPeer(route: { request, count in
            request.typedGET ? RawReply("") : typedFixtureReply(request, count: count)
        }) { peer, url in
            try await withClient(url, options: typedHTTPOptions) { client in
                let raw = try await client.backgroundEvents()
                let get = try await peer.typedGET()
                let filter = ClientSubscriptionFilter(
                    toolsListChanged: true, resourceSubscriptions: [firstURI]
                )
                let long = Task { try await client.subscribe(filter: filter, timeout: .seconds(6)) }
                defer { long.cancel() }
                let short = Task { try await client.subscribe(filter: filter, timeout: .milliseconds(200)) }
                defer { short.cancel() }
                let canceled = Task { try await client.subscribe(filter: filter, timeout: .seconds(6)) }
                canceled.cancel()
                await #expect(throws: (any Error).self) { try await canceled.value }
                await #expect(throws: (any Error).self) { try await short.value }
                #expect(peer.typedGETs.count == 1)
                #expect(peer.openConnections.contains(get.connection))
                #expect(peer.typedRequests(resourceSubscribe).isEmpty)
                try await peer.send(.stream(), on: get)
                let handle = try await long.value
                #expect(handle.confirmedFilter == filter)
                #expect(peer.typedRequests(resourceSubscribe).count == 1)
                await raw.cancel()
                #expect(peer.openConnections.contains(get.connection))
                await handle.cancel()
                _ = try await peer.typedRequest(resourceUnsubscribe)
                #expect(peer.typedRequests(resourceUnsubscribe).count == 1)
            }
        }
    }

    @Test func bothRoutesDeliverIdenticalPayloadsAndOverflowIsLocal() async throws {
        try await withRawPeer(route: { request, count in
            if request.typedGET { return .stream() }
            if request.method == "tools/list" {
                return .stream(typedNotice(toolsChanged)
                    + "data: " + request.result(["tools": []]) + "\n\n", end: true)
            }
            return typedFixtureReply(request, count: count)
        }) { peer, url in
            try await withClient(url, options: typedHTTPOptions) { client in
                let raw = try await client.backgroundEvents()
                let filter = ClientSubscriptionFilter(
                    toolsListChanged: true, resourceSubscriptions: [firstURI]
                )
                let slow = try await client.subscribe(filter: filter, timeout: .seconds(3), bufferSize: 1)
                let fast = try await client.subscribe(filter: filter, timeout: .seconds(3))
                let get = try await peer.typedGET()
                var rawEvents = raw.makeAsyncIterator()
                var fastEvents = fast.makeAsyncIterator()
                try await peer.send(typedChunk(typedNotice(toolsChanged)), on: get)
                #expect(try await rawEvents.next()?.method == toolsChanged)
                #expect(try await fastEvents.next() == .toolsListChanged)

                // The POST notice overflows the slow handle before the correlated response arrives.
                let tools = try await client.listTools()
                #expect(tools.value.items.isEmpty)
                #expect(try await fastEvents.next() == .toolsListChanged)
                var slowEvents = slow.makeAsyncIterator()
                #expect(try await slowEvents.next() == .toolsListChanged)
                await #expect(throws: ClientSubscriptionError.bufferOverflow) { try await slowEvents.next() }
                #expect(try await slowEvents.next() == nil)
                #expect(peer.typedRequests(resourceSubscribe).count == 1)
                #expect(peer.typedRequests(resourceUnsubscribe).isEmpty)

                try await peer.send(typedChunk(typedNotice(resourceUpdated, uri: firstURI)), on: get)
                #expect(try await rawEvents.next()?.method == resourceUpdated)
                #expect(try await fastEvents.next() == .resourceUpdated(uri: firstURI))
                await slow.cancel()
                await fast.cancel()
                let unsubscribe = try await peer.typedRequest(resourceUnsubscribe)
                #expect(unsubscribe.params["uri"] == .string(firstURI))
                #expect(peer.typedRequests(resourceUnsubscribe).count == 1)
                await raw.cancel()
                #expect(peer.typedGETs.count == 1)
            }
        }
    }

    @Test func canceledWireRegistrationLeavesUnknownStateDespiteLateAcknowledgment() async throws {
        try await withRawPeer(route: { request, count in
            if request.typedGET { return .stream() }
            if request.method == resourceSubscribe, request.params["uri"] == .string(firstURI) { return RawReply("") }
            return typedFixtureReply(request, count: count)
        }) { peer, url in
            try await withClient(url, options: typedHTTPOptions) { client in
                let raw = try await client.backgroundEvents()
                let filter = ClientSubscriptionFilter(resourceSubscriptions: [firstURI])
                let opening = Task { try await client.subscribe(filter: filter, timeout: .seconds(5)) }
                defer { opening.cancel() }
                let first = try await peer.typedRequest(resourceSubscribe)
                opening.cancel()
                await #expect(throws: (any Error).self) { try await opening.value }
                if peer.openConnections.contains(first.connection) {
                    // Cancellation can close the request socket before the peer writes the late response.
                    try? await peer.send(.fixed(first.result([:])), on: first)
                }
                await #expect(throws: ClientSubscriptionError.legacyResourceStateUnknown(uri: firstURI)) {
                    try await client.subscribe(filter: filter, timeout: .seconds(2))
                }
                #expect(peer.typedRequests(resourceUnsubscribe).isEmpty)
                let sibling = try await client.subscribe(
                    filter: .init(resourceSubscriptions: [secondURI]), timeout: .seconds(2)
                )
                #expect(sibling.confirmedFilter == .init(resourceSubscriptions: [secondURI]))
                await sibling.cancel()
                let unsubscribe = try await peer.typedRequest(resourceUnsubscribe)
                #expect(unsubscribe.params["uri"] == .string(secondURI))
                #expect(peer.typedRequests(resourceSubscribe).compactMap { $0.params["uri"]?.stringValue }
                    == [firstURI, secondURI])
                #expect(peer.typedRequests(resourceUnsubscribe).count == 1)
                await raw.cancel()
            }
        }
    }

    @Test(arguments: [false, true])
    func stateful404RestoresTypedButRequiresNewRawAdmission(_ expiresOnGET: Bool) async throws {
        try await withRawPeer(route: { request, count in
            if request.typedGET {
                if expiresOnGET, request.headers["last-event-id"] == "old-stream" {
                    return .fixed(status: 404)
                }
                return .stream()
            }
            if request.method == "tools/list", request.headers["mcp-session-id"] == "typed-1" {
                return expiresOnGET ? RawReply("") : .fixed(status: 404)
            }
            return typedFixtureReply(request, count: count)
        }) { peer, url in
            try await withClient(url, options: typedHTTPOptions) { client in
                let raw = try await client.backgroundEvents()
                let filter = ClientSubscriptionFilter(
                    toolsListChanged: true, resourceSubscriptions: [firstURI]
                )
                let handle = try await client.subscribe(filter: filter, timeout: .seconds(3))
                var events = handle.makeAsyncIterator()
                var oldRaw = raw.makeAsyncIterator()
                let oldGET = try await peer.typedGET()
                let event = "id: old-stream\nretry: 10\n" + typedNotice(resourceUpdated, uri: firstURI)
                try await peer.send(typedChunk(event), on: oldGET)
                #expect(try await oldRaw.next()?.method == resourceUpdated)
                #expect(try await events.next() == .resourceUpdated(uri: firstURI))

                let ordinary = Task { try await client.listTools() }
                defer { ordinary.cancel() }
                _ = try await peer.typedRequest("tools/list")
                if expiresOnGET {
                    try await peer.send(RawReply("0\r\n\r\n"), on: oldGET)
                    let rejected = try await peer.typedGET(at: 1)
                    #expect(rejected.headers["mcp-session-id"] == "typed-1")
                    #expect(rejected.headers["last-event-id"] == "old-stream")
                }
                await #expect(throws: (any Error).self) { try await ordinary.value }
                await #expect(throws: HTTPBackgroundEventsError.sessionExpired) { try await oldRaw.next() }
                #expect(try await oldRaw.next() == nil)
                #expect(try await events.next() == .interrupted)
                #expect(try await events.next() == .resubscribed(confirmedFilter: filter))
                let newGET = try await peer.typedGET(at: expiresOnGET ? 2 : 1)
                #expect(newGET.headers["mcp-session-id"] == "typed-2")
                #expect(newGET.headers["last-event-id"] == nil)
                #expect(peer.typedRequests("initialize").count == 2)
                #expect(peer.typedRequests("tools/list").count == 1)
                #expect(peer.typedRequests(resourceSubscribe).compactMap { $0.headers["mcp-session-id"] }
                    == ["typed-1", "typed-2"])
                #expect(peer.typedRequests(resourceUnsubscribe).isEmpty)

                let freshRaw = try await client.backgroundEvents()
                var rawEvents = freshRaw.makeAsyncIterator()
                try await peer.send(typedChunk(typedNotice(toolsChanged)), on: newGET)
                #expect(try await events.next() == .toolsListChanged)
                #expect(try await rawEvents.next()?.method == toolsChanged)
                let tools = try await client.listTools()
                #expect(tools.value.items.isEmpty)
                await handle.cancel()
                let unsubscribe = try await peer.typedRequest(resourceUnsubscribe)
                #expect(unsubscribe.headers["mcp-session-id"] == "typed-2")
                await freshRaw.cancel()
                #expect(peer.typedGETs.count == (expiresOnGET ? 3 : 2))
            }
        }
    }
}

extension HTTPLegacyTypedSubscriptionContractTests {
    @Test func cancelledTypedPrefixRetainsSharedBytesUntilDrained() async throws {
        let policy = HTTPClientOptions(
            timeout: .seconds(3), maxPending: 8, maxFrameBytes: 4096, maxBufferedBytes: 2048,
            legacyVersion: .v2025_11_25
        )
        let uri = "file:///" + String(repeating: "x", count: 1050)
        let payload = typedNotice(resourceUpdated, uri: uri)
        let barrierID = "typed-prefix-barrier"
        let barrier = typedPing(barrierID)
        try await withRawPeer(route: { request, count in
            if request.typedGET { return .stream() }
            if request.id == .string(barrierID) { return .fixed(status: 202) }
            return typedFixtureReply(request, count: count)
        }) { peer, url in
            try await withClient(url, options: policy) { client in
                let raw = try await client.backgroundEvents()
                let held = try await client.subscribe(
                    filter: .init(resourceSubscriptions: [uri]), timeout: .seconds(3)
                )
                let get = try await peer.typedGET()
                var rawEvents = raw.makeAsyncIterator()
                try await peer.send(typedChunk(payload + barrier), on: get)
                #expect(try await rawEvents.next()?.params["uri"] == .string(uri))
                try await waitForPeer { peer.hasWritten(.string(barrierID)) }
                await held.cancel()

                try await peer.send(typedChunk(payload), on: get)
                await #expect(throws: HTTPBackgroundEventsError.bufferOverflow) { try await rawEvents.next() }
                let tools = try await client.listTools()
                #expect(tools.value.items.isEmpty)
                var retained = held.makeAsyncIterator()
                #expect(try await retained.next() == .resourceUpdated(uri: uri))
                #expect(try await retained.next() == nil)

                let freshRaw = try await client.backgroundEvents()
                let freshGET = try await peer.typedGET(at: 1)
                try await peer.send(typedChunk(payload), on: freshGET)
                var freshEvents = freshRaw.makeAsyncIterator()
                #expect(try await freshEvents.next()?.params["uri"] == .string(uri))
                await freshRaw.cancel()
            }
        }
    }
}

extension HTTPLegacyTypedSubscriptionContractTests {
    @Test func unreadPOSTLogsRetainPrefixWithoutFailingTheExchange() async throws {
        let policy = HTTPClientOptions(
            timeout: .seconds(3), maxPending: 8, maxFrameBytes: 4096, maxBufferedBytes: 2048,
            legacyVersion: .v2025_11_25
        )
        let payloads = (1...4).map { "post-log-\($0)-" + String(repeating: "x", count: 530) }
        let frames = payloads.map { payload in
            let body: JSONValue = [
                "jsonrpc": "2.0", "method": "notifications/message",
                "params": ["level": "info", "data": .string(payload)],
            ]
            return "data: \(body.description)\n\n"
        }
        try #require(frames.allSatisfy { (600...650).contains($0.utf8.count) })
        try await withRawPeer(route: { request, count in
            if request.method == "tools/list" {
                return .stream(frames.joined() + "data: " + request.result(["tools": []]) + "\n\n", end: true)
            }
            return typedFixtureReply(request, count: count)
        }) { peer, url in
            try await withClient(url, options: policy) { client in
                let logs = await client.logMessages(bufferSize: 8)
                let tools = try await client.listTools()
                #expect(tools.value.items.isEmpty)
                await client.close()

                var iterator = logs.makeAsyncIterator()
                var retained: [JSONValue] = []
                while let log = await iterator.next() {
                    retained.append(log.data)
                }
                #expect(retained == payloads.prefix(3).map { .string($0) })
                #expect(peer.typedGETs.isEmpty)
                #expect(peer.typedRequests("tools/list").count == 1)
            }
        }
    }
}

extension HTTPLegacyTypedSubscriptionContractTests {
    @Test func readingPOSTLogsReleasesBudgetEvenWhenMessagesStayAlive() async throws {
        let policy = HTTPClientOptions(
            timeout: .seconds(3), maxPending: 8, maxFrameBytes: 4096, maxBufferedBytes: 2048,
            legacyVersion: .v2025_11_25
        )
        let payloads = (1...4).map { "retained-post-log-\($0)-" + String(repeating: "x", count: 520) }
        let frames = payloads.map { payload in
            let body: JSONValue = [
                "jsonrpc": "2.0", "method": "notifications/message",
                "params": ["level": "info", "data": .string(payload)],
            ]
            return "data: \(body.description)\n\n"
        }
        try #require(frames.allSatisfy { (600...650).contains($0.utf8.count) })
        try await withRawPeer(route: { request, count in
            if request.method == "tools/list", let frame = frames.dropFirst(count - 1).first {
                return .stream(frame + "data: " + request.result(["tools": []]) + "\n\n", end: true)
            }
            return typedFixtureReply(request, count: count)
        }) { peer, url in
            try await withClient(url, options: policy) { client in
                let logs = await client.logMessages(bufferSize: 8)
                var iterator = logs.makeAsyncIterator()
                let firstResult = try await client.listTools()
                #expect(firstResult.value.items.isEmpty)
                let firstLog = try #require(await iterator.next())
                var retained = [firstLog]

                for _ in 0..<2 {
                    let result = try await client.listTools()
                    #expect(result.value.items.isEmpty)
                    let log = try #require(await iterator.next())
                    retained.append(log)
                }
                let fourthResult = try await client.listTools()
                #expect(fourthResult.value.items.isEmpty)
                await client.close()

                while let log = await iterator.next() {
                    retained.append(log)
                }
                #expect(retained.map(\.data) == payloads.map { .string($0) })
                #expect(peer.typedGETs.isEmpty)
                #expect(peer.typedRequests("tools/list").count == 4)
            }
        }
    }

    @Test func recoveryRegistersOriginallyRequestedURIWhenReplacementSupportsIt() async throws {
        try await withRawPeer(route: { request, count in
            if request.typedGET { return .stream() }
            if request.method == "initialize", count == 1 {
                return .fixed(request.result([
                    "protocolVersion": "2025-11-25",
                    "capabilities": ["tools": ["listChanged": true]],
                    "serverInfo": ["name": "list-only-fixture", "version": "1"],
                ]), fields: ["Mcp-Session-Id: typed-1"])
            }
            if request.method == "tools/list", request.headers["mcp-session-id"] == "typed-1" {
                return .fixed(status: 404)
            }
            return typedFixtureReply(request, count: count)
        }) { peer, url in
            try await withClient(url, options: typedHTTPOptions) { client in
                let requested = ClientSubscriptionFilter(toolsListChanged: true, resourceSubscriptions: [firstURI])
                let handle = try await client.subscribe(filter: requested, timeout: .seconds(3))
                #expect(handle.confirmedFilter == .init(toolsListChanged: true))
                #expect(peer.typedRequests(resourceSubscribe).isEmpty)
                var events = handle.makeAsyncIterator()

                await #expect(throws: (any Error).self) { try await client.listTools() }
                #expect(try await events.next() == .interrupted)
                #expect(try await events.next() == .resubscribed(confirmedFilter: requested))

                let registrations = peer.typedRequests(resourceSubscribe)
                #expect(registrations.count == 1)
                #expect(registrations.first?.headers["mcp-session-id"] == "typed-2")
                #expect(registrations.first?.params["uri"] == .string(firstURI))
                #expect(peer.typedRequests("tools/list").count == 1)
                #expect(peer.typedRequests("initialize").count == 2)
                await handle.cancel()
            }
        }
    }
}

extension HTTPLegacyTypedSubscriptionContractTests {
    @Test func rawReadinessDeadlineLeavesPendingTypedSubscriptionOnOriginalGET() async throws {
        try await withRawPeer(route: { request, count in
            request.typedGET ? RawReply("") : typedFixtureReply(request, count: count)
        }) { peer, url in
            try await withClient(url, options: typedHTTPOptions) { client in
                let filter = ClientSubscriptionFilter(toolsListChanged: true)
                let opening = Task { try await client.subscribe(filter: filter, timeout: .seconds(3)) }
                defer { opening.cancel() }
                let get = try await peer.typedGET()

                await #expect(throws: HTTPBackgroundEventsError.timedOut) {
                    try await client.backgroundEvents(readyBy: .now + .milliseconds(350))
                }

                try await peer.send(.stream(), on: get)
                let subscription = try await opening.value
                #expect(subscription.confirmedFilter == filter)
                let raw = try await client.backgroundEvents(readyBy: .now + .seconds(2))
                let watchdog = Task {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    await client.close()
                }
                defer { watchdog.cancel() }
                try await peer.send(typedChunk(typedNotice(toolsChanged)), on: get)
                var events = subscription.makeAsyncIterator()
                #expect(try await events.next() == .toolsListChanged)
                #expect(peer.typedGETs.count == 1)
                await raw.cancel()
                await subscription.cancel()
            }
        }
    }
}
