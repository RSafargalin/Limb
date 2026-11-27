import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient
import Synchronization
import Testing

private let s6FirstToken = "s6-fixture/first+="
private let s6SecondToken = "s6-fixture/second+="
private let s6Resource = "https://fixture.invalid/resource?tenant=one"
private let s6BearerChallenge = #"Bearer realm="s6", scope="read""#

private struct S6ProviderError: Error, Equatable {}

private final class S6ProviderGate: Sendable {
    private struct State {
        var entered = false
        var released = false
        var continuation: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())

    var entered: Bool { state.withLock { $0.entered } }

    func hold() async {
        await withCheckedContinuation { continuation in
            let alreadyReleased = state.withLock { state in
                state.entered = true
                if state.released { return true }
                state.continuation = continuation
                return false
            }
            if alreadyReleased { continuation.resume() }
        }
    }

    func release() {
        let continuation = state.withLock { state in
            state.released = true
            let continuation = state.continuation
            state.continuation = nil
            return continuation
        }
        continuation?.resume()
    }
}

private actor S6Provider: HTTPAuthorizationProvider {
    private(set) var requests: [CredentialRequest] = []
    private(set) var recoveries: [AuthorizationRecoveryContext] = []
    private(set) var closeCount = 0
    private let initialToken: String?
    private let firstRecoveryToken: String
    private let initialError: Bool
    private let initialGate: S6ProviderGate?
    private let recoveryGate: S6ProviderGate?

    init(
        initialToken: String? = nil, initialError: Bool = false, firstRecoveryToken: String = s6FirstToken,
        initialGate: S6ProviderGate? = nil, recoveryGate: S6ProviderGate? = nil
    ) {
        self.initialToken = initialToken
        self.firstRecoveryToken = firstRecoveryToken
        self.initialError = initialError
        self.initialGate = initialGate
        self.recoveryGate = recoveryGate
    }

    func initialCredential(for request: CredentialRequest) async throws -> BearerCredential? {
        requests.append(request)
        await initialGate?.hold()
        if initialError { throw S6ProviderError() }
        return try initialToken.map { try BearerCredential($0) }
    }

    func recover(
        _ context: AuthorizationRecoveryContext, action: AuthorizationAction,
        deadline: ContinuousClock.Instant
    ) async throws -> AuthorizationCandidate {
        recoveries.append(context)
        let first = recoveries.count == 1
        if first { await recoveryGate?.hold() }
        let scopes: Set<String>?
        switch action {
        case .refresh: scopes = nil
        case .authorize(let requested): scopes = requested
        }
        return try AuthorizationCandidate(
            credential: BearerCredential(first ? firstRecoveryToken : s6SecondToken),
            requestedScopes: scopes, grantedScopes: ["read"]
        )
    }

    func close() async { closeCount += 1 }
}

private func s6Coordinator(
    _ url: URL, provider: S6Provider, profile: OAuthProfile = .r2026_07_28
) throws -> HTTPAuthorizationCoordinator {
    try HTTPAuthorizationCoordinator(
        binding: .init(endpoint: url.absoluteString, resourceIdentifier: s6Resource, profile: profile),
        provider: provider, timeout: .seconds(5)
    )
}

private func s6Options(
    _ coordinator: HTTPAuthorizationCoordinator,
    profile: OAuthProfile = .r2026_07_28, legacyVersion: ProtocolVersion? = nil,
    inputHandlers: ClientInputHandlers? = nil
) -> HTTPClientOptions {
    var options: HTTPClientOptions
    if let inputHandlers {
        options = .init(timeout: .seconds(5), inputHandlers: inputHandlers, legacyVersion: legacyVersion)
    } else {
        options = .init(timeout: .seconds(5), legacyVersion: legacyVersion)
    }
    options.authorizationCoordinator = coordinator
    options.authorizationProfile = profile
    return options
}

private func s6Failure<T>(
    _ operation: () async throws -> T
) async throws -> HTTPAuthorizationFailure {
    do {
        _ = try await operation()
    } catch let failure as HTTPAuthorizationFailure {
        return failure
    }
    throw HTTPFixtureError("Expected a structured HTTP authorization failure")
}

private func s6ConnectFailure(
    _ url: URL, options: HTTPClientOptions
) async throws -> HTTPAuthorizationFailure {
    try await s6Failure {
        let client = try await Client.connect(http: .init(url), options: options)
        await client.close()
    }
}

