import Foundation
import LimbCore
import LimbServer
import NIOCore
import NIOHTTP1
import Synchronization

/// The loopback listener admits local requests after authority and Origin validation.
enum LegacySessionIdentity: Equatable, Sendable {
    case anonymousLoopback
    case verified(VerifiedPrincipal)
}

/// Identity separates a session generation from its wire ID and its individual exchanges.
final class LegacyHTTPSession: Sendable {
    let id: String
    let identity: LegacySessionIdentity
    // The generation object doubles as the session account. It carries only
    // counters, so retained replay backing need not keep the session/core alive.
    let replayAccount: LegacyReplayBudget.Account
    let connection: Connection
    private let live = Atomic(true)

    var isLive: Bool { live.load(ordering: .acquiring) }
    func retire() { live.store(false, ordering: .releasing) }

    var generationID: ObjectIdentifier { ObjectIdentifier(replayAccount) }

    init(server: Server, registry: LegacyHTTPRegistry, identity: LegacySessionIdentity = .anonymousLoopback) {
        let id = UUID().uuidString
        self.id = id
        self.identity = identity
        let generation = LegacyReplayBudget.Account()
        replayAccount = generation
        let deliver: (@Sendable ([UInt8], LegacyBackgroundOrigin?) -> Bool)?
        if registry.enableBackgroundSSE {
            deliver = { [weak registry] frame, origin in
                registry?.deliverBackground(frame, to: id, generation: ObjectIdentifier(generation), origin: origin) ?? false
            }
        } else {
            deliver = nil
        }
        connection = server.connectLegacyHTTP(enablePostSSE: registry.enablePostSSE, authorizedBackgroundEvents: deliver)
    }
}

struct LegacyHTTPExchange: Sendable {
    let registry: LegacyHTTPRegistry
    let session: LegacyHTTPSession
    let requestIDs: [RequestID]
    var initialize = false
    var usesEvents = false
    var isBatch = false
}

struct LegacyHTTPBackground: Sendable {
    let registry: LegacyHTTPRegistry
    let session: LegacyHTTPSession
}

/// Owns session admission, idle state and all retained request IDs. Socket cancellation
/// happens after a mutation releases the registry lock.
final class LegacyHTTPRegistry: Sendable {
    enum Admission {
        case accepted
        case closed
        case rejected(HTTPResponseStatus, retirement: Retirement? = nil)
    }

    /// One charged index node per journal. Links belong to the registry lock
    /// until session removal transfers the chain to a single retirement worker.
    final class ReplayEntry: @unchecked Sendable {
        let stream: LegacyReplayStream
        var next: ReplayEntry?

        init(_ stream: LegacyReplayStream, next: ReplayEntry?) {
            self.stream = stream
            self.next = next
        }
    }

    struct Retirement {
        let owner: LegacyHTTPSession
        let requests: [HTTPOutput]
        let streams: [HTTPOutput]
        let replay: ReplayEntry?

        func terminate() {
            // Session removal has already revoked writer claims via the owner's live flag.
            if let replay {
                if replay.stream.isOnWriterLoop {
                    Task.detached { Self.retireReplay(replay) }
                } else {
                    Self.retireReplay(replay)
                }
            }
            owner.connection.retireLegacyHTTP()
            for request in requests { request.abortLegacy() }
            for stream in streams { stream.abortLegacyBackground() }
        }

        private static func retireReplay(_ head: ReplayEntry) {
            var cursor: ReplayEntry? = head
            while let entry = cursor {
                entry.stream.retire(reclaiming: true)
                cursor = entry.next
                entry.next = nil
            }
        }
    }

    private enum Phase { case tentative, awaitingAcknowledgment, ready }

    private struct BackgroundStream {
        let output: HTTPOutput
        let deadline: NIODeadline
        var ready: Bool
    }

    private struct Session {
        let owner: LegacyHTTPSession
        var phase = Phase.tentative
        var profile: RevisionProfile?
        var lastActivity = ContinuousClock.now
        var requestIDs: Set<RequestID> = []
        var retainedBytes = 0
        var exchanges: [RequestID: HTTPOutput] = [:]
        var batches: [ObjectIdentifier: HTTPOutput] = [:]
        var streams: [BackgroundStream] = []
        var replay: ReplayEntry?

