import AsyncHTTPClient
import Foundation
import LimbClient
import LimbCore
import NIOCore
import NIOHTTP1
import NIOSSL
import Synchronization
#if canImport(Network) && canImport(Security)
import Security
#endif

enum LegacyHTTPExchangeFailure: Error {
    case sessionExpired
}

enum LegacyHTTPReverseDispatch: Sendable {
    case unhandled
    case ignored
    case admitted
}

final class LegacyHTTPReverseSegment: Sendable {
    let resumes: Bool

    init(resumes: Bool) { self.resumes = resumes }
}

/// A batch of reverse requests shares one wire frame and one retained byte charge.
final class LegacyHTTPReverseFrame: Sendable {
    struct Delivery: Sendable {
        let frame: LegacyHTTPReverseFrame
        let index: Int
    }

    struct Archive: Sendable {
        let payload: [UInt8]
        let reservation: SSEFrameReservation

        func element(at index: Int) throws -> JSONValue {
            try LegacyHTTPReverseFrame.element(in: payload, at: index)
        }
    }

    let payload: [UInt8]
    let reservation: SSEFrameReservation
    let segment: LegacyHTTPReverseSegment
    private let archiveCharge: SSEFrameReservation.Shared

    init(payload: [UInt8], reservation: SSEFrameReservation, segment: LegacyHTTPReverseSegment, budget: HTTPBufferBudget) {
        self.payload = payload
        self.reservation = reservation
        self.segment = segment
        archiveCharge = .init(size: payload.count, budget: budget)
    }

    static func element(in payload: [UInt8], at index: Int) throws -> JSONValue {
        let frame = payload[...]
        let value = try ClientMessage.parseFrame(frame.span)
        if case .array(let items) = value {
            guard items.indices.contains(index) else { throw HTTPExchangeFailure.protocolViolation }
            return items[index]
        }
        guard index == 0 else { throw HTTPExchangeFailure.protocolViolation }
        return value
    }

    func archive() -> Archive? {
        guard let charge = archiveCharge.retain() else { return nil }
        return Archive(payload: payload, reservation: charge)
    }
}

/// One generation's reverse-request IDs, including those admitted during its
/// provisional initialize exchange. Only a confirmed resume of the same owner
/// and the complete original envelope can join an existing record.
struct LegacyHTTPReverseLedger: Sendable {
    enum Match {
        case new
        case replayed
        case conflicting
    }

    private struct Record: Sendable {
        let owner: LegacyHTTPReverseStream.Identity
        let segment: LegacyHTTPReverseSegment
        let frame: LegacyHTTPReverseFrame.Archive
        let index: Int
        let reservation: SSEFrameReservation

        func matches(_ delivery: LegacyHTTPReverseFrame.Delivery) -> Bool {
            if index == delivery.index, frame.payload == delivery.frame.payload { return true }
            // Strictly parse the full admitted envelopes. JSONValue equality is exact
            // on keys, strings and decimal values and independent of object key order.
            guard let previous = try? frame.element(at: index),
                let current = try? LegacyHTTPReverseFrame.element(in: delivery.frame.payload, at: delivery.index)
            else { return false }
            return previous == current
        }
    }

    private var records: [RequestID: Record] = [:]

    func match(
        _ id: RequestID, owner: LegacyHTTPReverseStream.Identity, delivery: LegacyHTTPReverseFrame.Delivery
    ) -> Match {
        guard let previous = records[id] else { return .new }
        guard previous.owner === owner, delivery.frame.segment.resumes,
            previous.segment !== delivery.frame.segment, previous.matches(delivery)
        else { return .conflicting }
        return .replayed
    }

    mutating func insert(
        _ id: RequestID, owner: LegacyHTTPReverseStream.Identity, delivery: LegacyHTTPReverseFrame.Delivery,
        configuration: HTTPClientConfiguration
    ) throws(LegacyHTTPReverseFailure) {
        let idBytes = id.description.utf8.count
        guard records.count < max(1024, configuration.maxPending),
            idBytes <= Int.max - 128,
            let charge = SSEFrameReservation.reserve(idBytes + 128, in: configuration.reverseReplayBytes),
            let archive = delivery.frame.archive()
        else { throw .overloaded }
        records[id] = Record(
            owner: owner, segment: delivery.frame.segment, frame: archive,
            index: delivery.index, reservation: charge)
    }
}

