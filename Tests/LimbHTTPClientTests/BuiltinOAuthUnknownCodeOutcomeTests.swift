import LimbHTTPClient
import Testing

@Suite(.timeLimit(.minutes(1)))
struct BuiltinOAuthUnknownCodeOutcomeTests {
    @Test
    func lostCodeExchangeAfterPOSTHasTypedUnknownOutcome() async throws {
        let error = try await exerciseLostOAuthCodeExchange()
        guard let oauthError = error as? OAuthError, case .unknownCodeExchangeOutcome = oauthError else {
            Issue.record("Expected the public unknown code exchange outcome")
            return
        }
    }
}