        func replayStream(_ token: String) -> LegacyReplayStream? {
            var cursor = replay
            while let entry = cursor {
                if entry.stream.token == token { return entry.stream }
                cursor = entry.next
            }
            return nil
        }

        mutating func removeReplay(_ token: String) -> LegacyReplayStream? {
            var previous: ReplayEntry?
            var cursor = replay
            while let entry = cursor {
                if entry.stream.token == token {
                    if let previous { previous.next = entry.next } else { replay = entry.next }
                    entry.next = nil
                    return entry.stream
                }
                previous = entry
                cursor = entry.next
            }
            return nil
        }

        var retirement: Retirement {
            let requests = exchanges.values.filter { batches[ObjectIdentifier($0)] == nil }
            return Retirement(owner: owner, requests: requests + Array(batches.values), streams: streams.map(\.output), replay: replay)
        }
    }

    private struct State {
        var sessions: [String: Session] = [:]
        var retainedBytes = 0
        var stopped = false
    }

    private let limits: HTTPServerLimits
    private let state = Mutex(State())

    let versions: Set<String>
    let enablePostSSE: Bool
    let enableBackgroundSSE: Bool
    let enableReplay: Bool
    private let replayBudget: LegacyReplayBudget
    var allowsStreaming: Bool { enablePostSSE || enableBackgroundSSE || enableReplay }

    init(
        limits: HTTPServerLimits, versions: [ProtocolVersion],
        enablePostSSE: Bool = false, enableBackgroundSSE: Bool = false, enableReplay: Bool = false
    ) {
        self.limits = limits
        self.versions = Set(versions.map(\.rawValue))
        self.enablePostSSE = enablePostSSE
        self.enableBackgroundSSE = enableBackgroundSSE
        self.enableReplay = enableReplay
        replayBudget = LegacyReplayBudget(limits: limits)
    }

    func reserve(_ exchange: LegacyHTTPExchange, output: HTTPOutput) -> Admission {
        guard let id = exchange.requestIDs.first else { return .rejected(.badRequest) }
        let bytes = id.description.utf8.count
        return state.withLock { state in
            guard !state.stopped, state.sessions.count < limits.maxLegacySessions,
                state.sessions[exchange.session.id] == nil,
                bytes <= limits.maxBufferedLegacyRequestIDBytes - state.retainedBytes
            else { return .rejected(.serviceUnavailable) }
            state.retainedBytes += bytes
            state.sessions[exchange.session.id] = Session(
                owner: exchange.session, requestIDs: [id], retainedBytes: bytes,
                exchanges: [id: output])
            return .accepted
        }
    }

    func publish(_ owner: LegacyHTTPSession, profile: RevisionProfile) -> Bool {
        state.withLock { state in
            guard state.sessions[owner.id]?.owner === owner,
                state.sessions[owner.id]?.phase == .tentative else { return false }
            state.sessions[owner.id]?.profile = profile
            state.sessions[owner.id]?.phase = .awaitingAcknowledgment
            return true
        }
    }

    func inspect(_ id: String, version: String?) -> Result<LegacyHTTPSession, HTTPHeadError> {
        lookup(id, version: version, retireExpired: false)
    }

    func allowsPostControlLookup(for id: String) -> Bool {
        enablePostSSE || state.withLock { $0.sessions[id]?.profile?.acceptsBatch == true }
    }

    func lookup(
        _ id: String, version: String?, identity: LegacySessionIdentity = .anonymousLoopback, retireExpired: Bool = true
    ) -> Result<LegacyHTTPSession, HTTPHeadError> {
        let (result, retired): (Result<LegacyHTTPSession, HTTPHeadError>, Session?) = state.withLock { state in
            guard let session = state.sessions[id], let profile = session.profile,
                session.owner.identity == identity else {
                return (.failure(.init(.notFound)), nil)
            }
            guard version == nil || version == profile.version.rawValue else {
                return (.failure(.init(.badRequest)), nil)
            }
            if expired(session, now: .now) {
                return (.failure(.init(.notFound)), retireExpired ? remove(id, in: &state) : nil)
            }
            return (.success(session.owner), nil)
        }
        terminate(retired)
        return result
    }

    func makeReplay(
        _ owner: LegacyHTTPSession, deadline: NIODeadline, loop: any EventLoop, wake: @escaping @Sendable () -> Void,
        origin: OutputOrigin? = nil
    ) -> (stream: LegacyReplayStream, writer: LegacyReplayStream.Writer)? {
        LegacyReplayStream.make(
            session: owner, limits: limits, budget: replayBudget, deadline: deadline, loop: loop, wake: wake, origin: origin
        ) {
            reclaimReplay($0, for: owner)
        }
    }

