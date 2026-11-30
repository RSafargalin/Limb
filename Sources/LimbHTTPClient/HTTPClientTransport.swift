import AsyncHTTPClient
import LimbClient
import LimbCore
import NIOCore
import NIOHTTP1
import Synchronization

/// The pool has one shutdown even if close and final release overlap.
final class HTTPPool: Sendable {
    let client: HTTPClient
    private let shutdown = Mutex<Task<Void, Never>?>(nil)

    init(
        maxPending: Int, cleanupSlot: Bool = false,
        http1ConnectionInitializer: (@Sendable (any Channel) -> EventLoopFuture<Void>)? = nil
    ) {
        var configuration = HTTPClient.Configuration(redirectConfiguration: .disallow)
        configuration.httpVersion = .http1Only
        #if LIMB_OAUTH_CONFORMANCE
        configuration.dnsOverride = OAuthConformanceOrigins.loopbackDNSOverride
        #endif
        configuration.http1_1ConnectionDebugInitializer = http1ConnectionInitializer
        configuration.connectionPool.concurrentHTTP1ConnectionsPerHostSoftLimit = 2 * maxPending + (cleanupSlot ? 1 : 0)
        configuration.connectionPool.retryConnectionEstablishment = false
        client = HTTPClient(configuration: configuration)
    }

    func beginShutdown() -> Task<Void, Never> {
        shutdown.withLock { task in
            if let task { return task }
            let result = Task { [client] in try? await client.shutdown(); return () }
            task = result
            return result
        }
    }

    deinit { _ = beginShutdown() }
}

/// The cancellation hook can run synchronously before the task has been installed.
private final class HTTPWorkerCancellation: Sendable {
    private struct State {
        var cancelled = false
        var task: Task<Void, Never>?
    }
    private let state = Mutex(State())

    func install(_ task: Task<Void, Never>) {
        let cancelled = state.withLock { state in
            state.task = task
            return state.cancelled
        }
        if cancelled { task.cancel() }
    }

    func cancel() {
        state.withLock { state in
            state.cancelled = true
            return state.task
        }?.cancel()
    }

    func retire() { state.withLock { $0.task = nil } }
}

actor HTTPClientTransport: ClientTransport {
    nonisolated let pool: HTTPPool
    private let configuration: HTTPClientConfiguration
    private let catalog: HTTPToolMappingCache?
    private var ordinary: [RequestID: Task<Void, Never>] = [:]
    private var subscriptions: [RequestID: Task<Void, Never>] = [:]
    private var shutdown: Task<Void, Never>?

    init(
        configuration: HTTPClientConfiguration,
        http1ConnectionInitializer: (@Sendable (any Channel) -> EventLoopFuture<Void>)? = nil
    ) {
        var configuration = configuration
        configuration.authorizationPhase = .operation
        self.configuration = configuration
        catalog = configuration.authorizationCoordinator == nil ? HTTPToolMappingCache() : nil
        pool = HTTPPool(maxPending: configuration.maxPending, http1ConnectionInitializer: http1ConnectionInitializer)
    }

    func send(
        _ request: ClientRequest, submission: ClientSubmission, receive: @escaping ClientEventReceiver
    ) async {
        let subscription = request.method == "subscriptions/listen"
        let count = subscription ? subscriptions.count : ordinary.count
        guard shutdown == nil else {
            await receive(.sendFailed(request.id, provenNotSent: true))
            return
        }
        guard count < configuration.maxPending else {
            await receive(.workOverloaded(request.id))
            return
        }
        let cancellation = HTTPWorkerCancellation()
        guard submission.observeWithdrawal({ _ in cancellation.cancel() }) else { return }
        let task = Task { [configuration, pool, catalog] in
            defer {
                cancellation.retire()
                if subscription { subscriptions.removeValue(forKey: request.id) }
                else { ordinary.removeValue(forKey: request.id) }
            }
            await configuration.run(
                request, submission: submission, cancel: { _ in cancellation.cancel() }, in: pool, catalog: catalog, receive: receive)
        }
        if subscription { subscriptions[request.id] = task } else { ordinary[request.id] = task }
        cancellation.install(task)
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            cancellation.cancel()
        }
    }

    func close() async {
        if let shutdown { await shutdown.value; return }
        catalog?.invalidate(closing: true)
        let workers = Array(ordinary.values) + Array(subscriptions.values)
        let shutdown = Task { [pool] in
            for worker in workers { worker.cancel() }
            await pool.beginShutdown().value
            for worker in workers { await worker.value }
        }
        self.shutdown = shutdown
        await shutdown.value
    }
}

