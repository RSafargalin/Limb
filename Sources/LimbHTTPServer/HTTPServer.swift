public import LimbServer
import LimbCore
import NIOCore
import NIOHTTP1
import NIOPosix
import Synchronization

/// Bounds the network work and buffering of a loopback HTTP server.
public struct HTTPServerLimits: Sendable {
    public var maxConnections: Int
    public var maxActiveRequests: Int
    public var maxHeaderBytes: Int
    public var maxHeaderCount: Int
    public var maxBodyBytes: Int
    public var maxBufferedBodyBytes: Int
    public var headerReadTimeout: Duration
    public var bodyReadTimeout: Duration
    public var responseWriteTimeout: Duration
    public var requestTimeout: Duration
    public var shutdownTimeout: Duration
    /// Bytes in one complete SSE event, including the SSE framing.
    public var maxSSEEventBytes: Int
    /// Per-stream limit on SSE bytes waiting for NIO write completion.
    public var maxQueuedSSEBytes: Int
    /// Listener-wide limit on SSE bytes waiting for NIO write completion.
    public var maxBufferedSSEBytes: Int
    /// Listener-wide count shared by modern subscriptions and legacy GET streams.
    public var maxSubscriptions: Int
    /// Time from admission until a modern subscription starts completing or a legacy GET stream closes.
    public var subscriptionLifetime: Duration

    /// Number of tentative and published legacy HTTP sessions.
    public var maxLegacySessions: Int
    /// Idle time allowed between accepted exchanges in a legacy session.
    public var legacySessionIdleTimeout: Duration
    /// Number of distinct JSON-RPC request IDs retained in one legacy session.
    public var maxLegacyRequestIDsPerSession: Int
    /// Listener-wide byte limit for retained legacy request IDs.
    public var maxBufferedLegacyRequestIDBytes: Int

    /// Number of replay streams with live or retained state across the listener.
    public var maxLegacyReplayStreams: Int = 128
    public var maxLegacyReplayStreamsPerSession: Int = 32
    /// Maximum number of frames retained in one replay window.
    public var maxLegacyReplayFramesPerStream: Int = 256
    public var maxLegacyReplayBytesPerStream: Int = 2_097_152
    public var maxLegacyReplayBytesPerSession: Int = 4_194_304
    /// Listener-wide replay storage, including retained outbound chunks.
    public var maxBufferedLegacyReplayBytes: Int = 16_777_216
    /// How long a completed stream remains eligible for resume.
    public var legacyReplayRetention: Duration = .seconds(60)
    public var maxLegacyEventIDBytes: Int = 256

    fileprivate var isReplayValid: Bool {
        let writeLimit = min(maxQueuedSSEBytes, maxBufferedSSEBytes)
        guard let required = LegacyReplayFootprint.initialBytes(
            maximumEventBytes: maxSSEEventBytes, maximumWriteBytes: writeLimit)
        else { return false }
        return maxLegacyReplayStreams > 0 && maxLegacyReplayStreamsPerSession > 0
            && maxLegacyReplayFramesPerStream > 0 && legacyReplayRetention > .zero
            && maxLegacyEventIDBytes >= LegacyReplayStream.maximumCursorBytes
            && maxLegacyReplayBytesPerStream >= required
            && maxLegacyReplayBytesPerSession >= maxLegacyReplayBytesPerStream
            && maxBufferedLegacyReplayBytes >= maxLegacyReplayBytesPerSession
    }

