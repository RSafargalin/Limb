import AsyncHTTPClient
import LimbClient
import LimbCore
import NIOCore

enum HTTPPostEvents: Sendable {
    case none
    case operation(logicalID: RequestID, progressToken: RequestID?, logs: Bool, receive: ClientEventReceiver)
    case subscription(
        logicalID: RequestID, watchTools: Bool, toolsChanged: @Sendable () -> Void, receive: ClientEventReceiver
    )
}

extension HTTPClientConfiguration {
    func readEvents(
        _ body: HTTPClientResponse.Body, id: RequestID, events: HTTPPostEvents, byteLimit: Int?
    ) async throws -> HTTPPostResult {
        var parser = SSEParser(maxFrameBytes: maxFrameBytes, budget: bytes)
        defer { parser.discard() }
        var stream = HTTPEventStream(id: id, events: events)
        var total = 0
        do {
            var iterator = body.makeAsyncIterator()
            while true {
                try Task.checkCancellation()
                guard let buffer = try await iterator.next() else { break }
                let receivedAt = byteLimit == nil ? nil : ContinuousClock.now
                let chunk = buffer.readableBytesView
                let available = min(chunk.count, (byteLimit ?? Int.max) - total)
                let end = chunk.index(chunk.startIndex, offsetBy: available)
                var start = chunk.startIndex
                while start < end {
                    let separator = chunk[start..<end].firstIndex { $0 == 0x0A || $0 == 0x0D } ?? end
                    try parser.appendLineBytes(chunk[start..<separator])
                    total += separator - start
                    guard separator != end else { break }
                    start = chunk.index(after: separator)
                    total += 1
                    guard let payload = try parser.push(chunk[separator]) else { continue }
                    let frame = payload[...]
                    let message: ClientMessage
                    do { message = try ClientMessage.decode(frame.span) }
                    catch { throw HTTPExchangeFailure.protocolViolation }
                    if let terminal = try await stream.process(message) {
                        return HTTPPostResult(terminal: terminal, wireBytes: total, receivedAt: receivedAt)
                    }
                    parser.releaseFrame()
                    try Task.checkCancellation()
                }
                if available < chunk.count {
                    throw HTTPExchangeFailure.preparation(.catalogLimit)
                }
            }
        } catch let error as HTTPExchangeFailure {
            throw error
        } catch {
            throw HTTPExchangeFailure.lost
        }
        throw HTTPExchangeFailure.lost
    }
}

private struct HTTPEventStream {
    let id: RequestID
    let events: HTTPPostEvents
    private var acknowledged = false
    private var toolsListChanged = false

    init(id: RequestID, events: HTTPPostEvents) {
        self.id = id
        self.events = events
    }

    mutating func process(_ message: ClientMessage) async throws -> HTTPTerminal? {
        switch message {
        case .response(let wireID, let result):
            guard wireID == id else { throw HTTPExchangeFailure.protocolViolation }
            return .reply(result, status: 200, correlated: true)
        case .uncorrelatedError, .request:
            throw HTTPExchangeFailure.protocolViolation
        case .notification(let method, let params):
            return try await notification(method, params: params)
        }
    }

    private mutating func notification(_ method: String, params: JSONObject) async throws -> HTTPTerminal? {
        switch events {
        case .none:
            return nil
        case .operation(let logicalID, let token, let logs, let receive):
            var params = params
            switch method {
            case "notifications/progress":
                guard let token, params[MetaKey.progressToken].flatMap(RequestID.init(json:)) == token else { return nil }
                params[MetaKey.progressToken] = logicalID.json
            case "notifications/message":
                guard logs else { return nil }
            default:
                return nil
            }
            await receive(.notification(source: .exchange(logicalID), method: method, params: params))
            return nil
        case .subscription(let logicalID, let watchTools, let toolsChanged, let receive):
            let source = ClientResponseSource.exchange(logicalID)
            if method == "notifications/cancelled" {
                guard ClientSubscriptionWire.cancellationID(params) == id else { return nil }
                guard acknowledged else { throw HTTPExchangeFailure.protocolViolation }
                await receive(.notification(source: source, method: method, params: params))
                return .subscriptionEnded
            }
            switch method {
            case "notifications/subscriptions/acknowledged":
                guard let subscriptionID = params["_meta"]?[MetaKey.subscriptionID].flatMap(RequestID.init(json:)) else {
                    throw HTTPExchangeFailure.protocolViolation
                }
                guard subscriptionID == id else { return nil }
                guard !acknowledged else { throw HTTPExchangeFailure.protocolViolation }
                acknowledged = true
                toolsListChanged = watchTools && params["notifications"]?["toolsListChanged"] == true
            case "notifications/tools/list_changed", "notifications/prompts/list_changed",
                 "notifications/resources/list_changed", "notifications/resources/updated":
                guard params["_meta"]?[MetaKey.subscriptionID].flatMap(RequestID.init(json:)) == id else { return nil }
                guard acknowledged else { throw HTTPExchangeFailure.protocolViolation }
                if method == "notifications/tools/list_changed", toolsListChanged { toolsChanged() }
            default:
                return nil
            }
            await receive(.notification(source: source, method: method, params: params))
            return nil
        }
    }
}
