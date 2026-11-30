import Dispatch
import Foundation
import LimbClient
import LimbCore
import LimbHTTPClient
import Synchronization
import Testing

private final class CancellationHookLatch: Sendable {
    private struct State {
        var initialCalls = 0
        var initial: CheckedContinuation<Void, Never>?
        var cancelled = false
        var cancellationReturned = false
        var invalidateReturned = false
        var released = false
    }

    private let state = Mutex(State())
    private let permitCancellationReturn = DispatchSemaphore(value: 0)

    var initialWaiting: Bool { state.withLock { $0.initial != nil } }
    var initialCalls: Int { state.withLock { $0.initialCalls } }
    var cancellationEntered: Bool { state.withLock { $0.cancelled } }
    var cancellationReturned: Bool { state.withLock { $0.cancellationReturned } }
    var invalidateReturned: Bool { state.withLock { $0.invalidateReturned } }

    func holdInitial() async {
        await withCheckedContinuation { continuation in
            let released = state.withLock { state in
                state.initialCalls += 1
                if state.released { return true }
                state.initial = continuation
                return false
            }
            if released { continuation.resume() }
        }
    }

    func holdCancellation() {
        state.withLock { $0.cancelled = true }
        if permitCancellationReturn.wait(timeout: .now() + .seconds(20)) == .timedOut {
            Issue.record("The test did not release the cancellation hook")
        }
        state.withLock { $0.cancellationReturned = true }
    }

    func markInvalidateReturned() {
        state.withLock { $0.invalidateReturned = true }
    }

    func release() {
        let continuation = state.withLock { state in
            state.released = true
            let continuation = state.initial
            state.initial = nil
            return continuation
        }
        permitCancellationReturn.signal()
        continuation?.resume()
    }
}

private struct CancellationHookProvider: HTTPAuthorizationProvider {
    let latch: CancellationHookLatch

    func initialCredential(for request: CredentialRequest) async throws -> BearerCredential? {
        await withTaskCancellationHandler {
            await latch.holdInitial()
        } onCancel: {
            latch.holdCancellation()
        }
        return try BearerCredential("retired-fixture-credential")
    }

    func recover(
        _ context: AuthorizationRecoveryContext, action: AuthorizationAction,
        deadline: ContinuousClock.Instant
    ) async throws -> AuthorizationCandidate {
        throw HTTPFixtureError("Unexpected recovery")
    }

    func close() async {}
}

@Suite(.timeLimit(.minutes(1)))
struct HTTPAuthorizationInvalidationCancellationContractTests {
    @Test func invalidateAndNewSendProgressWhileProviderCancellationHookIsBlocked() async throws {
        try await withRawPeer(route: { request, _ in .fixed(request.result(modernDiscovery)) }) { peer, url in
            let latch = CancellationHookLatch()
            let coordinator = try HTTPAuthorizationCoordinator(
                binding: .init(
                    endpoint: url.absoluteString, resourceIdentifier: "https://fixture.invalid/mcp", profile: .r2026_07_28
                ),
                provider: CancellationHookProvider(latch: latch), timeout: .seconds(10)
            )
            var configuration = HTTPClientOptions(timeout: .seconds(8))
            configuration.authorizationCoordinator = coordinator
            configuration.authorizationProfile = .r2026_07_28
            let options = configuration
            let oldConnect = Task.detached {
                if let client = try? await Client.connect(http: .init(url), options: options) {
                    await client.close()
                }
            }
            do {
                try await waitForPeer { latch.initialWaiting }
                #expect(peer.posts.isEmpty)
            } catch {
                latch.release()
                await oldConnect.value
                await coordinator.close()
                throw error
            }
            let invalidate = Task.detached {
                await coordinator.invalidate()
                latch.markInvalidateReturned()
            }
            do {
                try await waitForPeer { latch.cancellationEntered }
                try await waitForPeer { latch.invalidateReturned }
                #expect(!latch.cancellationReturned)
                try await withClient(url, options: options) { client in
                    #expect(client.protocolVersion == .v2026_07_28)
                }
                #expect(!latch.cancellationReturned)
                #expect(latch.initialCalls == 1)
                #expect(!peer.posts.isEmpty)
                let anonymousWhileBlocked = peer.posts.allSatisfy { $0.headers["authorization"] == nil }
                #expect(anonymousWhileBlocked)
            } catch {
                latch.release()
                await invalidate.value
                await oldConnect.value
                await coordinator.close()
                throw error
            }
            latch.release()
            await invalidate.value
            await oldConnect.value
            let anonymousAfterRelease = peer.posts.allSatisfy { $0.headers["authorization"] == nil }
            #expect(anonymousAfterRelease)
            await coordinator.close()
        }
    }
}