    private func admitReplay(
        _ stream: LegacyReplayStream, owner: LegacyHTTPSession, in state: inout State
    ) -> Bool {
        guard let session = state.sessions[owner.id], session.replayStream(stream.token) == nil else { return false }
        state.sessions[owner.id]?.replay = ReplayEntry(stream, next: session.replay)
        return true
    }

    func replayForAuthorization(_ owner: LegacyHTTPSession, cursors: [String]) -> LegacyReplayStream? {
        guard cursors.count == 1, let text = cursors.first,
              let (token, _) = LegacyReplayStream.parseCursor(text, maxBytes: limits.maxLegacyEventIDBytes)
        else { return nil }
        return state.withLock { state in
            guard let session = state.sessions[owner.id], session.owner === owner,
                  owner.isLive, !expired(session, now: .now)
            else { return nil }
            return session.replayStream(token)
        }
    }

    func resume(
        _ owner: LegacyHTTPSession, cursors: [String], acceptsEvents: Bool,
        loop: any EventLoop, wake: @escaping @Sendable () -> Void, expected: LegacyReplayStream? = nil
    ) -> Result<(LegacyReplayStream, LegacyReplayStream.Writer), HTTPHeadError> {
        let (result, retired): (Result<(LegacyReplayStream, LegacyReplayStream.Writer), HTTPHeadError>, Session?) = state.withLock { state in
            guard let session = state.sessions[owner.id], session.owner === owner else {
                return (.failure(.init(.notFound)), nil)
            }
            if expired(session, now: .now) { return (.failure(.init(.notFound)), remove(owner.id, in: &state)) }
            guard cursors.count == 1, let text = cursors.first,
                let (token, cursor) = LegacyReplayStream.parseCursor(text, maxBytes: limits.maxLegacyEventIDBytes),
                let stream = session.replayStream(token), expected == nil || expected === stream
            else { return (.failure(.init(.badRequest)), nil) }
            guard acceptsEvents else { return (.failure(.init(.notAcceptable)), nil) }
            do {
                let writer = try stream.attach(on: loop, wake: wake, after: cursor)
                state.sessions[owner.id]?.lastActivity = .now
                return (.success((stream, writer)), nil)
            } catch LegacyReplayStream.AttachFailure.capacity {
                return (.failure(.init(.serviceUnavailable)), nil)
            } catch {
                return (.failure(.init(.badRequest)), nil)
            }
        }
        terminate(retired)
        return result
    }

    func forgetReplay(_ stream: LegacyReplayStream, owner: LegacyHTTPSession) {
        state.withLock { state in
            guard state.sessions[owner.id]?.owner === owner,
                state.sessions[owner.id]?.replayStream(stream.token) === stream else { return }
            _ = state.sessions[owner.id]?.removeReplay(stream.token)
        }
    }

    func admit(
        _ exchange: LegacyHTTPExchange, method: String?, output: HTTPOutput
    ) -> Admission {
        let ids = exchange.requestIDs
        let bytes = ids.reduce(0) { $0 + $1.description.utf8.count }
        let owner = exchange.session
        return state.withLock { state in
            guard let session = state.sessions[owner.id], session.owner === owner else { return .rejected(.notFound) }
            if expired(session, now: .now) {
                return .rejected(.notFound, retirement: remove(owner.id, in: &state)?.retirement)
            }
            guard session.phase == .ready || method == "ping", session.requestIDs.isDisjoint(with: ids) else {
                return .rejected(.badRequest)
            }
            guard ids.count <= limits.maxLegacyRequestIDsPerSession - session.requestIDs.count else {
                if exchange.isBatch { return .rejected(.serviceUnavailable) }
                return .rejected(.notFound, retirement: remove(owner.id, in: &state)?.retirement)
            }
            guard bytes <= limits.maxBufferedLegacyRequestIDBytes - state.retainedBytes else {
                return .rejected(.serviceUnavailable)
            }
            state.retainedBytes += bytes
            state.sessions[owner.id]?.retainedBytes += bytes
            state.sessions[owner.id]?.requestIDs.formUnion(ids)
            for id in ids { state.sessions[owner.id]?.exchanges[id] = output }
            if exchange.isBatch { state.sessions[owner.id]?.batches[ObjectIdentifier(output)] = output }
            return .accepted
        }
    }

