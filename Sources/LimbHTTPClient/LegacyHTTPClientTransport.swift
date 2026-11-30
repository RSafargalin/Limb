import AsyncHTTPClient
import LimbClient
import LimbCore
import NIOCore
import NIOHTTP1
import Synchronization

final class LegacyHTTPReverseStream: Sendable {
    enum Source: Sendable {
        case foreground(RequestID)
        case background(ObjectIdentifier)
    }

    private struct State {
        var open = true
        var failure: (any Error)?
    }

    final class Identity: Sendable {}

    let identity = Identity()
    let source: Source
    let receive: ClientEventReceiver
    private let canReceive: @Sendable () -> Bool
    private let state = Mutex(State())

    init(source: Source, receive: @escaping ClientEventReceiver, canReceive: @escaping @Sendable () -> Bool) {
        self.source = source
        self.receive = receive
        self.canReceive = canReceive
    }

    var isOpen: Bool { whileOpen { true } ?? false }

    func whileOpen<T>(_ action: () -> T) -> T? {
        state.withLock { state in
            guard state.open, canReceive() else { return nil }
            return action()
        }
    }
    var failure: (any Error)? { state.withLock { $0.failure } }

    @discardableResult
    func stop(failure: (any Error)? = nil) -> Bool {
        state.withLock { state in
            guard state.open else { return false }
            state.open = false
            state.failure = failure
            return true
        }
    }
}

/// Synchronizes revocation with the final authorization permit without an actor hop.
private final class LegacyHTTPReverseAdmission: Sendable {
    private struct State { var active = true; var admitted = false }
    private let state = Mutex(State())

    func claim(in stream: LegacyHTTPReverseStream) throws {
        let claimed = stream.whileOpen {
            state.withLock { state in
                guard state.active, !state.admitted, !Task.isCancelled else { return false }
                state.admitted = true
                return true
            }
        } ?? false
        guard claimed else { throw CancellationError() }
    }

    /// An admitted POST is allowed to finish even when its logical owner retires.
    func revoke() -> Bool {
        state.withLock { state in
            state.active = false
            return !state.admitted
        }
    }
}

enum LegacyHTTPReverseFailure: Error {
    case overloaded
    case rejected(HTTPTerminal)
}

/// AHC asks for a fixed-length HTTP/1.1 body after its connected writer issues the head.
private struct LegacyHTTPPayload: AsyncSequence, Sendable {
    struct AsyncIterator: AsyncIteratorProtocol {
        let bytes: [UInt8]
        let submission: ClientSubmission
        var offset = 0

        mutating func next() async throws -> ByteBuffer? {
            guard offset < bytes.count else { return nil }
            try Task.checkCancellation()
            if offset == 0, !submission.beginPayload() { throw CancellationError() }
            let end = offset + Swift.min(bytes.count - offset, 4 * 1024 * 1024)
            defer { offset = end }
            return ByteBuffer(bytes: bytes[offset..<end])
        }
    }

    let bytes: [UInt8]
    let submission: ClientSubmission

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(bytes: bytes, submission: submission)
    }
}

