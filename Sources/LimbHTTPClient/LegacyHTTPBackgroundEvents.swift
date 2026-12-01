import AsyncHTTPClient
import LimbClient
import LimbCore
import NIOCore
import NIOHTTP1

typealias LegacyHTTPBackgroundReverseReceiver =
    @Sendable (ClientMessage, LegacyHTTPReverseFrame.Delivery?, ClientBackgroundRecovery?) async throws -> LegacyHTTPReverseDispatch

private enum HTTPBackgroundInterruption: Error {
    case openingTimeout
    case connection
}

extension HTTPClientConfiguration {
    /// Run a single listener. Each GET has a head deadline but no body deadline.
    @concurrent
    func listenInBackground(
        sessionID: String?, in pool: HTTPPool, reverseOwner: LegacyHTTPReverseStream, reverse: @escaping LegacyHTTPBackgroundReverseReceiver,
        ready: @escaping @Sendable (ClientBackgroundRecovery?) async throws -> Void,
        notification: @escaping @Sendable (String, JSONObject, SSEFrameReservation, ClientBackgroundRecovery?) async throws -> Bool
    ) async throws {
        defer { reverseOwner.stop() }
        var resume = SSEParser.SSEResumeState()
        var recovery: (deadline: ContinuousClock.Instant, attempts: Int)?
        var freshFailures = 0
        var retryFresh = false
        while true {
            try Task.checkCancellation()
            if let episode = recovery {
                guard episode.attempts < 4 else { throw HTTPBackgroundEventsError.connectionLost }
                try await Self.waitForBackgroundRetry(resume.retry, until: episode.deadline)
                recovery?.attempts += 1
            } else if retryFresh {
                try await Self.waitForFreshBackgroundRetry(resume.retry)
            }
            var interruption: HTTPBackgroundInterruption?
            do {
                let response = try await openBackgroundGET(
                    sessionID: sessionID, cursor: resume.cursor, in: pool, until: recovery?.deadline ?? .now + timeout)
                switch Int(response.status.code) {
                case 204:
                    guard HTTPHead.fits(response.headers) else { throw HTTPBackgroundEventsError.protocolViolation }
                    return
                case 405:
                    throw HTTPBackgroundEventsError.unavailable
                case 200:
                    guard HTTPHead.fits(response.headers), HTTPHead.Media(response.headers) == .events else {
                        throw HTTPBackgroundEventsError.protocolViolation
                    }
                    let segment = try await consumeBackgroundSegment(
                        response.body, resume: resume, deadline: recovery?.deadline,
                        reverse: reverse, ready: ready, notification: notification)
                    resume = segment.resume
                    if segment.advanced {
                        recovery = nil
                        freshFailures = 0
                    }
                    if segment.interrupted { interruption = .connection }
                case let status:
                    let refusal = try Self.legacyControlRejection(status, headers: response.headers)
                    throw Self.backgroundRejection(refusal)
                }
            } catch let error as HTTPBackgroundInterruption {
                try Task.checkCancellation()
                interruption = error
                if let recovery, ContinuousClock.now >= recovery.deadline {
                    throw HTTPBackgroundEventsError.timedOut
                }
            }
            if resume.cursor != nil {
                if recovery == nil { recovery = (.now + timeout, 0) }
                freshFailures = 0
            } else {
                // An explicit cursor reset cannot authorize a replacement stream.
                guard !resume.committedCursor else { throw HTTPBackgroundEventsError.connectionLost }
                // A handle for a peer that never issued an ID still authorizes
                // standalone fresh GETs, without proof of replay.
                retryFresh = true
                if let interruption {
                    freshFailures += 1
                    if freshFailures == 4 {
                        throw interruption == .openingTimeout
                            ? HTTPBackgroundEventsError.timedOut : HTTPBackgroundEventsError.connectionLost
                    }
                } else {
                    freshFailures = 0
                }
            }
        }
    }