    func installReplayPost(_ stream: LegacyReplayStream, owner: LegacyHTTPSession) -> Admission {
        state.withLock { state in
            guard state.sessions[owner.id]?.owner === owner, !state.stopped else { return .rejected(.notFound) }
            return admitReplay(stream, owner: owner, in: &state) ? .accepted : .rejected(.serviceUnavailable)
        }
    }

    func rollbackReplayPost(_ exchange: LegacyHTTPExchange, output: HTTPOutput) {
        let owner = exchange.session
        state.withLock { state in
            guard state.sessions[owner.id]?.owner === owner else { return }
            if exchange.isBatch {
                guard state.sessions[owner.id]?.batches.removeValue(forKey: ObjectIdentifier(output)) === output
                else { return }
            }
            for id in exchange.requestIDs where state.sessions[owner.id]?.exchanges[id] === output {
                let bytes = id.description.utf8.count
                state.sessions[owner.id]?.exchanges[id] = nil
                state.sessions[owner.id]?.requestIDs.remove(id)
                state.sessions[owner.id]?.retainedBytes -= bytes
                state.retainedBytes -= bytes
            }
        }
    }

    func admitBackground(
        _ owner: LegacyHTTPSession, output: HTTPOutput, resources: HTTPResources, deadline: NIODeadline,
        acceptsEvents: Bool, hasResumeID: Bool, preparingReplay: Bool = false
    ) -> Admission {
        state.withLock { state in
            guard let session = state.sessions[owner.id], session.owner === owner
            else { return .rejected(.notFound) }
            if expired(session, now: .now) {
                return .rejected(.notFound, retirement: remove(owner.id, in: &state)?.retirement)
            }
            guard session.phase == .ready else { return .rejected(.badRequest) }
            guard acceptsEvents else { return .rejected(.notAcceptable) }
            guard !hasResumeID else { return .rejected(.conflict) }
            guard resources.admitSubscription() else { return .rejected(.serviceUnavailable) }
            state.sessions[owner.id]?.streams.append(
                BackgroundStream(output: output, deadline: deadline, ready: !preparingReplay))
            return .accepted
        }
    }

    func installBackgroundReplay(
        _ stream: LegacyReplayStream, owner: LegacyHTTPSession, output: HTTPOutput
    ) -> Admission {
        state.withLock { state in
            guard !state.stopped, let session = state.sessions[owner.id], session.owner === owner,
                let index = session.streams.firstIndex(where: { $0.output === output && !$0.ready })
            else { return .rejected(.notFound) }
            guard NIODeadline.now() < session.streams[index].deadline else { return .closed }
            guard admitReplay(stream, owner: owner, in: &state) else { return .rejected(.serviceUnavailable) }
            state.sessions[owner.id]?.streams[index].ready = true
            return .accepted
        }
    }

    func canWriteBackground(_ owner: LegacyHTTPSession, output: HTTPOutput, resources: HTTPResources) -> Bool {
        state.withLock { state in
            guard let session = state.sessions[owner.id], session.owner === owner, session.phase == .ready,
                !resources.isStopping
            else { return false }
            return session.streams.contains { $0.output === output }
        }
    }

    func endBackground(_ owner: LegacyHTTPSession, output: HTTPOutput) {
        state.withLock { state in
            guard let session = state.sessions[owner.id], session.owner === owner,
                let index = session.streams.firstIndex(where: { $0.output === output })
            else { return }
            state.sessions[owner.id]?.streams.remove(at: index)
            state.sessions[owner.id]?.lastActivity = .now
        }
    }

    fileprivate func deliverBackground(
        _ frame: [UInt8], to id: String, generation: ObjectIdentifier, origin: LegacyBackgroundOrigin?
    ) -> Bool {
        let output = state.withLock { state -> HTTPOutput? in
            guard let session = state.sessions[id], session.owner.generationID == generation, session.phase == .ready
            else { return nil }
            // The writer can still own an expired slot while settling a pending write.
            let now = NIODeadline.now()
            return session.streams.first { $0.ready && now < $0.deadline }?.output
        }
        // A chosen event belongs to this stream even if it closes before enqueue.
        return output?.enqueueLegacyBackground(frame, source: origin) ?? false
    }

