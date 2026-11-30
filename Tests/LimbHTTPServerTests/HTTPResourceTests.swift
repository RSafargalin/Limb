import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

func isSuccessfulDiscovery(_ reply: HTTPReply) throws -> Bool {
    guard reply.status == 200 else { return false }
    let envelope = try reply.json()
    let result = envelope["result"] as? [String: Any]
    return envelope["id"] as? Int == 17
        && envelope["error"] == nil
        && result?["supportedVersions"] as? [String] == ["2026-07-28"]
}

private func startSignal(_ core: Server, name: String, started: Observation<Int>, cancelled: Observation<Int>) throws {
    try core.register(tool: ToolDefinition(name: name)) { _, _ in
        started.update { $0 += 1 }
        do {
            try await Task.sleep(for: .seconds(8))
        } catch is CancellationError {
            cancelled.update { $0 += 1 }
            throw CancellationError()
        }
        return .text("late response")
    }
}

/// A deliberately noncooperative handler waits on this barrier despite cancellation.
private actor HandlerBarrier {
    private var isOpen = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        isOpen = true
        waiter?.resume()
        waiter = nil
    }
}

@Suite(.serialized) struct HTTPResourceTests {
    @Test func pipelinedRequestCannotRun() async throws {
        let core = modernServer()
        let calls = Observation<[String]>([])
        try core.register(tool: ToolDefinition(name: "record")) { arguments, _ in
            let value = arguments["value"]?.stringValue ?? "missing"
            calls.update { $0.append(value) }
            return .text(value)
        }
        try await withHTTPServer(core) { port, _ in
            let first = MCPPost(method: "tools/call", name: "record", id: 1, argument: "first")
            let second = MCPPost(method: "tools/call", name: "record", id: 2, argument: "second")
            let wire = first.wire(port: port) + second.wire(port: port)
            let firstResponseText = try await firstText(HTTPReply(exchange(port, wire)), id: 1)
            #expect(firstResponseText == "first")
            #expect(calls.current == ["first"])
            let proofOfRecovery = MCPPost(method: "tools/call", name: "record", id: 3, argument: "new connection")
            let recoveryText = try await firstText(post(port, proofOfRecovery), id: 3)
            #expect(recoveryText == "new connection")
            #expect(calls.current == ["first", "new connection"])
        }
    }

    @Test func simultaneousIdenticalIDsRemainIndependent() async throws {
        let core = modernServer()
        let arrived = Observation<Set<String>>([])
        let release = Observation(false)
        try core.register(tool: ToolDefinition(name: "separate")) { arguments, _ in
            let value = arguments["value"]?.stringValue ?? "missing"
            arrived.update { _ = $0.insert(value) }
            guard await observe(within: .seconds(4), { release.current }) else { throw PeerFailure("handler release") }
            return .text(value)
        }
        try await withHTTPServer(core) { port, _ in
            let left = try HTTPPeer(port: port)
            let right = try HTTPPeer(port: port)
            defer { release.update { $0 = true } }
            try await left.write(MCPPost(method: "tools/call", name: "separate", argument: "left").wire(port: port))
            try await right.write(MCPPost(method: "tools/call", name: "separate", argument: "right").wire(port: port))
            try #require(await observe { arrived.current == Set(["left", "right"]) })
            release.update { $0 = true }
            let rightText = try await firstText(HTTPReply(right.readToClose()))
            #expect(rightText == "right")
            let leftText = try await firstText(HTTPReply(left.readToClose()))
            #expect(leftText == "left")
        }
    }

    @Test func individualHeaderAndBodyLimitsAndRecovery() async throws {
        let core = modernServer()
        let calls = Observation(0)
        try core.register(tool: ToolDefinition(name: "count")) { _, _ in
            calls.update { $0 += 1 }
            return .text("executed")
        }
        let limits = HTTPServerLimits(maxHeaderBytes: 1024, maxHeaderCount: 10, maxBodyBytes: 512)
        try await withHTTPServer(core, configuration: .init(limits: limits)) { port, _ in
            let request = MCPPost(method: "tools/call", name: "count")
            let tooMany = (1...8).map { ("X-Field-\($0)", "value") }
            let huge = [("X-Bytes", String(repeating: "x", count: 1100))]
            for fields in [tooMany, huge] {
                let response = try await HTTPReply(exchange(port, request.wire(port: port, fields: fields)))
                #expect(response.status == 431)
            }
            let largeBody = request.body + String(repeating: " ", count: 513 - request.body.utf8.count)
            let response = try await HTTPReply(exchange(port, request.wire(port: port, body: largeBody)))
            #expect(response.status == 413)
            let declared = request.wire(port: port, body: "", length: 513)
            let declaredStatus = try await HTTPReply(exchange(port, declared)).status
            #expect(declaredStatus == 413)
            #expect(calls.current == 0)
            let fitting = request.body + String(repeating: " ", count: 512 - request.body.utf8.count)
            let fittingText = try await firstText(HTTPReply(exchange(port, request.wire(port: port, body: fitting))))
            #expect(fittingText == "executed")
            #expect(calls.current == 1)
        }
    }

