import Foundation
import Synchronization

struct BuiltInOAuthState {
    var grant: BuiltInOAuthGrant?
    var refreshStatus: RefreshStatus = .available
    fileprivate var queue: [OAuthRecoveryFlow] = []
    fileprivate var activeID: UUID?
    fileprivate var tokenSendAdmitted = false
    fileprivate var workers: [UUID: Worker] = [:]

    fileprivate struct Worker {
        let task: Task<Void, Never>
        var cancellationScheduled = false
    }

    enum RefreshStatus: Equatable {
        case available
        case intent(UUID)
        case unknown
    }

    func wireRevision(_ revision: UInt64, hasCredential: Bool? = nil) -> UInt64 {
        // The low bit ties the prepared request to whether its snapshot carried a bearer.
        let includedCredential = hasCredential ?? (grant?.usableCredential != nil)
        return (revision << 1) | (includedCredential ? 1 : 0)
    }

    func matchesGrantRevision(_ wireRevision: UInt64, revision: UInt64) -> Bool {
        (revision << 1) == (wireRevision & ~1)
    }

    fileprivate mutating func workerToCancel(_ id: UUID) -> Task<Void, Never>? {
        guard let worker = workers[id], !worker.cancellationScheduled else { return nil }
        // Keep physically running workers counted until they report completion.
        workers[id]?.cancellationScheduled = true
        return worker.task
    }
}

private final class OAuthRecoveryFlow: Sendable {
    let id = UUID()
    let handle: AuthorizationRecoveryHandle
    let context: AuthorizationRecoveryContext
    let action: AuthorizationAction
    let deadline: ContinuousClock.Instant
    let waiter = AuthorizationWait<BuiltInGrantResult>()
    private struct State {
        var cancelled = false
        var codeExchangePending = false
        var codeExchangeInterrupted = false
    }
    private let state = Mutex(State())

    init(
        handle: AuthorizationRecoveryHandle, context: AuthorizationRecoveryContext,
        action: AuthorizationAction, deadline: ContinuousClock.Instant
    ) {
        self.handle = handle
        self.context = context
        self.action = action
        self.deadline = deadline
    }

    func whileLive<Value: Sendable>(admittingCodeExchange: Bool = false, _ perform: () throws -> Value) throws -> Value {
        try state.withLock { state in
            guard !state.cancelled else {
                if state.codeExchangeInterrupted { throw OAuthError.unknownCodeExchangeOutcome }
                throw CancellationError()
            }
            let result = try perform()
            if admittingCodeExchange { state.codeExchangePending = true }
            return result
        }
    }

    func resolveCodeExchange() {
        state.withLock { $0.codeExchangePending = false }
    }

    func hasUnknownCodeExchangeOutcome(after error: any Error) -> Bool {
        if (error as? OAuthError) == .unknownCodeExchangeOutcome { return true }
        return state.withLock {
            $0.codeExchangeInterrupted || ($0.codeExchangePending && Self.interruptsCodeExchange(error))
        }
    }

    func cancel(_ error: any Error) {
        let outcome: any Error = state.withLock { state in
            state.cancelled = true
            guard Self.interruptsCodeExchange(error) else { return error }
            // A response observed after cancellation cannot replace the interruption outcome.
            state.codeExchangeInterrupted = state.codeExchangeInterrupted || state.codeExchangePending
            return state.codeExchangeInterrupted ? OAuthError.unknownCodeExchangeOutcome : error
        }
        waiter.finish(.failure(outcome))
    }

    private static func interruptsCodeExchange(_ error: any Error) -> Bool {
        switch error {
        case OAuthError.transport, HTTPAuthorizationError.timeout, is CancellationError: true
        default: false
        }
    }
}

extension HTTPAuthorizationCoordinator {
    /// Creates an in-memory OAuth coordinator for one endpoint, resource, profile and local account.
    public static func oauth(
        settings: OAuthProviderSettings, authoritySelector: any OAuthAuthoritySelector,
        browser: any OAuthBrowser, subjectPolicy: OAuthSubjectPolicy
    ) throws -> HTTPAuthorizationCoordinator {
        HTTPAuthorizationCoordinator(
            oauthClient: BuiltInOAuthClient(
                settings: settings, authoritySelector: authoritySelector, browser: browser, subjectPolicy: subjectPolicy))
    }

