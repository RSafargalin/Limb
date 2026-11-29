import LimbCore
import LimbServer
import NIOCore
import NIOHTTP1
import Synchronization

/// The core offers complete messages from its own tasks. The socket drains this mailbox
/// on its event loop and keeps each event charged until its write promise settles.
final class HTTPOutput: HTTPFrameSink, LegacyHTTPResponder, Sendable {
    enum Action {
        case reply(HTTPReply)
        case head
        case event(Event)
        case terminalStream(Event)
        case replayFrame(ByteBuffer, OutputOrigin?)
        case end
    }

    enum WriteClaim {
        case claimed
        case replacedByReply
        case unavailable
        case expired
    }

    struct Event: Sendable {
        let frame: [UInt8]
        var isAcknowledgment = false
        var isProgress = false
        var progressID: RequestID?
        var origin: OutputOrigin?
        var envelopeBytes: Int { frame.count + 8 } // "data: " and the terminating empty line
    }

    private struct State {
        var authorization: (AuthorizedRequest, ResourceAuthorization)?
        var origin: OutputOrigin?
        var memberOrigins: [RequestID: OutputOrigin] = [:]
        var transportKind: VerifiedTransportAction.Kind?
        var producerExpiry: Task<Void, Never>?
        var onChange: (@Sendable () -> Void)?
        var connection: Connection?
        var legacy: LegacyHTTPExchange?
        var background: LegacyHTTPBackground?
        var backgroundWriting = false
        var replay: LegacyReplayStream?
        var replayWriter: LegacyReplayStream.Writer?
        var replayCleanupPending = false
        var detached = false
        var inputClosed = false
        var requestLease: HTTPRequestLease?
        var legacyDeadlineTimer: Scheduled<Void>?
        var legacyCancellationRequested = false
        var cancelledBatchIDs: Set<RequestID> = []
        var id: RequestID?
        var usesEvents = false
        var isSubscription = false
        var subscriptionDeadline: NIODeadline?
        var reply: HTTPReply?
        var events: [Event?] = []
        var nextEvent = 0
        var queuedBytes = 0
        var writingBytes = 0
        var finalQueued = false
        var headClaimed = false
        var wakePending = false
        var failed = false
    }

    private let loop: any EventLoop
    private let requestDeadline: NIODeadline
    private let limits: HTTPServerLimits
    private let resources: HTTPResources
    private let state: Mutex<State>

    init(
        on loop: any EventLoop, limits: HTTPServerLimits, resources: HTTPResources,
        requestDeadline: NIODeadline = .distantFuture, requestLease: HTTPRequestLease? = nil,
        onChange: @escaping @Sendable () -> Void
    ) {
        self.loop = loop
        self.requestDeadline = requestDeadline
        self.limits = limits
        self.resources = resources
        state = Mutex(State(onChange: onChange, requestLease: requestLease))
    }

    func configureAuthorization(_ request: AuthorizedRequest, authority: ResourceAuthorization) -> Bool {
        state.withLock { state in
            guard state.onChange != nil, !state.failed else { return false }
            state.authorization = (request, authority)
            return true
        }
    }

    func configureOrigin(
        _ operations: [VerifiedOperation], session: LegacyHTTPSession? = nil,
        members: [RequestID: VerifiedOperation] = [:], transport: VerifiedTransportAction.Kind? = nil
    ) {
        state.withLock { state in
            guard let (request, _) = state.authorization else { return }
            let principal = request.access.principal
            let generation = session?.generationID
            state.origin = OutputOrigin(principal: principal, generation: generation,
                                        operations: operations, transportKind: transport)
            state.memberOrigins = members.mapValues {
                OutputOrigin(principal: principal, generation: generation, operations: [$0])
            }
            state.transportKind = transport
        }
    }

    func operationOrigin(for id: RequestID) -> OperationSnapshot? {
        state.withLock { state in
            (state.memberOrigins[id] ?? state.origin)?.operations.first?.snapshot
        }
    }

    func authorizeDelivery(_ origin: OutputOrigin?) async -> Bool {
        let authorization = state.withLock { state -> (AuthorizedRequest, ResourceAuthorization, VerifiedTransportAction.Kind?)? in
            guard let (request, authority) = state.authorization else { return nil }
            return (request, authority, state.transportKind)
        }
        guard let (request, authority, kind) = authorization else { return true }
        guard let origin, state.withLock({ state in
            let generation = state.replay?.generationID ?? state.legacy?.session.generationID
                ?? state.background?.session.generationID
            return generation == origin.generation
        }) else { return false }
        do {
            try await origin.authorize(authority, request: request, kind: kind)
            return true
        } catch { return false }
    }

