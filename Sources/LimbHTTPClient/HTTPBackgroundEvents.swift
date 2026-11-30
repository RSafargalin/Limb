public import LimbClient
public import LimbCore
import Synchronization

/// An application notification received on a standalone HTTP event stream.
public struct HTTPBackgroundEvent: Sendable, Equatable {
    public let method: String
    public let params: JSONObject
}

public enum HTTPBackgroundEventsError: Error, Sendable, Equatable {
    case unsupportedTransport
    case invalidBufferSize
    case alreadyListening
    case alreadyIterating
    case unavailable
    case rejected(status: Int)
    case authorization(status: Int, challenges: [String])
    case protocolViolation
    case connectionLost
    case sessionExpired
    case timedOut
    case bufferOverflow
}

enum HTTPBackgroundReverseConflict: Error {
    case reusedRequestID
}

/// A standalone event stream for the current MCP 2025-11-25 HTTP session.
/// Make one iterator. Cancel the stream if you stop iterating and retain the handle.
public final class HTTPBackgroundEvents: AsyncSequence, Sendable {
    public typealias Element = HTTPBackgroundEvent

    public struct AsyncIterator: AsyncIteratorProtocol {
        private let handle: HTTPBackgroundEvents
        private var iterator: HTTPBackgroundStream.Iterator?
        private var duplicate: Bool

        fileprivate init(_ handle: HTTPBackgroundEvents, admitted: Bool) {
            self.handle = handle
            self.iterator = admitted ? handle.stream.makeAsyncIterator() : nil
            self.duplicate = !admitted
        }

        public mutating func next() async throws -> Element? {
            try await next(isolation: nil)
        }

        public mutating func next(isolation actor: isolated (any Actor)?) async throws -> Element? {
            if duplicate {
                duplicate = false
                try Task.checkCancellation()
                throw HTTPBackgroundEventsError.alreadyIterating
            }
            guard var active = iterator else { return nil }
            let handle = self.handle
            do {
                try Task.checkCancellation()
                let entry = try await withTaskCancellationHandler {
                    try await active.next(isolation: actor)
                } onCancel: {
                    Task { await handle.cancel() }
                }
                try Task.checkCancellation()
                if let entry {
                    iterator = active
                    return entry.event
                }
                iterator = nil
                await handle.waitForRetirement()
                try Task.checkCancellation()
                return nil
            } catch {
                iterator = nil
                if Task.isCancelled {
                    await handle.cancel()
                    throw CancellationError()
                }
                // The receiver already closed admission for this conflicting request.
                // Return its failure while callback and connection cleanup proceeds.
                if error is HTTPBackgroundReverseConflict { throw HTTPBackgroundEventsError.protocolViolation }
                await handle.waitForRetirement()
                try Task.checkCancellation()
                throw error
            }
        }
    }

    private let owner: Client
    private let transport: LegacyHTTPClientTransport
    private let token: HTTPBackgroundToken
    private let stream: HTTPBackgroundStream
    private let iterated = Mutex(false)

    init(
        owner: Client, transport: LegacyHTTPClientTransport, token: HTTPBackgroundToken, stream: HTTPBackgroundStream
    ) {
        self.owner = owner
        self.transport = transport
        self.token = token
        self.stream = stream
    }

    public func makeAsyncIterator() -> AsyncIterator {
        let admitted = iterated.withLock { iterated in
            guard !iterated else { return false }
            iterated = true
            return true
        }
        return AsyncIterator(self, admitted: admitted)
    }

    public func cancel() async {
        await transport.stopBackground(token)
    }

    private func waitForRetirement() async {
        await transport.waitForBackground(token)
    }

    deinit {
        Task { [transport, token] in await transport.stopBackground(token) }
    }
}

extension Client {
    /// Reserve the current legacy HTTP session's standalone notification stream.
    public nonisolated func backgroundEvents(bufferSize: Int = 32) async throws -> HTTPBackgroundEvents {
        try await reserveBackgroundEvents(bufferSize: bufferSize, readyBy: nil)
    }

    /// Reserve the standalone stream and await this listener's initial validated SSE response head.
    package nonisolated func backgroundEvents(
        readyBy deadline: ContinuousClock.Instant, bufferSize: Int = 32
    ) async throws -> HTTPBackgroundEvents {
        try await reserveBackgroundEvents(bufferSize: bufferSize, readyBy: deadline)
    }

    private nonisolated func reserveBackgroundEvents(
        bufferSize: Int, readyBy deadline: ContinuousClock.Instant?
    ) async throws -> HTTPBackgroundEvents {
        try Task.checkCancellation()
        guard (1...128).contains(bufferSize) else { throw HTTPBackgroundEventsError.invalidBufferSize }
        let target: ClientTransportTarget?
        do { target = try await legacyBackgroundTransport() }
        catch {
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()
        guard let target, let transport = target.transport as? LegacyHTTPClientTransport else {
            throw HTTPBackgroundEventsError.unsupportedTransport
        }
        if let deadline {
            return try await transport.openBackground(
                owner: self, target: target, bufferSize: bufferSize, readyBy: deadline)
        }
        return try await transport.openBackground(owner: self, target: target, bufferSize: bufferSize)
    }
}

/// Retains the frame reservation while the decoded notification is in the queue.
struct HTTPBackgroundEntry: Sendable {
    let event: HTTPBackgroundEvent
    let reservation: SSEFrameReservation
}

typealias HTTPBackgroundStream = AsyncThrowingStream<HTTPBackgroundEntry, any Error>

/// Identifies the listener without retaining its stream or buffered events.
final class HTTPBackgroundToken: Sendable {}