/// Owns one legacy session. A replacement gets a new transport and pool so the
/// old exchange receivers cannot route replies into a new generation.
actor LegacyHTTPClientTransport: ClientLegacySubscriptionTransport {
    private struct Exchange {
        let task: Task<Void, Never>
        let reverse: LegacyHTTPReverseStream
        let subscriptionControl: Bool
        var terminal = false
        var cancellationHandled = false
    }

    private struct RawBackgroundReadiness {
        let deadline: ContinuousClock.Instant
        let signal: AsyncThrowingStream<Void, any Error>.Continuation
        let timer: Task<Void, Never>
    }

    private struct RawBackground {
        let token: HTTPBackgroundToken
        let events: HTTPBackgroundStream.Continuation
        let admission: ClientTransportAdmission
        var readiness: RawBackgroundReadiness?
    }

    private struct Background {
        let token: HTTPBackgroundToken
        let worker: Task<Void, Never>
        let reverse: LegacyHTTPReverseStream
        var raw: RawBackground?
        var typed: Set<UInt64> = []
        var ready = false
        var ending = false
    }

    private struct ReverseRequest {
        let stream: LegacyHTTPReverseStream
        let task: Task<Void, Never>
        let urlID: String?
        var active = true
        let admission = LegacyHTTPReverseAdmission()
    }

    private let configuration: HTTPClientConfiguration
    private let pool: HTTPPool
    private let sessionID: String?
    private let legacyInput: ClientLegacyInput?
    private let reversePool: HTTPPool
    private var reverseLedger: LegacyHTTPReverseLedger
    private var reverseRequests: [RequestID: ReverseRequest] = [:]
    private let http1ConnectionInitializer: (@Sendable (any Channel) -> EventLoopFuture<Void>)?
    private var background: Background?
    private var exchanges: [RequestID: Exchange] = [:]
    private var controls: [RequestID: Task<Void, Never>] = [:]
    private var loss: Task<Void, Never>?
    private var shutdown: Task<Void, Never>?

    init(
        configuration: HTTPClientConfiguration, pool: HTTPPool, sessionID: String?,
        legacyInput: ClientLegacyInput?, reverseLedger: LegacyHTTPReverseLedger = .init(), http1ConnectionInitializer: (@Sendable (any Channel) -> EventLoopFuture<Void>)?
    ) {
        var configuration = configuration
        configuration.authorizationPhase = .operation
        self.configuration = configuration
        self.pool = pool
        self.sessionID = sessionID
        self.legacyInput = legacyInput
        self.reverseLedger = reverseLedger
        reversePool = HTTPPool(maxPending: configuration.maxPending, http1ConnectionInitializer: http1ConnectionInitializer)
        self.http1ConnectionInitializer = http1ConnectionInitializer
    }

    private var isLive: Bool { loss == nil && shutdown == nil }

    func openBackground(
        owner: Client, target: ClientTransportTarget, bufferSize: Int
    ) throws -> HTTPBackgroundEvents {
        let (token, stream) = try reserveBackground(owner: owner, target: target, bufferSize: bufferSize)
        return HTTPBackgroundEvents(owner: owner, transport: self, token: token, stream: stream)
    }

    func openBackground(
        owner: Client, target: ClientTransportTarget, bufferSize: Int, readyBy deadline: ContinuousClock.Instant
    ) async throws -> HTTPBackgroundEvents {
        let (token, stream) = try reserveBackground(
            owner: owner, target: target, bufferSize: bufferSize, readyBy: deadline)
        do {
            if background?.ready == true {
                guard ContinuousClock.now < deadline else { throw HTTPBackgroundEventsError.timedOut }
            } else {
                let (ready, signal) = AsyncThrowingStream<Void, any Error>.makeStream()
                let timer = Task {
                    do {
                        try await ContinuousClock().sleep(until: deadline)
                        finishRawReadiness(token, error: HTTPBackgroundEventsError.timedOut)
                    } catch {}
                }
                background?.raw?.readiness = RawBackgroundReadiness(deadline: deadline, signal: signal, timer: timer)
                var iterator = ready.makeAsyncIterator()
                _ = try await iterator.next(isolation: self)
            }
            try Task.checkCancellation()
            return HTTPBackgroundEvents(owner: owner, transport: self, token: token, stream: stream)
        } catch {
            detachRaw(token)
            try Task.checkCancellation()
            throw error
        }
    }

    private func reserveBackground(
        owner: Client, target: ClientTransportTarget, bufferSize: Int, readyBy deadline: ContinuousClock.Instant? = nil
    ) throws -> (HTTPBackgroundToken, HTTPBackgroundStream) {
        try checkBackgroundAdmission(target)
        try owner.transportAdmission.check()
        if let deadline, ContinuousClock.now >= deadline { throw HTTPBackgroundEventsError.timedOut }
        guard background?.raw == nil, background?.ending != true else {
            throw HTTPBackgroundEventsError.alreadyListening
        }
        if background == nil { startBackground(target: target) }
        let (stream, events) = HTTPBackgroundStream.makeStream(bufferingPolicy: .bufferingOldest(bufferSize))
        let token = HTTPBackgroundToken()
        background?.raw = RawBackground(token: token, events: events, admission: owner.transportAdmission)
        return (token, stream)
    }

    func attachSubscriptionBackground(
        owner: UInt64, target: ClientTransportTarget, until deadline: ContinuousClock.Instant
    ) async throws {
        while let background, background.ending {
            try checkBackgroundAdmission(target)
            guard ContinuousClock.now < deadline else { throw ClientError.timedOut(.notSent) }
            await background.worker.value
        }
        try checkBackgroundAdmission(target)
        guard ContinuousClock.now < deadline else { throw ClientError.timedOut(.notSent) }
        guard (background?.typed.count ?? 0) < configuration.maxPending else { throw ClientError.overloaded }
        if background == nil { startBackground(target: target) }
        background?.typed.insert(owner)
        if background?.ready == true { await target.readyBackgroundSubscriptions([owner], nil) }
    }

    func closeSubscriptionBackground(owner: UInt64) async {
        guard let background, background.typed.contains(owner) else { return }
        if background.ending || (background.typed.count == 1 && background.raw == nil) {
            cancelBackgroundIfUnowned(excluding: owner)
            await background.worker.value
        } else {
            self.background?.typed.remove(owner)
        }
    }

    nonisolated func reserveSubscriptionRecord(_ bytes: Int) -> (any Sendable)? {
        SSEFrameReservation.reserve(bytes, in: configuration.backgroundBytes)
    }

    private func checkBackgroundAdmission(_ target: ClientTransportTarget) throws {
        try Task.checkCancellation()
        try target.admission.check()
        guard isLive else { throw loss == nil ? ClientError.closed : ClientError.connectionLost(.notSent) }
    }

    private func startBackground(target: ClientTransportTarget) {
        let token = HTTPBackgroundToken()
        let reverse = LegacyHTTPReverseStream(source: .background(ObjectIdentifier(token)), receive: target.receive) {
            target.admission.isOpen
        }
        let worker = Task { [configuration, sessionID, http1ConnectionInitializer] in
            let backgroundPool = HTTPPool(maxPending: 1, http1ConnectionInitializer: http1ConnectionInitializer)
            let terminal: (any Error)?
            do {
                try await configuration.listenInBackground(
                    sessionID: sessionID, in: backgroundPool, reverseOwner: reverse,
                    reverse: { try await self.receiveReverse($0, delivery: $1, stream: reverse, recovery: $2) },
                    ready: { try await self.backgroundReady(token, target: target, recovery: $0) },
                    notification: { method, params, reservation, recovery in
                        try await self.deliverBackground(
                            method, params: params, reservation: reservation, token: token, target: target, recovery: recovery)
                    })
                if let failure = reverse.failure { throw failure }
                terminal = nil
            } catch LegacyHTTPExchangeFailure.sessionExpired {
                expire(.legacyBackgroundSessionExpired, receive: target.receive)
                terminal = HTTPBackgroundEventsError.sessionExpired
            } catch let error where reverse.failure != nil || error is LegacyHTTPReverseFailure {
                terminal = Self.backgroundReverseError(reverse.failure ?? error)
            } catch is CancellationError {
                terminal = nil
            } catch let error as HTTPAuthorizationFailure {
                terminal = error
            } catch let error as HTTPAuthorizationError {
                terminal = error
            } catch let error as HTTPBackgroundEventsError {
                terminal = error
            } catch HTTPExchangeFailure.protocolViolation, HTTPExchangeFailure.requestTooLarge, HTTPExchangeFailure.preparation {
                terminal = HTTPBackgroundEventsError.protocolViolation
            } catch {
                terminal = HTTPBackgroundEventsError.connectionLost
            }
            let reverseWorkers = reverseRequests.values.filter { $0.stream === reverse }.map(\.task)
            releaseReverseStream(reverse)
            await finishBackground(token, target: target, error: terminal)
            await backgroundPool.beginShutdown().value
            for task in reverseWorkers { await task.value }
            if background?.token === token { background = nil }
        }
        background = Background(token: token, worker: worker, reverse: reverse)
    }

    private func backgroundReady(
        _ token: HTTPBackgroundToken, target: ClientTransportTarget, recovery: ClientBackgroundRecovery?
    ) async throws {
        try Task.checkCancellation()
        guard isLive, let background, background.token === token, !background.ending, background.reverse.isOpen else {
            throw CancellationError()
        }
        if recovery?.expired == true { throw HTTPBackgroundEventsError.timedOut }
        if !background.ready {
            let markReady = {
                self.background?.ready = true
                if let raw = background.raw {
                    self.finishRawReadiness(raw.token, error: nil)
                }
                return false
            }
            _ = recovery?.admit(markReady) ?? markReady()
            if recovery?.expired == true { throw HTTPBackgroundEventsError.timedOut }
            await target.readyBackgroundSubscriptions(Array(background.typed), recovery)
        }
    }

    private func finishBackground(_ token: HTTPBackgroundToken, target: ClientTransportTarget, error: (any Error)?) async {
        guard let background, background.token === token else { return }
        self.background?.ending = true
        if isLive {
            finishRawEvents(error: error)
            await target.finishBackgroundSubscriptions(
                Array(background.typed), error, error ?? HTTPBackgroundEventsError.unavailable)
        } else {
            await loss?.value
        }
    }

    private func deliverBackground(
        _ method: String, params: JSONObject, reservation: SSEFrameReservation, token: HTTPBackgroundToken,
        target: ClientTransportTarget, recovery: ClientBackgroundRecovery?
    ) async throws -> Bool {
        try Task.checkCancellation()
        guard isLive, let background, background.token === token, !background.ending,
              target.admission.isOpen else { throw CancellationError() }
        if recovery?.expired == true { throw HTTPBackgroundEventsError.timedOut }
        var rawAccepted = false
        if method != "notifications/progress", let raw = background.raw, raw.admission.isOpen {
            let publish = {
                let entry = HTTPBackgroundEntry(event: HTTPBackgroundEvent(method: method, params: params), reservation: reservation)
                switch raw.events.yield(entry) {
                case .enqueued: return true
                case .dropped, .terminated: self.detachRaw(raw.token, error: HTTPBackgroundEventsError.bufferOverflow)
                @unknown default: self.detachRaw(raw.token, error: HTTPBackgroundEventsError.protocolViolation)
                }
                return false
            }
            rawAccepted = recovery?.admit(publish) ?? publish()
        }
        if recovery?.expired == true { throw HTTPBackgroundEventsError.timedOut }
        let accepted = await target.receiveBackgroundNotification(
            method, params, reservation, Array(background.typed), recovery)
        return rawAccepted || accepted
    }

    private func finishRawReadiness(_ token: HTTPBackgroundToken, error: (any Error)?) {
        guard let raw = background?.raw, raw.token === token, let readiness = raw.readiness else { return }
        let terminal = ContinuousClock.now < readiness.deadline ? error : HTTPBackgroundEventsError.timedOut
        background?.raw?.readiness = nil
        readiness.timer.cancel()
        readiness.signal.finish(throwing: terminal)
    }

    private func finishRawEvents(error: (any Error)?) {
        guard let raw = background?.raw else { return }
        finishRawReadiness(raw.token, error: error ?? HTTPBackgroundEventsError.unavailable)
        raw.events.finish(throwing: error)
    }

    private func detachRaw(_ token: HTTPBackgroundToken, error: (any Error)? = nil) {
        guard let background, background.raw?.token === token else { return }
        finishRawEvents(error: error)
        if background.typed.isEmpty {
            cancelBackgroundIfUnowned(ignoringRaw: true)
        } else if !background.ending {
            self.background?.raw = nil
        }
    }

    private func cancelBackgroundIfUnowned(excluding owner: UInt64? = nil, ignoringRaw: Bool = false) {
        guard let background, !background.ending, ignoringRaw || background.raw == nil,
              background.typed.allSatisfy({ $0 == owner }) else { return }
        self.background?.ending = true
        releaseReverseStream(background.reverse)
        background.worker.cancel()
    }

    func stopBackground(_ token: HTTPBackgroundToken) async {
        detachRaw(token)
        await waitForBackground(token)
    }

    func waitForBackground(_ token: HTTPBackgroundToken) async {
        guard let background, background.raw?.token === token, background.ending else { return }
        await background.worker.value
    }

    func send(
        _ request: ClientRequest, submission: ClientSubmission, receive: @escaping ClientEventReceiver
    ) async {
        guard isLive else {
            await loss?.value
            return
        }
        let subscriptionControl = request.method == "resources/subscribe" || request.method == "resources/unsubscribe"
        let limit = subscriptionControl ? 2 * configuration.maxPending : configuration.maxPending
        guard exchanges.values.lazy.filter({ $0.subscriptionControl == subscriptionControl }).count < limit else {
            await receive(.workOverloaded(request.id))
            return
        }

        let id = request.id
        let deadline = request.deadline
        let reverse = LegacyHTTPReverseStream(source: .foreground(id), receive: receive) {
            ContinuousClock.now < deadline && submission.permitsHTTPSend()
        }
        let task = Task { await run(request, submission: submission, receive: receive, reverse: reverse) }
        exchanges[id] = Exchange(task: task, reverse: reverse, subscriptionControl: subscriptionControl)
        await task.value
        await controls[id]?.value
        // Returning send invokes the client's exchange-lost fallback. Let
        // channel loss settle the submissions before any old send returns.
        await loss?.value
        exchanges.removeValue(forKey: id)
    }

    private func run(
        _ request: ClientRequest, submission: ClientSubmission, receive: @escaping ClientEventReceiver,
        reverse: LegacyHTTPReverseStream
    ) async {
        defer { releaseReverseStream(reverse) }
        let id = request.id
        let source = ClientResponseSource.exchange(id)
        let cancellation: ClientCancellation = request.method == "initialize" ? .abortBootstrap : .cancelExchange
        let event: ClientTransportEvent
        do {
            guard isLive else { return }
            let payload = Frame.request(id: id, method: request.method) { $0.write(request.params) }
            var outgoing = try configuration.prepareLegacy(payload: payload, sessionID: sessionID)
            outgoing.body = .stream(
                LegacyHTTPPayload(bytes: payload, submission: submission), length: .known(Int64(payload.count)))
            let progressToken = request.params["_meta"]?[MetaKey.progressToken].flatMap(RequestID.init(json:))
            let result = try await configuration.legacyPost(
                outgoing, id: id, sessionID: sessionID, in: pool, until: request.deadline,
                submission: submission, initialAdmission: { [weak self, weak submission] in
                    guard let submission else { throw CancellationError() }
                    guard submission.claim(onCancel: { [weak self, weak submission] reason in
                        guard let submission else { return }
                        let deadline = ContinuousClock.now + .seconds(2)
                        Task { await self?.cancel(id, reason: reason, submission: submission, receive: receive, until: deadline) }
                    }) else { throw CancellationError() }
                }, progressToken: progressToken, reverseOwner: reverse,
                reverse: { try await self.receiveReverse($0, delivery: $1, stream: reverse) }
            ) { event in
                await self.deliverNotification(event, submission: submission, receive: receive)
            }
            // legacyPost has closed the owner. A control failure that closed it first
            // wins even if the reader obtained a terminal frame before observing cancellation.
            if let failure = reverse.failure { throw failure }
            switch result.terminal {
            case .reply(let outcome, _, correlated: true):
                event = .response(source: result.source, id: id, result: outcome)
            case .reply(.failure(let error), _, correlated: false):
                event = .uncorrelatedError(exchange: id, error: error)
            case .reply, .subscriptionEnded:
                event = .protocolViolation(source: source, id: id)
            case .rejected(let status):
                event = .httpRejected(exchange: id, status: status)
            case .authorization(let status, let challenges):
                event = .httpAuthorizationRejected(exchange: id, status: status, challenges: challenges)
            }
        } catch LegacyHTTPExchangeFailure.sessionExpired {
            // Expiry belongs to the generation even if local cancellation won the exchange.
            expire(.legacySessionExpired(exchange: id), receive: receive)
            return
        } catch let error where reverse.failure != nil || error is LegacyHTTPReverseFailure {
            event = Self.foregroundReverseEvent(reverse.failure ?? error, id: id) ?? .exchangeEnded(id)
        } catch let failure as HTTPAuthorizationError {
            event = .httpAuthorizationFailure(exchange: id, failure: failure)
        } catch let failure as HTTPAuthorizationFailure {
            event = .httpAuthorizationFailure(exchange: id, failure: failure)
        } catch let failure as HTTPExchangeFailure {
            switch failure {
            case .protocolViolation: event = .protocolViolation(source: source, id: id)
            case .lost: event = .exchangeEnded(id)
            case .preparation(let reason): event = .httpPreparationFailed(exchange: id, reason: reason)
            case .requestTooLarge(let size, let limit): event = .requestTooLarge(id, bytes: size, limit: limit)
            case .authorization(let status, let challenges):
                event = .httpAuthorizationRejected(exchange: id, status: status, challenges: challenges)
            }
        } catch let error as HTTPClientError where error == .deadlineExceeded {
            guard isLive else { return }
            let controlDeadline = ContinuousClock.now + .seconds(2)
            await receive(.exchangeTimedOut(id))
            cancel(
                id, reason: cancellation, submission: submission, receive: receive, until: controlDeadline)
            return
        } catch {
            event = .exchangeEnded(id)
        }

        releaseReverseStream(reverse)
        guard isLive else { return }
        if case .exchangeEnded = event, submission.isCancellationPending {
            // A cancelled read can fail before its separately scheduled hook
            // runs. Consume the pending cancellation before send returns.
            cancel(
                id, reason: cancellation, submission: submission, receive: receive, until: .now + .seconds(2))
            return
        }
        exchanges[id]?.terminal = true
        await receive(event)
    }

    private func deliverNotification(
        _ event: ClientTransportEvent, submission: ClientSubmission, receive: ClientEventReceiver
    ) async {
        guard isLive, !Task.isCancelled, submission.permitsHTTPSend() else { return }
        await receive(event)
    }

    private func cancel(
        _ id: RequestID, reason: ClientCancellation, submission: ClientSubmission,
        receive: @escaping ClientEventReceiver, until deadline: ContinuousClock.Instant
    ) {
        guard isLive, let exchange = exchanges[id], !exchange.terminal,
              !exchange.cancellationHandled, submission.isCancellationPending else { return }
        exchanges[id]?.cancellationHandled = true
        releaseReverseStream(exchange.reverse)
        exchange.task.cancel()
        guard case .cancelExchange = reason, submission.hasStartedPayload,
              controls.count < configuration.maxPending else { return }
        controls[id] = Task {
            defer { controls.removeValue(forKey: id) }
            await exchange.task.value
            let payload = Frame.notification(method: "notifications/cancelled") { $0.write(["requestId": id.json]) }
            guard let request = try? configuration.prepareLegacy(payload: payload, sessionID: sessionID),
                  isLive, exchanges[id]?.terminal == false, submission.isCancellationPending else { return }
            let response = try? await configuration.execute(request, in: pool, until: deadline) {
                guard submission.isCancellationPending else { throw CancellationError() }
            }
            if response?.status.code == 404, sessionID != nil { expire(.legacySessionExpired(exchange: id), receive: receive) }
        }
    }

    private func expire(_ event: ClientTransportEvent, receive: @escaping ClientEventReceiver) {
        guard isLive else { return }
        loss = Task { await receive(event) }
        retireReverseGeneration()
        background?.ending = true
        finishRawEvents(error: HTTPBackgroundEventsError.sessionExpired)
        background?.worker.cancel()
        for exchange in exchanges.values { exchange.task.cancel() }
        for control in controls.values { control.cancel() }
    }

    func close() async {
        if let shutdown { await shutdown.value; return }
        background?.ending = true
        finishRawEvents(error: nil)
        retireReverseGeneration()
        let workers = exchanges.values.map(\.task) + Array(controls.values) + [background?.worker].compactMap { $0 }
        for worker in workers { worker.cancel() }
        let liveID = loss == nil ? sessionID : nil
        let shutdown = Task { [configuration, pool, reversePool] in
            if let liveID { await configuration.deleteLegacySession(liveID, in: pool) }
            let reverseShutdown = reversePool.beginShutdown()
            await pool.beginShutdown().value
            await reverseShutdown.value
            for worker in workers { await worker.value }
        }
        self.shutdown = shutdown
        await shutdown.value
    }
}