/// Provisional state is private to one initialize attempt and only transferred
/// to the client transport after that same attempt's validated ACK.
final class LegacyHTTPBootstrapReverse: Sendable {
    private let owner = LegacyHTTPReverseStream.Identity()
    private let ledger = Mutex(LegacyHTTPReverseLedger())

    func admit(
        _ id: RequestID, delivery: LegacyHTTPReverseFrame.Delivery, configuration: HTTPClientConfiguration
    ) throws -> Bool {
        try ledger.withLock { ledger in
            switch ledger.match(id, owner: owner, delivery: delivery) {
            case .replayed: return false
            case .conflicting: throw HTTPExchangeFailure.protocolViolation
            case .new:
                do { try ledger.insert(id, owner: owner, delivery: delivery, configuration: configuration) }
                catch { throw ClientError.overloaded }
                return true
            }
        }
    }

    func takeLedger() -> LegacyHTTPReverseLedger {
        ledger.withLock { ledger in
            defer { ledger = .init() }
            return ledger
        }
    }
}

typealias LegacyHTTPReverseReceiver =
    @Sendable (ClientMessage, LegacyHTTPReverseFrame.Delivery?) async throws -> LegacyHTTPReverseDispatch

struct LegacyHTTPPostResult: Sendable {
    let terminal: HTTPTerminal
    let source: ClientResponseSource
    let sessionID: String?
}

extension HTTPClientConfiguration {
    /// The whole frame must satisfy the negotiated direction before any callback can run.
    static func decodeLegacyFrame(
        _ bytes: Span<UInt8>, acceptsBatch: Bool, responseID: RequestID?
    ) throws -> [ClientMessage] {
        let value = try ClientMessage.parseFrame(bytes)
        guard case .array(let items) = value else { return [try ClientMessage.classify(value)] }
        guard acceptsBatch, !items.isEmpty else { throw HTTPExchangeFailure.protocolViolation }

        let messages = try items.map { try ClientMessage.classify($0) }
        var requestIDs: Set<RequestID> = []
        for message in messages {
            switch message {
            case .request(let id, _, _):
                guard requestIDs.insert(id).inserted else { throw HTTPExchangeFailure.protocolViolation }
            case .notification:
                break
            case .response(let id, _):
                guard messages.count == 1, id == responseID else { throw HTTPExchangeFailure.protocolViolation }
            case .uncorrelatedError:
                throw HTTPExchangeFailure.protocolViolation
            }
        }
        return messages
    }