    var requiresDeliveryAuthorization: Bool {
        state.withLock { $0.authorization != nil }
    }

    var permitsAuthorizedDispatch: Bool { !authorizationExpired }

    var authorizationExpired: Bool {
        state.withLock { $0.authorization?.0.isCurrent == false }
    }

    func expireAuthorization() -> HTTPReply? {
        state.withLock { state in
            guard let (request, authority) = state.authorization, !request.isCurrent,
                  state.onChange != nil, !state.headClaimed else { return nil }
            return authority.reply(AuthorizationFailure.invalidToken)
        }
    }

    var isClosed: Bool {
        state.withLock { $0.onChange == nil || $0.failed || $0.authorization?.0.isCurrent == false }
    }
    var hasFailed: Bool {
        state.withLock { state in
            state.failed || state.replayWriter.map { state.replay?.allowsWrite($0) != true } == true
        }
    }

    var isReplayWriter: Bool { state.withLock { $0.replayWriter != nil } }

    func attachReplay(
        _ background: LegacyHTTPBackground, cursors: [String], acceptsEvents: Bool, expected: LegacyReplayStream? = nil
    ) -> LegacyHTTPRegistry.Admission {
        state.withLock { state in
            guard let wake = state.onChange, state.authorization?.0.isCurrent != false else { return .closed }
            switch background.registry.resume(
                background.session, cursors: cursors, acceptsEvents: acceptsEvents, loop: loop, wake: wake, expected: expected
            ) {
            case .failure(let error): return .rejected(error.status)
            case .success(let (stream, writer)):
                state.replay = stream
                state.replayWriter = writer
                wakeWriter(&state)
                return .accepted
            }
        }
    }
    var subscriptionDeadline: NIODeadline? { state.withLock { $0.subscriptionDeadline } }

    func attach(connection: Connection, request: HTTPRequest) -> Bool {
        state.withLock { state in
            guard state.onChange != nil, !state.failed, state.authorization?.0.isCurrent != false else { return false }
            guard !state.inputClosed else {
                state.failed = true
                wakeWriter(&state)
                return false
            }
            state.connection = connection
            state.id = request.id
            state.usesEvents = request.usesEvents
            state.isSubscription = request.isSubscription
            return true
        }
    }

    func attachLegacy(
        _ exchange: LegacyHTTPExchange, admit: () -> LegacyHTTPRegistry.Admission
    ) -> LegacyHTTPRegistry.Admission {
        state.withLock { state in
            guard state.onChange != nil, !state.failed, !state.finalQueued,
                state.authorization?.0.isCurrent != false, NIODeadline.now() < requestDeadline else {
                return .closed
            }
            guard !state.inputClosed || exchange.usesEvents else {
                state.failed = true
                wakeWriter(&state)
                return .closed
            }
            let admission = admit()
            guard case .accepted = admission else { return admission }
            if exchange.usesEvents, !exchange.initialize, exchange.registry.enableReplay,
                let wake = state.onChange
            {
                guard let (stream, writer) = exchange.registry.makeReplay(
                    exchange.session, deadline: requestDeadline, loop: loop, wake: wake, origin: state.origin)
                else {
                    exchange.registry.rollbackReplayPost(exchange, output: self)
                    return .rejected(exchange.session.isLive ? .serviceUnavailable : .notFound)
                }
                let installation = exchange.registry.installReplayPost(stream, owner: exchange.session)
                guard case .accepted = installation else {
                    exchange.registry.rollbackReplayPost(exchange, output: self)
                    stream.retire()
                    return installation
                }
                state.replay = stream
                state.replayWriter = writer
            }
            state.legacy = exchange
            if state.replay != nil { scheduleProducerExpiry(&state) }
            if exchange.usesEvents {
                state.legacyDeadlineTimer = loop.scheduleTask(deadline: requestDeadline) { [weak self] in
                    self?.abortLegacy(onlyWhileAwaitingReply: true)
                }
                wakeWriter(&state)
            }
            return .accepted
        }
    }