@Suite(.timeLimit(.minutes(1)))
struct HTTPAuthorizationTransportContractTests {
    @Test func discoverySelectsFromOneSnapshotThenRequiresANewConnection() async throws {
        let basic = #"Basic realm="fixture, basic""#
        let first = #"Bearer realm="fixture, first", scope="read write""#
        let second = #"Bearer realm="fixture second", scope="read""#
        try await withRawPeer(route: { request, count in
            if count < 3 {
                return .fixed(status: 401, fields: [
                    "WWW-Authenticate: \(basic)", "WWW-Authenticate: \(first)",
                    "WWW-Authenticate: \(second)",
                ])
            }
            return .fixed(request.result(modernDiscovery))
        }) { peer, url in
            let provider = S6Provider()
            let coordinator = try s6Coordinator(url, provider: provider)
            let options = s6Options(coordinator)
            let failure = try await s6ConnectFailure(url, options: options)
            let other = try await s6ConnectFailure(url, options: options)
            #expect(failure.status == 401)
            #expect(failure.rawWWWAuthenticate == [basic, first, second])
            #expect(!failure.challengesTruncated)
            #expect(failure.challenges.map { $0.scheme.lowercased() } == ["basic", "bearer", "bearer"])
            let chosen = try #require(failure.challenges.first { $0.parameters["realm"] == "fixture, first" })
            let foreign = try #require(other.challenges.first { $0.parameters["realm"] == "fixture, first" })
            let unsupported = try #require(failure.challenges.first { $0.scheme.lowercased() == "basic" })
            #expect(chosen.parameters["scope"] == "read write")
            #expect(foreign.selector != chosen.selector)
            let handle = try #require(failure.recovery)
            #expect(handle.requestURL == url.absoluteString)
            #expect(handle.profile == .r2026_07_28)
            for selector: ChallengeSelector? in [nil, foreign.selector, unsupported.selector] {
                await #expect(throws: (any Error).self) {
                    try await coordinator.authorize(
                        failure, selector: selector, action: .authorize(scopes: nil), deadline: .now + .seconds(3)
                    )
                }
            }
            #expect(await provider.recoveries.isEmpty)
            let outcome = try await coordinator.authorize(
                failure, selector: chosen.selector, action: .authorize(scopes: ["read", "write"]),
                deadline: .now + .seconds(3)
            )
            #expect(outcome.requestedScopes == ["read", "write"])
            #expect(outcome.grantedScopes == ["read"])
            #expect(peer.posts.count == 2)
            await #expect(throws: (any Error).self) {
                try await coordinator.authorize(
                    failure, selector: chosen.selector, action: .authorize(scopes: nil), deadline: .now + .seconds(3)
                )
            }
            try await withClient(url, options: options) { client in
                #expect(client.protocolVersion.rawValue == "2026-07-28")
            }
            let requests = await provider.requests
            let recoveries = await provider.recoveries
            #expect(requests.count == 1)
            #expect(requests.first?.requestURL == url.absoluteString)
            #expect(requests.first?.resourceIdentifier == s6Resource)
            #expect(requests.first?.profile == .r2026_07_28)
            #expect(recoveries.count == 1)
            #expect(recoveries.first?.resourceIdentifier == s6Resource)
            #expect(recoveries.first?.requestURL == url.absoluteString)
            #expect(recoveries.first?.profile == .r2026_07_28)
            #expect(recoveries.first?.selectedChallenge.selector == chosen.selector)
            #expect(peer.posts.map(\.method) == Array(repeating: "server/discover", count: 3))
            #expect(peer.posts.map { $0.headers["authorization"] } == [nil, nil, "Bearer \(s6FirstToken)"])
            for request in peer.posts {
                #expect(request.requestLine == "POST /mcp?route=fixture HTTP/1.1")
                #expect(request.headers["mcp-protocol-version"] == "2026-07-28")
                #expect(request.headers["mcp-method"] == "server/discover")
                #expect(request.headers["mcp-session-id"] == nil)
                #expect(request.params["_meta"]?["io.modelcontextprotocol/protocolVersion"] == "2026-07-28")
            }
            await coordinator.close()
        }
    }

    @Test func bindingMismatchAndCombinedCredentialOptionsFailBeforeNetwork() async throws {
        try await withRawPeer(route: { request, _ in .fixed(request.result(modernDiscovery)) }) { peer, url in
            let provider = S6Provider(initialToken: s6FirstToken)
            let coordinator = try s6Coordinator(url, provider: provider)
            let options = s6Options(coordinator)
            let changed = try #require(URL(string: url.absoluteString + "&other=1"))
            var pinned = s6Options(coordinator, profile: .r2025_11_25, legacyVersion: .v2025_11_25)
            for (target, mismatch) in [(changed, options), (url, pinned)] {
                await #expect(throws: (any Error).self) {
                    let client = try await Client.connect(http: .init(target), options: mismatch)
                    await client.close()
                }
            }
            pinned = s6Options(coordinator)
            pinned.bearerToken = s6SecondToken
            await #expect(throws: HTTPClientConnectionError.invalidOptions) {
                let client = try await Client.connect(http: .init(url), options: pinned)
                await client.close()
            }
            #expect(peer.posts.isEmpty)
            #expect(peer.openConnections.isEmpty)
            #expect(await provider.requests.isEmpty)
            await coordinator.close()
        }
    }

    @Test func forbiddenSideEffectIsNeverReplayedAndUsesFreshBearerOnlyOnAnExplicitCall() async throws {
        let effects = Mutex<[String]>([])
        try await withRawPeer(route: { request, _ in
            switch request.method {
            case "server/discover": return .fixed(request.result(modernDiscovery))
            case "tools/list":
                return .fixed(request.result([
                    "resultType": "complete", "ttlMs": 0, "cacheScope": "private",
                    "tools": [
                        ["name": "first-side-effect", "inputSchema": ["type": "object", "properties": [:]]],
                        ["name": "explicit-side-effect", "inputSchema": ["type": "object", "properties": [:]]],
                    ],
                ]))
            case "tools/call":
                effects.withLock { $0.append(request.params["name"]?.stringValue ?? "") }
                if request.params["name"] == "first-side-effect" {
                    return .fixed(status: 403, fields: [
                        #"WWW-Authenticate: Bearer error="insufficient_scope", scope="read""#,
                    ])
                }
                return .fixed(request.result(["resultType": "complete", "content": [["type": "text", "text": "done"]]]))
            default: return .fixed(status: 405)
            }
        }) { peer, url in
            let provider = S6Provider(initialToken: s6SecondToken)
            let coordinator = try s6Coordinator(url, provider: provider)
            try await withClient(url, options: s6Options(coordinator)) { client in
                let failure = try await s6Failure { try await client.callTool("first-side-effect") }
                #expect(failure.status == 403)
                #expect(failure.challenges.first?.parameters["error"] == "insufficient_scope")
                #expect(failure.recovery != nil)
                #expect(effects.withLock { $0 } == ["first-side-effect"])
                #expect(await provider.recoveries.isEmpty)
                _ = try await coordinator.authorize(
                    failure, selector: nil, action: .authorize(scopes: ["read"]), deadline: .now + .seconds(3)
                )
                await #expect(throws: (any Error).self) {
                    try await coordinator.authorize(
                        failure, selector: nil, action: .refresh, deadline: .now + .seconds(3)
                    )
                }
                #expect(effects.withLock { $0 } == ["first-side-effect"])
                let result = try await client.callTool("explicit-side-effect")
                #expect(result.value.content == [.text("done")])
            }
            #expect(effects.withLock { $0 } == ["first-side-effect", "explicit-side-effect"])
            #expect(peer.posts.map(\.method) == ["server/discover", "tools/list", "tools/call", "tools/list", "tools/call"])
            #expect(peer.posts.map { $0.headers["authorization"] } == [
                "Bearer \(s6SecondToken)", "Bearer \(s6SecondToken)", "Bearer \(s6SecondToken)",
                "Bearer \(s6FirstToken)", "Bearer \(s6FirstToken)",
            ])
            #expect(await provider.recoveries.count == 1)
            await coordinator.close()
        }
    }

    @Test(arguments: [
        #"Basic realm="unsupported""#,
        #"Bearer realm="first", REALM="duplicate""#,
    ])
    func unusableForbiddenChallengeHasNoRecovery(_ header: String) async throws {
        try await withRawPeer(route: { _, _ in
            .fixed(status: 403, fields: ["WWW-Authenticate: \(header)"])
        }) { peer, url in
            let provider = S6Provider()
            let coordinator = try s6Coordinator(url, provider: provider)
            let failure = try await s6ConnectFailure(url, options: s6Options(coordinator))
            #expect(failure.status == 403)
            #expect(failure.rawWWWAuthenticate == [header])
            #expect(failure.recovery == nil)
            await #expect(throws: (any Error).self) {
                try await coordinator.authorize(
                    failure, selector: nil, action: .authorize(scopes: nil), deadline: .now + .seconds(3)
                )
            }
            #expect(await provider.recoveries.isEmpty)
            #expect(peer.posts.map(\.method) == ["server/discover"])
            await coordinator.close()
        }
    }

    @Test func initialProviderErrorCannotSendAnAnonymousRequest() async throws {
        try await withRawPeer(route: { request, _ in .fixed(request.result(modernDiscovery)) }) { peer, url in
            let provider = S6Provider(initialError: true)
            let coordinator = try s6Coordinator(url, provider: provider)
            let options = s6Options(coordinator)
            for _ in 0..<2 {
                await #expect(throws: (any Error).self) {
                    let client = try await Client.connect(http: .init(url), options: options)
                    await client.close()
                }
            }
            #expect(await provider.requests.count == 1)
            #expect(peer.posts.isEmpty)
            await coordinator.close()
        }
    }

    @Test func oversizedCoordinatorBearerFailsBeforeDiscoverySendsAnyBytes() async throws {
        let token = String(repeating: "a", count: 65_536)
        _ = try BearerCredential(token)
        try await withRawPeer(route: { request, _ in .fixed(request.result(modernDiscovery)) }) { peer, url in
            let provider = S6Provider(initialToken: token)
            let coordinator = try s6Coordinator(url, provider: provider)
            await #expect(throws: ClientError.httpPreparationFailed(reason: .headersTooLarge, delivery: .notSent)) {
                let client = try await Client.connect(http: .init(url), options: s6Options(coordinator))
                await client.close()
            }
            #expect(await provider.requests.count == 1)
            #expect(peer.receivedByteCount == 0)
            #expect(peer.posts.isEmpty)
            await coordinator.close()
        }
    }

    @Test func discoverySendsTheCoordinatorBearerWhenTheHeadFits() async throws {
        try await withRawPeer(route: { request, _ in .fixed(request.result(modernDiscovery)) }) { peer, url in
            let provider = S6Provider(initialToken: s6FirstToken)
            let coordinator = try s6Coordinator(url, provider: provider)
            try await withClient(url, options: s6Options(coordinator)) { _ in }
            #expect(await provider.requests.count == 1)
            #expect(peer.posts.map(\.method) == ["server/discover"])
            #expect(peer.posts.map { $0.headers["authorization"] } == ["Bearer \(s6FirstToken)"])
            await coordinator.close()
        }
    }

    @Test func oversizedRecoveredBearerFailsBeforeAnOrdinaryRequestSendsAnyBytes() async throws {
        let token = String(repeating: "a", count: 65_536)
        _ = try BearerCredential(token)
        try await withRawPeer(route: { request, count in
            switch request.method {
            case "server/discover":
                return .fixed(request.result(modernDiscovery))
            case "tools/list" where count == 1:
                return .fixed(status: 401, fields: ["WWW-Authenticate: \(s6BearerChallenge)"])
            case "tools/list":
                return .fixed(request.result(emptyTools))
            default:
                return .fixed(status: 405)
            }
        }) { peer, url in
            let provider = S6Provider(initialToken: s6FirstToken, firstRecoveryToken: token)
            let coordinator = try s6Coordinator(url, provider: provider)
            try await withClient(url, options: s6Options(coordinator)) { client in
                let failure = try await s6Failure { try await client.listTools() }
                _ = try await coordinator.authorize(
                    failure, selector: nil, action: .authorize(scopes: ["read"]), deadline: .now + .seconds(3)
                )
                let bytesBeforeRetry = peer.receivedByteCount
                await #expect(throws: ClientError.httpPreparationFailed(reason: .headersTooLarge, delivery: .notSent)) {
                    try await client.listTools()
                }
                #expect(peer.receivedByteCount == bytesBeforeRetry)
                #expect(peer.posts.map(\.method) == ["server/discover", "tools/list"])
            }
            await coordinator.close()
        }
    }

    @Test func concurrentConnectsShareTheInitialLookup() async throws {
        let lookup = S6ProviderGate()
        defer { lookup.release() }
        try await withRawPeer(route: { request, _ in .fixed(request.result(modernDiscovery)) }) { peer, url in
            let provider = S6Provider(initialToken: s6FirstToken, initialGate: lookup)
            let coordinator = try s6Coordinator(url, provider: provider)
            let options = s6Options(coordinator)
            let first = Task { try await Client.connect(http: .init(url), options: options) }
            let second = Task { try await Client.connect(http: .init(url), options: options) }
            defer {
                first.cancel()
                second.cancel()
                lookup.release()
            }
            try await waitForPeer { lookup.entered }
            #expect(peer.posts.isEmpty)
            lookup.release()
            let a = try await first.value
            await a.close()
            let b = try await second.value
            await b.close()
            #expect(await provider.requests.count == 1)
            #expect(peer.posts.map(\.method) == ["server/discover", "server/discover"])
            #expect(peer.posts.map { $0.headers["authorization"] } == Array(repeating: "Bearer \(s6FirstToken)", count: 2))
            await coordinator.close()
        }
    }

    @Test func lateRecoveryCannotReplaceTheGrantFromTheNextGeneration() async throws {
        let gate = S6ProviderGate()
        defer { gate.release() }
        try await withRawPeer(route: { request, count in
            if count <= 2 { return .fixed(status: 401, fields: ["WWW-Authenticate: \(s6BearerChallenge)"]) }
            return .fixed(request.result(modernDiscovery))
        }) { peer, url in
            let provider = S6Provider(initialToken: s6FirstToken, recoveryGate: gate)
            let coordinator = try s6Coordinator(url, provider: provider)
            let options = s6Options(coordinator)
            let first = try await s6ConnectFailure(url, options: options)
            let oldRecovery = Task {
                try await coordinator.authorize(
                    first, selector: nil, action: .authorize(scopes: ["read"]), deadline: .now + .seconds(5)
                )
            }
            defer { gate.release() }
            try await waitForPeer { gate.entered }
            await coordinator.invalidate()
            let second = try await s6ConnectFailure(url, options: options)
            _ = try await coordinator.authorize(
                second, selector: nil, action: .authorize(scopes: ["read"]), deadline: .now + .seconds(3)
            )
            gate.release()
            _ = await oldRecovery.result
            try await withClient(url, options: options) { _ in }
            #expect(peer.posts.map { $0.headers["authorization"] } == [
                "Bearer \(s6FirstToken)", nil, "Bearer \(s6SecondToken)",
            ])
            #expect(await provider.requests.count == 1)
            #expect(await provider.recoveries.count == 2)
            await coordinator.close()
        }
    }

    @Test func unusedFailureFromPriorGenerationCannotRecover() async throws {
        try await withRawPeer(route: { _, _ in
            .fixed(status: 401, fields: ["WWW-Authenticate: \(s6BearerChallenge)"])
        }) { peer, url in
            let provider = S6Provider(initialToken: s6FirstToken)
            let coordinator = try s6Coordinator(url, provider: provider)
            let options = s6Options(coordinator)
            let unused = try await s6ConnectFailure(url, options: options)
            #expect(unused.recovery != nil)
            await coordinator.invalidate()
            await #expect(throws: (any Error).self) {
                try await coordinator.authorize(
                    unused, selector: nil, action: .authorize(scopes: ["read"]), deadline: .now + .seconds(3)
                )
            }
            _ = try await s6ConnectFailure(url, options: options)
            #expect(await provider.recoveries.isEmpty)
            #expect(await provider.requests.count == 1)
            #expect(peer.posts.map { $0.headers["authorization"] } == ["Bearer \(s6FirstToken)", nil])
            await coordinator.close()
        }
    }

    @Test func cancellingConnectBeforeInitialCredentialReturnsSendsNothing() async throws {
        let gate = S6ProviderGate()
        defer { gate.release() }
        try await withRawPeer(route: { request, _ in .fixed(request.result(modernDiscovery)) }) { peer, url in
            let provider = S6Provider(initialToken: s6FirstToken, initialGate: gate)
            let coordinator = try s6Coordinator(url, provider: provider)
            let options = s6Options(coordinator)
            let connecting = Task { try await Client.connect(http: .init(url), options: options) }
            defer {
                connecting.cancel()
                gate.release()
            }
            try await waitForPeer { gate.entered }
            connecting.cancel()
            gate.release()
            if case .success(let client) = await connecting.result {
                await client.close()
                Issue.record("Cancelled connection was published")
            }
            #expect(peer.posts.isEmpty)
            await coordinator.close()
        }
    }

    @Test func invalidateBeforeInitialProviderReturnsDropsItsCredential() async throws {
        let gate = S6ProviderGate()
        defer { gate.release() }
        try await withRawPeer(route: { request, _ in .fixed(request.result(modernDiscovery)) }) { peer, url in
            let provider = S6Provider(initialToken: s6FirstToken, initialGate: gate)
            let coordinator = try s6Coordinator(url, provider: provider)
            let options = s6Options(coordinator)
            let connecting = Task { try await Client.connect(http: .init(url), options: options) }
            defer {
                connecting.cancel()
                gate.release()
            }
            try await waitForPeer { gate.entered }
            #expect(peer.posts.isEmpty)
            await coordinator.invalidate()
            gate.release()
            if case .success(let client) = await connecting.result { await client.close() }
            try await withClient(url, options: options) { _ in }
            #expect(!peer.posts.isEmpty)
            #expect(peer.posts.allSatisfy { $0.headers["authorization"] == nil })
            #expect(await provider.requests.count == 1)
            await coordinator.close()
        }
    }

    @Test func closeRejectsSubsequentConnectAndOutstandingFailure() async throws {
        try await withRawPeer(route: { _, _ in
            .fixed(status: 401, fields: ["WWW-Authenticate: \(s6BearerChallenge)"])
        }) { peer, url in
            let provider = S6Provider(initialToken: s6FirstToken)
            let coordinator = try s6Coordinator(url, provider: provider)
            let options = s6Options(coordinator)
            let failure = try await s6ConnectFailure(url, options: options)
            try #require(failure.recovery != nil)
            let connectionsBeforeClose = peer.acceptedConnectionCount
            let bytesBeforeClose = peer.receivedByteCount
            await coordinator.close()
            do {
                _ = try await coordinator.authorize(
                    failure, selector: nil, action: .authorize(scopes: nil), deadline: .now + .seconds(3)
                )
                Issue.record("Expected staleContext when authorizing after close")
            } catch HTTPAuthorizationError.staleContext {
            } catch {
                Issue.record("Expected staleContext when authorizing after close, got \(error)")
            }
            await #expect(throws: (any Error).self) {
                let client = try await Client.connect(http: .init(url), options: options)
                await client.close()
            }
            #expect(peer.posts.count == 1)
            #expect(peer.acceptedConnectionCount == connectionsBeforeClose)
            #expect(peer.receivedByteCount == bytesBeforeClose)
            #expect(await provider.closeCount == 1)
            #expect(await provider.recoveries.isEmpty)
            #expect(await provider.requests.count == 1)
        }
    }
}