extension HTTPClientConfiguration {
    @concurrent
    fileprivate func run(
        _ request: ClientRequest, submission: ClientSubmission, cancel: @escaping @Sendable (ClientCancellation) -> Void,
        in pool: HTTPPool, catalog: HTTPToolMappingCache?, receive: @escaping ClientEventReceiver
    ) async {
        let id = request.id
        let source = ClientResponseSource.exchange(id)
        let event: ClientTransportEvent
        do {
            let toolHeaders = try await request.method == "tools/call"
                ? HTTPToolCatalog.headers(for: request, submission: submission, refresh: false, configuration: self, in: pool, cache: catalog)
                : HTTPHeaders()
            let outgoing = try prepare(id: id, method: request.method, params: request.params, toolHeaders: toolHeaders)
            try Task.checkCancellation()
            var result = try await post(
                outgoing, id: id, in: pool, until: request.deadline,
                events: postEvents(for: request, params: request.params, submission: submission, catalog: catalog, receive: receive),
                admission: {
                    try Task.checkCancellation()
                    guard submission.claim(onCancel: cancel) else { throw CancellationError() }
                })
            let mismatch = result.terminal.headerMismatch
            if mismatch != nil, request.method == "tools/call" { catalog?.invalidate() }
            if let error = mismatch, request.httpRetry?.take() == true {
                try Task.checkCancellation()
                let replacement = try await HTTPToolCatalog.headers(for: request, submission: submission, refresh: true, configuration: self, in: pool, cache: catalog)
                if !HTTPToolCatalog.matches(toolHeaders, replacement) {
                    let retryID = RequestID("limb-http-\(id)-retry")
                    var retryParams = request.params
                    if var meta = retryParams["_meta"]?.objectValue, meta[MetaKey.progressToken] != nil {
                        meta[MetaKey.progressToken] = retryID.json
                        retryParams["_meta"] = .object(meta)
                    }
                    let retry: HTTPClientRequest
                    do {
                        retry = try prepare(id: retryID, method: request.method, params: retryParams, toolHeaders: replacement)
                    } catch HTTPExchangeFailure.requestTooLarge {
                        // The first POST was sent. Preserve the peer's rejection when the fresh
                        // correlation fields make the bounded retry frame too large.
                        await receive(.response(source: source, id: id, result: .failure(error)))
                        return
                    }
                    result = try await post(
                        retry, id: retryID, in: pool, until: request.deadline,
                        events: postEvents(for: request, params: retryParams, submission: submission, catalog: catalog, receive: receive),
                        admission: {
                            guard submission.permitsHTTPSend() else { throw CancellationError() }
                        })
                    if request.method == "tools/call", result.terminal.headerMismatch != nil { catalog?.invalidate() }
                }
            }
            switch result.terminal {
            case .reply(let outcome, _, let correlated):
                if correlated {
                    event = .response(source: source, id: id, result: outcome)
                } else if case .failure(let error) = outcome {
                    event = .uncorrelatedError(exchange: id, error: error)
                } else {
                    event = .protocolViolation(source: source, id: id)
                }
            case .subscriptionEnded: return
            case .rejected(let status): event = .httpRejected(exchange: id, status: status)
            case .authorization(let status, let challenges):
                event = .httpAuthorizationRejected(exchange: id, status: status, challenges: challenges)
            }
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
        } catch {
            event = .exchangeEnded(id)
        }
        await receive(event)
    }

    private func postEvents(
        for request: ClientRequest, params: JSONObject, submission: ClientSubmission, catalog: HTTPToolMappingCache?,
        receive: @escaping ClientEventReceiver
    ) -> HTTPPostEvents {
        if request.method == "subscriptions/listen" {
            let watchTools = params["notifications"]?["toolsListChanged"] == true
            return .subscription(logicalID: request.id, watchTools: watchTools, toolsChanged: {
                if submission.permitsHTTPSend() { catalog?.invalidate() }
            }, receive: receive)
        }
        let meta = params["_meta"]?.objectValue
        return .operation(
            logicalID: request.id, progressToken: meta?[MetaKey.progressToken].flatMap(RequestID.init(json:)),
            logs: meta?[MetaKey.logLevel] != nil, receive: receive)
    }
}

private extension HTTPTerminal {
    var headerMismatch: MCPError? {
        guard case .reply(.failure(let error), status: 400, correlated: true) = self,
              error.code == MCPError.Code.headerMismatch else { return nil }
        return error
    }
}