    func respond(
        _ owner: LegacyHTTPSession, id: RequestID, outcome: Result<JSONValue, MCPError>
    ) -> HTTPResponseStatus {
        respond(owner, responses: [(id, outcome)])
    }

    func respond(
        _ owner: LegacyHTTPSession, responses: [(RequestID, Result<JSONValue, MCPError>)],
        authorized: [RequestID: Connection.LegacyReplyTicket]? = nil, request: AuthorizedRequest? = nil
    ) -> HTTPResponseStatus {
        let (status, retired): (HTTPResponseStatus, Session?) = state.withLock { state in
            guard request?.isCurrent != false, let session = state.sessions[owner.id], session.owner === owner
            else { return (.notFound, nil) }
            let now = ContinuousClock.now
            if expired(session, now: now) { return (.notFound, remove(owner.id, in: &state)) }
            guard session.phase == .ready, enablePostSSE || session.profile?.acceptsBatch == true else {
                return (.badRequest, nil)
            }
            state.sessions[owner.id]?.lastActivity = now
            return (.accepted, nil)
        }
        terminate(retired)
        guard status == .accepted else { return status }
        // The table check permits dispatch. The connection rechecks this generation's
        // live flag and correlates the reply under its own lock.
        return owner.connection.receiveLegacyHTTPResponses(
            responses, authorized: authorized, isLive: { owner.isLive && request?.isCurrent != false })
            ? .accepted : .notFound
    }

    func notify(
        _ owner: LegacyHTTPSession, method: String, cancelledID: RequestID?, request: AuthorizedRequest? = nil
    ) -> HTTPResponseStatus {
        notifyBatch(owner, notifications: [(method, cancelledID)], request: request)
    }

    func notifyBatch(
        _ owner: LegacyHTTPSession, notifications: [(String, RequestID?)], request: AuthorizedRequest? = nil
    ) -> HTTPResponseStatus {
        // Acknowledgment must establish core readiness before registry admission opens.
        if notifications.contains(where: { $0.0 == "notifications/initialized" }) {
            let readiness: HTTPResponseStatus = state.withLock { state in
                guard request?.isCurrent != false, let session = state.sessions[owner.id], session.owner === owner
                else { return .notFound }
                let beforeAcknowledgment = notifications.prefix { $0.0 != "notifications/initialized" }
                return session.phase == .ready || beforeAcknowledgment.allSatisfy { $0.0 == "notifications/cancelled" }
                    ? .accepted : .badRequest
            }
            guard readiness == .accepted else { return readiness }
            guard owner.connection.acknowledgeLegacyHTTP(whileCurrent: { owner.isLive && request?.isCurrent != false })
            else { return .notFound }
        }

        typealias Cancellation = (RequestID, HTTPOutput)
        let (status, cancellations, retired): (HTTPResponseStatus, [Cancellation], Session?) = state.withLock { state in
            guard request?.isCurrent != false, let session = state.sessions[owner.id], session.owner === owner
            else { return (.notFound, [], nil) }
            let now = ContinuousClock.now
            if expired(session, now: now) { return (.notFound, [], remove(owner.id, in: &state)) }
            var phase = session.phase
            var cancellations: [Cancellation] = []
            for (method, id) in notifications {
                switch method {
                case "notifications/initialized": phase = .ready
                case "notifications/cancelled":
                    if let id, let output = session.exchanges[id] { cancellations.append((id, output)) }
                default:
                    guard phase == .ready else { return (.badRequest, [], nil) }
                }
            }
            state.sessions[owner.id]?.phase = phase
            state.sessions[owner.id]?.lastActivity = now
            return (.accepted, cancellations, nil)
        }
        terminate(retired)
        for (id, output) in cancellations { output.cancelLegacyRequest(id) }
        return status
    }

    func end(_ exchange: LegacyHTTPExchange, output: HTTPOutput, deliveredInitialization: Bool) {
        let owner = exchange.session
        let terminated: Session? = state.withLock { state in
            guard let session = state.sessions[owner.id], session.owner === owner else { return nil }
            if exchange.isBatch {
                guard session.batches[ObjectIdentifier(output)] === output else { return nil }
                state.sessions[owner.id]?.batches[ObjectIdentifier(output)] = nil
            } else {
                guard let id = exchange.requestIDs.first, session.exchanges[id] === output else { return nil }
            }
            for id in exchange.requestIDs where session.exchanges[id] === output {
                state.sessions[owner.id]?.exchanges[id] = nil
            }
            if exchange.initialize, !deliveredInitialization { return remove(owner.id, in: &state) }
            state.sessions[owner.id]?.lastActivity = .now
            return nil
        }
        terminate(terminated)
    }