extension HTTPAuthorizationTransportContractTests {
    @Test(arguments: [400, 401, 403])
    func automaticNegotiationNeverUsesModernGrantForLegacyInitialize(_ status: Int) async throws {
        try await withRawPeer(route: { request, _ in
            if request.method == "server/discover" {
                return status == 400 ? .fixed(status: 400) :
                    .fixed(status: status, fields: ["WWW-Authenticate: \(s6BearerChallenge)"])
            }
            return s6LegacyInitialize(request)
        }) { peer, url in
            let provider = S6Provider(initialToken: s6FirstToken)
            let coordinator = try s6Coordinator(url, provider: provider)
            var options = s6Options(coordinator)
            options.negotiateLegacy = true
            if status == 400 {
                await #expect(throws: (any Error).self) {
                    let client = try await Client.connect(http: .init(url), options: options)
                    await client.close()
                }
            } else {
                let failure = try await s6ConnectFailure(url, options: options)
                #expect(failure.status == status)
            }
            #expect(peer.posts.map(\.method) == ["server/discover"])
            #expect(peer.posts.first?.headers["authorization"] == "Bearer \(s6FirstToken)")
            #expect(await provider.recoveries.isEmpty)
            await coordinator.close()
        }
    }

    @Test(arguments: [307, 308])
    func credentialedRedirectNeverPerformsASecondSend(_ status: Int) async throws {
        try await withRawPeer(route: { request, _ in
            if request.requestLine == "POST /mcp?route=fixture HTTP/1.1" {
                return .fixed(status: status, fields: ["Location: /redirect-target"])
            }
            return .fixed(request.result(modernDiscovery))
        }) { peer, url in
            let provider = S6Provider(initialToken: s6FirstToken)
            let coordinator = try s6Coordinator(url, provider: provider)
            let options = s6Options(coordinator)
            await #expect(throws: (any Error).self) {
                let client = try await Client.connect(http: .init(url), options: options)
                await client.close()
            }
            #expect(peer.posts.map(\.requestLine) == ["POST /mcp?route=fixture HTTP/1.1"])
            #expect(peer.posts.first?.headers["authorization"] == "Bearer \(s6FirstToken)")
            await coordinator.close()
        }
    }

    @Test func staticBearerRemainsUsableWithoutCoordinator() async throws {
        try await withRawPeer(route: { request, _ in
            .fixed(request.result(request.method == "server/discover" ? modernDiscovery : emptyTools))
        }) { peer, url in
            try await withClient(url, options: .init(timeout: .seconds(3), bearerToken: s6FirstToken)) { client in
                let tools = try await client.listTools()
                #expect(tools.value.items.isEmpty)
            }
            #expect(peer.posts.map(\.method) == ["server/discover", "tools/list"])
            #expect(peer.posts.map { $0.headers["authorization"] } == Array(repeating: "Bearer \(s6FirstToken)", count: 2))
        }
    }

    @Test func legacyPinUsesBearerForGETResumeReverseReplyCancellationAndDelete() async throws {
        try await withRawPeer(route: { request, _ in
            if request.requestLine.hasPrefix("GET ") {
                return request.headers["last-event-id"] == "s6-resume"
                    ? .init("") : .stream(": bg-ready\n\n")
            }
            if request.requestLine.hasPrefix("DELETE ") { return .fixed(status: 204) }
            switch request.method {
            case "initialize": return s6LegacyInitialize(request)
            case "notifications/initialized", "notifications/cancelled", "":
                return .fixed(status: 202)
            case "tools/call":
                if request.params["name"] == "resume" {
                    return .fragmentedSSE("retry: 0\nid: s6-resume\ndata:\n\n", end: true, closes: true)
                }
                return .stream("data: " + #"{"jsonrpc":"2.0","id":"s6-roots","method":"roots/list"}"# + "\n\n")
            default: return .fixed(status: 405)
            }
        }) { peer, url in
            let provider = S6Provider(initialToken: s6FirstToken)
            let coordinator = try s6Coordinator(url, provider: provider, profile: .r2025_11_25)
            let options = s6Options(
                coordinator, profile: .r2025_11_25, legacyVersion: .v2025_11_25,
                inputHandlers: ClientInputHandlers(roots: { _ in [.init(uri: "file:///fixture")] })
            )
            try await withClient(url, options: options) { client in
                #expect(client.protocolVersion == .v2025_11_25)
                let background = try await client.backgroundEvents()
                try await waitForPeer { peer.posts.contains { $0.requestLine.hasPrefix("GET ") } }
                await background.cancel()

                let reverse = Task { try await client.callTool("reverse") }
                defer { reverse.cancel() }
                try await waitForPeer { peer.posts.contains { $0.id == "s6-roots" } }
                let reverseCall = try #require(peer.posts.first { $0.params["name"] == "reverse" })
                let terminal = reverseCall.result(["content": [["type": "text", "text": "done"]]])
                let frame = "data: \(terminal)\n\n"
                try await peer.send(
                    RawReply("\(String(frame.utf8.count, radix: 16))\r\n\(frame)\r\n0\r\n\r\n"), on: reverseCall
                )
                let answered = try await reverse.value
                #expect(answered.value.content == [.text("done")])

                let call = Task { try await client.callTool("resume", options: .init(timeout: .seconds(5))) }
                defer { call.cancel() }
                try await waitForPeer { peer.posts.contains { $0.headers["last-event-id"] == "s6-resume" } }
                call.cancel()
                await #expect(throws: ClientError.cancelled(.unknown)) { try await call.value }
                try await waitForPeer { peer.posts.contains { $0.method == "notifications/cancelled" } }
            }
            let posts = peer.posts
            #expect(posts.filter { $0.requestLine.hasPrefix("POST ") }.map(\.method) == [
                "initialize", "notifications/initialized", "tools/call", "", "tools/call", "notifications/cancelled",
            ])
            #expect(posts.filter { $0.requestLine.hasPrefix("GET ") }.map { $0.headers["last-event-id"] } == [nil, "s6-resume"])
            #expect(posts.filter { $0.requestLine.hasPrefix("DELETE ") }.count == 1)
            #expect(posts.last?.requestLine == "DELETE /mcp?route=fixture HTTP/1.1")
            let initial = try #require(posts.first)
            #expect(initial.params["protocolVersion"] == "2025-11-25")
            #expect(initial.headers["mcp-session-id"] == nil)
            #expect(initial.headers["mcp-protocol-version"] == nil)
            let reverse = try #require(posts.first { $0.id == "s6-roots" })
            #expect(reverse.body["result"] == ["roots": [["uri": "file:///fixture"]]])
            let call = try #require(posts.first { $0.params["name"] == "resume" })
            let cancellation = try #require(posts.first { $0.method == "notifications/cancelled" })
            #expect(cancellation.params["requestId"] == call.id)
            for post in posts {
                #expect(post.headers["authorization"] == "Bearer \(s6FirstToken)")
                #expect(post.headers["mcp-method"] == nil)
                if post.method != "initialize" {
                    #expect(post.headers["mcp-session-id"] == "s6-legacy")
                    #expect(post.headers["mcp-protocol-version"] == "2025-11-25")
                }
            }
            #expect(await provider.requests.count == 1)
            await coordinator.close()
        }
    }
}