    @Test func aggregateBodyBudgetReclaimedAfterPartialPeersDisconnect() async throws {
        let core = modernServer()
        let request = MCPPost(method: "server/discover")
        let limits = HTTPServerLimits(
            maxConnections: 16, maxActiveRequests: 16, maxBodyBytes: 512, maxBufferedBodyBytes: 900,
            bodyReadTimeout: .seconds(8), requestTimeout: .seconds(10))
        try await withHTTPServer(core, configuration: .init(limits: limits)) { port, _ in
            try #require(request.body.utf8.count <= limits.maxBodyBytes)
            let partial = request.wire(port: port, body: String(repeating: " ", count: 300), length: 500)
            let peers = try (1...6).map { _ in try HTTPPeer(port: port) }
            defer { peers.forEach { $0.disconnect() } }
            for peer in peers { try await peer.write(partial) }
            // The test observes which sockets were rejected, without assuming actor or channel ordering.
            let cutoff = ContinuousClock.now + .seconds(2)
            var rejected = 0
            for peer in peers {
                let timeout = max(.milliseconds(100), ContinuousClock.now.duration(to: cutoff))
                let raw: Data
                do { raw = try await peer.readToClose(within: timeout) }
                catch let failure as PeerFailure where failure.description == "socket deadline expired" { continue }
                rejected += 1
                if !raw.isEmpty {
                    let overflowStatus = try HTTPReply(raw).status
                    #expect(overflowStatus == 503)
                }
            }
            #expect(rejected >= 3)
            peers.forEach { $0.disconnect() }
            var recovered = false
            let until = ContinuousClock.now + .seconds(2)
            while !recovered, ContinuousClock.now < until {
                let raw = try await exchange(port, request.wire(port: port))
                if !raw.isEmpty { recovered = try isSuccessfulDiscovery(HTTPReply(raw)) }
                if !recovered { try await Task.sleep(for: .milliseconds(20)) }
            }
            #expect(recovered)
        }
    }

    @Test func activeLimitDisconnectCancellationAndRecovery() async throws {
        let core = modernServer()
        let started = Observation(0)
        let cancelled = Observation(0)
        try startSignal(core, name: "hold", started: started, cancelled: cancelled)
        let limits = HTTPServerLimits(maxActiveRequests: 1, requestTimeout: .seconds(7))
        try await withHTTPServer(core, configuration: .init(limits: limits)) { port, _ in
            let held = try HTTPPeer(port: port)
            let call = MCPPost(method: "tools/call", name: "hold")
            try await held.write(call.wire(port: port))
            try #require(await observe { started.current == 1 })
            let busyStatus = try await post(port, call).status
            #expect(busyStatus == 503)
            #expect(started.current == 1)
            held.disconnect()
            try #require(await observe { cancelled.current == 1 })
            let expires = ContinuousClock.now + .seconds(2)
            var recovered = false
            while !recovered, ContinuousClock.now < expires {
                recovered = try await isSuccessfulDiscovery(post(port, MCPPost(method: "server/discover")))
                if !recovered { try await Task.sleep(for: .milliseconds(20)) }
            }
            #expect(recovered)
            #expect(started.current == 1)
        }
    }