    func invalidateBuiltInOAuth() -> [Task<Void, Never>] {
        let flows = oauthState.queue
        oauthState.grant = nil
        oauthState.refreshStatus = .available
        oauthState.queue.removeAll()
        oauthState.activeID = nil
        oauthState.tokenSendAdmitted = false
        for flow in flows { flow.cancel(HTTPAuthorizationError.staleContext) }
        let workerIDs = Array(oauthState.workers.keys)
        return workerIDs.compactMap { oauthState.workerToCancel($0) }
    }

    func authorizeBuiltInOAuth(
        _ client: BuiltInOAuthClient, handle: AuthorizationRecoveryHandle,
        context: AuthorizationRecoveryContext, action: AuthorizationAction, deadline: ContinuousClock.Instant
    ) async throws -> AuthorizationOutcome {
        let admittedIDs = Set(oauthState.queue.map(\.id)).union(oauthState.workers.keys)
        guard admittedIDs.count < client.settings.maxConcurrentFlows else { throw OAuthError.flowLimitReached }
        let flow = OAuthRecoveryFlow(handle: handle, context: context, action: action, deadline: deadline)
        oauthState.queue.append(flow)
        startBuiltInOAuthFlow(client)
        let timer = Task {
            do {
                try await ContinuousClock().sleep(until: deadline)
                flow.cancel(HTTPAuthorizationError.timeout)
            } catch {}
        }
        defer {
            timer.cancel()
            retireBuiltInOAuthFlow(flow, client: client)
        }
        return try await withTaskCancellationHandler {
            let result: BuiltInGrantResult
            do {
                result = try await withCheckedThrowingContinuation { flow.waiter.install($0) }
            } catch {
                // An expired deadline cannot undo an exchange with a potentially redeemed code.
                // An explicitly retired generation or grant still invalidates the recovery.
                if ownsBuiltInOAuthFlow(flow), flow.hasUnknownCodeExchangeOutcome(after: error) {
                    throw OAuthError.unknownCodeExchangeOutcome
                }
                try checkRecovery(handle, deadline: deadline)
                throw try flow.whileLive { settleBuiltInOAuthFailure(error, flow: flow) }
            }
            guard ownsBuiltInOAuthFlow(flow) else { throw HTTPAuthorizationError.staleContext }
            return try flow.whileLive {
                try checkRecovery(handle, deadline: deadline)
                try checkBuiltInOAuthFlow(flow)
                guard result.generation == generation, result.flowID == flow.id,
                      result.grant.identity.matches(client.settings) else { throw HTTPAuthorizationError.staleContext }
                guard result.grant.usableCredential != nil else {
                    if oauthState.refreshStatus == .intent(flow.id) { throw OAuthError.unknownRefreshOutcome }
                    throw OAuthError.invalidTokenResponse
                }

                let requested: Set<String>?
                switch flow.action {
                case .authorize:
                    generation &+= 1
                    requested = result.grant.requestedScopes
                case .refresh:
                    guard oauthState.refreshStatus == .intent(flow.id), let current = oauthState.grant,
                          current.identity.hasSameRegistration(as: result.grant.identity) else {
                        throw HTTPAuthorizationError.staleContext
                    }
                    requested = nil
                }
                oauthState.grant = result.grant
                oauthState.refreshStatus = .available
                grantRevision &+= 1
                return AuthorizationOutcome(requestedScopes: requested, grantedScopes: result.grant.grantedScopes)
            }
        } onCancel: {
            flow.cancel(CancellationError())
        }
    }