    func delete(_ owner: LegacyHTTPSession, request: AuthorizedRequest? = nil) -> Bool {
        let (removed, wasLive): (Session?, Bool) = state.withLock { state in
            guard request?.isCurrent != false, let session = state.sessions[owner.id], session.owner === owner
            else { return (nil, false) }
            return (remove(owner.id, in: &state), !expired(session, now: .now))
        }
        terminate(removed)
        return wasLive
    }

    func stop() {
        let sessions = state.withLock { state in
            state.stopped = true
            let sessions = state.sessions
            for session in sessions.values { session.owner.retire() }
            state.sessions = [:]
            state.retainedBytes = 0
            return sessions
        }
        for session in sessions.values { terminate(session) }
    }

    func expireWhileRunning() async {
        let interval = max(.milliseconds(1), min(limits.legacySessionIdleTimeout, .seconds(1)))
        while !Task.isCancelled {
            do { try await ContinuousClock().sleep(for: interval) } catch { return }
            expireIdle()
        }
    }

    func expireIdle() {
        let retired = state.withLock { state in
            let now = ContinuousClock.now
            let expiredIDs = state.sessions.compactMap { id, session in
                expired(session, now: now) ? id : nil
            }
            return expiredIDs.compactMap { remove($0, in: &state) }
        }
        for session in retired { terminate(session) }
        if enableReplay {
            for _ in 0..<limits.maxLegacyReplayStreams {
                guard evictReplay(expiredOnly: true) else { break }
            }
        }
    }

    func reclaimReplay(_ pressure: LegacyReplayBudget.Pressure, for owner: LegacyHTTPSession) -> Bool {
        switch pressure {
        case .stream: false
        case .session: evictReplay(requester: owner, sessionOnly: true, expiredOnly: false)
        case .listener: evictReplay(requester: owner, expiredOnly: false)
        }
    }

    private func evictReplay(
        requester: LegacyHTTPSession? = nil, sessionOnly: Bool = false, expiredOnly: Bool
    ) -> Bool {
        let (evicted, disposal): (Bool, LegacyReplayStream.Disposal?) = state.withLock { state in
            if let requester {
                guard state.sessions[requester.id]?.owner === requester, requester.isLive else { return (false, nil) }
            }
            // Select one node before mutating, with no temporary array of owners.
            var selected: (session: String, token: String, time: NIODeadline, expired: Bool)?
            for (id, session) in state.sessions where !sessionOnly || session.owner === requester {
                var cursor = session.replay
                while let entry = cursor {
                    cursor = entry.next
                    let stream = entry.stream
                    let token = stream.token
                    guard let order = stream.completionOrder, !expiredOnly || order.expired else { continue }
                    if let selected {
                        if selected.expired != order.expired {
                            if selected.expired { continue }
                        } else if selected.time < order.time || (selected.time == order.time && selected.token <= token) {
                            continue
                        }
                    }
                    selected = (id, token, order.time, order.expired)
                }
            }
            guard let selected,
                let victim = state.sessions[selected.session]?.replayStream(selected.token)
            else { return (false, nil) }
            // Revoke before removing the cursor lookup while holding registry → stream.
            // An already-authorized on-loop write is still allowed to settle.
            let disposal = victim.detachForRetirement()
            _ = state.sessions[selected.session]?.removeReplay(selected.token)
            return (true, disposal)
        }
        disposal?.finish(reclaiming: true)
        return evicted
    }

    private func expired(_ session: Session, now: ContinuousClock.Instant) -> Bool {
        // A detached replay GET remains registered through its original lifetime.
        session.exchanges.isEmpty && session.batches.isEmpty && session.streams.isEmpty
            && now - session.lastActivity >= limits.legacySessionIdleTimeout
    }

    private func remove(_ id: String, in state: inout State) -> Session? {
        guard let session = state.sessions.removeValue(forKey: id) else { return nil }
        session.owner.retire()
        state.retainedBytes -= session.retainedBytes
        return session
    }

    private func terminate(_ session: Session?) {
        session?.retirement.terminate()
    }
}