extension LegacyHTTPClientTransport {
    private func receiveReverse(
        _ message: ClientMessage, delivery: LegacyHTTPReverseFrame.Delivery?, stream: LegacyHTTPReverseStream,
        recovery: ClientBackgroundRecovery? = nil
    ) async throws -> LegacyHTTPReverseDispatch {
        try Task.checkCancellation()
        guard isLive, stream.isOpen else { throw CancellationError() }
        if recovery?.expired == true { throw HTTPBackgroundEventsError.timedOut }
        switch message {
        case .notification(let method, let params)
            where method == "notifications/cancelled" || method == "notifications/elicitation/complete":
            let receiveControl = {
                if method == "notifications/cancelled" {
                    if let id = params["requestId"].flatMap(RequestID.init(json:)),
                        params["reason"].map({ $0.stringValue != nil }) != false {
                        self.revokeReverse(id)
                    }
                } else if let id = params["elicitationId"]?.stringValue {
                    self.legacyInput?.completeURL(id)
                }
                return false
            }
            _ = recovery?.admit(receiveControl) ?? receiveControl()
            return .ignored
        case .request(let id, let method, let params):
            guard let delivery else { throw HTTPExchangeFailure.protocolViolation }
            return try await admitReverse(
                id, method: method, params: params, delivery: delivery, stream: stream, recovery: recovery)
        default:
            return .unhandled
        }
    }