    private func startBuiltInOAuthFlow(_ client: BuiltInOAuthClient) {
        guard oauthState.activeID == nil, let flow = oauthState.queue.first else { return }
        oauthState.activeID = flow.id
        do {
            try flow.whileLive { try checkBuiltInOAuthFlow(flow) }
            if case .refresh = flow.action {
                guard oauthState.refreshStatus != .unknown else { throw OAuthError.unknownRefreshOutcome }
                guard oauthState.grant?.refreshToken != nil else { throw OAuthError.refreshUnavailable }
            }
        } catch {
            flow.waiter.finish(.failure(error))
            return
        }

        let previous = oauthState.grant
        let admission = OAuthFlowAdmission(
            deadline: flow.deadline,
            admit: { [weak self] purpose in
                guard let self else { throw HTTPAuthorizationError.staleContext }
                try await self.admitBuiltInOAuthSend(flow, purpose: purpose)
            },
            resolveCodeExchange: { flow.resolveCodeExchange() }
        )
        let worker = Task.detached(priority: Task.currentPriority) { [weak self] in
            let result: Result<BuiltInGrantResult, any Error>
            do {
                let grant: BuiltInOAuthGrant
                switch flow.action {
                case .authorize(let scopes):
                    grant = try await client.consent(flow.context, requested: scopes, previous: previous, flow: admission)
                case .refresh:
                    guard let previous else { throw OAuthError.refreshUnavailable }
                    grant = try await client.refresh(previous, flow: admission)
                }
                result = .success(BuiltInGrantResult(grant: grant, generation: flow.handle.generation, flowID: flow.id))
            } catch {
                result = .failure(error)
            }
            await self?.completeBuiltInOAuthWorker(flow.id)
            flow.waiter.finish(result)
        }
        oauthState.workers[flow.id] = BuiltInOAuthState.Worker(task: worker)
    }

    private func ownsBuiltInOAuthFlow(_ flow: OAuthRecoveryFlow) -> Bool {
        oauthState.activeID == flow.id && flow.handle.generation == generation && flow.handle.grantRevision == grantRevision
    }

    private func checkBuiltInOAuthFlow(_ flow: OAuthRecoveryFlow) throws {
        guard ownsBuiltInOAuthFlow(flow),
              flow.context.requestURL == binding.endpoint, flow.context.resourceIdentifier == binding.resourceIdentifier,
              flow.context.profile == binding.profile else { throw HTTPAuthorizationError.staleContext }
        guard ContinuousClock.now < flow.deadline else { throw HTTPAuthorizationError.timeout }
    }

    private func admitBuiltInOAuthSend(_ flow: OAuthRecoveryFlow, purpose: OAuthEndpointPurpose) throws {
        try flow.whileLive(admittingCodeExchange: purpose == .token) {
            try Task.checkCancellation()
            try checkBuiltInOAuthFlow(flow)
            switch (flow.action, purpose) {
            case (.refresh, .refresh):
                guard !oauthState.tokenSendAdmitted, oauthState.refreshStatus == .available
                else { throw HTTPAuthorizationError.staleContext }
                oauthState.refreshStatus = .intent(flow.id)
                oauthState.tokenSendAdmitted = true
            case (.authorize, .token):
                guard !oauthState.tokenSendAdmitted else { throw HTTPAuthorizationError.staleContext }
                oauthState.tokenSendAdmitted = true
            case (.authorize, .authorization), (.authorize, .protectedResourceMetadata), (.authorize, .authorizationServerMetadata):
                break
            default:
                throw HTTPAuthorizationError.staleContext
            }
        }
    }

    private func settleBuiltInOAuthFailure(_ error: any Error, flow: OAuthRecoveryFlow) -> any Error {
        switch error {
        case OAuthTokenExchangeError.notSent:
            if oauthState.refreshStatus == .intent(flow.id) { oauthState.refreshStatus = .available }
            return OAuthError.transport
        case OAuthTokenExchangeError.rejected(let rejection):
            if oauthState.refreshStatus == .intent(flow.id) {
                oauthState.grant = oauthState.grant?.removingRefreshToken()
                oauthState.refreshStatus = .available
                grantRevision &+= 1
            }
            return rejection
        case is CancellationError, HTTPAuthorizationError.timeout:
            return error
        default:
            if oauthState.refreshStatus == .intent(flow.id) { return OAuthError.unknownRefreshOutcome }
            return error
        }
    }

    private func completeBuiltInOAuthWorker(_ id: UUID) {
        oauthState.workers.removeValue(forKey: id)
    }

    private func retireBuiltInOAuthFlow(_ flow: OAuthRecoveryFlow, client: BuiltInOAuthClient) {
        oauthState.queue.removeAll { $0.id == flow.id }
        if oauthState.activeID == flow.id {
            if oauthState.refreshStatus == .intent(flow.id) {
                oauthState.refreshStatus = .unknown
            }
            oauthState.activeID = nil
            oauthState.tokenSendAdmitted = false
            startBuiltInOAuthFlow(client)
        }
        cancelAuthorizationTask(oauthState.workerToCancel(flow.id))
    }
}