    public init(
        maxConnections: Int = 128, maxActiveRequests: Int = 64,
        maxHeaderBytes: Int = 16384, maxHeaderCount: Int = 100,
        maxBodyBytes: Int = 1048576, maxBufferedBodyBytes: Int = 8388608,
        headerReadTimeout: Duration = .seconds(10), bodyReadTimeout: Duration = .seconds(30),
        responseWriteTimeout: Duration = .seconds(30), requestTimeout: Duration = .seconds(60),
        shutdownTimeout: Duration = .seconds(5),
        maxSSEEventBytes: Int = 1_048_576, maxQueuedSSEBytes: Int = 2_097_152,
        maxBufferedSSEBytes: Int = 8_388_608, maxSubscriptions: Int = 32,
        subscriptionLifetime: Duration = .seconds(300),
        maxLegacySessions: Int = 64, legacySessionIdleTimeout: Duration = .seconds(300),
        maxLegacyRequestIDsPerSession: Int = 4096, maxBufferedLegacyRequestIDBytes: Int = 1_048_576
    ) {
        self.maxConnections = maxConnections
        self.maxActiveRequests = maxActiveRequests
        self.maxHeaderBytes = maxHeaderBytes
        self.maxHeaderCount = maxHeaderCount
        self.maxBodyBytes = maxBodyBytes
        self.maxBufferedBodyBytes = maxBufferedBodyBytes
        self.headerReadTimeout = headerReadTimeout
        self.bodyReadTimeout = bodyReadTimeout
        self.responseWriteTimeout = responseWriteTimeout
        self.requestTimeout = requestTimeout
        self.shutdownTimeout = shutdownTimeout
        self.maxSSEEventBytes = maxSSEEventBytes
        self.maxQueuedSSEBytes = maxQueuedSSEBytes
        self.maxBufferedSSEBytes = maxBufferedSSEBytes
        self.maxSubscriptions = maxSubscriptions
        self.subscriptionLifetime = subscriptionLifetime
        self.maxLegacySessions = maxLegacySessions
        self.legacySessionIdleTimeout = legacySessionIdleTimeout
        self.maxLegacyRequestIDsPerSession = maxLegacyRequestIDsPerSession
        self.maxBufferedLegacyRequestIDBytes = maxBufferedLegacyRequestIDBytes
    }

    fileprivate var isValid: Bool {
        [
            maxConnections, maxActiveRequests, maxHeaderBytes, maxHeaderCount, maxBodyBytes, maxBufferedBodyBytes,
            maxSSEEventBytes, maxQueuedSSEBytes, maxBufferedSSEBytes, maxSubscriptions,
            maxLegacySessions, maxLegacyRequestIDsPerSession, maxBufferedLegacyRequestIDBytes,
        ].allSatisfy { $0 > 0 }
            && [headerReadTimeout, bodyReadTimeout, responseWriteTimeout, requestTimeout, shutdownTimeout, subscriptionLifetime, legacySessionIdleTimeout]
            .allSatisfy { $0 > .zero }
    }
}

/// Configures the exact endpoint path and allowed Origin header values.
public struct HTTPServerConfiguration: Sendable {
    public var path: String
    public var allowedOrigins: Set<String>
    public var limits: HTTPServerLimits
    public var authorization: ResourceAuthorizationConfiguration? = nil
    /// Streams request-local progress, logs and the final reply for MCP 2025-11-25 POST requests.
    public var enableLegacyPostSSE: Bool
    /// Opens a separate GET event stream for unsolicited messages in MCP 2025-11-25 sessions.
    public var enableLegacyBackgroundSSE: Bool = false
    /// Enables resumable event IDs on legacy SSE streams that are already enabled.
    public var enableLegacyReplay: Bool = false

    public init(path: String, allowedOrigins: Set<String>, limits: HTTPServerLimits) {
        self.init(path: path, allowedOrigins: allowedOrigins, limits: limits, enableLegacyPostSSE: false)
    }

    public init(
        path: String = "/mcp", allowedOrigins: Set<String> = [], limits: HTTPServerLimits = .init(),
        enableLegacyPostSSE: Bool = false
    ) {
        self.path = path
        self.allowedOrigins = allowedOrigins
        self.limits = limits
        self.enableLegacyPostSSE = enableLegacyPostSSE
    }
}

/// A single-use IPv4 loopback listener for MCP Streamable HTTP.
public final class HTTPServer: Sendable {
    private let listener: HTTPListener