    func attachLegacyBackground(
        _ background: LegacyHTTPBackground, acceptsEvents: Bool, hasResumeID: Bool
    ) -> LegacyHTTPRegistry.Admission {
        state.withLock { state in
            guard state.onChange != nil, !state.failed, state.authorization?.0.isCurrent != false,
                NIODeadline.now() < requestDeadline else { return .closed }
            let deadline = NIODeadline.now() + limits.subscriptionLifetime.nioTime
            let admission = background.registry.admitBackground(
                background.session, output: self, resources: resources, deadline: deadline,
                acceptsEvents: acceptsEvents, hasResumeID: hasResumeID)
            if case .accepted = admission {
                state.background = background
                state.subscriptionDeadline = deadline
                wakeWriter(&state)
            }
            return admission
        }
    }

    enum ReplayBackgroundPreparation: Sendable {
        case closed
        case rejected(HTTPResponseStatus)
        case prepared(LegacyReplayStream, LegacyReplayStream.Writer, PendingReplayBackground)
    }

    final class PendingReplayBackground: Sendable {
        private let rollback: @Sendable () -> Void
        private let installed = Mutex(false)

        init(rollback: @escaping @Sendable () -> Void) { self.rollback = rollback }

        func transfer() { installed.withLock { $0 = true } }

        deinit {
            if installed.withLock({ !$0 }) { rollback() }
        }
    }

    /// The pending registry entry reserves the subscription but receives no
    /// broadcasts until the socket event loop commits the writer.
    func prepareReplayBackground(
        _ background: LegacyHTTPBackground, acceptsEvents: Bool
    ) -> ReplayBackgroundPreparation {
        let wake = state.withLock { state -> (@Sendable () -> Void)? in
            guard !state.failed, state.authorization?.0.isCurrent != false,
                NIODeadline.now() < requestDeadline else { return nil }
            return state.onChange
        }
        guard let wake else { return .closed }
        let deadline = NIODeadline.now() + limits.subscriptionLifetime.nioTime
        switch background.registry.admitBackground(
            background.session, output: self, resources: resources, deadline: deadline,
            acceptsEvents: acceptsEvents, hasResumeID: false, preparingReplay: true
        ) {
        case .closed: return .closed
        case .rejected(let status, let retirement):
            retirement?.terminate()
            return .rejected(status)
        case .accepted: break
        }
        let pending = PendingReplayBackground { [self] in
            background.registry.endBackground(background.session, output: self)
            resources.endSubscription()
        }
        guard !isClosed, NIODeadline.now() < requestDeadline else { return .closed }
        guard let (stream, writer) = background.registry.makeReplay(
            background.session, deadline: deadline, loop: loop, wake: wake, origin: state.withLock { $0.origin })
        else { return .rejected(background.session.isLive ? .serviceUnavailable : .notFound) }
        return .prepared(stream, writer, pending)
    }

    func installReplayBackground(
        _ background: LegacyHTTPBackground, stream: LegacyReplayStream, writer: LegacyReplayStream.Writer,
        pending: PendingReplayBackground
    ) -> LegacyHTTPRegistry.Admission {
        precondition(loop.inEventLoop)
        let admission: LegacyHTTPRegistry.Admission = state.withLock { state in
            guard state.onChange != nil, !state.failed, state.authorization?.0.isCurrent != false,
                NIODeadline.now() < requestDeadline else { return .closed }
            let admission = background.registry.installBackgroundReplay(stream, owner: background.session, output: self)
            guard case .accepted = admission else { return admission }
            pending.transfer()
            state.background = background
            state.replay = stream
            state.replayWriter = writer
            scheduleProducerExpiry(&state)
            state.legacyDeadlineTimer = loop.scheduleTask(deadline: stream.deadline) { [weak self] in
                self?.finishReplayBackground()
            }
            wakeWriter(&state)
            return .accepted
        }
        if case .accepted = admission { return admission }
        stream.retire()
        return admission
    }

    var isLegacyBackground: Bool { state.withLock { $0.background != nil && $0.replay == nil } }