    @Test func readDeadlinesCloseAndFreeConnectionSlot() async throws {
        let limits = HTTPServerLimits(
            maxConnections: 1, maxActiveRequests: 1, maxBodyBytes: 512, maxBufferedBodyBytes: 512,
            headerReadTimeout: .milliseconds(550), bodyReadTimeout: .milliseconds(550), requestTimeout: .seconds(5))
        try await withHTTPServer(modernServer(), configuration: .init(limits: limits)) { port, _ in
            let request = MCPPost(method: "server/discover")
            try #require(request.body.utf8.count <= limits.maxBodyBytes)
            let header = try HTTPPeer(port: port)
            try await header.write("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nX-Slow: ")
            try await expectSlowReadTimeout(header)
            let afterHeader = try await post(port, request)
            #expect(try isSuccessfulDiscovery(afterHeader))
            let body = try HTTPPeer(port: port)
            try await body.write(request.wire(port: port, body: " ", length: 500))
            try await expectSlowReadTimeout(body)
            let afterBody = try await post(port, request)
            #expect(try isSuccessfulDiscovery(afterBody))
        }
    }

    /// The writer continues below the allowed inactivity interval, while the reader must
    /// still see close before the sender stops. The sender has its own unconditional end.
    private func expectSlowReadTimeout(_ peer: HTTPPeer) async throws {
        var sent = 0
        // Interleave polling for termination with byte writes on the same socket.
        let until = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < until {
            do {
                try await peer.awaitReadable(within: .milliseconds(60))
                let raw = try await peer.readToClose(within: .seconds(1))
                if !raw.isEmpty {
                    let timeoutStatus = try HTTPReply(raw).status
                    #expect(timeoutStatus == 408)
                }
                #expect(sent > 0)
                return
            } catch let failure as PeerFailure where failure.description == "socket deadline expired" {
                try? await peer.write(" ")
                sent += 1
            }
        }
        Issue.record("connection did not close while the peer was sending bytes below the inactivity interval")
    }

    @Test func requestTimeoutCancelsHandlerAndAllowsNextRequest() async throws {
        let core = modernServer()
        let started = Observation(0)
        let cancelled = Observation(0)
        try startSignal(core, name: "timeout", started: started, cancelled: cancelled)
        let limits = HTTPServerLimits(maxActiveRequests: 1, requestTimeout: .milliseconds(600))
        try await withHTTPServer(core, configuration: .init(limits: limits)) { port, _ in
            let peer = try HTTPPeer(port: port)
            try await peer.write(MCPPost(method: "tools/call", name: "timeout").wire(port: port))
            try #require(await observe { started.current == 1 })
            let raw = try await peer.readToClose(within: .seconds(3))
            if !raw.isEmpty {
                let requestTimeoutStatus = try HTTPReply(raw).status
                #expect(requestTimeoutStatus == 504)
            }
            try #require(await observe { cancelled.current == 1 })
            let recovery = try await post(port, MCPPost(method: "server/discover"))
            #expect(try isSuccessfulDiscovery(recovery))
        }
    }

    @Test func backpressuredResponseTimesOutAndReleasesConnection() async throws {
        let core = modernServer {
            $0.budgets.maxResponseBytes = 12 << 20
            $0.budgets.maxOutboundBytes = 16 << 20
        }
        let started = Observation(false)
        let payload = String(repeating: "x", count: 8 << 20)
        try core.register(tool: ToolDefinition(name: "large")) { _, _ in
            started.update { $0 = true }
            return .text(payload)
        }
        let limits = HTTPServerLimits(maxConnections: 1, responseWriteTimeout: .milliseconds(700), requestTimeout: .seconds(12))
        try await withHTTPServer(core, configuration: .init(limits: limits)) { port, _ in
            let peer = try HTTPPeer(port: port, smallReceiveBuffer: true)
            try await peer.write(MCPPost(method: "tools/call", name: "large").wire(port: port))
            try #require(await observe { started.current })
            // Keep the peer entirely unread. A fresh connection can run only after the first slot is freed.
            let until = ContinuousClock.now + .seconds(7)
            var recovered = false
            let probe = MCPPost(method: "server/discover")
            while !recovered, ContinuousClock.now < until {
                do {
                    let raw = try await exchange(port, probe.wire(port: port))
                    if !raw.isEmpty { recovered = try isSuccessfulDiscovery(HTTPReply(raw)) }
                } catch let failure as PeerFailure where failure.description.hasPrefix("send:") { }
                if !recovered { try await Task.sleep(for: .milliseconds(60)) }
            }
            #expect(recovered)
        }
    }

