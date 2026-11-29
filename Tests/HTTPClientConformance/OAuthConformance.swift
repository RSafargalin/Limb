import AsyncHTTPClient
import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient
import NIOCore
import NIOHTTP1

private enum AdapterFailure: String, Error {
    case unsupportedScenario, unsupportedRevision, invalidRunnerInput
    case unexpectedAnonymousSuccess, unexpectedChallenge, authorizationFailure
    case unexpectedAuthority, browserFailure, authenticatedConnectFailure
    case listFailure, unexpectedToolList, toolCallFailure, unexpectedToolResult
}

private struct RunnerRegistration: Decodable {
    let clientID: String
    let clientSecret: String
    let issuer: String

    enum CodingKeys: String, CodingKey {
        case issuer
        case clientID = "client_id"
        case clientSecret = "client_secret"
    }
}

private struct FixtureOrigin: Sendable {
    let host: String
    let port: Int

    init?(_ url: URL) {
        // The pinned runner emits "localhost". Retain the original URI on wire.
        guard url.scheme == "http", url.user == nil, url.password == nil,
              let host = url.host, ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host),
              let port = url.port, (1...65535).contains(port), url.fragment == nil
        else { return nil }
        self.host = host
        self.port = port
    }

    func matches(_ url: URL) -> Bool {
        guard let origin = FixtureOrigin(url) else { return false }
        return origin.host == host && origin.port == port
    }

    func matches(_ destination: OAuthTransportDestination) -> Bool {
        destination.scheme == "http" && destination.asciiHost == host && destination.effectivePort == port
    }
}

private struct FixtureHost: OAuthAuthoritySelector, OAuthBrowser {
    let endpoint: String
    let resourceOrigin: FixtureOrigin
    let issuerOrigin: FixtureOrigin
    let issuer: String
    let registeredClient: OAuthRegistration
    let callback: URL

    func select(
        resource: String, profile: OAuthProfile, candidates: [OAuthAuthorityCandidate],
        deadline: ContinuousClock.Instant
    ) async throws -> OAuthAuthority {
        guard resource == endpoint, candidates.count == 1 else { throw AdapterFailure.unexpectedAuthority }
        return .issuer(issuer)
    }

    func registration(
        for authority: OAuthAuthority, accountKey: String, deadline: ContinuousClock.Instant
    ) async throws -> OAuthRegistration {
        guard authority == .issuer(issuer), accountKey == "conformance-local" else {
            throw AdapterFailure.unexpectedAuthority
        }
        return registeredClient
    }

    func trustDiscovery(
        destination: OAuthTransportDestination, originalURI: String,
        provenance: OAuthDiscoveryProvenance, purpose: OAuthEndpointPurpose,
        expectedAuthority: String?, deadline: ContinuousClock.Instant
    ) async throws -> Bool {
        guard let url = URL(string: originalURI) else { return false }
        switch purpose {
        case .protectedResourceMetadata:
            return resourceOrigin.matches(destination) && resourceOrigin.matches(url)
                && destination.pathAndQuery == "/.well-known/oauth-protected-resource/mcp"
        case .authorizationServerMetadata:
            return expectedAuthority == issuer && issuerOrigin.matches(destination) && issuerOrigin.matches(url)
                && destination.pathAndQuery == "/.well-known/oauth-authorization-server"
        default:
            return false
        }
    }

    func trustVerifiedEndpoint(
        destination: OAuthTransportDestination, originalURI: String, purpose: OAuthEndpointPurpose,
        authority: OAuthAuthority, deadline: ContinuousClock.Instant
    ) async throws -> Bool {
        guard authority == .issuer(issuer), let url = URL(string: originalURI),
              issuerOrigin.matches(destination), issuerOrigin.matches(url)
        else { return false }
        switch purpose {
        case .authorization: return url.path == "/authorize"
        case .token: return destination.pathAndQuery == "/token"
        default: return false
        }
    }

    func authorize(url: URL, redirectURI: URL, deadline: ContinuousClock.Instant) async throws -> URL {
        guard deadline > .now, redirectURI == callback, issuerOrigin.matches(url),
              url.path == "/authorize"
        else { throw AdapterFailure.browserFailure }
        var configuration = HTTPClient.Configuration(redirectConfiguration: .disallow)
        if issuerOrigin.host == "localhost" {
            // Connect to loopback without changing the original URL or Host header.
            configuration.dnsOverride = ["localhost": "127.0.0.1"]
        }
        let browser = HTTPClient(configuration: configuration)
        let target: URL
        do {
            let request = HTTPClientRequest(url: url.absoluteString)
            let response = try await browser.execute(request, timeout: .seconds(5))
            let locations = response.headers["Location"]
            guard deadline > .now, [301, 302, 303, 307, 308].contains(response.status.code),
                  locations.count == 1, let location = locations.first,
                  let redirect = URL(string: location, relativeTo: url)?.absoluteURL
            else { throw AdapterFailure.browserFailure }
            _ = try await response.body.collect(upTo: 64 * 1024)
            target = redirect
        } catch {
            try? await browser.shutdown()
            throw AdapterFailure.browserFailure
        }
        try await browser.shutdown()
        // OAuthBrowser returns the redirect for SDK validation without fetching it.
        return target
    }
}