    private func admitReverse(
        _ id: RequestID, method: String, params: JSONObject, delivery: LegacyHTTPReverseFrame.Delivery,
        stream: LegacyHTTPReverseStream, recovery: ClientBackgroundRecovery?
    ) async throws -> LegacyHTTPReverseDispatch {
        switch reverseLedger.match(id, owner: stream.identity, delivery: delivery) {
        case .replayed:
            return .ignored
        case .conflicting:
            let error = HTTPExchangeFailure.protocolViolation
            let reject = { () throws -> Bool in
                if case .background(let token) = stream.source, let background = self.background,
                    ObjectIdentifier(background.token) == token, stream.stop(failure: error)
                {
                    self.background?.ending = true
                    self.finishRawEvents(error: HTTPBackgroundReverseConflict.reusedRequestID)
                }
                throw error
            }
            _ = try recovery?.admit(reject) ?? reject()
            throw HTTPBackgroundEventsError.timedOut
        case .new:
            break
        }
        let reserve = { () throws -> Bool in
            try self.reverseLedger.insert(id, owner: stream.identity, delivery: delivery, configuration: self.configuration)
            guard self.reverseRequests.count < self.configuration.maxPending else {
                throw LegacyHTTPReverseFailure.overloaded
            }
            return true
        }
        // The new ID is owned and the recovery timer disarmed before preparation
        // or the callback/control POST can start. Those use their own deadline.
        guard try recovery?.admit(reserve) ?? reserve() else { throw HTTPBackgroundEventsError.timedOut }
        let reservation = delivery.frame.reservation

        let input = legacyInput
        let deadline = input?.deadline ?? .now + configuration.timeout
        let preparation: Result<ElicitRequest?, MCPError>
        if method == "ping" {
            preparation = .success(nil)
        } else if let input, input.supports(method) {
            if params["task"] != nil {
                preparation = .failure(.invalidParams("task augmentation was not negotiated"))
            } else {
                preparation = Result { () throws(MCPError) in
                    try input.prepareURL(method: method, params: params, request: id)
                }
            }
        } else if method == "elicitation/create" && input != nil {
            preparation = .failure(.invalidParams("elicitation mode was not negotiated"))
        } else {
            preparation = .failure(MCPError(code: MCPError.Code.methodNotFound, message: "Method not found"))
        }

        let (ready, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            await runReverse(
                id, method: method, params: params, reservation: reservation, preparation: preparation,
                stream: stream, deadline: deadline, signal: signal)
        }
        reverseRequests[id] = ReverseRequest(stream: stream, task: task, urlID: (try? preparation.get())?.elicitationID)
        // An application callback releases the reader after preparation. Ping and refusals
        // release it after the bounded control POST has settled.
        var iterator = ready.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
        guard isLive, stream.isOpen else { throw CancellationError() }
        return .admitted
    }