    @Test func boundedStopInitiatesCancellationAndKeepsCoreSlotUntilHandlerReturns() async throws {
        let core = modernServer {
            $0.budgets.maxConcurrentHandlers = 1
            $0.budgets.maxQueuedRequests = 0
        }
        let started = Observation(false)
        let cancelled = Observation(false)
        let replacementRuns = Observation(0)
        let barrier = HandlerBarrier()
        defer { Task { await barrier.release() } }
        try core.register(tool: ToolDefinition(name: "stubborn")) { _, _ in
            await withTaskCancellationHandler {
                started.update { $0 = true }
                await barrier.wait()
            } onCancel: {
                cancelled.update { $0 = true }
            }
            return .text("late")
        }
        try core.register(tool: ToolDefinition(name: "quick")) { _, _ in
            replacementRuns.update { $0 += 1 }
            return .text("quick")
        }
        let limits = HTTPServerLimits(requestTimeout: .seconds(12), shutdownTimeout: .milliseconds(250))
        try await withHTTPServer(core, configuration: .init(limits: limits)) { port, server in
            let peer = try HTTPPeer(port: port)
            try await peer.write(MCPPost(method: "tools/call", name: "stubborn").wire(port: port))
            try #require(await observe { started.current })
            async let first = boundedStop(server, within: .seconds(2))
            async let second = boundedStop(server, within: .seconds(2))
            let stopped = await (first, second)
            try #require(stopped.0 && stopped.1)
            #expect(await observe { cancelled.current })
            let shutdownReply = try await peer.readToClose()
            if !shutdownReply.isEmpty {
                let reply = try HTTPReply(shutdownReply)
                #expect(reply.status != 200)
                #expect(!String(decoding: reply.body, as: UTF8.self).contains("late"))
            }
            #expect(throws: (any Error).self) { try HTTPPeer(port: port) }
            await expectStartFailure(server)
            try await withHTTPServer(core) { replacement, _ in
                let quick = MCPPost(method: "tools/call", name: "quick")
                let exhausted = try await post(replacement, quick).json()
                #expect(exhausted["error"] != nil)
                #expect(replacementRuns.current == 0)
                await barrier.release()
                let until = ContinuousClock.now + .seconds(2)
                var recovered = false
                while !recovered, ContinuousClock.now < until {
                    let reply = try await post(replacement, quick)
                    let response = try reply.json()
                    recovered = response["result"] != nil
                    if !recovered { try await Task.sleep(for: .milliseconds(20)) }
                }
                #expect(recovered)
                #expect(replacementRuns.current == 1)
            }
        }
    }

    @Test func startAndStopAreOneShotAndConcurrentCallsFinish() async throws {
        let idle = try HTTPServer(server: modernServer())
        #expect(await boundedStop(idle))
        await expectStartFailure(idle)
        let running = try HTTPServer(server: modernServer())
        async let a = recordedStart(running)
        async let b = recordedStart(running)
        let (firstStart, secondStart) = await (a, b)
        let winners = [firstStart, secondStart].compactMap { $0 }
        try #require(winners.count == 1)
        let winner = try #require(winners.first)
        let discovery = try await post(winner, MCPPost(method: "server/discover"))
        #expect(try isSuccessfulDiscovery(discovery))
        let failed = try HTTPServer(server: modernServer())
        await expectStartFailure(failed, port: winner)
        #expect(await boundedStop(running))
        #expect(throws: (any Error).self) { try HTTPPeer(port: winner) }
        await expectStartFailure(failed)
        #expect(await boundedStop(failed))
        for _ in 1...12 {
            let racing = try HTTPServer(server: modernServer())
            async let start = recordedStart(racing)
            async let stop = boundedStop(racing)
            let (published, finished) = await (start, stop)
            #expect(finished)
            if let published { #expect(throws: (any Error).self) { try HTTPPeer(port: published) } }
            #expect(await boundedStop(racing))
            await expectStartFailure(racing)
        }
    }

    private func expectStartFailure(_ server: HTTPServer, port: UInt16 = 0) async {
        do {
            let unexpectedlyBoundPort = try await boundedStart(server, port: port)
            _ = await boundedStop(server)
            Issue.record("start unexpectedly bound port \(unexpectedlyBoundPort)")
        } catch let failure as PeerFailure {
            Issue.record("\(failure)")
        } catch { }
    }

    private func recordedStart(_ server: HTTPServer) async -> UInt16? {
        do { return try await boundedStart(server) }
        catch let failure as PeerFailure { Issue.record("\(failure)"); return nil }
        catch { return nil }
    }
}