private func s6LegacyInitialize(_ request: RecordedPost) -> RawReply {
    .fixed(request.result([
        "protocolVersion": "2025-11-25", "capabilities": ["tools": [:]],
        "serverInfo": ["name": "s6-legacy-peer", "version": "1"],
    ]), fields: ["Mcp-Session-Id: s6-legacy"])
}


extension HTTPAuthorizationTransportContractTests {
    @Test func sameGrantRecoveryWinnerRejectsLateCandidateAndOtherStaleHandles() async throws {
        let gate = S6ProviderGate()
        defer { gate.release() }
        let originalToken = "s6-fixture/original+="
        try await withRawPeer(route: { request, count in
            if count <= 3 {
                return .fixed(status: 401, fields: ["WWW-Authenticate: \(s6BearerChallenge)"])
            }
            return .fixed(request.result(modernDiscovery))
        }) { peer, url in
            let provider = S6Provider(initialToken: originalToken, recoveryGate: gate)
            let coordinator = try s6Coordinator(url, provider: provider)
            let options = s6Options(coordinator)
            let older = try await s6ConnectFailure(url, options: options)
            let winner = try await s6ConnectFailure(url, options: options)
            let unrelated = try await s6ConnectFailure(url, options: options)
            #expect(older.recovery != nil)
            #expect(winner.recovery != nil)
            #expect(unrelated.recovery != nil)
            let late = Task {
                try await coordinator.authorize(
                    older, selector: nil, action: .authorize(scopes: ["read"]),
                    deadline: .now + .seconds(5)
                )
            }
            defer { late.cancel(); gate.release() }
            try await waitForPeer { gate.entered }
            _ = try await coordinator.authorize(
                winner, selector: nil, action: .authorize(scopes: ["read"]),
                deadline: .now + .seconds(3)
            )
            #expect(await provider.recoveries.count == 2)
            #expect(peer.posts.count == 3)
            // Publication of the winner must retire both a consumed handle and
            // a different, still unused handle from the original grant.
            for stale in [winner, unrelated, unrelated, older] {
                await #expect(throws: (any Error).self) {
                    try await coordinator.authorize(
                        stale, selector: nil, action: .authorize(scopes: ["read"]),
                        deadline: .now + .seconds(3)
                    )
                }
            }
            #expect(await provider.recoveries.count == 2)
            gate.release()
            _ = await late.result
            try await withClient(url, options: options) { _ in }
            #expect(peer.posts.map(\.method) == Array(repeating: "server/discover", count: 4))
            #expect(peer.posts.map { $0.headers["authorization"] } == [
                "Bearer \(originalToken)", "Bearer \(originalToken)", "Bearer \(originalToken)",
                "Bearer \(s6SecondToken)",
            ])
            #expect(await provider.requests.count == 1)
            #expect(await provider.recoveries.count == 2)
            await coordinator.close()
        }
    }

    @Test func oldGrantResponseAfterRecoveryCannotAuthorizeTheNewGrant() async throws {
        let originalToken = "s6-fixture/original+="
        try await withRawPeer(route: { request, count in
            // Hold the first old-grant request at the TCP response boundary.
            if count == 1 { return .init("") }
            if count == 2 {
                return .fixed(status: 401, fields: ["WWW-Authenticate: \(s6BearerChallenge)"])
            }
            return .fixed(request.result(modernDiscovery))
        }) { peer, url in
            let provider = S6Provider(initialToken: originalToken)
            let coordinator = try s6Coordinator(url, provider: provider)
            let options = s6Options(coordinator)
            let delayed = Task { try await s6ConnectFailure(url, options: options) }
            defer { delayed.cancel() }
            try await waitForPeer { peer.posts.count == 1 }
            let oldRequest = try #require(peer.posts.first)
            #expect(oldRequest.headers["authorization"] == "Bearer \(originalToken)")
            let currentFailure = try await s6ConnectFailure(url, options: options)
            _ = try await coordinator.authorize(
                currentFailure, selector: nil, action: .authorize(scopes: ["read"]),
                deadline: .now + .seconds(3)
            )
            #expect(await provider.recoveries.count == 1)
            #expect(peer.posts.count == 2)
            try await peer.send(
                .fixed(status: 401, fields: ["WWW-Authenticate: \(s6BearerChallenge)"]), on: oldRequest
            )
            let stale = try await delayed.value
            #expect(stale.status == 401)
            if stale.recovery != nil {
                for _ in 0..<2 {
                    await #expect(throws: (any Error).self) {
                        try await coordinator.authorize(
                            stale, selector: nil, action: .authorize(scopes: ["read"]),
                            deadline: .now + .seconds(3)
                        )
                    }
                }
            }
            #expect(await provider.recoveries.count == 1)
            #expect(peer.posts.count == 2)
            try await withClient(url, options: options) { _ in }
            #expect(peer.posts.map(\.method) == Array(repeating: "server/discover", count: 3))
            #expect(peer.posts.map { $0.headers["authorization"] } == [
                "Bearer \(originalToken)", "Bearer \(originalToken)", "Bearer \(s6FirstToken)",
            ])
            #expect(await provider.requests.count == 1)
            #expect(await provider.recoveries.count == 1)
            await coordinator.close()
        }
    }
}