    private func runReverse(
        _ id: RequestID, method: String, params: JSONObject, reservation: SSEFrameReservation,
        preparation: Result<ElicitRequest?, MCPError>, stream: LegacyHTTPReverseStream, deadline: ContinuousClock.Instant,
        signal: AsyncStream<Void>.Continuation
    ) async {
        var acceptedURL = false
        defer {
            finishReverse(id, stream: stream, acceptedURL: acceptedURL)
            signal.finish()
        }
        guard ownsReverse(id, stream: stream) else { return }
        let result: Result<JSONValue, MCPError>?
        switch preparation {
        case .failure(let error):
            result = .failure(error)
        case .success where method == "ping":
            result = .success(.object([:]))
        case .success(let url):
            let input = legacyInput
            let prepared = await input?.prepareAnswer(
                id: id, method: method, params: params, url: url, until: deadline, retaining: reservation)
            guard ownsReverse(id, stream: stream) else { return }
            switch prepared {
            case .success(let callback):
                signal.yield(())
                result = await input?.answer(callback, retaining: reservation)
            case .failure(let error):
                result = .failure(error)
            case nil:
                result = nil
            }
        }
        guard ownsReverse(id, stream: stream) else { return }
        guard let result else {
            failReverseStream(stream, with: HTTPExchangeFailure.lost)
            return
        }
        var payload: [UInt8]
        switch result {
        case .success(let value):
            payload = Frame.result(id: id) { $0.write(value) }
        case .failure(let error):
            payload = Frame.error(id: id, error)
        }
        let fits = payload.count <= configuration.maxFrameBytes
        if !fits {
            payload = Frame.error(id: id, .responseTooLarge(bytes: payload.count, limit: configuration.maxFrameBytes))
        }

        do {
            // Recheck inside the control task before claiming the network write. A completed
            // POST only confirms its URL while the same logical stream still owns it.
            let controlDeadline = ContinuousClock.now + min(configuration.timeout, .seconds(2))
            try await postReverse(payload, id: id, stream: stream, until: controlDeadline)
            acceptedURL = fits && ContinuousClock.now < deadline && (try? result.get()["action"]) == "accept"
        } catch LegacyHTTPExchangeFailure.sessionExpired {
            switch stream.source {
            case .foreground(let caller):
                expire(.legacySessionExpired(exchange: caller), receive: stream.receive)
            case .background:
                expire(.legacyBackgroundSessionExpired, receive: stream.receive)
            }
        } catch {
            if ownsReverse(id, stream: stream) { failReverseStream(stream, with: error) }
        }
    }

