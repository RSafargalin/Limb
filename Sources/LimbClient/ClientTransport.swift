package import LimbCore
import Synchronization

package enum ClientRouting: Sendable {
    case sharedChannel
    case isolatedExchanges
    case legacySession

    func accepts(_ source: ClientResponseSource, for requestID: RequestID) -> Bool {
        switch (self, source) {
        case (.sharedChannel, .channel):
            true
        case (.isolatedExchanges, .exchange(let id)),
             (.legacySession, .exchange(let id)),
             (.legacySession, .resumedExchange(let id)):
            id == requestID
        default:
            false
        }
    }

    func acceptsLog(_ source: ClientResponseSource) -> Bool {
        switch (self, source) {
        case (.sharedChannel, .channel), (.isolatedExchanges, .exchange),
             (.legacySession, .exchange), (.legacySession, .resumedExchange), (.legacySession, .legacyBackground):
            true
        default:
            false
        }
    }

    func acceptsProgress(_ source: ClientResponseSource, for token: RequestID) -> Bool {
        if case (.legacySession, .legacyBackground) = (self, source) { return true }
        return accepts(source, for: token)
    }

    func acceptsUnsolicitedLegacy(_ source: ClientResponseSource) -> Bool {
        if case (.sharedChannel, .channel) = (self, source) { return true }
        return false
    }
}

package enum ClientResponseSource: Sendable {
    case channel
    case exchange(RequestID)
    /// A legacy stream for which the adapter verified the original exchange and session.
    case resumedExchange(RequestID)
    case legacyBackground
}

package enum ClientTransportEvent: Sendable {
    case response(source: ClientResponseSource, id: RequestID, result: Result<JSONValue, MCPError>)
    case notification(source: ClientResponseSource, method: String, params: JSONObject)
    case retainedLegacyNotification(
        source: ClientResponseSource, method: String, params: JSONObject, retain: @Sendable () -> (any Sendable)?
    )
    /// The adapter verified that the error without an ID came from this request's original POST.
    case uncorrelatedError(exchange: RequestID, error: MCPError)
    /// A malformed response the adapter could reliably attribute to this request.
    case protocolViolation(source: ClientResponseSource, id: RequestID)
    /// An HTTP rejection of the original POST without a usable JSON-RPC error.
    case httpRejected(exchange: RequestID, status: Int)
    case httpAuthorizationFailure(exchange: RequestID, failure: any Error)
    case httpAuthorizationRejected(exchange: RequestID, status: Int, challenges: [String])
    case httpPreparationFailed(exchange: RequestID, reason: ClientHTTPPreparationError)
    case workOverloaded(RequestID)
    /// Local frame preparation exceeded the adapter's limit before sending.
    case requestTooLarge(RequestID, bytes: Int, limit: Int)
    /// This submission failed. Set provenNotSent only if the adapter can prove no request was sent.
    case sendFailed(RequestID, provenNotSent: Bool = false)
    case exchangeEnded(RequestID)
    /// The HTTP head deadline elapsed before the local request timer won.
    case exchangeTimedOut(RequestID)
    /// A legacy session request returned 404. Select its outcome and retire the
    /// session in one event, before any other sends can report their own endings.
    case legacySessionExpired(exchange: RequestID)
    case legacyBackgroundSessionExpired
    /// Delivered after all complete messages already received on the channel.
    case channelEnded
}

/// Share the receiver's isolation convention with adapters built under different Swift settings.
package typealias ClientEventReceiver = @Sendable (ClientTransportEvent) async -> Void

package struct ClientTransportTarget: Sendable {
    package let transport: any ClientTransport
    package let admission: ClientTransportAdmission
    package let receive: ClientEventReceiver
    package let receiveBackgroundNotification:
        @Sendable (String, JSONObject, any Sendable, [UInt64], ClientBackgroundRecovery?) async -> Bool
    package let readyBackgroundSubscriptions: @Sendable ([UInt64], ClientBackgroundRecovery?) async -> Void
    package let finishBackgroundSubscriptions: @Sendable ([UInt64], (any Error)?, any Error) async -> Void
}