func runOAuthConformance() async throws {
    try await OAuthConformanceAdapter.run()
}

private enum OAuthConformanceAdapter {
    static func run() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["MCP_CONFORMANCE_SCENARIO"] == "auth/pre-registration" else {
            throw AdapterFailure.unsupportedScenario
        }
        let profile: OAuthProfile
        let legacy: ProtocolVersion?
        switch env["MCP_CONFORMANCE_PROTOCOL_VERSION"] {
        case "2025-11-25":
            profile = .r2025_11_25
            legacy = .v2025_11_25
        case "2026-07-28":
            profile = .r2026_07_28
            legacy = nil
        default:
            throw AdapterFailure.unsupportedRevision
        }

        guard CommandLine.arguments.count == 2,
              let endpoint = CommandLine.arguments.last,
              let url = URL(string: endpoint), url.path == "/mcp", url.query == nil,
              let resourceOrigin = FixtureOrigin(url),
              let context = env["MCP_CONFORMANCE_CONTEXT"],
              let fixture = try? JSONDecoder().decode(RunnerRegistration.self, from: Data(context.utf8)),
              let issuer = URL(string: fixture.issuer), issuer.path.isEmpty, issuer.query == nil,
              let issuerOrigin = FixtureOrigin(issuer),
              let callback = URL(string: "http://127.0.0.1:8765/callback")
        else { throw AdapterFailure.invalidRunnerInput }

        #if LIMB_OAUTH_CONFORMANCE
        OAuthConformanceOrigins.install(resource: endpoint, issuer: fixture.issuer)
        #endif

        let registration = try OAuthRegistration(
            id: "conformance-registration", authority: .issuer(fixture.issuer),
            clientID: fixture.clientID, authentication: .clientSecretBasic(Secret(fixture.clientSecret)),
            redirectURI: callback.absoluteString
        )
        let host = FixtureHost(
            endpoint: endpoint, resourceOrigin: resourceOrigin, issuerOrigin: issuerOrigin,
            issuer: fixture.issuer, registeredClient: registration, callback: callback
        )
        let settings = try OAuthProviderSettings(
            endpoint: endpoint, resourceIdentifier: endpoint, profile: profile,
            accountKey: "conformance-local", timeout: .seconds(15)
        )
        let coordinator = try HTTPAuthorizationCoordinator.oauth(
            settings: settings, authoritySelector: host, browser: host, subjectPolicy: .acceptUnverified
        )
        var options = HTTPClientOptions(timeout: .seconds(5), legacyVersion: legacy)
        options.authorizationCoordinator = coordinator
        options.authorizationProfile = profile
        do {
            try await connectAndCall(url, options: options, coordinator: coordinator)
        } catch {
            await coordinator.close()
            throw error
        }
        await coordinator.close()
    }

    private static func connectAndCall(
        _ url: URL, options: HTTPClientOptions, coordinator: HTTPAuthorizationCoordinator
    ) async throws {
        let failure: HTTPAuthorizationFailure
        do {
            let anonymous = try await Client.connect(http: .init(url), options: options)
            await anonymous.close()
            throw AdapterFailure.unexpectedAnonymousSuccess
        } catch let challenge as HTTPAuthorizationFailure where challenge.status == 401 {
            failure = challenge
        } catch let failure as AdapterFailure {
            throw failure
        } catch {
            throw AdapterFailure.unexpectedChallenge
        }
        do {
            _ = try await coordinator.authorize(
                failure, selector: nil, action: .authorize(scopes: nil), deadline: .now + .seconds(15)
            )
        } catch {
            throw AdapterFailure.authorizationFailure
        }

        let client: Client
        do {
            client = try await Client.connect(http: .init(url), options: options)
        } catch {
            throw AdapterFailure.authenticatedConnectFailure
        }
        do {
            let env = ProcessInfo.processInfo.environment
            let expected = env["MCP_CONFORMANCE_PROTOCOL_VERSION"] ?? ""
            try reportNegotiation(scenario: env["MCP_CONFORMANCE_SCENARIO"] ?? "", requested: expected, client: client)
            guard client.protocolVersion.rawValue == expected else { throw AdapterFailure.unsupportedRevision }
            try await invokeFixtureTool(client)
        } catch {
            await client.close()
            throw error
        }
        await client.close()
    }

    private static func invokeFixtureTool(_ client: Client) async throws {
        let names: [String]
        do {
            names = try await client.listTools().value.items.map(\.name)
        } catch {
            throw AdapterFailure.listFailure
        }
        guard names.contains("test-tool") else { throw AdapterFailure.unexpectedToolList }
        let expectedContent: Bool
        do {
            let result = try await client.callTool("test-tool").value
            expectedContent = !result.isError && result.content == [.text("test")]
        } catch {
            throw AdapterFailure.toolCallFailure
        }
        guard expectedContent else { throw AdapterFailure.unexpectedToolResult }
    }
}
