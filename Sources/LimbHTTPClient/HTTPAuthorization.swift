public import Foundation
public import LimbCore
import Dispatch
import Synchronization

public enum OAuthProfile: String, Sendable, Hashable {
    case r2025_03_26 = "2025-03-26"
    case r2025_06_18 = "2025-06-18"
    case r2025_11_25 = "2025-11-25"
    case r2026_07_28 = "2026-07-28"
}
public enum AuthorizationPhase: Sendable, Equatable { case bootstrap, operation }
public enum HTTPAuthorizationError: Error, Sendable {
    case invalidBinding, bindingMismatch, profileMismatch, staleContext, unsupportedChallenge, ambiguousChallenge
    case timeout, cancelled, closed
    case providerFailure(any Error)
}
public struct HTTPAuthorizationBinding: Sendable {
    public let endpoint: String
    public let resourceIdentifier: String
    public let profile: OAuthProfile
    public init(endpoint: String, resourceIdentifier: String, profile: OAuthProfile) throws {
        func valid(_ value: String) -> Bool {
            value.utf8.allSatisfy { (33...126).contains($0) } && OAuthNetworkURL(value) != nil
        }
        guard valid(endpoint), valid(resourceIdentifier) else { throw HTTPAuthorizationError.invalidBinding }
        self.endpoint = endpoint; self.resourceIdentifier = resourceIdentifier; self.profile = profile
    }
}
public struct CredentialRequest: Sendable {
    public let requestURL: String
    public let resourceIdentifier: String
    public let profile: OAuthProfile
    public let deadline: ContinuousClock.Instant
}
public protocol HTTPAuthorizationProvider: Sendable {
    func initialCredential(for request: CredentialRequest) async throws -> BearerCredential?
    func recover(_ context: AuthorizationRecoveryContext, action: AuthorizationAction,
                 deadline: ContinuousClock.Instant) async throws -> AuthorizationCandidate
    func close() async
}
public struct AuthorizationCandidate: Sendable {
    public let credential: BearerCredential
    public let requestedScopes: Set<String>?
    public let grantedScopes: Set<String>?
    public init(credential: BearerCredential, requestedScopes: Set<String>?, grantedScopes: Set<String>?) {
        self.credential = credential; self.requestedScopes = requestedScopes; self.grantedScopes = grantedScopes
    }
}
public enum AuthorizationAction: Sendable { case refresh, authorize(scopes: Set<String>?) }
public enum OAuthScopeStepUpPolicy: Sendable {
    case disabled
    case once
    case twice

    fileprivate var limit: Int {
        switch self {
        case .disabled: 0
        case .once: 1
        case .twice: 2
        }
    }
}
public struct AuthorizationOutcome: Sendable {
    public let requestedScopes: Set<String>?
    public let grantedScopes: Set<String>?
}
public struct ChallengeSelector: Sendable, Hashable { let snapshot: UUID; let index: Int }
public struct HTTPAuthenticationChallenge: Sendable {
    public let selector: ChallengeSelector
    public let scheme: String
    public let parameters: [String: String]
    let valid: Bool
}
public struct HTTPAuthorizationFailure: Error, Sendable {
    public let status: Int
    public let challengesTruncated: Bool
    public let rawWWWAuthenticate: [String]
    public let challenges: [HTTPAuthenticationChallenge]
    public let recovery: AuthorizationRecoveryHandle?

    fileprivate var bearerChallenges: [HTTPAuthenticationChallenge] {
        challenges.filter { $0.valid && $0.scheme.lowercased() == "bearer" }
    }
}
public struct AuthorizationRecoveryHandle: Sendable {
    public let requestURL: String
    public let profile: OAuthProfile
    public let phase: AuthorizationPhase
    let owner: UUID
    let generation: UInt64
    let grantRevision: UInt64
    let expiresAt: ContinuousClock.Instant
    fileprivate let consumption: AuthorizationHandleConsumption
}
fileprivate final class AuthorizationHandleConsumption: Sendable {
    private let consumed = Mutex(false)
    var isConsumed: Bool { consumed.withLock { $0 } }
    func consume() -> Bool {
        consumed.withLock { value in
            guard !value else { return false }
            value = true
            return true
        }
    }
}
public struct AuthorizationRecoveryContext: Sendable {
    public let resourceIdentifier: String
    public let requestURL: String
    public let profile: OAuthProfile
    public let phase: AuthorizationPhase
    public let selectedChallenge: HTTPAuthenticationChallenge
    let status: Int
}