/// Arbitrates the opening deadline with a synchronous publication at its
/// actual destination. An admitted operation never holds the gate lock while
/// yielding into a continuation or invoking other code.
package final class ClientBackgroundRecovery: Sendable {
    private enum State { case waiting, admitting, advanced, expired }
    private enum Permit { case tracked, recovered, denied }

    package let deadline: ContinuousClock.Instant
    private let state = Mutex(State.waiting)

    package init(deadline: ContinuousClock.Instant) { self.deadline = deadline }

    package var expired: Bool {
        state.withLock { $0 == .expired || ($0 == .waiting && ContinuousClock.now >= deadline) }
    }

    package func expire() -> Bool {
        state.withLock {
            guard $0 == .waiting else { return false }
            $0 = .expired
            return true
        }
    }

    /// The reader awaits each destination in order. A permit won before the
    /// deadline may finish its bounded synchronous operation after the deadline.
    /// Only a successful admission disarms the timer for this response.
    package func admit(_ publish: () throws -> Bool) rethrows -> Bool {
        let permit = state.withLock { state -> Permit in
            switch state {
            case .advanced: return .recovered
            case .waiting where ContinuousClock.now < deadline:
                state = .admitting
                return .tracked
            default: return .denied
            }
        }
        guard permit != .denied else { return false }
        var accepted = false
        defer {
            if permit == .tracked {
                state.withLock { $0 = accepted ? .advanced : .waiting }
            }
        }
        accepted = try publish()
        return accepted
    }
}

/// Lets a transport revalidate admission after crossing an actor boundary.
package final class ClientTransportAdmission: Sendable {
    private let failure = Mutex<ClientError?>(nil)

    package var isOpen: Bool { failure.withLock { $0 == nil } }

    package func check() throws(ClientError) {
        if let error = failure.withLock({ $0 }) { throw error }
    }

    func stop(_ error: ClientError) {
        failure.withLock { if $0 == nil { $0 = error } }
    }
}

package struct ClientRequest: Sendable {
    package let id: RequestID
    package let method: String
    package let params: JSONObject
    package let profile: RevisionProfile
    package let deadline: ContinuousClock.Instant
    package let httpRetry: ClientHTTPRetry?

    init(
        id: RequestID, method: String, params: JSONObject, profile: RevisionProfile,
        deadline: ContinuousClock.Instant, httpRetry: ClientHTTPRetry? = nil
    ) {
        self.id = id
        self.method = method
        self.params = params
        self.profile = profile
        self.deadline = deadline
        self.httpRetry = httpRetry
    }
}

/// Shared by all exchanges in one logical HTTP tools/call, including input rounds.
package final class ClientHTTPRetry: Sendable {
    private let unused = Mutex(true)

    package func take() -> Bool {
        unused.withLock { unused in
            let allowed = unused
            unused = false
            return allowed
        }
    }
}

package enum ClientCancellation: Sendable {
    case cancelExchange
    /// Retire the bootstrap locally. Legacy MCP forbids a wire cancellation for initialize.
    case abortBootstrap
}

package protocol ClientTransport: Sendable {
    /// Accept an outbound request. Claim its submission before performing the operation's I/O.
    /// The HTTP adapter may perform its bounded read-only tools/list lookup before claiming.
    /// Report failure if
    /// the exchange cannot be started. The adapter may retain the receiver for incoming events.
    /// Keep this call active while the exchange can still receive a response or has work
    /// in the writer or HTTP owner. Deliver and await the final event before returning.
    /// For a cancelled exchange, return after its cancellation is consumed or superseded
    /// by a final response, local abort or shutdown. Shared transport writes may use one
    /// writer while these calls suspend independently.
    func send(
        _ request: ClientRequest,
        submission: ClientSubmission,
        receive: @escaping ClientEventReceiver
    ) async

    /// Stop accepting submissions, unblock send calls and release the transport resources.
    func close() async
}

/// One physical legacy session owns the network listener shared by typed and raw consumers.
package protocol ClientLegacySubscriptionTransport: ClientTransport {
    func attachSubscriptionBackground(
        owner: UInt64, target: ClientTransportTarget, until deadline: ContinuousClock.Instant
    ) async throws
    func closeSubscriptionBackground(owner: UInt64) async
    nonisolated func reserveSubscriptionRecord(_ bytes: Int) -> (any Sendable)?
}