    private func postReverse(
        _ bytes: [UInt8], id: RequestID, stream: LegacyHTTPReverseStream, until deadline: ContinuousClock.Instant
    ) async throws {
        let closeConnection: Bool
        if case .background = stream.source { closeConnection = true }
        else { closeConnection = false }
        let request = try configuration.prepareLegacy(
            payload: bytes, sessionID: sessionID, closeConnection: closeConnection)
        guard ownsReverse(id, stream: stream), let admission = reverseRequests[id]?.admission else {
            throw CancellationError()
        }
        let control = Task { [configuration, reversePool, sessionID] in
            let response = try await configuration.execute(request, in: reversePool, until: deadline) {
                try admission.claim(in: stream)
            }
            if response.status.code == 404, sessionID != nil { throw LegacyHTTPExchangeFailure.sessionExpired }
            try Task.checkCancellation()
            if response.status.code != 202 {
                throw LegacyHTTPReverseFailure.rejected(
                    try HTTPClientConfiguration.legacyControlRejection(Int(response.status.code), headers: response.headers))
            }
            try await HTTPClientConfiguration.requireEmptyLegacyAccepted(response, strictFraming: true)
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw HTTPClientError.deadlineExceeded }
        }
        let timer = Task {
            do {
                try await ContinuousClock().sleep(until: deadline)
                control.cancel()
            } catch {}
        }
        defer { timer.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await control.value
            } onCancel: { control.cancel() }
        } catch where ContinuousClock.now >= deadline {
            throw HTTPClientError.deadlineExceeded
        }
    }

    private func ownsReverse(_ id: RequestID, stream: LegacyHTTPReverseStream) -> Bool {
        isLive && stream.isOpen && reverseRequests[id]?.stream === stream && reverseRequests[id]?.active == true
    }

    private func finishReverse(
        _ id: RequestID, stream: LegacyHTTPReverseStream, acceptedURL: Bool
    ) {
        guard let request = reverseRequests.removeValue(forKey: id) else { return }
        guard let urlID = request.urlID else { return }
        if acceptedURL, request.active, isLive,
            stream.whileOpen({ legacyInput?.finishURL(urlID, request: id, accepted: true) }) != nil {
            return
        }
        legacyInput?.finishURL(urlID, request: id, accepted: false)
    }

    private func revokeReverse(_ id: RequestID) {
        guard let request = reverseRequests[id], request.active else { return }
        let shouldCancel = request.admission.revoke()
        reverseRequests[id]?.active = false
        if let urlID = request.urlID { legacyInput?.finishURL(urlID, request: id, accepted: false) }
        if shouldCancel { request.task.cancel() }
    }

    private func releaseReverseStream(_ stream: LegacyHTTPReverseStream) {
        stream.stop()
        for (id, request) in reverseRequests where request.stream === stream { revokeReverse(id) }
    }

    private func failReverseStream(_ stream: LegacyHTTPReverseStream, with error: any Error) {
        guard stream.stop(failure: error) else { return }
        releaseReverseStream(stream)
        switch stream.source {
        case .foreground(let id):
            exchanges[id]?.task.cancel()
        case .background(let id):
            if let background, ObjectIdentifier(background.token) == id { background.worker.cancel() }
        }
    }

    private func retireReverseGeneration() {
        legacyInput?.close()
        for exchange in exchanges.values { exchange.reverse.stop() }
        background?.reverse.stop()
        for id in reverseRequests.keys { revokeReverse(id) }
        reverseLedger = .init()
    }

    private static func foregroundReverseEvent(
        _ error: any Error, id: RequestID
    ) -> ClientTransportEvent? {
        if error is HTTPAuthorizationFailure || error is HTTPAuthorizationError { return .httpAuthorizationFailure(exchange: id, failure: error) }
        if error as? HTTPClientError == .deadlineExceeded { return .exchangeTimedOut(id) }
        switch error {
        case LegacyHTTPReverseFailure.overloaded:
            return .workOverloaded(id)
        case LegacyHTTPReverseFailure.rejected(.rejected(let status)):
            return .httpRejected(exchange: id, status: status)
        case LegacyHTTPReverseFailure.rejected(.authorization(let status, let challenges)):
            return .httpAuthorizationRejected(exchange: id, status: status, challenges: challenges)
        case HTTPExchangeFailure.protocolViolation:
            return .protocolViolation(source: .exchange(id), id: id)
        default:
            return nil
        }
    }

    private static func backgroundReverseError(_ error: any Error) -> any Error {
        if error is HTTPAuthorizationFailure || error is HTTPAuthorizationError { return error }
        if error as? HTTPClientError == .deadlineExceeded { return HTTPBackgroundEventsError.timedOut }
        let result: HTTPBackgroundEventsError = switch error {
        case LegacyHTTPReverseFailure.overloaded: .bufferOverflow
        case LegacyHTTPReverseFailure.rejected(.rejected(let status)): .rejected(status: status)
        case LegacyHTTPReverseFailure.rejected(.authorization(let status, let challenges)):
            .authorization(status: status, challenges: challenges)
        case HTTPExchangeFailure.protocolViolation: .protocolViolation
        default: .connectionLost
        }
        return result
    }
}
