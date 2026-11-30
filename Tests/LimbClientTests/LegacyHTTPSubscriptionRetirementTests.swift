@testable import LimbClient
import LimbCore
import Synchronization
import Testing

private actor RetirementTransport: ClientLegacySubscriptionTransport {
    private struct Background {
        let owner: UInt64
        let target: ClientTransportTarget
    }

    private struct PendingUnsubscribe {
        let request: ClientRequest
        let receive: ClientEventReceiver
        let sent: CheckedContinuation<Void, Never>
    }

    private let heldSubscribePayloadStarted: Bool?
    private var heldSubscribe: CheckedContinuation<Void, Never>?
    private var attachments: [Background] = []
    private var pendingUnsubscribe: PendingUnsubscribe?
    private var holdBackgroundClose = false
    private var backgroundClosers: [CheckedContinuation<Void, Never>] = []
    private(set) var requests: [ClientRequest] = []

    init(heldSubscribePayloadStarted: Bool? = nil) {
        self.heldSubscribePayloadStarted = heldSubscribePayloadStarted
    }

    func attachSubscriptionBackground(
        owner: UInt64, target: ClientTransportTarget, until: ContinuousClock.Instant
    ) async throws {
        attachments.append(Background(owner: owner, target: target))
    }

    func closeSubscriptionBackground(owner: UInt64) async {
        guard holdBackgroundClose else { return }
        await withCheckedContinuation { backgroundClosers.append($0) }
    }

    func holdBackgroundRetirement() { holdBackgroundClose = true }

    func awaitBackgroundRetirement() async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while backgroundClosers.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(!backgroundClosers.isEmpty)
    }

    func releaseBackgroundRetirement() {
        holdBackgroundClose = false
        for closer in backgroundClosers { closer.resume() }
        backgroundClosers.removeAll()
    }

    nonisolated func reserveSubscriptionRecord(_ bytes: Int) -> (any Sendable)? { bytes }

    func send(
        _ request: ClientRequest, submission: ClientSubmission, receive: @escaping ClientEventReceiver
    ) async {
        guard submission.claim(onCancel: { _ in }) else {
            Issue.record("Registration request could not be claimed")
            return
        }
        if request.method == "resources/subscribe", let payloadStarted = heldSubscribePayloadStarted {
            if payloadStarted, !submission.beginPayload() {
                Issue.record("Registration payload could not start")
                return
            }
            requests.append(request)
            await withCheckedContinuation { heldSubscribe = $0 }
            return
        }
        guard submission.beginPayload() else {
            Issue.record("Registration payload could not start")
            return
        }
        requests.append(request)
        if request.method == "resources/unsubscribe" {
            await withCheckedContinuation { sent in
                pendingUnsubscribe = PendingUnsubscribe(request: request, receive: receive, sent: sent)
            }
        } else {
            await receive(.response(source: .exchange(request.id), id: request.id, result: .success([:])))
        }
    }

    func close() async {
        releaseBackgroundRetirement()
        let held = heldSubscribe
        heldSubscribe = nil
        held?.resume()
        let pending = pendingUnsubscribe
        pendingUnsubscribe = nil
        pending?.sent.resume()
    }

    func awaitAttachment(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while attachments.count < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(attachments.count == count)
    }

    func markReady(attachment index: Int) async throws {
        let attachment = try #require(attachments.dropFirst(index).first)
        await attachment.target.readyBackgroundSubscriptions([attachment.owner], nil)
    }

    func finishBackground(attachment index: Int, error: any Error) async throws {
        let attachment = try #require(attachments.dropFirst(index).first)
        await attachment.target.finishBackgroundSubscriptions([attachment.owner], error, error)
    }

    func awaitHeldSubscribe() async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while heldSubscribe == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(heldSubscribe != nil)
    }

    func expireSession(attachment index: Int) async throws {
        let attachment = try #require(attachments.dropFirst(index).first)
        await attachment.target.receive(.legacyBackgroundSessionExpired)
    }

    func awaitUnsubscribe() async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while pendingUnsubscribe == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(pendingUnsubscribe != nil)
    }

    func acknowledgeUnsubscribe() async throws {
        let pending = try #require(pendingUnsubscribe)
        pendingUnsubscribe = nil
        let id = pending.request.id
        await pending.receive(.response(source: .exchange(id), id: id, result: .success([:])))
        pending.sent.resume()
    }
}

private final class OpeningCompletion: Sendable {
    let returned = Mutex(false)
}

