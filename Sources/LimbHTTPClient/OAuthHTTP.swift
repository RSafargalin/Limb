import AsyncHTTPClient
import Foundation
import LimbCore
import NIOCore
import NIOHTTP1
import NIOPosix

// These classifications apply only after the coordinator issued a token send permit.
enum OAuthTokenExchangeError: Error {
    case notSent
    case rejected(OAuthError)
}

enum OAuthTime {
    static func check(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw HTTPAuthorizationError.timeout }
    }

    static func transportDeadline(until deadline: ContinuousClock.Instant) throws -> NIODeadline {
        let now = ContinuousClock.now
        guard now < deadline else { throw HTTPAuthorizationError.timeout }
        let remaining = now.duration(to: deadline).components
        return .now() + .nanoseconds(max(1, remaining.seconds * 1_000_000_000 + remaining.attoseconds / 1_000_000_000))
    }
}

struct OAuthFlowAdmission: Sendable {
    let deadline: ContinuousClock.Instant
    let admit: @Sendable (OAuthEndpointPurpose) async throws -> Void
    let resolveCodeExchange: @Sendable () -> Void
}

struct OAuthHTTP: Sendable {
    private let pool = HTTPPool(maxPending: 1)

    func close() async { await pool.beginShutdown().value }

    func metadata(
        _ initial: String, provenance: OAuthDiscoveryProvenance, purpose: OAuthEndpointPurpose,
        expectedAuthority: String?, protocolVersion: String? = nil,
        selector: any OAuthAuthoritySelector, flow: OAuthFlowAdmission
    ) async throws -> JSONObject? {
        guard var location = OAuthNetworkURL(initial) else { throw OAuthError.invalidMetadata }
        var visited: Set<ExactString> = []
        for _ in 0...OAuthLimits.metadataRedirects {
            try OAuthTime.check(flow.deadline)
            guard visited.insert(ExactString(location.url.absoluteString)).inserted else { throw OAuthError.invalidMetadata }
            let trusted: Bool
            do {
                trusted = try await selector.trustDiscovery(
                    destination: location.destination, originalURI: location.original, provenance: provenance,
                    purpose: purpose, expectedAuthority: expectedAuthority, deadline: flow.deadline)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw OAuthError.untrustedDiscovery
            }
            guard trusted else { throw OAuthError.untrustedDiscovery }

            var request = HTTPClientRequest(url: location.url.absoluteString)
            request.headers.add(name: "Accept", value: "application/json")
            if let protocolVersion {
                request.headers.add(name: "MCP-Protocol-Version", value: protocolVersion)
            }
            let deadline = try OAuthTime.transportDeadline(until: flow.deadline)
            try await flow.admit(purpose)
            let response = try await execute(request, deadline: deadline, tokenRequest: false)
            guard HTTPHead.fits(response.headers) else { throw OAuthError.invalidMetadata }
            switch response.status.code {
            case 200:
                return try await readObject(response, malformed: .invalidMetadata)
            case 404, 410:
                return nil
            case 301, 302, 303, 307, 308:
                let redirects = response.headers["Location"]
                guard redirects.count == 1, let redirect = redirects.first,
                      let next = location.redirected(to: redirect)
                else { throw OAuthError.invalidMetadata }
                location = next
            default:
                throw OAuthError.transport
            }
        }
        throw OAuthError.invalidMetadata
    }

