import Dispatch
import LimbCore
import LimbHTTPServer
import LimbServer
import Synchronization
import Testing

private final class AdmissionCancellationGate: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Void, Never>?
        var released = false
    }

    private let state = Mutex(State())
    private let cancellationRelease = DispatchSemaphore(value: 0)
    let operationEntered = Observation(false)
    let cancellationEntered = Observation(false)
    let cancellationExited = Observation(false)

    func hold() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let released = state.withLock { state in
                    if state.released { return true }
                    state.continuation = continuation
                    return false
                }
                operationEntered.update { $0 = true }
                if released { continuation.resume() }
            }
        } onCancel: {
            cancellationEntered.update { $0 = true }
            _ = cancellationRelease.wait(timeout: .now() + .seconds(12))
            cancellationExited.update { $0 = true }
        }
    }

    func release() {
        let continuation = state.withLock { state in
            state.released = true
            let continuation = state.continuation
            state.continuation = nil
            return continuation
        }
        cancellationRelease.signal()
        continuation?.resume()
    }
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct HTTPAuthorizationDeadlineCancellationContractTests {
    enum AdmissionStage: Sendable {
        case verification
        case rpcPolicy
    }

    @Test(arguments: [AdmissionStage.verification, .rpcPolicy])
    func deadlineResponseDoesNotWaitForTheHostCancellationHandler(_ stage: AdmissionStage) async throws {
        let gate = AdmissionCancellationGate()
        let dispatched = Observation(false)
        let token = fixtureCredential()
        let verifier = AuthorizationVerifier { credential, _ in
            guard credential.withValue({ $0 == token }) else { return .invalidToken }
            if case .verification = stage { await gate.hold() }
            return .valid(try authorizationAccess())
        }
        let policy = AuthorizationPolicy(rpc: { _, _ in
            if case .rpcPolicy = stage { await gate.hold() }
            return .allow
        })
        var configuration = HTTPServerConfiguration()
        configuration.authorization = try ResourceAuthorizationConfiguration(
            resource: authorizationResource, publication: authorizationPublication(), verifier: verifier,
            policy: policy, maxConcurrentAdmissions: 1, admissionTimeout: .seconds(1)
        )
        let core = modernServer()
        try core.register(tool: ToolDefinition(name: "deadline")) { _, _ in
            dispatched.update { $0 = true }
            return .text("unexpected dispatch")
        }

        try await withHTTPServer(core, configuration: configuration) { port, _ in
            defer { gate.release() }
            let peer = try HTTPPeer(port: port)
            let request = MCPPost(method: "tools/call", name: "deadline")
            try await peer.write(request.wire(port: port, fields: authorizationFields(token)))

            try #require(await observe { gate.operationEntered.current })
            try #require(await observe { gate.cancellationEntered.current })
            let response = try await HTTPReply(peer.readToClose(within: .seconds(3)))
            #expect(response.status == 503)
            #expect(!gate.cancellationExited.current)
            #expect(!dispatched.current)
        }
    }
}