    func enqueueLegacyBackground(_ frame: [UInt8], source: LegacyBackgroundOrigin? = nil) -> Bool {
        state.withLock { state in
            var origin: OutputOrigin?
            if let background = state.background, case .verified(let principal) = background.session.identity {
                switch source {
                case .operation(let operation):
                    origin = OutputOrigin(principal: principal, generation: background.session.generationID,
                                          operations: [VerifiedOperation(snapshot: operation)])
                case .stream:
                    guard state.origin?.transportKind == .openStream else { return false }
                    origin = state.origin
                case nil:
                    return false
                }
            }
            if let stream = state.replay, state.background != nil {
                guard NIODeadline.now() < stream.deadline, !state.failed,
                      state.authorization?.0.isCurrent != false else { return false }
                return publishReplay(frame, terminal: false, &state, origin: origin)
            }
            guard state.onChange != nil, !state.failed, let background = state.background,
                let deadline = state.subscriptionDeadline else { return false }
            guard NIODeadline.now() < deadline, background.session.isLive,
                  state.authorization?.0.isCurrent != false else {
                failStream(&state)
                return false
            }
            return append(Event(frame: frame, origin: origin), &state)
        }
    }

    func abortLegacyBackground() {
        state.withLock { state in
            if state.replay != nil, state.background != nil {
                failReplay(&state)
                return
            }
            guard state.onChange != nil, !state.failed, state.background != nil else { return }
            failStream(&state)
        }
    }

    var hasLegacyExchange: Bool { state.withLock { $0.legacy != nil } }
    var usesLegacyEvents: Bool { state.withLock { $0.legacy?.usesEvents == true } }

    /// Before profile selection, preserve the socket of a candidate long enough to classify its body.
    func receiveInputFIN() -> Bool {
        state.withLock { state in
            state.inputClosed = true
            if state.background != nil || state.replayWriter != nil { return true }
            if let legacy = state.legacy { return legacy.usesEvents }
            return state.connection == nil && !state.finalQueued && !state.failed
        }
    }

    var isAwaitingLegacyReply: Bool {
        state.withLock { isAwaitingLegacyReply($0) }
    }

    private func isAwaitingLegacyReply(_ state: State) -> Bool {
        (state.onChange != nil || state.detached || state.replay != nil) && !state.failed && !state.finalQueued
            && state.legacy?.session.isLive == true && NIODeadline.now() < requestDeadline
            && state.authorization?.0.isCurrent != false
    }

    func isAwaitingLegacyBatchMember(_ id: RequestID) -> Bool {
        state.withLock { isAwaitingLegacyReply($0) && !$0.cancelledBatchIDs.contains(id) }
    }

    var maxLegacyBatchFrameBytes: Int {
        let envelope = state.withLock { $0.replay != nil ? LegacyReplayStream.maximumEnvelopeBytes : 8 }
        return max(0, min(limits.maxSSEEventBytes, limits.maxQueuedSSEBytes, limits.maxBufferedSSEBytes) - envelope)
    }

    func completeLegacyBatch(_ frame: [UInt8]?) {
        _ = completeLegacy(frame, profile: nil)
    }

    func failLegacyBatch() {
        let replay = state.withLock { state in
            guard state.replay != nil else { return false }
            failReplay(&state)
            return true
        }
        if !replay { abortLegacy(onlyWhileAwaitingReply: true) }
    }

    func completeLegacyReply(_ frame: [UInt8], profile: RevisionProfile?) -> Bool {
        completeLegacy(frame, profile: profile)
    }

    private func completeLegacy(_ frame: [UInt8]?, profile: RevisionProfile?) -> Bool {
        var detachedExchange: LegacyHTTPExchange?
        let completed = state.withLock { state in
            guard let exchange = state.legacy, isAwaitingLegacyReply(state) else { return false }
            if exchange.usesEvents {
                if state.replay != nil {
                    guard publishReplay(frame, terminal: true, &state) else { return false }
                    detachedExchange = exchange
                    state.legacy = nil
                } else if state.detached {
                    detachedExchange = exchange
                    state.legacy = nil
                } else if let frame, !append(Event(frame: frame), &state) {
                    return false
                }
                state.finalQueued = true
                releaseLegacyWork(&state)
                wakeWriter(&state)
            } else {
                guard let frame else { return false }
                if let profile, !exchange.registry.publish(exchange.session, profile: profile) { return false }
                setReply(HTTPReply(.ok, body: frame, sessionID: profile != nil ? exchange.session.id : nil), &state)
            }
            return true
        }
        if let detachedExchange {
            detachedExchange.registry.end(detachedExchange, output: self, deliveredInitialization: false)
        }
        return completed
    }