    public init(server: Server, configuration: HTTPServerConfiguration = .init()) throws {
        guard HTTPRequestTarget.validEndpoint(configuration.path), configuration.limits.isValid,
            !configuration.enableLegacyReplay || configuration.limits.isReplayValid,
            !server.configuration.supportedVersions.isEmpty,
            server.configuration.supportedVersions.allSatisfy({ RevisionProfile.profile(for: $0) != nil }),
            configuration.authorization?.isValid(path: configuration.path, versions: server.configuration.supportedVersions) != false
        else { throw HTTPServerFailure.invalidConfiguration }
        listener = HTTPListener(server: server, configuration: configuration)
    }

    /// Binds to 127.0.0.1. Port zero lets the OS select a port.
    public func start(port: UInt16 = 0) async throws -> UInt16 {
        try await listener.start(port: port)
    }

    /// Closes network resources and initiates cancellation of outstanding requests.
    public func stop() async {
        await listener.stop()
    }

    deinit {
        Task { [listener] in await listener.stop() }
    }
}

private enum HTTPServerFailure: Error {
    case invalidConfiguration
    case listenerAlreadyUsed
    case listenerStopped
    case boundPortUnavailable
}

private actor HTTPListener {
    private enum Phase {
        case idle
        case starting
        case running(any Channel, MultiThreadedEventLoopGroup)
        case stopping
        case stopped
    }

    private let server: Server
    private let configuration: HTTPServerConfiguration
    private let resources: HTTPResources
    private var phase = Phase.idle
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private var legacyExpiryTask: Task<Void, Never>?
    private var stopTimer: Task<Void, Never>?
    private var stopDeadline: ContinuousClock.Instant?
    private var networkStopDeadline: NIODeadline?

    init(server: Server, configuration: HTTPServerConfiguration) {
        self.server = server
        self.configuration = configuration
        resources = HTTPResources(
            limits: configuration.limits,
            legacyVersions: server.configuration.supportedVersions.filter {
                RevisionProfile.profile(for: $0)?.era == .legacy
            },
            enableLegacyPostSSE: configuration.enableLegacyPostSSE,
            enableLegacyBackgroundSSE: configuration.enableLegacyBackgroundSSE,
            enableLegacyReplay: configuration.enableLegacyReplay, authorization: configuration.authorization)
    }

    func start(port: UInt16) async throws -> UInt16 {
        guard case .idle = phase else { throw HTTPServerFailure.listenerAlreadyUsed }
        phase = .starting
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        let channel: any Channel
        do {
            channel = try await ServerBootstrap(group: group)
                .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(.allowRemoteHalfClosure, value: resources.legacy?.allowsStreaming == true)
                .childChannelOption(.maxMessagesPerRead, value: 1)
                .childChannelOption(.recvAllocator, value: FixedSizeRecvByteBufferAllocator(capacity: 16 * 1024))
                .childChannelInitializer { [resources, server, configuration] channel in
                    let acceptedAt = NIODeadline.now()
                    guard resources.track(channel) else {
                        // A failed initializer tells the bootstrap to close the rejected socket.
                        return channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel)
                    }
                    let headerGate = HTTPHeaderGate(limits: configuration.limits)
                    do {
                        try channel.pipeline.syncOperations.addHandler(HTTPResponseEncoder(), name: HTTPExchangeHandler.responseEncoderName)
                        try channel.pipeline.syncOperations.addHandler(headerGate)
                        try channel.pipeline.syncOperations.addHandler(ByteToMessageHandler(HTTPRequestDecoder()))
                        try channel.pipeline.syncOperations.addHandler(HTTPExchangeHandler(
                            server: server, configuration: configuration, resources: resources,
                            acceptedAt: acceptedAt, headerGate: headerGate))
                        return channel.eventLoop.makeSucceededVoidFuture()
                    } catch {
                        return channel.eventLoop.makeFailedFuture(error)
                    }
                }
                .bind(host: "127.0.0.1", port: Int(port)).get()
        } catch {
            if case .starting = phase { beginStop() }
            drainNetwork(listener: nil, group: group)
            await stop()
            throw error
        }
        guard case .starting = phase else {
            // stop() ended admission while bind was in flight. This task owns the bind
            // result and retires the listener before the event loop can shut down.
            drainNetwork(listener: channel, group: group)
            await stop()
            throw HTTPServerFailure.listenerStopped
        }
        phase = .running(channel, group)
        if let legacy = resources.legacy {
            legacyExpiryTask = Task.detached { await legacy.expireWhileRunning() }
        }
        guard let port = channel.localAddress?.port, let assigned = UInt16(exactly: port) else {
            await stop()
            throw HTTPServerFailure.boundPortUnavailable
        }
        return assigned
    }

    func stop() async {
        switch phase {
        case .idle:
            phase = .stopped
            return
        case .stopped: return
        case .starting:
            beginStop()
        case .running(let listener, let group):
            beginStop()
            drainNetwork(listener: listener, group: group)
        case .stopping: break
        }
        guard let stopDeadline, ContinuousClock.now < stopDeadline else { return }
        await withCheckedContinuation { stopWaiters.append($0) }
    }

    private func beginStop() {
        phase = .stopping
        resources.stopAdmission()
        legacyExpiryTask?.cancel()
        legacyExpiryTask = nil
        let timeout = configuration.limits.shutdownTimeout.nioTime
        networkStopDeadline = NIODeadline.now() + timeout
        let deadline = ContinuousClock.now + .nanoseconds(timeout.nanoseconds)
        stopDeadline = deadline
        stopTimer = Task {
            do {
                try await ContinuousClock().sleep(until: deadline)
                resumeStopWaiters()
            } catch {
                // Normal network shutdown finished before the deadline.
            }
        }
    }

    private func drainNetwork(listener: (any Channel)?, group: MultiThreadedEventLoopGroup) {
        let deadline = networkStopDeadline ?? .now()
        Task {
            listener?.close(promise: nil)
            let channels = resources.openChannels
            let forceClose = group.next().scheduleTask(deadline: deadline) {
                for channel in channels { channel.close(promise: nil) }
            }
            for channel in channels {
                channel.pipeline.fireUserInboundEventTriggered(HTTPListenerStopping(deadline: deadline))
            }
            // All accept initializers share the listener's event loop and complete
            // synchronously. Closing the listener ends acceptance, including sockets
            // rejected after admission stops. Close futures run after pipeline removal.
            if let listener { _ = try? await listener.closeFuture.get() }
            for channel in channels { _ = try? await channel.closeFuture.get() }
            forceClose.cancel()
            // A failed bind also schedules pipeline removal on its event loop before
            // publishing its error. Let the already queued cleanup run before shutdown.
            _ = try? await group.next().submit {}.get()
            try? await group.shutdownGracefully()
            finishStop()
        }
    }

    private func finishStop() {
        phase = .stopped
        stopDeadline = nil
        networkStopDeadline = nil
        stopTimer?.cancel()
        stopTimer = nil
        resumeStopWaiters()
    }

    private func resumeStopWaiters() {
        let waiters = stopWaiters
        stopWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

struct HTTPListenerStopping: Sendable {
    let deadline: NIODeadline
}

final class HTTPResources: Sendable {
    private struct State {
        var stopping = false
        var channels: [ObjectIdentifier: any Channel] = [:]
        var active = 0
        var controls = 0
        var buffered = 0
        var bufferedEvents = 0
        var subscriptions = 0
        var pendingReplayBackgroundAdmissions = 0
    }

    private let limits: HTTPServerLimits
    private let state = Mutex(State())

    let legacy: LegacyHTTPRegistry?
    let authorization: ResourceAuthorization?

    init(
        limits: HTTPServerLimits, legacyVersions: [ProtocolVersion] = [], enableLegacyPostSSE: Bool = false,
        enableLegacyBackgroundSSE: Bool = false, enableLegacyReplay: Bool = false,
        authorization: ResourceAuthorizationConfiguration? = nil
    ) {
        self.limits = limits
        self.authorization = authorization.map(ResourceAuthorization.init)
        legacy = legacyVersions.isEmpty ? nil : LegacyHTTPRegistry(
            limits: limits, versions: legacyVersions,
            enablePostSSE: enableLegacyPostSSE, enableBackgroundSSE: enableLegacyBackgroundSSE,
            enableReplay: enableLegacyReplay)
    }

    func track(_ channel: any Channel) -> Bool {
        let id = ObjectIdentifier(channel)
        let tracked = state.withLock { state in
            guard !state.stopping, state.channels.count < limits.maxConnections else { return false }
            state.channels[id] = channel
            return true
        }
        if tracked {
            channel.closeFuture.whenComplete { [self] _ in
                _ = state.withLock { $0.channels.removeValue(forKey: id) }
            }
        }
        return tracked
    }

    func stopAdmission() {
        state.withLock { $0.stopping = true }
        legacy?.stop()
    }

    var isStopping: Bool { state.withLock { $0.stopping } }

    var openChannels: [any Channel] {
        state.withLock { Array($0.channels.values) }
    }

    func admit(allowControlReserve: Bool) -> HTTPRequestLease? {
        state.withLock { state in
            guard !state.stopping else { return nil }
            if state.active < limits.maxActiveRequests {
                state.active += 1
                return HTTPRequestLease(resources: self, controlOnly: false)
            }
            guard allowControlReserve, state.controls < 2 else { return nil }
            state.controls += 1
            return HTTPRequestLease(resources: self, controlOnly: true)
        }
    }

    fileprivate func endRequest(controlOnly: Bool) {
        state.withLock { state in
            if controlOnly { state.controls -= 1 } else { state.active -= 1 }
        }
    }

    func reserveBody(_ bytes: Int) -> Bool {
        state.withLock { state in
            guard !state.stopping, bytes <= limits.maxBufferedBodyBytes - state.buffered else { return false }
            state.buffered += bytes
            return true
        }
    }

    func releaseBody(_ bytes: Int) {
        state.withLock { $0.buffered -= bytes }
    }

    // The reservation survives a disconnected socket until its detached
    // admission job returns. Connection churn cannot queue unbounded jobs.
    func admitReplayBackgroundJob() -> HTTPReplayBackgroundJob? {
        state.withLock { state in
            guard !state.stopping, state.pendingReplayBackgroundAdmissions < limits.maxConnections else { return nil }
            state.pendingReplayBackgroundAdmissions += 1
            return HTTPReplayBackgroundJob(resources: self)
        }
    }

    fileprivate func endReplayBackgroundJob() {
        state.withLock { $0.pendingReplayBackgroundAdmissions -= 1 }
    }

    func admitSubscription() -> Bool {
        state.withLock { state in
            guard !state.stopping, state.subscriptions < limits.maxSubscriptions else { return false }
            state.subscriptions += 1
            return true
        }
    }

    func endSubscription() {
        state.withLock { $0.subscriptions -= 1 }
    }

    /// Adjust both ways so replacement progress keeps its previous reservation until the
    /// new frame fits. Graceful terminal events can still reserve bytes during shutdown.
    func adjustEventBytes(by bytes: Int) -> Bool {
        state.withLock { state in
            guard bytes <= limits.maxBufferedSSEBytes - state.bufferedEvents else { return false }
            state.bufferedEvents += bytes
            return true
        }
    }
}

final class HTTPReplayBackgroundJob: Sendable {
    private let resources: HTTPResources

    fileprivate init(resources: HTTPResources) { self.resources = resources }

    deinit { resources.endReplayBackgroundJob() }
}

/// A request occupies a single listener slot while the socket or a detached SSE exchange owns it.
final class HTTPRequestLease: Sendable {
    private let resources: HTTPResources
    let controlOnly: Bool

    fileprivate init(resources: HTTPResources, controlOnly: Bool) {
        self.resources = resources
        self.controlOnly = controlOnly
    }

    deinit { resources.endRequest(controlOnly: controlOnly) }
}

extension Duration {
    /// NIO represents intervals as signed 64-bit nanoseconds.
    var nioTime: TimeAmount {
        let (seconds, attoseconds) = components
        let (whole, secondsOverflow) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        let (total, fractionOverflow) = whole.addingReportingOverflow(attoseconds / 1_000_000_000)
        return .nanoseconds(secondsOverflow || fractionOverflow ? .max : max(1, total))
    }
}