@Suite(.timeLimit(.minutes(1)))
struct LegacyHTTPSubscriptionRetirementTests {
    @Test func lastProvisionalOwnerAwaitsUnsubscribeWhenCanceledBeforeReadiness() async throws {
        let transport = RetirementTransport()
        let client = Client(
            transport: transport, profile: .r2025_11_25, routing: .legacySession, maxPending: 4,
            serverCapabilities: ["resources": ["subscribe": true]]
        )
        defer { Task { await client.close() } }
        let uri = "file:///shared"
        let filter = ClientSubscriptionFilter(resourceSubscriptions: [uri])
        let first = Task { try await client.subscribe(filter: filter, timeout: .seconds(5)) }
        defer { first.cancel() }
        try await transport.awaitAttachment(1)
        try await transport.markReady(attachment: 0)
        let confirmed = try await first.value
        #expect(confirmed.confirmedFilter == filter)

        let completion = OpeningCompletion()
        let second = Task {
            defer { completion.returned.withLock { $0 = true } }
            do {
                let handle = try await client.subscribe(filter: filter, timeout: .seconds(5))
                await handle.cancel()
                return false
            } catch is CancellationError {
                return true
            } catch ClientError.cancelled {
                return true
            }
        }
        defer { second.cancel() }
        try await transport.awaitAttachment(2)
        await confirmed.cancel()
        let beforeLastRelease = await transport.requests
        #expect(beforeLastRelease.map(\.method) == ["resources/subscribe"])

        second.cancel()
        try await transport.awaitUnsubscribe()
        let whileUnsubscribePending = await transport.requests
        #expect(whileUnsubscribePending.map(\.method) == ["resources/subscribe", "resources/unsubscribe"])
        #expect(whileUnsubscribePending.allSatisfy { $0.params == ["uri": .string(uri)] })

        // Give the cancelled task a bounded opportunity to return while the peer withholds its reply.
        let observationEnd = ContinuousClock.now + .milliseconds(150)
        while !completion.returned.withLock({ $0 }), ContinuousClock.now < observationEnd {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(!completion.returned.withLock { $0 })
        try await transport.acknowledgeUnsubscribe()
        let canceled = try await second.value
        #expect(canceled)

        let retry = Task { try await client.subscribe(filter: filter, timeout: .seconds(5)) }
        defer { retry.cancel() }
        try await transport.awaitAttachment(3)
        try await transport.markReady(attachment: 2)
        let reopened = try await retry.value
        #expect(reopened.confirmedFilter == filter)
        let release = Task { await reopened.cancel() }
        defer { release.cancel() }
        try await transport.awaitUnsubscribe()
        try await transport.acknowledgeUnsubscribe()
        await release.value

        let requests = await transport.requests
        #expect(requests.map(\.method) == [
            "resources/subscribe", "resources/unsubscribe", "resources/subscribe", "resources/unsubscribe",
        ])
        #expect(requests.allSatisfy { $0.params == ["uri": .string(uri)] })
        await client.close()
    }
}

private enum BackgroundRetirementError: Error {
    case streamFailed
    case unexpectedReconnect
}

extension LegacyHTTPSubscriptionRetirementTests {
    @Test func logicalCancellationPreservesPhysicalFailureSelectedDuringRetirement() async throws {
        let transport = RetirementTransport()
        let physical = Client(
            transport: transport, profile: .r2025_11_25, routing: .legacySession, maxPending: 4,
            serverCapabilities: ["tools": ["listChanged": true]]
        )
        let client = try await Client.withSessionRecovery(physical, limit: 4, backoff: .zero) { _ in
            Issue.record("A terminal subscription stream failure must not reconnect the session")
            throw BackgroundRetirementError.unexpectedReconnect
        }
        defer {
            Task {
                await transport.releaseBackgroundRetirement()
                await client.close()
            }
        }
        let opening = Task {
            try await client.subscribe(filter: .init(toolsListChanged: true), timeout: .seconds(5))
        }
        defer { opening.cancel() }
        try await transport.awaitAttachment(1)
        try await transport.markReady(attachment: 0)
        let handle = try await opening.value
        #expect(handle.confirmedFilter == .init(toolsListChanged: true))

        await transport.holdBackgroundRetirement()
        let failure = Task {
            try await transport.finishBackground(attachment: 0, error: BackgroundRetirementError.streamFailed)
        }
        defer { failure.cancel() }
        try await transport.awaitBackgroundRetirement()
        let cancellation = OpeningCompletion()
        let cancel = Task {
            defer { cancellation.returned.withLock { $0 = true } }
            await handle.cancel()
        }
        defer { cancel.cancel() }

        // A correct cancel can wait for physical cleanup. Keep the gate held long enough
        // for a cancel that replaces the selected failure to do so before cleanup resumes.
        let observationEnd = ContinuousClock.now + .milliseconds(150)
        while !cancellation.returned.withLock({ $0 }), ContinuousClock.now < observationEnd {
            try await Task.sleep(for: .milliseconds(1))
        }
        await transport.releaseBackgroundRetirement()
        try await failure.value
        await cancel.value

        var iterator = handle.makeAsyncIterator()
        await #expect(throws: BackgroundRetirementError.streamFailed) { try await iterator.next() }
        #expect(try await iterator.next() == nil)
        await client.close()
    }
}

extension LegacyHTTPSubscriptionRetirementTests {
    @Test(arguments: [false, true])
    func trustedSessionExpiryClassifiesSubscribeByPayloadStart(_ payloadStarted: Bool) async throws {
        let transport = RetirementTransport(heldSubscribePayloadStarted: payloadStarted)
        let client = Client(
            transport: transport, profile: .r2025_11_25, routing: .legacySession, maxPending: 4,
            serverCapabilities: ["resources": ["subscribe": true]]
        )
        defer { Task { await client.close() } }
        let opening = Task {
            try await client.subscribe(
                filter: .init(resourceSubscriptions: ["file:///held"]), timeout: .seconds(5)
            )
        }
        defer { opening.cancel() }
        try await transport.awaitAttachment(1)
        try await transport.markReady(attachment: 0)
        try await transport.awaitHeldSubscribe()
        try await transport.expireSession(attachment: 0)

        let expected: ClientError = payloadStarted ? .connectionLost(.unknown) : .connectionLost(.notSent)
        await #expect(throws: expected) { try await opening.value }
        let requests = await transport.requests
        #expect(requests.map(\.method) == ["resources/subscribe"])
        await client.close()
    }
}
