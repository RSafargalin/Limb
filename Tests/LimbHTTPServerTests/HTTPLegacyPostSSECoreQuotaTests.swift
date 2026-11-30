import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

private actor LegacyQuotaBarrier {
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        if released { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}

private struct LegacyQuotaFixture {
    let server: Server
    let heldRuns = Observation(0)
    let quickRuns = Observation(0)
    let cancelled = Observation(false)
    let leftBarrier = Observation(false)
    let barrier = LegacyQuotaBarrier()

    init() throws {
        server = modernServer {
            $0.supportedVersions = [.v2025_11_25]
            $0.budgets.maxConcurrentHandlers = 1
            $0.budgets.maxQueuedRequests = 0
        }
        try server.register(tool: ToolDefinition(name: "held")) { [heldRuns, cancelled, leftBarrier, barrier] _, _ in
            await withTaskCancellationHandler {
                heldRuns.update { $0 += 1 }
                await barrier.wait()
            } onCancel: {
                cancelled.update { $0 = true }
            }
            leftBarrier.update { $0 = true }
            return .text("held")
        }
        try server.register(tool: ToolDefinition(name: "quick")) { [quickRuns] _, _ in
            quickRuns.update { $0 += 1 }
            return .text("quick")
        }
    }
}

private func quotaCall(_ name: String, id: Int) -> String {
    legacyRequest("tools/call", id: id, params: #"{"name":"\#(name)","arguments":{}}"#)
}

private func requireQuotaSSE(_ head: StreamingHTTPHead) throws {
    try #require(head.status == 200)
    try #require(head.headers["content-type"]?.lowercased().hasPrefix("text/event-stream") == true)
}

private func quotaOverload(_ response: [String: Any], id: Int) throws {
    checkWireID(response["id"], id)
    #expect(response["jsonrpc"] as? String == "2.0")
    #expect(response["result"] == nil)
    #expect(response["method"] == nil)
    let error = try #require(response["error"] as? [String: Any])
    #expect(error["code"] as? Int == MCPError.Code.overloaded)
}

private func quotaCallFrame(_ port: UInt16, _ session: String, id: Int) async throws -> [String: Any] {
    let peer = try StreamingHTTPPeer(port: port)
    try await peer.write(legacyWire(port, quotaCall("quick", id: id), session: session))
    try await requireQuotaSSE(peer.head())
    let frame = try #require(await peer.next())
    try await peer.checkEnd()
    return frame
}

@Suite(.serialized) struct HTTPLegacyPostSSECoreQuotaTests {
    @Test func httpAdmissionSelectsSSEBeforeTheCoreRejectsAnOverloadedCall() async throws {
        let fixture = try LegacyQuotaFixture()
        let limits = HTTPServerLimits(maxActiveRequests: 2)
        try await withHTTPServer(fixture.server, configuration: .init(limits: limits, enableLegacyPostSSE: true)) { port, _ in
            defer { Task { await fixture.barrier.release() } }
            let session = try await readySession(port)
            let held = try StreamingHTTPPeer(port: port)
            try await held.write(legacyWire(port, quotaCall("held", id: 2), session: session))
            try await requireQuotaSSE(held.head())
            try #require(await observe { fixture.heldRuns.current == 1 })

            let overloaded = try await quotaCallFrame(port, session, id: 3)
            try quotaOverload(overloaded, id: 3)
            #expect(fixture.heldRuns.current == 1)
            #expect(fixture.quickRuns.current == 0)
            #expect(!fixture.leftBarrier.current)

            await fixture.barrier.release()
            let result = try wireResult(#require(await held.next()), id: 2)
            #expect(try wireText(result) == "held")
            try await held.checkEnd()
        }
    }

    @Test(arguments: [false, true])
    func detachedTerminationFreesHTTPAdmissionWhileTheHandlerOwnsTheCoreSlot(_ byDeadline: Bool) async throws {
        let fixture = try LegacyQuotaFixture()
        let limits = HTTPServerLimits(
            maxActiveRequests: 1, requestTimeout: byDeadline ? .seconds(4) : .seconds(15)
        )
        try await withHTTPServer(fixture.server, configuration: .init(limits: limits, enableLegacyPostSSE: true)) { port, _ in
            defer { Task { await fixture.barrier.release() } }
            let session = try await readySession(port)
            let held = try StreamingHTTPPeer(port: port)
            try await held.write(legacyWire(port, quotaCall("held", id: 2), session: session))
            try await requireQuotaSSE(held.head())
            try #require(await observe { fixture.heldRuns.current == 1 })
            try held.resetConnection()

            let blocked = try await legacyExchange(port, quotaCall("quick", id: 3), session: session)
            try #require(blocked.status == 503)
            #expect(blocked.headers["content-type"]?.lowercased().hasPrefix("text/event-stream") != true)
            try #require(!fixture.cancelled.current)
            if !byDeadline {
                let cancellation = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2}}"#
                let control = try await legacyExchange(port, cancellation, session: session)
                #expect(control.status == 202)
                #expect(control.body.isEmpty)
            }
            try #require(await observe(within: .seconds(6)) { fixture.cancelled.current })
            try #require(!fixture.leftBarrier.current)

            // Both fresh calls have HTTP admission, even though the cancelled handler still holds the core slot.
            for id in 4...5 {
                let response = try await quotaCallFrame(port, session, id: id)
                try quotaOverload(response, id: id)
            }
            #expect(fixture.heldRuns.current == 1)
            #expect(fixture.quickRuns.current == 0)
            #expect(!fixture.leftBarrier.current)

            await fixture.barrier.release()
            try #require(await observe { fixture.leftBarrier.current })
            let until = ContinuousClock.now + .seconds(3)
            var id = 6
            while ContinuousClock.now < until {
                let response = try await quotaCallFrame(port, session, id: id)
                if response["result"] != nil {
                    let result = try wireResult(response, id: id)
                    #expect(try wireText(result) == "quick")
                    #expect(fixture.quickRuns.current == 1)
                    return
                }
                try quotaOverload(response, id: id)
                id += 1
                try await Task.sleep(for: .milliseconds(20))
            }
            throw PeerFailure("core slot was not released after the detached handler returned")
        }
    }
}