/// Linearizes the handoff to I/O against cancellation, including cancellation before send starts.
package final class ClientSubmission: Sendable {
    enum Ending {
        case response
        case cancelled
        case timedOut
        case closed
        /// The session owner will stop I/O directly.
        case transportClosing
        case connectionLost
        case exchangeLost(provenNotSent: Bool = false)
        case requestTooLarge(bytes: Int, limit: Int)
        case protocolViolation
        case httpRejected(Int)
        case httpAuthorizationRejected(Int, [String])
        case httpAuthorizationFailure(any Error)
        case httpPreparationFailed(ClientHTTPPreparationError)
        case workOverloaded

        var requiresClaim: Bool {
            switch self {
            case .response, .protocolViolation, .httpRejected: true
            default: false
            }
        }

        var cancelsIO: Bool {
            switch self {
            case .cancelled, .timedOut, .closed: true
            default: false
            }
        }

        func outcome(delivery: ClientDelivery, expired: Bool) -> Outcome {
            if expired { return .failure(ClientError.timedOut(delivery)) }
            switch self {
            case .response: return .response
            case .cancelled: return .failure(ClientError.cancelled(delivery))
            case .timedOut: return .failure(ClientError.timedOut(delivery))
            case .closed, .transportClosing: return .failure(ClientError.closedDuringRequest(delivery))
            case .connectionLost: return .failure(ClientError.connectionLost(delivery))
            case .exchangeLost: return .failure(ClientError.exchangeLost(delivery))
            case .requestTooLarge(let bytes, let limit): return .failure(ClientError.requestTooLarge(bytes: bytes, limit: limit))
            case .protocolViolation: return .failure(ClientError.protocolViolation(delivery))
            case .httpRejected(let status): return .failure(ClientError.httpRejected(status: status, delivery: delivery))
            case .httpAuthorizationFailure(let error): return .failure(error)
            case .httpAuthorizationRejected(let status, let challenges):
                return .failure(ClientError.httpAuthorizationRejected(status: status, challenges: challenges, delivery: delivery))
            case .httpPreparationFailed(let reason):
                return .failure(ClientError.httpPreparationFailed(reason: reason, delivery: delivery))
            case .workOverloaded: return .failure(ClientError.workOverloaded(delivery))
            }
        }
    }

    enum Outcome {
        case response
        case failure(any Error)
    }

    private typealias CancellationHook = @Sendable (ClientCancellation) -> Void

    private enum State {
        case queued(CancellationHook? = nil)
        case claimed(CancellationHook, acknowledged: Bool = false, payloadStarted: Bool = false)
        case finished(Outcome, delivery: ClientDelivery, cancellationPending: Bool, payloadStarted: Bool)
    }

    private let state = Mutex<State>(.queued())
    private let cancellation: ClientCancellation
    private let initialDeadline: ContinuousClock.Instant
    private let sharedDeadline: Mutex<ContinuousClock.Instant>?
    private var deadline: ContinuousClock.Instant { sharedDeadline?.withLock { $0 } ?? initialDeadline }

    init(cancellation: ClientCancellation, deadline: ContinuousClock.Instant, shared: Bool = false) {
        self.cancellation = cancellation
        self.initialDeadline = deadline
        self.sharedDeadline = shared ? Mutex(deadline) : nil
    }

    /// The lease registry updates the deadline of an in-flight shared HTTP mutation.
    func updateSharedDeadline(_ deadline: ContinuousClock.Instant) {
        sharedDeadline?.withLock {
            if ContinuousClock.now < $0 { $0 = deadline }
        }
    }

    /// Wake a transport that can retire a queued request without waiting for its writer.
    /// The observer stops applying once the transport claims the submission.
    package func observeWithdrawal(_ observer: @escaping @Sendable (ClientCancellation) -> Void) -> Bool {
        state.withLock {
            guard case .queued = $0 else { return false }
            $0 = .queued(observer)
            return true
        }
    }

    /// Register the cancellation hook and obtain exclusive permission to start I/O. The hook
    /// must hand off promptly and coordinate with the adapter's writer or HTTP task. For stdio
    /// it orders any wire cancellation after the complete request frame. It can run before
    /// claim returns or race with a final response. The owner must disregard the hook
    /// if it has already retired the exchange. Check isCancellationPending when consuming
    /// a queued cancellation, since the client may have accepted a terminal event meanwhile.
    package func claim(onCancel: @escaping @Sendable (ClientCancellation) -> Void) -> Bool {
        state.withLock {
            guard case .queued = $0, ContinuousClock().now < deadline else { return false }
            $0 = .claimed(onCancel)
            return true
        }
    }

    /// Synchronously gate another physical HTTP send on the caller's current outcome.
    /// Catalog lookups may run while queued; retries require an already claimed owner.
    package func permitsHTTPSend(allowQueued: Bool = false) -> Bool {
        state.withLock {
            switch $0 {
            case .queued: allowQueued && ContinuousClock.now < deadline
            case .claimed(_, let acknowledged, _): acknowledged || ContinuousClock.now < deadline
            case .finished: false
            }
        }
    }

    /// A transport can use the connected writer's first demand to authorize its
    /// payload. An outcome already selected by the caller or client wins over demand.
    package func beginPayload() -> Bool {
        state.withLock {
            guard case .claimed(let hook, let acknowledged, false) = $0,
                  acknowledged || ContinuousClock.now < deadline else { return false }
            $0 = .claimed(hook, acknowledged: acknowledged, payloadStarted: true)
            return true
        }
    }

    /// Indicates local writer demand. It does not establish delivery to the peer.
    package var hasStartedPayload: Bool {
        state.withLock {
            switch $0 {
            case .queued: false
            case .claimed(_, _, let started), .finished(_, _, _, let started): started
            }
        }
    }

    var canSubmit: Bool {
        state.withLock {
            if case .queued = $0 { return true }
            return false
        }
    }

    var acceptsProgress: Bool { acceptsProgress(requiringStartedPayload: false) }

    func acceptsProgress(requiringStartedPayload: Bool) -> Bool {
        state.withLock {
            guard case .claimed(_, let acknowledged, let started) = $0,
                  !requiringStartedPayload || started else { return false }
            return acknowledged || ContinuousClock.now < deadline
        }
    }

    /// After acknowledging a long-lived exchange, the opening deadline no longer applies.
    func acknowledge() -> Bool {
        state.withLock {
            guard case .claimed(let hook, false, let started) = $0, ContinuousClock.now < deadline else { return false }
            $0 = .claimed(hook, acknowledged: true, payloadStarted: started)
            return true
        }
    }

    /// Check before emitting a queued wire cancellation. A response already observed by
    /// the client can make that cancellation unnecessary.
    package var isCancellationPending: Bool {
        state.withLock {
            if case .finished(_, _, cancellationPending: true, _) = $0 { return true }
            return false
        }
    }

    var delivery: ClientDelivery {
        state.withLock {
            switch $0 {
            case .queued: .notSent
            case .claimed: .unknown
            case .finished(_, let delivery, _, _): delivery
            }
        }
    }

    /// Choose the application's outcome before calling the adapter. Ending the transport can
    /// clear a queued wire cancellation, but cannot change an outcome already selected here.
    func finish(_ ending: Ending) -> Outcome? {
        let (outcome, hook) = state.withLock { state -> (Outcome?, CancellationHook?) in
            let delivery: ClientDelivery
            let hook: CancellationHook?
            let cancellationPending: Bool
            let payloadStarted: Bool
            let expired: Bool
            switch state {
            case .queued(let observer):
                guard !ending.requiresClaim else { return (nil, nil) }
                delivery = .notSent
                hook = ending.cancelsIO ? observer : nil
                cancellationPending = false
                payloadStarted = false
                expired = ContinuousClock.now >= deadline
            case .claimed(let onCancel, let acknowledged, let started):
                if case .exchangeLost(provenNotSent: true) = ending {
                    delivery = .notSent
                } else {
                    delivery = .unknown
                }
                hook = ending.cancelsIO ? onCancel : nil
                cancellationPending = hook != nil
                payloadStarted = started
                expired = !acknowledged && ContinuousClock.now >= deadline
            case .finished(let selected, let delivery, _, let started):
                if !ending.cancelsIO {
                    state = .finished(selected, delivery: delivery, cancellationPending: false, payloadStarted: started)
                }
                return (selected, nil)
            }
            let selected = ending.outcome(delivery: delivery, expired: expired)
            state = .finished(
                selected, delivery: delivery, cancellationPending: cancellationPending, payloadStarted: payloadStarted)
            return (selected, hook)
        }
        hook?(cancellation)
        return outcome
    }
}