    private func consumeBackgroundSegment(
        _ body: HTTPClientResponse.Body, resume: SSEParser.SSEResumeState, deadline: ContinuousClock.Instant?,
        reverse: @escaping LegacyHTTPBackgroundReverseReceiver, ready: @escaping @Sendable (ClientBackgroundRecovery?) async throws -> Void,
        notification: @escaping @Sendable (String, JSONObject, SSEFrameReservation, ClientBackgroundRecovery?) async throws -> Bool
    ) async throws -> (resume: SSEParser.SSEResumeState, advanced: Bool, interrupted: Bool) {
        let gate = deadline.map(ClientBackgroundRecovery.init)
        let reader = Task {
            var resume = resume
            var advanced = false
            if gate?.expired == true { throw HTTPBackgroundEventsError.timedOut }
            try await ready(gate)
            do {
                try await readBackgroundSegment(
                    body, resuming: resume.cursor != nil, resume: &resume, advanced: &advanced, recovery: gate,
                    reverse: reverse, notification: notification)
                return (resume, advanced, false)
            } catch HTTPBackgroundInterruption.connection {
                return (resume, advanced, true)
            }
        }
        let timer = gate.map { gate in
            Task {
                do {
                    try await ContinuousClock().sleep(until: gate.deadline)
                    if gate.expire() { reader.cancel() }
                } catch is CancellationError {}
            }
        }
        defer { timer?.cancel() }
        return try await withTaskCancellationHandler {
            do {
                let result = try await reader.value
                try Task.checkCancellation()
                if gate?.expired == true { throw HTTPBackgroundEventsError.timedOut }
                return result
            } catch is CancellationError {
                try Task.checkCancellation()
                if gate?.expired == true { throw HTTPBackgroundEventsError.timedOut }
                throw CancellationError()
            }
        } onCancel: {
            reader.cancel()
        }
    }

    private func openBackgroundGET(
        sessionID: String?, cursor: String?, in pool: HTTPPool, until deadline: ContinuousClock.Instant
    ) async throws -> HTTPClientResponse {
        var headers = authorizationHeaders
        headers.add(name: "Accept", value: "text/event-stream")
        if let cursor { headers.add(name: "Last-Event-ID", value: cursor) }
        addLegacyHeaders(to: &headers, sessionID: sessionID)
        let request = try prepare(method: .GET, headers: headers, payload: [])
        let response: HTTPClientResponse
        do {
            response = try await execute(request, in: pool, until: deadline)
        } catch {
            try Task.checkCancellation()
            if error as? HTTPClientError == .deadlineExceeded { throw HTTPBackgroundInterruption.openingTimeout }
            if case HTTPExchangeFailure.lost = error { throw HTTPBackgroundInterruption.connection }
            if Self.isLegacyStreamInterruption(error) { throw HTTPBackgroundInterruption.connection }
            throw error
        }
        if response.status.code == 404, sessionID != nil { throw LegacyHTTPExchangeFailure.sessionExpired }
        try Task.checkCancellation()
        return response
    }

