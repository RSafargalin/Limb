import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient
import Testing

private actor ChallengeListProvider: HTTPAuthorizationProvider {
    private(set) var recoveries: [AuthorizationRecoveryContext] = []

    func initialCredential(for request: CredentialRequest) async throws -> BearerCredential? {
        nil
    }

    func recover(
        _ context: AuthorizationRecoveryContext, action: AuthorizationAction,
        deadline: ContinuousClock.Instant
    ) async throws -> AuthorizationCandidate {
        recoveries.append(context)
        return try AuthorizationCandidate(
            credential: BearerCredential("list-fixture-token"),
            requestedScopes: nil, grantedScopes: ["write"]
        )
    }

    func close() async {}
}

@Suite(.timeLimit(.minutes(1)))
struct HTTPBearerChallengeListContractTests {
    @Test(arguments: [
        [#"Bearer scope="read", scope="write""#],
        [#"Bearer scope="read", , scope="write""#],
        ["Bearer scope=read", "scope=write"],
    ])
    func duplicateScopePreventsRecovery(_ headers: [String]) async throws {
        try await checkIneligibleBearer(headers)
    }

    @Test(arguments: [
        "Bearer\tscope=read",
        "Bearer \tscope=read",
        "Bearer, scope=read",
    ])
    func malformedBearerPayloadDoesNotAuthorize(_ header: String) async throws {
        try await checkIneligibleBearer([header])
    }

    @Test(arguments: [
        [#"Bearer realm="x", scope="write""#],
        [#"Bearer realm="x", , scope="write""#],
        [#"Bearer realm="x""#, "scope=write"],
        [#"Bearer  realm="x", scope="write""#],
    ])
    func oneBearerPreservesBothParameters(_ headers: [String]) async throws {
        try await checkEligibleBearer(
            headers, schemes: ["bearer"], parameters: ["realm": "x", "scope": "write"]
        )
    }

    @Test(arguments: [
        #"Bearer, Basic realm="neighbor""#,
        "Bearer \t, Basic realm=\"neighbor\"",
    ])
    func bareBearerAllowsTrailingWhitespaceBeforeAnotherScheme(_ header: String) async throws {
        try await checkEligibleBearer([header], schemes: ["bearer", "basic"], parameters: [:])
    }

    @Test(arguments: [
        ["Negotiate YWJjZA==, Bearer realm=\"x\ty\", scope=write"],
        ["Negotiate YWJjZA==", "Bearer realm=\"x\ty\", scope=write"],
    ])
    func quotedTabAndNeighboringToken68PreserveBearer(_ headers: [String]) async throws {
        try await checkEligibleBearer(
            headers, schemes: ["negotiate", "bearer"], parameters: ["realm": "x\ty", "scope": "write"]
        )
    }

    private func checkIneligibleBearer(_ headers: [String]) async throws {
        try await withFailure(for: headers) { coordinator, provider, failure in
            #expect(failure.recovery == nil)
            await #expect(throws: (any Error).self) {
                try await coordinator.authorize(
                    failure, selector: nil, action: .authorize(scopes: nil), deadline: .now + .seconds(3)
                )
            }
            for challenge in failure.challenges where challenge.scheme.lowercased() == "bearer" {
                await #expect(throws: (any Error).self) {
                    try await coordinator.authorize(
                        failure, selector: challenge.selector, action: .authorize(scopes: nil),
                        deadline: .now + .seconds(3)
                    )
                }
            }
            #expect(await provider.recoveries.isEmpty)
        }
    }

    private func checkEligibleBearer(
        _ headers: [String], schemes: [String], parameters: [String: String]
    ) async throws {
        try await withFailure(for: headers) { coordinator, provider, failure in
            #expect(failure.challenges.map { $0.scheme.lowercased() } == schemes)
            let challenge = try #require(failure.challenges.first { $0.scheme.lowercased() == "bearer" })
            #expect(challenge.parameters == parameters)
            _ = try #require(failure.recovery)
            _ = try await coordinator.authorize(
                failure, selector: challenge.selector, action: .authorize(scopes: nil), deadline: .now + .seconds(3)
            )
            let recoveries = await provider.recoveries
            #expect(recoveries.count == 1)
            #expect(recoveries.first?.selectedChallenge.selector == challenge.selector)
            #expect(recoveries.first?.selectedChallenge.parameters == parameters)
        }
    }

    private func withFailure(
        for headers: [String],
        _ check: (HTTPAuthorizationCoordinator, ChallengeListProvider, HTTPAuthorizationFailure) async throws -> Void
    ) async throws {
        try await withRawPeer(route: { _, _ in
            .fixed(status: 401, fields: headers.map { "WWW-Authenticate: \($0)" })
        }) { peer, url in
            let provider = ChallengeListProvider()
            let coordinator = try HTTPAuthorizationCoordinator(
                binding: .init(
                    endpoint: url.absoluteString, resourceIdentifier: "https://fixture.invalid/mcp",
                    profile: .r2026_07_28
                ),
                provider: provider, timeout: .seconds(5)
            )
            var options = HTTPClientOptions(timeout: .seconds(5))
            options.authorizationCoordinator = coordinator
            options.authorizationProfile = .r2026_07_28
            do {
                do {
                    let client = try await Client.connect(http: .init(url), options: options)
                    await client.close()
                    throw HTTPFixtureError("Expected a typed HTTP authorization failure")
                } catch let failure as HTTPAuthorizationFailure {
                    #expect(failure.status == 401)
                    #expect(failure.rawWWWAuthenticate == headers)
                    #expect(!failure.challengesTruncated)
                    try await check(coordinator, provider, failure)
                }
                #expect(peer.posts.map(\.method) == ["server/discover"])
            } catch {
                await coordinator.close()
                throw error
            }
            await coordinator.close()
        }
    }
}