/// Shared by clients for exactly one endpoint, resource and account.
public actor HTTPAuthorizationCoordinator {
    public nonisolated let binding: HTTPAuthorizationBinding
    private let provider: (any HTTPAuthorizationProvider)?
    private let oauthClient: BuiltInOAuthClient?
    var oauthState = BuiltInOAuthState()
    private let timeout: Duration
    private let identity = UUID()
    var generation: UInt64 = 0
    var grantRevision: UInt64 = 0
    private var closed = false
    private var initial: InitialCredentialLookup?
    private var initialized = false
    private var credential: BearerCredential?
    public init(binding: HTTPAuthorizationBinding, provider: any HTTPAuthorizationProvider, timeout: Duration) {
        self.binding = binding; self.provider = provider; self.timeout = timeout
        self.oauthClient = nil
    }
    init(oauthClient: BuiltInOAuthClient) {
        self.binding = oauthClient.settings.binding
        self.provider = nil
        self.timeout = oauthClient.settings.timeout
        self.oauthClient = oauthClient
        self.initialized = true
    }
    public func invalidate() {
        generation &+= 1
        credential = nil
        initialized = true
        let lookup = initial
        initial = nil
        let workers = invalidateBuiltInOAuth()
        lookup?.finishWaiters(.failure(HTTPAuthorizationError.staleContext))
        cancelAuthorizationTask(lookup?.worker)
        for worker in workers { cancelAuthorizationTask(worker) }
    }
    public func close() async {
        guard !closed else { return }
        closed = true; invalidate()
        if let oauthClient { await oauthClient.http.close() }
        else if let provider { await closeAuthorizationProvider(provider) }
    }
    private func check(_ expected: UInt64, deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard !closed else { throw HTTPAuthorizationError.closed }
        guard generation == expected else { throw HTTPAuthorizationError.staleContext }
        guard ContinuousClock.now < deadline else { throw HTTPAuthorizationError.timeout }
    }
    func admit(url: String, profile: OAuthProfile, deadline: ContinuousClock.Instant) async throws -> (BearerCredential?, UInt64, UInt64) {
        guard url == binding.endpoint else { throw HTTPAuthorizationError.bindingMismatch }
        guard profile == binding.profile else { throw HTTPAuthorizationError.profileMismatch }
        let expected = generation
        let end = min(deadline, ContinuousClock.now + min(.seconds(Int32.max), max(.zero, timeout)))
        try check(expected, deadline: end)
        if oauthClient != nil {
            let credential = oauthState.grant?.usableCredential
            return (credential, expected, oauthState.wireRevision(grantRevision, hasCredential: credential != nil))
        }
        if !initialized, let provider {
            if initial == nil {
                let request = CredentialRequest(requestURL: url, resourceIdentifier: binding.resourceIdentifier,
                                                profile: profile, deadline: end)
                let worker = Task { @concurrent [weak self] in
                    let result: Result<BearerCredential?, any Error>
                    do { result = .success(try await provider.initialCredential(for: request)) }
                    catch { result = .failure(HTTPAuthorizationError.providerFailure(error)) }
                    await self?.completeInitialCredentialLookup(result, generation: expected)
                }
                initial = InitialCredentialLookup(worker: worker)
            }
            let value: BearerCredential?
            do { value = try await waitForInitialCredential(until: end) }
            catch { try check(expected, deadline: end); throw error }
            try check(expected, deadline: end)
            if !initialized { credential = value; initialized = true; initial = nil; grantRevision &+= 1 }
        }
        try check(expected, deadline: end)
        return (credential, expected, grantRevision)
    }
    private func waitForInitialCredential(until deadline: ContinuousClock.Instant) async throws -> BearerCredential? {
        guard initial != nil else { return nil }
        if let result = initial?.result { return try result.get() }
        let id = UUID()
        let waiter = AuthorizationWait<BearerCredential?>()
        initial?.waiters[id] = waiter
        defer { initial?.waiters.removeValue(forKey: id) }
        return try await waiter.value(until: deadline)
    }

    private func completeInitialCredentialLookup(_ result: Result<BearerCredential?, any Error>, generation expected: UInt64) {
        guard generation == expected, let lookup = initial else { return }
        initial?.result = result
        initial?.waiters.removeAll()
        lookup.finishWaiters(result)
    }

    func validateSend(url: String, generation: UInt64, grantRevision: UInt64, deadline: ContinuousClock.Instant,
                      admission: (@Sendable () throws -> Void)? = nil) throws {
        guard url == binding.endpoint else { throw HTTPAuthorizationError.bindingMismatch }
        try check(generation, deadline: deadline)
        let currentRevision = oauthClient == nil ? self.grantRevision : oauthState.wireRevision(self.grantRevision)
        guard currentRevision == grantRevision else { throw HTTPAuthorizationError.staleContext }
        try admission?()
    }
    func failure(status: Int, headers: [String], generation expected: UInt64, grantRevision expectedRevision: UInt64, phase: AuthorizationPhase) -> HTTPAuthorizationFailure {
        let parsed = parseAuthenticationChallenges(headers)
        let sameGrant = oauthClient == nil ? grantRevision == expectedRevision : oauthState.matchesGrantRevision(
            expectedRevision, revision: grantRevision)
        let recoverable = !closed && generation == expected && sameGrant && !parsed.truncated
            && parsed.challenges.contains { $0.valid && $0.scheme.lowercased() == "bearer" }
        let handle: AuthorizationRecoveryHandle?
        if recoverable {
            handle = AuthorizationRecoveryHandle(requestURL: binding.endpoint, profile: binding.profile,
                phase: phase, owner: identity, generation: expected, grantRevision: grantRevision,
                expiresAt: ContinuousClock.now + min(.seconds(Int32.max), max(.zero, timeout)),
                consumption: AuthorizationHandleConsumption())
        } else { handle = nil }
        return HTTPAuthorizationFailure(status: status, challengesTruncated: parsed.truncated,
            rawWWWAuthenticate: parsed.raw, challenges: parsed.challenges, recovery: handle)
    }
    func checkRecovery(_ handle: AuthorizationRecoveryHandle, deadline: ContinuousClock.Instant) throws {
        guard !closed, generation == handle.generation,
              ContinuousClock.now < handle.expiresAt else { throw HTTPAuthorizationError.staleContext }
        try check(handle.generation, deadline: deadline)
        guard grantRevision == handle.grantRevision else {
            throw HTTPAuthorizationError.staleContext
        }
    }
    /// Runs a caller-approved operation which is safe to execute repeatedly after an OAuth scope step-up.
    ///
    /// Each invocation receives the same absolute deadline. The operation must cooperate with
    /// cancellation and enforce the deadline on its I/O.
    public func performWithOAuthScopeStepUp<Value: Sendable>(
        policy: OAuthScopeStepUpPolicy = .once,
        deadline: ContinuousClock.Instant,
        operation: @Sendable (ContinuousClock.Instant) async throws -> Value
    ) async throws -> Value {
        var remaining = policy.limit
        while true {
            try check(generation, deadline: deadline)
            let value: Value
            do {
                value = try await operation(deadline)
            } catch let failure as HTTPAuthorizationFailure {
                guard remaining > 0, oauthClient != nil,
                      failure.status == 403, !failure.challengesTruncated,
                      let handle = failure.recovery, handle.owner == identity, handle.profile == binding.profile,
                      handle.profile == .r2025_11_25 || handle.profile == .r2026_07_28
                else { throw failure }

                let challenges = failure.bearerChallenges
                guard challenges.count == 1, let challenge = challenges.first,
                      challenge.parameters["error"] == "insufficient_scope",
                      let scope = challenge.parameters["scope"], (try? OAuthScope.parse(scope)) != nil
                else { throw failure }

                try check(generation, deadline: deadline)
                _ = try await authorize(failure, selector: challenge.selector, action: .authorize(scopes: nil),
                                        deadline: deadline)
                remaining -= 1
                continue
            }
            try check(generation, deadline: deadline)
            return value
        }
    }

    public func authorize(_ failure: HTTPAuthorizationFailure, selector: ChallengeSelector?, action: AuthorizationAction,
                          deadline: ContinuousClock.Instant) async throws -> AuthorizationOutcome {
        guard let handle = failure.recovery, handle.owner == identity, !handle.consumption.isConsumed else { throw HTTPAuthorizationError.staleContext }
        let end = min(deadline, handle.expiresAt)
        try checkRecovery(handle, deadline: end)
        let eligible = failure.bearerChallenges
        let selected: HTTPAuthenticationChallenge
        if let selector {
            guard let match = eligible.first(where: { $0.selector == selector }) else { throw HTTPAuthorizationError.unsupportedChallenge }
            selected = match
        } else {
            guard eligible.count == 1 else { throw eligible.isEmpty ? HTTPAuthorizationError.unsupportedChallenge : .ambiguousChallenge }
            selected = eligible[0]
        }
        if oauthClient == nil, case .refresh = action, credential == nil { throw HTTPAuthorizationError.staleContext }
        guard handle.consumption.consume() else { throw HTTPAuthorizationError.staleContext }
        let context = AuthorizationRecoveryContext(resourceIdentifier: binding.resourceIdentifier,
            requestURL: handle.requestURL, profile: handle.profile, phase: handle.phase, selectedChallenge: selected,
            status: failure.status)
        if let oauthClient {
            return try await authorizeBuiltInOAuth(oauthClient, handle: handle, context: context, action: action, deadline: end)
        }
        guard let provider else { throw HTTPAuthorizationError.staleContext }
        let candidate: AuthorizationCandidate
        do { candidate = try await authorizationWait(until: end) {
            do { return try await provider.recover(context, action: action, deadline: end) }
            catch { throw HTTPAuthorizationError.providerFailure(error) }
        } } catch { try checkRecovery(handle, deadline: end); throw error }
        try checkRecovery(handle, deadline: end)
        credential = candidate.credential
        grantRevision &+= 1
        initialized = true
        let lookup = initial
        initial = nil
        lookup?.finishWaiters(.success(candidate.credential))
        cancelAuthorizationTask(lookup?.worker)
        return AuthorizationOutcome(requestedScopes: candidate.requestedScopes, grantedScopes: candidate.grantedScopes)
    }
}