    private func readBackgroundSegment(
        _ body: HTTPClientResponse.Body, resuming: Bool, resume: inout SSEParser.SSEResumeState,
        advanced: inout Bool, recovery: ClientBackgroundRecovery?, reverse: LegacyHTTPBackgroundReverseReceiver,
        notification: @Sendable (String, JSONObject, SSEFrameReservation, ClientBackgroundRecovery?) async throws -> Bool
    ) async throws {
        var parser = SSEParser(
            maxFrameBytes: maxFrameBytes, budget: backgroundBytes, resume: resume,
            distinguishBudgetOverflow: true, defersCursor: true)
        let segment = LegacyHTTPReverseSegment(resumes: resuming)
        defer {
            if let state = parser.resume { resume = state }
            parser.discard()
        }
        var iterator = body.makeAsyncIterator()
        while true {
            try Task.checkCancellation()
            if recovery?.expired == true { throw HTTPBackgroundEventsError.timedOut }
            let buffer: ByteBuffer?
            do {
                buffer = try await iterator.next()
            } catch {
                try Task.checkCancellation()
                if Self.isLegacyStreamInterruption(error) { throw HTTPBackgroundInterruption.connection }
                if error is HTTPParserError { throw HTTPBackgroundEventsError.protocolViolation }
                throw error
            }
            guard let buffer else { return }
            let chunk = buffer.readableBytesView
            var start = chunk.startIndex
            while start < chunk.endIndex {
                try Task.checkCancellation()
                let separator = chunk[start...].firstIndex { $0 == 0x0A || $0 == 0x0D } ?? chunk.endIndex
                try parser.appendLineBytes(chunk[start..<separator])
                guard separator != chunk.endIndex else { break }
                start = chunk.index(after: separator)

                if recovery?.expired == true { throw HTTPBackgroundEventsError.timedOut }
                let frame = try parser.push(chunk[separator])
                guard let payload = frame, !payload.isEmpty else {
                    parser.acceptEvent()
                    continue
                }
                let messages: [ClientMessage]
                do {
                    let bytes = payload[...]
                    messages = try Self.decodeLegacyFrame(
                        bytes.span, acceptsBatch: legacyProfile?.acceptsBatch == true, responseID: nil)
                } catch { throw HTTPBackgroundEventsError.protocolViolation }
                var reservation: SSEFrameReservation?
                var reverseFrame: LegacyHTTPReverseFrame?
                for (index, message) in messages.enumerated() {
                    switch message {
                    case .notification(let method, let params):
                        if try await reverse(message, nil, recovery) != .unhandled { continue }
                        if reservation == nil { reservation = parser.takeFrameReservation() }
                        guard let reservation else { throw HTTPBackgroundEventsError.protocolViolation }
                        if try await notification(method, params, reservation, recovery) { advanced = true }
                    case .request:
                        if reservation == nil { reservation = parser.takeFrameReservation() }
                        guard let reservation else { throw HTTPBackgroundEventsError.protocolViolation }
                        if reverseFrame == nil {
                            reverseFrame = LegacyHTTPReverseFrame(
                                payload: payload, reservation: reservation, segment: segment, budget: reverseReplayBytes)
                        }
                        guard let reverseFrame else { throw HTTPBackgroundEventsError.protocolViolation }
                        switch try await reverse(message, .init(frame: reverseFrame, index: index), recovery) {
                        case .admitted: advanced = true
                        case .ignored: break
                        case .unhandled: throw HTTPBackgroundEventsError.protocolViolation
                        }
                    case .response, .uncorrelatedError:
                        throw HTTPBackgroundEventsError.protocolViolation
                    }
                }
                if recovery?.expired == true { throw HTTPBackgroundEventsError.timedOut }
                parser.acceptEvent(admittedJSON: true)
                parser.releaseFrame()
            }
        }
    }

    private static func backgroundRejection(_ terminal: HTTPTerminal) -> HTTPBackgroundEventsError {
        switch terminal {
        case .rejected(let status): .rejected(status: status)
        case .authorization(let status, let challenges): .authorization(status: status, challenges: challenges)
        default: .protocolViolation
        }
    }

    private static func waitForFreshBackgroundRetry(_ retry: Duration) async throws {
        var remaining = max(retry, .milliseconds(10))
        while remaining > .zero {
            let interval = min(remaining, .seconds(3600))
            try await ContinuousClock().sleep(for: interval)
            remaining -= interval
        }
    }

    private static func waitForBackgroundRetry(_ retry: Duration, until deadline: ContinuousClock.Instant) async throws {
        let now = ContinuousClock.now
        let delay = max(retry, .milliseconds(10))
        guard delay < now.duration(to: deadline) else { throw HTTPBackgroundEventsError.timedOut }
        try await ContinuousClock().sleep(until: now + delay)
        guard ContinuousClock.now < deadline else { throw HTTPBackgroundEventsError.timedOut }
    }
}
