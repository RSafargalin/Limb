public import Foundation
public import LimbClient
public import LimbCore
import NIOCore

/// A Streamable HTTP URL, validated when opening the connection.
public struct HTTPServerEndpoint: Sendable {
    public let url: URL

    public init(_ url: URL) {
        self.url = url
    }
}

/// Options for a Streamable HTTP client.
public struct HTTPClientOptions: Sendable {
    public var clientInfo: Implementation
    public var timeout: Duration
    public var maxPending: Int
    public var maxFrameBytes: Int
    public var maxBufferedBytes: Int
    public var inputHandlers: ClientInputHandlers?
    /// Fixed for the lifetime of the client. Requires HTTPS or numeric loopback HTTP.
    public var bearerToken: String?
    public var authorizationCoordinator: HTTPAuthorizationCoordinator?
    public var authorizationProfile: OAuthProfile?
    /// Pin a legacy MCP revision. By default the client uses modern HTTP.
    public var legacyVersion: ProtocolVersion?
    /// Allow a rejected modern discovery probe to fall back to a legacy handshake.
    public var negotiateLegacy = false

    public init(
        clientInfo: Implementation = .init(name: "Limb", version: "0.1.0"),
        timeout: Duration = .seconds(15), maxPending: Int = 128,
        maxFrameBytes: Int = 8 * 1024 * 1024, maxBufferedBytes: Int = 64 * 1024 * 1024,
        inputHandlers: ClientInputHandlers? = nil, bearerToken: String? = nil,
        legacyVersion: ProtocolVersion? = nil
    ) {
        self.init(clientInfo: clientInfo, timeout: timeout, maxPending: maxPending,
                  maxFrameBytes: maxFrameBytes, maxBufferedBytes: maxBufferedBytes,
                  inputHandlers: inputHandlers, bearerToken: bearerToken, legacyVersion: legacyVersion,
                  authorizationCoordinator: nil, authorizationProfile: nil)
    }

    public init(
        clientInfo: Implementation = .init(name: "Limb", version: "0.1.0"),
        timeout: Duration = .seconds(15), maxPending: Int = 128,
        maxFrameBytes: Int = 8 * 1024 * 1024, maxBufferedBytes: Int = 64 * 1024 * 1024,
        inputHandlers: ClientInputHandlers? = nil, bearerToken: String? = nil,
        legacyVersion: ProtocolVersion? = nil,
        authorizationCoordinator: HTTPAuthorizationCoordinator?, authorizationProfile: OAuthProfile? = nil
    ) {
        self.clientInfo = clientInfo
        self.timeout = timeout
        self.maxPending = maxPending
        self.maxFrameBytes = maxFrameBytes
        self.maxBufferedBytes = maxBufferedBytes
        self.inputHandlers = inputHandlers
        self.bearerToken = bearerToken
        self.authorizationCoordinator = authorizationCoordinator
        self.authorizationProfile = authorizationProfile
        self.legacyVersion = legacyVersion
    }
}

public enum HTTPClientConnectionError: Error, Sendable, Equatable {
    case invalidEndpoint
    case invalidOptions
    case unsupportedVersions([String])
    case invalidDiscovery
}

extension Client {
    /// Connect to a modern Streamable HTTP peer or use the explicitly selected legacy revision.
    public static func connect(http endpoint: HTTPServerEndpoint, options: HTTPClientOptions = .init()) async throws -> Client {
        try await connectHTTP(endpoint, options: options)
    }

    static func connectHTTP(
        _ endpoint: HTTPServerEndpoint, options: HTTPClientOptions,
        http1ConnectionInitializer: (@Sendable (any Channel) -> EventLoopFuture<Void>)? = nil
    ) async throws -> Client {
        let deadline = ContinuousClock.now + min(max(options.timeout, .zero), .seconds(Int32.max))
        let configuration = try HTTPClientConfiguration(endpoint: endpoint, options: options)
        if options.legacyVersion != nil {
            return try await connectLegacyHTTP(
                configuration, timeout: options.timeout, deadline: deadline,
                http1ConnectionInitializer: http1ConnectionInitializer)
        }
        let transport = HTTPClientTransport(
            configuration: configuration, http1ConnectionInitializer: http1ConnectionInitializer)
        do {
            let discovery = try await withThrowingTaskGroup(of: HTTPDiscovery?.self) { group in
                group.addTask {
                    try await configuration.discover(
                        in: transport.pool, until: deadline, allowingLegacy: options.negotiateLegacy)
                }
                group.addTask {
                    try await ContinuousClock().sleep(until: deadline)
                    throw ClientError.timedOut(.unknown)
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            guard !Task.isCancelled else { throw ClientError.cancelled(.unknown) }
            guard ContinuousClock.now < deadline else { throw ClientError.timedOut(.unknown) }
            guard let discovery else {
                if configuration.authorizationCoordinator != nil { throw HTTPAuthorizationError.profileMismatch }
                await transport.close()
                return try await connectLegacyHTTP(
                    configuration, timeout: options.timeout, deadline: deadline,
                    http1ConnectionInitializer: http1ConnectionInitializer)
            }
            return Client(
                transport: transport, profile: .r2026_07_28, routing: .isolatedExchanges,
                maxPending: options.maxPending, serverInfo: discovery.info,
                serverCapabilities: discovery.capabilities, inputHandlers: options.inputHandlers,
                serverIdentity: configuration.serverIdentity, httpToolFilter: HTTPToolCatalog.filter)
        } catch {
            await transport.close()
            if Task.isCancelled { throw ClientError.cancelled(.unknown) }
            if ContinuousClock.now >= deadline { throw ClientError.timedOut(.unknown) }
            throw error
        }
    }
}

struct HTTPDiscovery: Sendable {
    let info: Implementation?
    let capabilities: JSONObject

    init(_ body: JSONValue) throws(HTTPClientConnectionError) {
        guard body["resultType"] == "complete", let entries = body["supportedVersions"]?.arrayValue,
              !entries.isEmpty, let capabilities = body["capabilities"]?.objectValue,
              let ttl = body["ttlMs"]?.numberValue, ttl.isInteger,
              body["cacheScope"] == "public" || body["cacheScope"] == "private" else {
            throw .invalidDiscovery
        }
        var versions: [String] = []
        for entry in entries {
            guard let version = entry.stringValue, !version.isEmpty else { throw .invalidDiscovery }
            versions.append(version)
        }
        if let metadata = body["_meta"], metadata.objectValue == nil { throw .invalidDiscovery }
        if let identity = body["_meta"]?[MetaKey.serverInfo] {
            guard identity["name"]?.stringValue != nil, identity["version"]?.stringValue != nil else {
                throw .invalidDiscovery
            }
            for key in ["title", "description", "websiteUrl"] {
                if let value = identity[key], value.stringValue == nil { throw .invalidDiscovery }
            }
            var info = Implementation(lenient: identity)
            if let icons = identity["icons"] {
                guard let entries = icons.arrayValue else { throw .invalidDiscovery }
                do { info.icons = try entries.map { try Icon(wire: $0) } }
                catch { throw .invalidDiscovery }
            }
            self.info = info
        } else {
            info = nil
        }
        guard versions.contains(ProtocolVersion.v2026_07_28.rawValue) else { throw .unsupportedVersions(versions) }
        self.capabilities = capabilities
    }
}
