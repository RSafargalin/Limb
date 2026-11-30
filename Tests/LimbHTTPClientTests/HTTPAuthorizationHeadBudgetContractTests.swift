import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient
import Testing

private struct HeadBudgetProvider: HTTPAuthorizationProvider {
    func initialCredential(for request: CredentialRequest) async throws -> BearerCredential? {
        nil
    }

    func recover(
        _ context: AuthorizationRecoveryContext, action: AuthorizationAction,
        deadline: ContinuousClock.Instant
    ) async throws -> AuthorizationCandidate {
        Issue.record("A rejected discovery triggered implicit authorization recovery")
        throw HTTPFixtureError("Unexpected recovery")
    }

    func close() async {}
}

@Suite(.timeLimit(.minutes(1)))
struct HTTPAuthorizationHeadBudgetContractTests {
    @Test(arguments: [401, 403], [126, 129])
    func discoveryRequiresResponseHeadWithinFieldBudget(status: Int, paddingCount: Int) async throws {
        let challenge = #"Bearer realm="fixture""#
        let fields = ["WWW-Authenticate: \(challenge)"] + (0..<paddingCount).map { "X-Fixture-\($0): x" }
        let reply = RawReply(
            (["HTTP/1.1 \(status) fixture", "Content-Length: 0"] + fields)
                .joined(separator: "\r\n") + "\r\n\r\n"
        )
        try await withRawPeer(route: { _, _ in reply }) { peer, url in
            let coordinator = try HTTPAuthorizationCoordinator(
                binding: .init(endpoint: url.absoluteString, resourceIdentifier: "https://fixture.invalid/mcp", profile: .r2026_07_28),
                provider: HeadBudgetProvider(), timeout: .seconds(5)
            )
            var options = HTTPClientOptions(timeout: .seconds(5))
            options.authorizationCoordinator = coordinator
            options.authorizationProfile = .r2026_07_28

            do {
                let client = try await Client.connect(http: .init(url), options: options)
                await client.close()
                Issue.record("Discovery unexpectedly succeeded")
            } catch let failure as HTTPAuthorizationFailure {
                #expect(paddingCount == 126)
                #expect(failure.status == status)
                #expect(failure.rawWWWAuthenticate == [challenge])
                #expect(!failure.challengesTruncated)
                #expect(failure.recovery != nil)
            } catch let error as ClientError {
                #expect(paddingCount == 129)
                #expect(error == .httpRejected(status: status, delivery: .unknown))
            } catch {
                Issue.record("Discovery returned an unexpected error type")
            }
            #expect(peer.posts.map(\.method) == ["server/discover"])
            #expect(peer.acceptedConnectionCount == 1)
        }
    }
}