    func enqueueLegacyEvent(_ frame: [UInt8], replacesProgress: Bool) -> Bool {
        state.withLock { state in
            guard state.legacy?.usesEvents == true, isAwaitingLegacyReply(state) else { return false }
            if state.replay != nil { return publishReplay(frame, terminal: false, &state) }
            guard !state.detached else { return false }
            return append(Event(frame: frame, isProgress: replacesProgress), &state)
        }
    }

    func enqueueLegacyBatchEvent(_ frame: [UInt8], id: RequestID, replacesProgress: Bool) -> Bool {
        state.withLock { state in
            guard isAwaitingLegacyReply(state), !state.cancelledBatchIDs.contains(id) else { return false }
            if state.replay != nil { return publishReplay(frame, terminal: false, &state, origin: state.memberOrigins[id]) }
            guard !state.detached else { return false }
            return append(Event(frame: frame, isProgress: replacesProgress, progressID: id, origin: state.memberOrigins[id]), &state)
        }
    }

    func cancelLegacyRequest(_ id: RequestID) {
        let cancellation: (LegacyHTTPExchange, new: Bool)? = state.withLock { state in
            guard let exchange = state.legacy, !state.failed, !state.finalQueued else { return nil }
            guard exchange.isBatch else { return (exchange, true) }
            return (exchange, state.cancelledBatchIDs.insert(id).inserted)
        }
        guard let (exchange, isNew) = cancellation, isNew else { return }
        if exchange.isBatch {
            exchange.session.connection.cancelLegacyHTTP(id: id, responder: self)
        } else if !exchange.initialize {
            abortLegacy(onlyWhileAwaitingReply: true)
        }
    }

    func abortLegacy(onlyWhileAwaitingReply: Bool = false) {
        let aborted: (LegacyHTTPExchange, detached: Bool)? = state.withLock { state in
            guard let exchange = state.legacy, !state.failed, !onlyWhileAwaitingReply || !state.finalQueued else {
                return nil
            }
            if state.replay != nil {
                failReplay(&state)
                return nil
            }
            if !exchange.usesEvents {
                state.failed = true
                wakeWriter(&state)
                return nil
            }
            failStream(&state)
            releaseLegacyWork(&state)
            state.legacyCancellationRequested = true
            if state.detached { state.legacy = nil }
            return (exchange, state.detached)
        }
        if let (exchange, detached) = aborted {
            if detached {
                exchange.registry.end(exchange, output: self, deliveredInitialization: false)
            }
            exchange.session.connection.cancelLegacyHTTP(ids: exchange.requestIDs, responder: self)
        }
    }

    private func publishReplay(
        _ frame: [UInt8]?, terminal: Bool, _ state: inout State, origin: OutputOrigin? = nil
    ) -> Bool {
        let registry = state.legacy?.registry ?? state.background?.registry
        let owner = state.legacy?.session ?? state.background?.session
        guard let stream = state.replay, let registry, let owner,
            stream.publish(frame, terminal: terminal, origin: origin ?? state.origin, reclaim: { registry.reclaimReplay($0, for: owner) })
        else {
            failReplay(&state)
            return false
        }
        return true
    }

    private func failReplay(_ state: inout State) {
        guard !state.replayCleanupPending, state.legacy != nil || state.background != nil else { return }
        state.replayCleanupPending = true
        state.failed = true
        let disposal = state.replay?.detachForRetirement()
        Task.detached { [self] in
            disposal?.finish(reclaiming: true)
            endFailedReplay()
        }
    }

    private func endFailedReplay() {
        let work = state.withLock { state in
            let work = (state.replay, state.legacy, state.background)
            state.legacy = nil
            state.background = nil
            releaseLegacyWork(&state)
            return work
        }
        guard let stream = work.0 else { return }
        if let exchange = work.1 {
            exchange.registry.forgetReplay(stream, owner: exchange.session)
            exchange.registry.end(exchange, output: self, deliveredInitialization: false)
            exchange.session.connection.cancelLegacyHTTP(ids: exchange.requestIDs, responder: self)
        }
        if let background = work.2 {
            background.registry.forgetReplay(stream, owner: background.session)
            background.registry.endBackground(background.session, output: self)
            resources.endSubscription()
        }
    }

