import LimbCore
@testable import LimbHTTPServer
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

@Suite(.timeLimit(.minutes(1)))
struct HTTPModernPostIsolationTests {
    @Test(arguments: [nil, "2025-11-25"] as [String?])
    func overloadedModernPostLeavesExpiredLegacySessionForMatchingLookup(_ headerVersion: String?) async throws {
        let core = legacyServer(dual: true)
        let version = ProtocolVersion.v2025_11_25
        let limits = HTTPServerLimits(maxActiveRequests: 1, legacySessionIdleTimeout: .seconds(2))
        let configuration = HTTPServerConfiguration(limits: limits, enableLegacyPostSSE: true)
        let resources = HTTPResources(
            limits: limits, legacyVersions: [version], enableLegacyPostSSE: true, enableLegacyBackgroundSSE: false
        )
        let registry = try #require(resources.legacy)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { group.shutdownGracefully { _ in } }
        defer {
            resources.stopAdmission()
            registry.stop()
        }

        // Use the HTTP exchange pipeline without starting the listener's idle-session sweeper.
        let listener = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let headerGate = HTTPHeaderGate(limits: limits)
                    try channel.pipeline.syncOperations.addHandlers(
                        HTTPResponseEncoder(), headerGate, ByteToMessageHandler(HTTPRequestDecoder()),
                        HTTPExchangeHandler(
                            server: core, configuration: configuration, resources: resources,
                            acceptedAt: .now(), headerGate: headerGate
                        )
                    )
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        defer { listener.close(promise: nil) }
        let port = try #require(listener.localAddress?.port.flatMap(UInt16.init(exactly:)))
        let session = try await readySession(port)
        let owner = try registry.lookup(session, version: version.rawValue).get()
        try #require(owner.isLive)

        // Let the monotonic idle deadline pass while keeping the registry entry in place.
        try await ContinuousClock().sleep(for: .seconds(2))
        try #require(owner.isLive)

        let lease = try #require(resources.admit(allowControlReserve: false))
        defer { withExtendedLifetime(lease) {} }
        let modern = MCPPost(method: "server/discover")
        let response = try await legacyExchange(port, modern.body, session: session, version: headerVersion)
        #expect(response.status == 503)
        #expect(owner.isLive, "The modern POST retired the legacy owner")

        switch registry.lookup(session, version: version.rawValue) {
        case .success:
            Issue.record("A matching legacy lookup acquired the expired session")
        case .failure(let error):
            #expect(error.status == .notFound)
        }
        #expect(!owner.isLive)
    }
}