    func token(
        endpoint: OAuthNetworkURL, registration: OAuthRegistration, parameters: [(String, String)],
        purpose: OAuthEndpointPurpose, flow: OAuthFlowAdmission
    ) async throws -> (JSONObject, ContinuousClock.Instant) {
        var request = HTTPClientRequest(url: endpoint.url.absoluteString)
        request.method = .POST
        request.headers.add(name: "Accept", value: "application/json")
        request.headers.add(name: "Content-Type", value: "application/x-www-form-urlencoded")
        var fields = parameters
        switch registration.authentication {
        case .none:
            fields.append(("client_id", registration.clientID))
        case .clientSecretBasic(let secret):
            let user = OAuthForm.encode(registration.clientID)
            let password = secret.withValue(OAuthForm.encode)
            let credentials = Base64.encode((user + ":" + password).utf8)
            guard credentials.utf8.count < 32 * 1_024 else { throw OAuthError.invalidRegistration }
            request.headers.add(name: "Authorization", value: "Basic " + credentials)
        case .clientSecretPost(let secret):
            fields.append(("client_id", registration.clientID))
            fields.append(("client_secret", secret.withValue { $0 }))
        }
        let form = OAuthForm.encode(fields)
        guard form.utf8.count <= OAuthLimits.form else { throw OAuthError.invalidTokenResponse }
        request.body = .bytes(ByteBuffer(string: form))

        let deadline = try OAuthTime.transportDeadline(until: flow.deadline)
        let startedAt = ContinuousClock.now
        try await flow.admit(purpose)
        let resolveCodeExchange = purpose == .token ? flow.resolveCodeExchange : nil
        let response: HTTPClientResponse
        do {
            response = try await execute(request, deadline: deadline, tokenRequest: true)
        } catch OAuthTokenExchangeError.notSent {
            resolveCodeExchange?()
            throw OAuthTokenExchangeError.notSent
        }
        guard HTTPHead.fits(response.headers) else {
            resolveCodeExchange?()
            throw OAuthError.invalidTokenResponse
        }
        switch response.status.code {
        case 200:
            let object = try await readObject(response, malformed: .invalidTokenResponse, resolveCodeExchange: resolveCodeExchange)
            return (object, startedAt)
        case 400, 401:
            let object = try await readObject(response, malformed: .invalidTokenResponse, resolveCodeExchange: resolveCodeExchange)
            let tokenFields = ["access_token", "refresh_token", "token_type", "scope", "expires_in", "id_token"]
            guard tokenFields.allSatisfy({ object[$0] == nil }), let name = object["error"]?.stringValue else {
                throw OAuthError.invalidTokenResponse
            }
            switch name {
            case "invalid_grant":
                throw OAuthTokenExchangeError.rejected(.invalidGrant)
            case "invalid_request", "invalid_client", "unauthorized_client", "unsupported_grant_type", "invalid_scope":
                throw OAuthTokenExchangeError.rejected(.tokenRejected)
            default:
                throw OAuthError.invalidTokenResponse
            }
        default:
            resolveCodeExchange?()
            throw OAuthError.invalidTokenResponse
        }
    }

    private func execute(
        _ request: HTTPClientRequest, deadline: NIODeadline, tokenRequest: Bool
    ) async throws -> HTTPClientResponse {
        do {
            return try await pool.client.execute(request, deadline: deadline)
        } catch is CancellationError {
            throw CancellationError()
        } catch where tokenRequest && Self.precedesTransmission(error) {
            throw OAuthTokenExchangeError.notSent
        } catch {
            throw OAuthError.transport
        }
    }

    private static func precedesTransmission(_ error: any Error) -> Bool {
        // AHC's pool and connection establishment errors are emitted before writing a request.
        // A generic deadline, EOF or response timeout cannot establish that no bytes moved.
        if error is NIOConnectionError { return true }
        guard let error = error as? HTTPClientError else { return false }
        return error == .connectTimeout || error == .tlsHandshakeTimeout || error == .getConnectionFromPoolTimeout
    }

    private func readObject(
        _ response: HTTPClientResponse, malformed: OAuthError, resolveCodeExchange: (@Sendable () -> Void)? = nil
    ) async throws -> JSONObject {
        guard case .json = HTTPHead.Media(response.headers) else {
            resolveCodeExchange?()
            throw malformed
        }
        let body: ByteBuffer
        do {
            body = try await response.body.collect(upTo: OAuthLimits.responseBody)
        } catch is CancellationError {
            throw CancellationError()
        } catch is NIOTooManyBytesError {
            resolveCodeExchange?()
            throw malformed
        } catch {
            throw OAuthError.transport
        }
        resolveCodeExchange?()
        let bytes = Array(body.readableBytesView)[...]
        let options = JSONParseOptions(maxDepth: 16, maxNodes: 4_096)
        guard let object = try? JSON.parseStrict(bytes.span, options: options).objectValue else { throw malformed }
        return object
    }
}