    private func scheduleProducerExpiry(_ state: inout State) {
        guard let (request, _) = state.authorization else { return }
        let deadline = request.deadline
        state.producerExpiry = Task.detached { [weak self] in
            do {
                try await ContinuousClock().sleep(until: deadline)
                self?.expireReplayProducer()
            } catch {}
        }
    }

    func expireReplayProducer() {
        let (exchange, background) = state.withLock { state -> (LegacyHTTPExchange?, LegacyHTTPBackground?) in
            guard state.authorization?.0.isCurrent == false, let stream = state.replay,
                  state.legacy != nil || state.background != nil else { return (nil, nil) }
            let exchange = state.legacy
            let background = state.background
            state.legacy = nil
            state.background = nil
            stream.finishBackground(at: .now())
            releaseLegacyWork(&state)
            return (exchange, background)
        }
        if let exchange {
            exchange.registry.end(exchange, output: self, deliveredInitialization: false)
            exchange.session.connection.cancelLegacyHTTP(ids: exchange.requestIDs, responder: self)
        }
        if let background {
            background.registry.endBackground(background.session, output: self)
            resources.endSubscription()
        }
    }

    private func finishReplayBackground() {
        let background = state.withLock { state -> LegacyHTTPBackground? in
            guard !state.failed, let background = state.background else { return nil }
            state.replay?.finishBackground()
            state.background = nil
            releaseLegacyWork(&state)
            return background
        }
        if let background {
            background.registry.endBackground(background.session, output: self)
            resources.endSubscription()
        }
    }

    func reject(_ reply: HTTPReply) {
        state.withLock { state in
            guard state.onChange != nil, !state.failed, !state.finalQueued, !state.headClaimed else { return }
            if state.inputClosed {
                state.failed = true
                wakeWriter(&state)
                return
            }
            setReply(reply, &state)
        }
    }

    private func setReply(_ reply: HTTPReply, _ state: inout State) {
        discardQueued(&state)
        state.reply = reply
        state.finalQueued = true
        wakeWriter(&state)
    }

    func enqueueResponse(_ frame: [UInt8], id: RequestID, preAdmissionRejection: Bool = false) {
        state.withLock { state in
            guard state.onChange != nil, !state.failed, !state.finalQueued else { return }
            if !state.headClaimed, Frame.hasErrorCode(MCPError.Code.missingRequiredClientCapability, in: frame, id: id) {
                setReply(HTTPReply(.badRequest, body: frame), &state)
            } else if !state.headClaimed, preAdmissionRejection,
                Frame.hasErrorCode(MCPError.Code.methodNotFound, in: frame, id: id)
            {
                setReply(HTTPReply(.notFound, body: frame), &state)
            } else if !state.headClaimed, preAdmissionRejection || !state.usesEvents
                && state.subscriptionDeadline == nil
            {
                setReply(HTTPReply(.ok, body: frame), &state)
            } else {
                if append(Event(frame: frame), &state) {
                    state.finalQueued = true
                }
            }
        }
    }

    func enqueueAcknowledgment(_ frame: [UInt8], id: RequestID) -> Bool {
        state.withLock { state in
            guard state.onChange != nil, !state.failed, !state.finalQueued, state.isSubscription,
                state.id == id, state.subscriptionDeadline == nil else { return false }
            guard resources.admitSubscription() else {
                setReply(HTTPReply(.serviceUnavailable), &state)
                return false
            }
            state.subscriptionDeadline = NIODeadline.now() + limits.subscriptionLifetime.nioTime
            return append(Event(frame: frame, isAcknowledgment: true), &state)
        }
    }

    func finishSubscription(reason: String) {
        let (connection, id) = state.withLock { ($0.connection, $0.id) }
        // The core lock serializes these control messages with published events.
        if let connection, let id { connection.finishHTTPSubscription(id: id, reason: reason) }
    }

    func enqueue(_ frame: [UInt8], key: RequestID?, urgent: Bool, replacesProgress: Bool) -> Bool {
        state.withLock { state in
            guard state.onChange != nil, !state.failed, !state.finalQueued,
                state.isSubscription ? state.subscriptionDeadline != nil : state.usesEvents,
                key == state.id
            else { return false }
            return append(Event(frame: frame, isProgress: replacesProgress), &state)
        }
    }