extension HTTPAuthorizationTransportContractTests {
    @Test func expiredRecoveryHandleCannotBeRevivedWithAFreshCallerDeadline() async throws {
        try await withRawPeer(route: { _, _ in
            .fixed(status: 401, fields: ["WWW-Authenticate: \(s6BearerChallenge)"])
        }) { peer, url in
            let provider = S6Provider(initialToken: s6FirstToken)
            let coordinator = try HTTPAuthorizationCoordinator(
                binding: .init(
                    endpoint: url.absoluteString, resourceIdentifier: s6Resource, profile: .r2026_07_28
                ),
                provider: provider, timeout: .seconds(1)
            )
            let failure = try await s6ConnectFailure(url, options: s6Options(coordinator))
            #expect(failure.status == 401)
            #expect(failure.recovery != nil)
            #expect(peer.posts.count == 1)
            // Start the wait after observing the complete failure, so even a
            // handle minted at the latest possible point is beyond its window.
            try await ContinuousClock().sleep(for: .seconds(2))
            await #expect(throws: (any Error).self) {
                try await coordinator.authorize(
                    failure, selector: nil, action: .authorize(scopes: ["read"]),
                    deadline: .now + .seconds(5)
                )
            }
            #expect(await provider.recoveries.isEmpty)
            #expect(await provider.requests.count == 1)
            #expect(peer.posts.map(\.method) == ["server/discover"])
            #expect(peer.posts.map { $0.headers["authorization"] } == ["Bearer \(s6FirstToken)"])
            await coordinator.close()
        }
    }
}