private struct InitialCredentialLookup {
    let worker: Task<Void, Never>
    var result: Result<BearerCredential?, any Error>?
    var waiters: [UUID: AuthorizationWait<BearerCredential?>] = [:]

    func finishWaiters(_ result: Result<BearerCredential?, any Error>) {
        for waiter in waiters.values { waiter.finish(result) }
    }
}

@concurrent
private func closeAuthorizationProvider(_ provider: any HTTPAuthorizationProvider) async {
    await provider.close()
}

// Task.cancel invokes cancellation handlers synchronously. Providers and OAuth adapters may block there.
func cancelAuthorizationTask(_ task: Task<Void, Never>?) {
    guard let task else { return }
    DispatchQueue.global().async { task.cancel() }
}

final class AuthorizationWait<Value: Sendable>: Sendable {
    private struct State { var result: Result<Value, any Error>?; var continuation: CheckedContinuation<Value, any Error>? }
    private let state = Mutex(State())
    func finish(_ result: Result<Value, any Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<Value, any Error>? in
            guard state.result == nil else { return nil }; state.result = result
            let continuation = state.continuation; state.continuation = nil; return continuation
        }
        continuation?.resume(with: result)
    }
    func install(_ continuation: CheckedContinuation<Value, any Error>) {
        let result = state.withLock { state -> Result<Value, any Error>? in
            if let result = state.result { return result }; state.continuation = continuation; return nil
        }
        if let result { continuation.resume(with: result) }
    }

    func value(until deadline: ContinuousClock.Instant) async throws -> Value {
        let timer = Task {
            do {
                try await ContinuousClock().sleep(until: deadline)
                finish(.failure(HTTPAuthorizationError.timeout))
            } catch {}
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { install($0) }
        } onCancel: {
            finish(.failure(CancellationError()))
        }
    }
}

private func authorizationWait<Value: Sendable>(until deadline: ContinuousClock.Instant,
    operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
    let waiter = AuthorizationWait<Value>()
    let operationTask = Task { @concurrent in
        do { waiter.finish(.success(try await operation())) }
        catch { waiter.finish(.failure(error)) }
    }
    defer { cancelAuthorizationTask(operationTask) }
    return try await waiter.value(until: deadline)
}