    private func append(_ proposed: Event, _ state: inout State) -> Bool {
        var event = proposed
        if event.origin == nil { event.origin = state.origin }
        // Coalesce only adjacent progress, so the surviving events remain in FIFO order.
        let oldTail = state.events.last ?? nil
        let replacing = event.isProgress && oldTail?.isProgress == true && event.progressID == oldTail?.progressID
        let previousBytes = replacing ? oldTail?.envelopeBytes ?? 0 : 0
        let bytes = event.envelopeBytes
        let delta = bytes - previousBytes
        guard bytes <= limits.maxSSEEventBytes,
            delta <= limits.maxQueuedSSEBytes - state.queuedBytes - state.writingBytes,
            resources.adjustEventBytes(by: delta)
        else {
            failStream(&state)
            return false
        }
        state.queuedBytes += delta
        if replacing {
            state.events[state.events.count - 1] = event
        } else {
            state.events.append(event)
        }
        wakeWriter(&state)
        return true
    }

    private func failStream(_ state: inout State) {
        state.failed = true
        if let background = state.background {
            background.registry.endBackground(background.session, output: self)
        }
        discardQueued(&state)
        // Wake even if an outstanding write has suspended the normal drain.
        if let onChange = state.onChange { loop.execute(onChange) }
    }

    private func wakeWriter(_ state: inout State) {
        guard !state.wakePending, let onChange = state.onChange else { return }
        state.wakePending = true
        // Synchronize scheduling with close so a late frame cannot wake a stopped loop.
        loop.execute(onChange)
    }

    /// Selects work for the event loop to prepare. A selected HEAD is still replaceable.
    func nextAction() -> Action? {
        state.withLock { state in
            guard state.onChange != nil, !state.failed else { return nil }
            if let reply = state.reply {
                state.reply = nil
                state.wakePending = false
                return .reply(reply)
            }
            if let stream = state.replay, let writer = state.replayWriter {
                if !state.headClaimed { return .head }
                let (read, origin) = stream.readWithOrigin(writer)
                switch read {
                case .frame(let buffer):
                    guard resources.adjustEventBytes(by: buffer.readableBytes) else {
                        stream.detach(writer)
                        return nil
                    }
                    state.writingBytes = buffer.readableBytes
                    return .replayFrame(buffer, origin)
                case .waiting:
                    state.wakePending = false
                    return nil
                case .end:
                    return .end
                case .lost:
                    stream.detach(writer)
                    return nil
                }
            }
            if !state.headClaimed,
                state.background != nil || state.legacy?.usesEvents == true || state.nextEvent < state.events.count {
                if let event = terminalStreamEvent(state) { return .terminalStream(event) }
                return .head
            }
            if state.nextEvent < state.events.count {
                let index = state.nextEvent
                guard let event = state.events[index] else { preconditionFailure("missing SSE event") }
                state.events[index] = nil
                state.nextEvent += 1
                state.queuedBytes -= event.envelopeBytes
                state.writingBytes = event.envelopeBytes
                if state.nextEvent == state.events.count {
                    state.events.removeAll(keepingCapacity: true)
                    state.nextEvent = 0
                } else if state.nextEvent >= 64, state.nextEvent >= state.events.count - state.nextEvent {
                    state.events.removeFirst(state.nextEvent)
                    state.nextEvent = 0
                }
                return .event(event)
            }
            if state.finalQueued { return .end }
            state.wakePending = false
            return nil
        }
    }

    /// A complete modern response with no earlier event or per-event authorization.
    private func terminalStreamEvent(_ state: State) -> Event? {
        guard state.connection != nil, state.usesEvents, !state.isSubscription,
            state.legacy == nil, state.background == nil, state.replay == nil, state.authorization == nil,
            !state.inputClosed, !state.headClaimed, state.finalQueued, state.reply == nil,
            state.nextEvent == 0, state.events.count == 1, let event = state.events[0],
            !event.isProgress, !event.isAcknowledgment
        else { return nil }
        return event
    }

    /// The terminal event becomes the in-flight body and stays charged until that part settles.
    func claimTerminalStream(before deadline: NIODeadline) -> Bool {
        state.withLock { state in
            guard state.onChange != nil, !state.failed, NIODeadline.now() < deadline,
                let event = terminalStreamEvent(state)
            else { return false }
            state.headClaimed = true
            state.events.removeAll(keepingCapacity: true)
            state.queuedBytes -= event.envelopeBytes
            state.writingBytes = event.envelopeBytes
            return true
        }
    }