    @concurrent
    func legacyPost(
        _ request: HTTPClientRequest, id: RequestID, sessionID: String?, bootstrap: Bool = false,
        in pool: HTTPPool, until deadline: ContinuousClock.Instant,
        submission: ClientSubmission? = nil, initialAdmission: (@Sendable () throws -> Void)? = nil, progressToken: RequestID? = nil,
        reverseOwner: LegacyHTTPReverseStream? = nil, reverse: LegacyHTTPReverseReceiver? = nil,
        bootstrapReverse: LegacyHTTPBootstrapReverse? = nil, receive: ClientEventReceiver? = nil
    ) async throws -> LegacyHTTPPostResult {
        defer { reverseOwner?.stop() }
        var resume = SSEParser.SSEResumeState()
        let (initial, sessionID) = try await initialLegacyResponse(
            request, id: id, sessionID: sessionID, bootstrap: bootstrap, in: pool, until: deadline,
            submission: submission, admission: initialAdmission, progressToken: progressToken, reverse: reverse, bootstrapReverse: bootstrapReverse,
            receive: receive, resume: &resume)
        if let initial {
            return LegacyHTTPPostResult(terminal: initial, source: .exchange(id), sessionID: sessionID)
        }

        for _ in 0..<4 {
            guard let cursor = resume.cursor else { break }
            try await waitToResume(after: resume.retry, until: deadline)
            var headers = authorizationHeaders
            headers.add(name: "Accept", value: "text/event-stream")
            headers.add(name: "Last-Event-ID", value: cursor)
            addLegacyHeaders(to: &headers, sessionID: sessionID)
            let request = try prepare(method: .GET, headers: headers, payload: [])
            try Self.checkLegacyActive(submission)
            let response: HTTPClientResponse
            do {
                response = try await execute(request, in: pool, until: deadline) {
                    if let submission, !submission.permitsHTTPSend() { throw CancellationError() }
                }
            } catch {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw HTTPClientError.deadlineExceeded }
                if case HTTPExchangeFailure.lost = error { continue }
                if Self.isLegacyConnectionInterruption(error) { continue }
                throw error
            }
            if response.status.code == 404, sessionID != nil { throw LegacyHTTPExchangeFailure.sessionExpired }
            try Task.checkCancellation()
            let source = ClientResponseSource.resumedExchange(id)
            let status = Int(response.status.code)
            if status == 204 || status == 405 { throw HTTPExchangeFailure.lost }
            let terminal: HTTPTerminal?
            if status == 200 {
                guard HTTPHead.fits(response.headers), HTTPHead.Media(response.headers) == .events else {
                    throw HTTPExchangeFailure.protocolViolation
                }
                terminal = try await legacyEventSegment(
                    response.body, id: id, source: source, sessionID: sessionID, in: pool, until: deadline,
                    submission: submission, progressToken: progressToken, reverse: reverse,
                    bootstrapReverse: bootstrapReverse, receive: receive, resume: &resume,
                    acceptsBatch: !bootstrap && legacyProfile?.acceptsBatch == true, resuming: true)
            } else {
                terminal = try Self.legacyControlRejection(status, headers: response.headers)
            }
            if let terminal {
                return LegacyHTTPPostResult(terminal: terminal, source: source, sessionID: sessionID)
            }
        }
        throw HTTPExchangeFailure.lost
    }

    private func initialLegacyResponse(
        _ request: HTTPClientRequest, id: RequestID, sessionID: String?, bootstrap: Bool,
        in pool: HTTPPool, until deadline: ContinuousClock.Instant,
        submission: ClientSubmission?, admission: (@Sendable () throws -> Void)?, progressToken: RequestID?, reverse: LegacyHTTPReverseReceiver?,
        bootstrapReverse: LegacyHTTPBootstrapReverse?, receive: ClientEventReceiver?,
        resume: inout SSEParser.SSEResumeState
    ) async throws -> (HTTPTerminal?, String?) {
        let response = try await execute(request, in: pool, until: deadline, admission: admission)
        if response.status.code == 404, sessionID != nil { throw LegacyHTTPExchangeFailure.sessionExpired }
        try Task.checkCancellation()
        let sessionID = if bootstrap, response.status.code == 200 {
            try LegacyHTTPPeer.sessionID(in: response.headers)
        } else {
            sessionID
        }
        let acceptsBatch = !bootstrap && legacyProfile?.acceptsBatch == true
        guard response.status.code == 200, HTTPHead.fits(response.headers), HTTPHead.Media(response.headers) == .events else {
            let result = try await decodePost(response, id: id, unary: true, acceptsBatch: acceptsBatch)
            return (result.terminal, sessionID)
        }
        let terminal = try await legacyEventSegment(
            response.body, id: id, source: .exchange(id), sessionID: sessionID, in: pool, until: deadline,
            submission: submission, progressToken: progressToken, reverse: reverse,
            bootstrapReverse: bootstrapReverse, receive: receive, resume: &resume, acceptsBatch: acceptsBatch)
        return (terminal, sessionID)
    }

    private func legacyEventSegment(
        _ body: HTTPClientResponse.Body, id: RequestID, source: ClientResponseSource, sessionID: String?,
        in pool: HTTPPool, until deadline: ContinuousClock.Instant,
        submission: ClientSubmission?, progressToken: RequestID?, reverse: LegacyHTTPReverseReceiver?,
        bootstrapReverse: LegacyHTTPBootstrapReverse?, receive: ClientEventReceiver?,
        resume: inout SSEParser.SSEResumeState,
        acceptsBatch: Bool, resuming: Bool = false
    ) async throws -> HTTPTerminal? {
        var parser = SSEParser(
            maxFrameBytes: maxFrameBytes, budget: bytes, resume: resume, defersCursor: true)
        let segment = LegacyHTTPReverseSegment(resumes: resuming)
        defer {
            if let state = parser.resume { resume = state }
            parser.discard()
        }
        var iterator = body.makeAsyncIterator()
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw HTTPClientError.deadlineExceeded }
            let buffer: ByteBuffer?
            do {
                buffer = try await iterator.next()
            } catch {
                try Task.checkCancellation()
                if Self.isLegacyStreamInterruption(error) { return nil }
                if error is HTTPParserError { throw HTTPExchangeFailure.protocolViolation }
                throw error
            }
            guard let buffer else { return nil }
            let chunk = buffer.readableBytesView
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let separator = chunk[start...].firstIndex { $0 == 0x0A || $0 == 0x0D } ?? chunk.endIndex
                try parser.appendLineBytes(chunk[start..<separator])
                guard separator != chunk.endIndex else { break }
                start = chunk.index(after: separator)
                guard let payload = try parser.push(chunk[separator]), !payload.isEmpty else {
                    parser.acceptEvent()
                    continue
                }
                try Self.checkLegacyActive(submission)
                guard ContinuousClock.now < deadline else { throw HTTPClientError.deadlineExceeded }
                let frame = payload[...]
                let messages: [ClientMessage]
                do { messages = try Self.decodeLegacyFrame(frame.span, acceptsBatch: acceptsBatch, responseID: id) }
                catch { throw HTTPExchangeFailure.protocolViolation }
                let size = payload.count
                var reverseFrame: LegacyHTTPReverseFrame?
                var retainedNotifications: SSEFrameReservation.Shared?
                for (index, message) in messages.enumerated() {
                    try Self.checkLegacyActive(submission)
                    switch message {
                    case .response(let wireID, let result):
                        guard wireID == id else { throw HTTPExchangeFailure.protocolViolation }
                        return .reply(result, status: 200, correlated: true)
                    case .uncorrelatedError:
                        throw HTTPExchangeFailure.protocolViolation
                    case .notification(let method, let params):
                        if let reverse, try await reverse(message, nil) != .unhandled { continue }
                        switch method {
                        case "notifications/progress":
                            if let progressToken, params[MetaKey.progressToken].flatMap(RequestID.init(json:)) == progressToken {
                                await receive?(.notification(source: source, method: method, params: params))
                            }
                        case "notifications/message", "notifications/tools/list_changed", "notifications/prompts/list_changed",
                             "notifications/resources/list_changed", "notifications/resources/updated":
                            if messages.count > 1 {
                                let shared = retainedNotifications ?? SSEFrameReservation.Shared(size: size, budget: backgroundBytes)
                                retainedNotifications = shared
                                await receive?(.retainedLegacyNotification(
                                    source: source, method: method, params: params, retain: shared.retain))
                            } else {
                                await receive?(.retainedLegacyNotification(source: source, method: method, params: params) {
                                    SSEFrameReservation.reserve(size, in: backgroundBytes)
                                })
                            }
                        default:
                            break
                        }
                    case .request(let serverID, let method, _):
                        if reverseFrame == nil, let reservation = parser.takeFrameReservation() {
                            reverseFrame = LegacyHTTPReverseFrame(
                                payload: payload, reservation: reservation, segment: segment, budget: reverseReplayBytes)
                        }
                        guard let reverseFrame else { throw HTTPExchangeFailure.protocolViolation }
                        let delivery = LegacyHTTPReverseFrame.Delivery(frame: reverseFrame, index: index)
                        if let reverse {
                            guard try await reverse(message, delivery) != .unhandled else {
                                throw HTTPExchangeFailure.protocolViolation
                            }
                        } else {
                            guard let bootstrapReverse else { throw HTTPExchangeFailure.protocolViolation }
                            if try bootstrapReverse.admit(serverID, delivery: delivery, configuration: self),
                                let refusal = try await replyToLegacyRequest(
                                    serverID, method: method, sessionID: sessionID, in: pool, until: deadline)
                            {
                                return refusal
                            }
                        }
                    }
                }
                parser.acceptEvent(admittedJSON: true)
                parser.releaseFrame()
            }
        }
    }

    func replyToLegacyRequest(
        _ id: RequestID, method: String, sessionID: String?, in pool: HTTPPool, until deadline: ContinuousClock.Instant,
        strictFraming: Bool = false
    ) async throws -> HTTPTerminal? {
        let payload = if method == "ping" {
            Frame.result(id: id, encodedResult: [0x7B, 0x7D])
        } else {
            Frame.error(id: id, MCPError(code: MCPError.Code.methodNotFound, message: "Method not found"))
        }
        let request = try prepareLegacy(payload: payload, sessionID: sessionID)
        let response = try await execute(request, in: pool, until: deadline)
        let status = Int(response.status.code)
        if status == 404, sessionID != nil { throw LegacyHTTPExchangeFailure.sessionExpired }
        try Task.checkCancellation()
        if status != 202 { return try Self.legacyControlRejection(status, headers: response.headers) }
        try await Self.requireEmptyLegacyAccepted(response, strictFraming: strictFraming)
        return nil
    }

    static func legacyControlRejection(_ status: Int, headers: HTTPHeaders) throws -> HTTPTerminal {
        if (200...299).contains(status) { throw HTTPExchangeFailure.protocolViolation }
        if (status == 401 || status == 403), HTTPHead.fits(headers) {
            return .authorization(status, headers["WWW-Authenticate"])
        }
        return .rejected(status)
    }

    static func requireEmptyLegacyAccepted(_ response: HTTPClientResponse, strictFraming: Bool = false) async throws {
        guard response.status.code == 202, HTTPHead.fits(response.headers) else {
            throw HTTPExchangeFailure.protocolViolation
        }
        do {
            for try await buffer in response.body where buffer.readableBytes != 0 {
                throw HTTPExchangeFailure.protocolViolation
            }
        } catch let failure as HTTPExchangeFailure {
            throw failure
        } catch let error as HTTPParserError where strictFraming && !isLegacyConnectionInterruption(error) {
            throw HTTPExchangeFailure.protocolViolation
        } catch {
            if strictFraming { try Task.checkCancellation() }
            throw HTTPExchangeFailure.lost
        }
    }

    private func waitToResume(after retry: Duration, until deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        let now = ContinuousClock.now
        let remaining = now.duration(to: deadline)
        guard remaining > .zero else { throw HTTPClientError.deadlineExceeded }
        let delay = max(retry, .milliseconds(10))
        if delay >= remaining {
            try await ContinuousClock().sleep(until: deadline)
            throw HTTPClientError.deadlineExceeded
        }
        try await ContinuousClock().sleep(until: now + delay)
        guard ContinuousClock.now < deadline else { throw HTTPClientError.deadlineExceeded }
    }

    private static func checkLegacyActive(_ submission: ClientSubmission?) throws {
        try Task.checkCancellation()
        if let submission, !submission.permitsHTTPSend() { throw CancellationError() }
    }

    static func isLegacyStreamInterruption(_ error: any Error) -> Bool {
        // These typed errors report TLS EOF without close_notify after the handshake.
        if let error = error as? NIOSSLError, case .uncleanShutdown = error { return true }
        #if canImport(Network) && canImport(Security)
        if let error = error as? HTTPClient.NWTLSError, error.status == errSSLClosedNoNotify { return true }
        #endif
        return isLegacyConnectionInterruption(error)
    }

    private static func isLegacyConnectionInterruption(_ error: any Error) -> Bool {
        if let error = error as? HTTPClientError {
            return error == .remoteConnectionClosed || error == .connectTimeout || error == .readTimeout
        }
        if let error = error as? HTTPParserError {
            switch error {
            case .invalidEOFState, .closedConnection: return true
            default: return false
            }
        }
        if let error = error as? ChannelError {
            switch error {
            case .eof, .inputClosed, .outputClosed, .ioOnClosedChannel, .connectTimeout: return true
            default: return false
            }
        }
        #if canImport(Network)
        if let error = error as? HTTPClient.NWPOSIXError {
            return Self.isLegacyConnectionErrno(error.errorCode.rawValue)
        }
        #endif
        #if !os(Windows)
        if let error = error as? IOError {
            return Self.isLegacyConnectionErrno(error.errnoCode)
        }
        #endif
        return false
    }

    #if !os(Windows)
    private static func isLegacyConnectionErrno(_ code: CInt) -> Bool {
        switch code {
        case ECONNRESET, ECONNABORTED, ECONNREFUSED, ETIMEDOUT, EPIPE, ENOTCONN: true
        default: false
        }
    }
    #endif
}