    /// Authorizes one prepared write immediately before its synchronous NIO call.
    /// Off-loop retirement or eviction that wins before the claim denies it. After
    /// the claim, the already-authorized write may complete. Replay takeover uses
    /// this same event loop, so it cannot run between the claim and the NIO call.
    func claimStreamWrite(isHead: Bool, before deadline: NIODeadline) -> WriteClaim {
        state.withLock { state in
            guard state.onChange != nil, !state.failed, state.legacy?.session.isLive != false else { return .unavailable }
            guard NIODeadline.now() < deadline, state.authorization?.0.isCurrent != false else { return .expired }
            if isHead, state.reply != nil { return .replacedByReply }
            if let writer = state.replayWriter {
                guard state.replay?.allowsWrite(writer) == true else { return .unavailable }
            } else if let background = state.background {
                guard let lifetime = state.subscriptionDeadline, NIODeadline.now() < lifetime else { return .expired }
                guard background.registry.canWriteBackground(background.session, output: self, resources: resources)
                else { return .unavailable }
                state.backgroundWriting = true
            }
            if isHead { state.headClaimed = true }
            return .claimed
        }
    }

    /// Settles a unary reply or a pre-HEAD timeout against concurrent producer failure.
    func claimReply() -> Bool {
        state.withLock { state in
            guard state.onChange != nil, !state.failed, !state.headClaimed,
                state.legacy?.usesEvents != true, state.legacy?.session.isLive != false,
                state.authorization?.0.isCurrent != false else { return false }
            state.finalQueued = true
            return true
        }
    }

    func releaseRequestLease() {
        state.withLock { $0.requestLease = nil }
    }

    func eventSettled() {
        state.withLock { state in
            _ = resources.adjustEventBytes(by: -state.writingBytes)
            state.writingBytes = 0
            if state.backgroundWriting {
                state.backgroundWriting = false
                if state.onChange == nil { releaseSubscription(&state) }
            }
        }
    }

    func waitForCapacity() async {}

    func discard(key: RequestID) {
        // The only HTTP cancellation signal closes the entire exchange.
    }

    func close(deliveredSessionID: String? = nil, socketLost: Bool = false) {
        let closed: (Connection?, RequestID?, LegacyHTTPExchange?, delivered: Bool, cancel: Bool)? =
            state.withLock { state in
                guard state.onChange != nil else { return nil }
                if let writer = state.replayWriter {
                    state.replay?.detach(writer)
                    state.replayWriter = nil
                    state.onChange = nil
                    state.wakePending = false
                    return nil
                }
                let detach = socketLost && state.legacy?.usesEvents == true && isAwaitingLegacyReply(state)
                state.onChange = nil
                state.reply = nil
                discardQueued(&state)
                if let background = state.background {
                    background.registry.endBackground(background.session, output: self)
                    state.background = nil
                }
                // A background write still owns its slot until NIO settles the write.
                if !state.backgroundWriting { releaseSubscription(&state) }
                if detach {
                    state.detached = true
                    return nil
                }
                releaseLegacyWork(&state)
                defer {
                    state.connection = nil
                    state.legacy = nil
                }
                let delivered = !state.failed && deliveredSessionID != nil
                let cancel = state.legacy?.usesEvents != true
                    || (!state.finalQueued && !state.legacyCancellationRequested)
                return (state.connection, state.id, state.legacy, delivered, cancel)
            }
        guard let (connection, id, legacy, delivered, cancel) = closed else { return }
        if let connection, let id { connection.cancelHTTP(id: id) }
        if let legacy {
            legacy.registry.end(legacy, output: self, deliveredInitialization: delivered)
            if cancel {
                legacy.session.connection.cancelLegacyHTTP(ids: legacy.requestIDs, responder: self)
            }
        }
    }

    private func releaseSubscription(_ state: inout State) {
        guard state.subscriptionDeadline != nil else { return }
        state.subscriptionDeadline = nil
        resources.endSubscription()
    }

    private func releaseLegacyWork(_ state: inout State) {
        state.producerExpiry?.cancel()
        state.producerExpiry = nil
        state.legacyDeadlineTimer?.cancel()
        state.legacyDeadlineTimer = nil
        state.requestLease = nil
    }

    private func discardQueued(_ state: inout State) {
        _ = resources.adjustEventBytes(by: -state.queuedBytes)
        state.queuedBytes = 0
        state.events = []
        state.nextEvent = 0
    }
}
