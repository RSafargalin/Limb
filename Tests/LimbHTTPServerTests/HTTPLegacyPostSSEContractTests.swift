import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

private func callBody(_ value: String, id: Int) -> String {
    legacyRequest("tools/call", id: id, params: #"{"name":"sse-fixture","arguments":{"value":"\#(value)"},"_meta":{"progressToken":"\#(value)"}}"#)
}

private func cancelBody(_ id: Int) -> String {
    #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":\#(id)}}"#
}

private func openLegacyStream(_ port: UInt16, _ session: String, _ body: String) async throws -> StreamingHTTPPeer {
    let peer = try StreamingHTTPPeer(port: port)
    try await peer.write(legacyWire(port, body, session: session))
    let head = try await peer.head()
    try #require(head.status == 200)
    try #require(head.headers["content-type"]?.lowercased().hasPrefix("text/event-stream") == true)
    #expect(head.headers["mcp-session-id"] == nil)
    return peer
}

private func nextNotification(_ peer: StreamingHTTPPeer, _ method: String) async throws -> [String: Any] {
    let frame = try #require(await peer.next())
    try #require(frame["method"] as? String == method)
    #expect(frame["id"] == nil)
    #expect(frame["result"] == nil)
    #expect(frame["error"] == nil)
    return try #require(frame["params"] as? [String: Any])
}

private func checkLegacyProgress(_ peer: StreamingHTTPPeer, _ token: String, _ position: Double) async throws {
    let params = try await nextNotification(peer, "notifications/progress")
    #expect(params["progressToken"] as? String == token)
    #expect(params["progress"] as? Double == position)
}

private func checkLegacyFinal(_ peer: StreamingHTTPPeer, id: Int, text: String) async throws {
    let result = try wireResult(#require(await peer.next()), id: id)
    #expect(try wireText(result) == text)
    try await peer.checkEnd()
}

private func recoverLegacySlot(_ port: UInt16, _ session: String, id: Int) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    repeat {
        let peer = try StreamingHTTPPeer(port: port)
        try await peer.write(legacyWire(port, legacyRequest("ping", id: id), session: session))
        let head = try await peer.head()
        if head.status == 200 {
            _ = try wireResult(#require(await peer.next()), id: id)
            try await peer.checkEnd()
            return
        }
        try #require(head.status == 503)
        try await Task.sleep(for: .milliseconds(20))
    } while ContinuousClock.now < deadline
    throw PeerFailure("ordinary POST slot did not recover")
}

private func probeSingleConnection(
    _ port: UInt16, _ wire: String, until deadline: ContinuousClock.Instant, retryBusy: Bool = false
) async throws -> HTTPReply {
    repeat {
        do {
            let raw = try await exchange(port, wire)
            if !raw.isEmpty {
                let reply = try HTTPReply(raw)
                if !retryBusy || reply.status != 503 { return reply }
            }
        } catch let failure as PeerFailure where failure.description.hasPrefix("send:") { }
        try await Task.sleep(for: .milliseconds(20))
    } while ContinuousClock.now < deadline
    throw PeerFailure("probe could not receive an HTTP response from the single-connection listener")
}

@Suite(.serialized) struct HTTPLegacyPostSSEContractTests {
    @Test func priorConfigurationInitializerRemainsUsableAsAFunction() {
        let factory: (String, Set<String>, HTTPServerLimits) -> HTTPServerConfiguration =
            HTTPServerConfiguration.init(path:allowedOrigins:limits:)
        let configuration = factory("/mcp", [], HTTPServerLimits())
        #expect(!configuration.enableLegacyPostSSE)
    }

    @Test func negotiatedLegacySSEPreservesHTTPBoundariesAndModernUnary() async throws {
        let core = legacyServer(dual: true)
        try await withHTTPServer(core, configuration: .init(enableLegacyPostSSE: true)) { port, _ in
            let handshake = try await legacyExchange(port, legacyInitialize(offer: "2025-06-18"))
            #expect(handshake.headers["content-type"]?.hasPrefix("application/json") == true)
            let session = try sessionID(handshake)
            let capabilities = try #require(try legacyResult(handshake, id: 1)["capabilities"] as? [String: Any])
            #expect(capabilities["logging"] as? [String: Any] != nil)
            let initialized = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
            let ack = try await legacyExchange(port, initialized, session: session)
            #expect(ack.status == 202)
            #expect(ack.body.isEmpty)

            for (id, accept) in [(2, "application/json"), (3, "text/event-stream")] {
                let invalid = legacyWire(port, legacyRequest("ping", id: id), session: session, accept: accept)
                let reply = try await HTTPReply(exchange(port, invalid))
                #expect(reply.status == 406)
                #expect(reply.headers["content-type"]?.hasPrefix("text/event-stream") != true)
            }
            let missing = try await legacyExchange(port, legacyRequest("ping", id: 4), session: "unknown-session")
            #expect(missing.status == 404)
            let get = try await legacyExchange(port, verb: "GET", session: session)
            #expect(get.status == 405)

            let ping = try await openLegacyStream(port, session, legacyRequest("ping", id: 5))
            _ = try wireResult(#require(await ping.next()), id: 5)
            try await ping.checkEnd()

            let failures = [
                ("unknown/rpc", "{}", -32601),
                ("logging/setLevel", #"{"level":"loud"}"#, -32602),
            ]
            for (index, failure) in failures.enumerated() {
                let id = 6 + index
                let (method, params, code) = failure
                let peer = try await openLegacyStream(port, session, legacyRequest(method, id: id, params: params))
                let frame = try #require(await peer.next())
                checkWireID(frame["id"], id)
                #expect(frame["result"] == nil)
                #expect(frame["method"] == nil)
                let error = try #require(frame["error"] as? [String: Any])
                #expect(error["code"] as? Int == code)
                try await peer.checkEnd()
            }

            let modern = try await post(port, MCPPost(method: "server/discover"))
            #expect(modern.headers["content-type"]?.hasPrefix("application/json") == true)
            _ = try legacyResult(modern, id: 17)
        }

        try await withHTTPServer(core) { port, _ in
            let session = try await readySession(port)
            let pong = try await legacyExchange(port, legacyRequest("ping", id: 2), session: session)
            #expect(pong.headers["content-type"]?.hasPrefix("application/json") == true)
            _ = try legacyResult(pong, id: 2)
        }
    }

    @Test func headPrecedesEventsAndOverlappingCallsKeepTheirOwnFrames() async throws {
        let core = legacyServer()
        let entered = Observation<Set<String>>([])
        let permitEvents = Observation(false)
        let permitFinal = Observation<Set<String>>([])
        let permitLate = Observation(false)
        let attemptedLate = Observation(false)
        try core.register(tool: ToolDefinition(name: "sse-fixture")) { arguments, context in
            let value = arguments["value"]?.stringValue ?? "missing"
            entered.update { _ = $0.insert(value) }
            guard await observe(within: .seconds(8), { permitEvents.current }) else { throw PeerFailure("event gate") }
            context.progress(1)
            context.log(.debug, "below-default")
            context.log(.info, .string(value), logger: "sse-fixture")
            context.progress(1, message: "duplicate")
            context.progress(0, message: "regression")
            context.log(.warning, .string(value), logger: "sse-fixture")
            context.progress(2)
            guard await observe(within: .seconds(8), { permitFinal.current.contains(value) }) else {
                throw PeerFailure("result gate")
            }
            if value == "a" {
                Task.detached {
                    guard await observe(within: .seconds(8), { permitLate.current }) else { return }
                    context.progress(3, message: "after the terminal frame")
                    context.log(.emergency, "after the terminal frame")
                    attemptedLate.update { $0 = true }
                }
            }
            return .text(value)
        }

        try await withHTTPServer(core, configuration: .init(enableLegacyPostSSE: true)) { port, _ in
            defer {
                permitEvents.update { $0 = true }
                permitFinal.update { $0 = ["a", "b", "c"] }
                permitLate.update { $0 = true }
            }
            let first = try await readySession(port)
            let second = try await readySession(port)
            let setLevel = legacyRequest("logging/setLevel", id: 7, params: #"{"level":"warning"}"#)
            let level = try await openLegacyStream(port, second, setLevel)
            _ = try wireResult(#require(await level.next()), id: 7)
            try await level.checkEnd()

            let a = try await openLegacyStream(port, first, callBody("a", id: 2))
            let b = try await openLegacyStream(port, second, callBody("b", id: 2))
            let c = try await openLegacyStream(port, first, callBody("c", id: 3))
            try #require(await observe { entered.current == ["a", "b", "c"] })
            permitEvents.update { $0 = true }
            for (peer, marker) in [(a, "a"), (b, "b"), (c, "c")] {
                try await checkLegacyProgress(peer, marker, 1)
                let expectedLevels = marker == "b" ? ["warning"] : ["info", "warning"]
                for expectedLevel in expectedLevels {
                    let log = try await nextNotification(peer, "notifications/message")
                    #expect(log["data"] as? String == marker)
                    #expect(log["logger"] as? String == "sse-fixture")
                    #expect(log["level"] as? String == expectedLevel)
                }
                try await checkLegacyProgress(peer, marker, 2)
            }

            permitFinal.update { _ = $0.insert("a") }
            try await checkLegacyFinal(a, id: 2, text: "a")
            permitLate.update { $0 = true }
            try #require(await observe { attemptedLate.current })
            permitFinal.update { $0.formUnion(["b", "c"]) }
            try await checkLegacyFinal(b, id: 2, text: "b")
            try await checkLegacyFinal(c, id: 3, text: "c")
        }
    }

    @Test func readSideSurvivesClientFINBeforeFirstEvent() async throws {
        let core = legacyServer()
        let release = Observation(false)
        try core.register(tool: ToolDefinition(name: "sse-fixture")) { _, context in
            guard await observe(within: .seconds(8), { release.current }) else { throw PeerFailure("FIN gate") }
            try Task.checkCancellation()
            context.progress(1)
            return .text("half-close")
        }
        try await withHTTPServer(core, configuration: .init(enableLegacyPostSSE: true)) { port, _ in
            defer { release.update { $0 = true } }
            let session = try await readySession(port)
            let peer = try StreamingHTTPPeer(port: port)
            try await peer.write(legacyWire(port, callBody("half-close", id: 2), session: session))
            try peer.finishSending()
            let head = try await peer.head()
            try #require(head.status == 200)
            try #require(head.headers["content-type"]?.hasPrefix("text/event-stream") == true)
            release.update { $0 = true }
            try await checkLegacyProgress(peer, "half-close", 1)
            try await checkLegacyFinal(peer, id: 2, text: "half-close")
        }
    }

    @Test(arguments: ["cancel", "delete", "deadline"])
    func resetPreservesWorkAndItsOrdinarySlotUntilLogicalTermination(_ termination: String) async throws {
        let core = legacyServer()
        let probe = Observation(false)
        let crossed = Observation(false)
        let cancelled = Observation(false)
        try core.register(tool: ToolDefinition(name: "sse-fixture")) { _, context in
            do {
                if termination != "deadline" { context.progress(1) }
                guard await observe(within: .seconds(8), { probe.current }) else {
                    try Task.checkCancellation()
                    throw PeerFailure("detached-work gate")
                }
                try Task.checkCancellation()
                crossed.update { $0 = true }
                try await Task.sleep(for: .seconds(12))
            } catch is CancellationError {
                cancelled.update { $0 = true }
                throw CancellationError()
            }
            return .text("unexpected return")
        }

        let limits = HTTPServerLimits(
            maxActiveRequests: 1, requestTimeout: termination == "deadline" ? .seconds(3) : .seconds(12)
        )
        try await withHTTPServer(core, configuration: .init(limits: limits, enableLegacyPostSSE: true)) { port, _ in
            defer { probe.update { $0 = true } }
            let session = try await readySession(port)
            let held = try await openLegacyStream(port, session, callBody("held", id: 2))
            if termination != "deadline" { try await checkLegacyProgress(held, "held", 1) }
            try held.resetConnection()

            probe.update { $0 = true }
            try #require(await observe(within: .seconds(2)) { crossed.current })
            let blocked = try await legacyExchange(port, legacyRequest("ping", id: 3), session: session)
            #expect(blocked.status == 503)
            #expect(blocked.headers["content-type"]?.hasPrefix("text/event-stream") != true)
            #expect(!cancelled.current)

            switch termination {
            case "cancel":
                let control = try await legacyExchange(port, cancelBody(2), session: session)
                #expect(control.status == 202)
                #expect(control.body.isEmpty)
            case "delete":
                let control = try await legacyExchange(port, verb: "DELETE", session: session)
                #expect(control.status == 204)
                #expect(control.body.isEmpty)
            default: break
            }
            try #require(await observe(within: .seconds(5)) { cancelled.current })
            if termination == "delete" {
                let staleCancel = try await legacyExchange(port, cancelBody(2), session: session)
                #expect(staleCancel.status == 404)
                let stalePing = try await legacyExchange(port, legacyRequest("ping", id: 3), session: session)
                #expect(stalePing.status == 404)
                let replacement = try await readySession(port)
                try await recoverLegacySlot(port, replacement, id: 3)
            } else {
                try await recoverLegacySlot(port, session, id: 3)
            }
        }
    }

    @Test(arguments: [false, true])
    func resetFreesConnectionBeforeDetachedHandlerFinishes(_ stop: Bool) async throws {
        let core = legacyServer()
        let release = Observation(false)
        let returned = Observation(false)
        let cancelled = Observation(false)
        try core.register(tool: ToolDefinition(name: "sse-fixture")) { _, context in
            await withTaskCancellationHandler {
                _ = await observe(within: .seconds(8), { release.current })
            } onCancel: {
                cancelled.update { $0 = true }
            }
            try Task.checkCancellation()
            context.progress(1, message: "only after the socket was freed")
            returned.update { $0 = true }
            return .text("detached")
        }
        let limits = HTTPServerLimits(maxConnections: 1, maxActiveRequests: stop ? 2 : 1)
        try await withHTTPServer(core, configuration: .init(limits: limits, enableLegacyPostSSE: true)) { port, server in
            defer { release.update { $0 = true } }
            let session = try await readySession(port)
            let held = try await openLegacyStream(port, session, callBody("reset", id: 2))
            try held.resetConnection()

            let ping = legacyWire(port, legacyRequest("ping", id: 3), session: session)
            let probe = try await probeSingleConnection(port, ping, until: ContinuousClock.now + .seconds(3))
            try #require(probe.status == (stop ? 200 : 503))
            #expect((probe.headers["content-type"]?.hasPrefix("text/event-stream") == true) == stop)
            #expect(!returned.current)
            #expect(!cancelled.current)
            if stop {
                try #require(await boundedStop(server))
                try #require(await observe { cancelled.current })
                #expect(!returned.current)
            } else {
                release.update { $0 = true }
                try #require(await observe { returned.current })
                // Successful admission at maxActiveRequests=1 proves the detached terminal
                // released its lease before the late cancellation is sent.
                let recovered = try await probeSingleConnection(
                    port, ping, until: ContinuousClock.now + .seconds(3), retryBusy: true
                )
                try #require(recovered.status == 200)
                #expect(recovered.headers["content-type"]?.hasPrefix("text/event-stream") == true)
                let cancel = legacyWire(port, cancelBody(2), session: session)
                let late = try await probeSingleConnection(port, cancel, until: ContinuousClock.now + .seconds(3))
                #expect(late.status == 202)
                #expect(!cancelled.current)
            }
        }
    }

    @Test func detachedCancellationLeavesMatchingIDInAnotherSessionActive() async throws {
        let core = legacyServer()
        let release = Observation(false)
        let cancelled = Observation<Set<String>>([])
        try core.register(tool: ToolDefinition(name: "sse-fixture")) { arguments, context in
            let marker = arguments["value"]?.stringValue ?? "missing"
            context.progress(1)
            try await withTaskCancellationHandler {
                if marker == "survivor" {
                    guard await observe(within: .seconds(8), { release.current }) else {
                        try Task.checkCancellation()
                        throw PeerFailure("survivor gate")
                    }
                } else {
                    try await Task.sleep(for: .seconds(12))
                }
                try Task.checkCancellation()
            } onCancel: {
                cancelled.update { _ = $0.insert(marker) }
            }
            context.progress(2)
            return .text(marker)
        }
        try await withHTTPServer(core, configuration: .init(enableLegacyPostSSE: true)) { port, _ in
            defer { release.update { $0 = true } }
            let first = try await readySession(port)
            let second = try await readySession(port)
            let dropped = try await openLegacyStream(port, first, callBody("dropped", id: 2))
            let survivor = try await openLegacyStream(port, second, callBody("survivor", id: 2))
            try await checkLegacyProgress(dropped, "dropped", 1)
            try await checkLegacyProgress(survivor, "survivor", 1)
            try dropped.resetConnection()

            let control = try await legacyExchange(port, cancelBody(2), session: first)
            #expect(control.status == 202)
            try #require(await observe { cancelled.current.contains("dropped") })
            #expect(cancelled.current == ["dropped"])
            release.update { $0 = true }
            try await checkLegacyProgress(survivor, "survivor", 2)
            try await checkLegacyFinal(survivor, id: 2, text: "survivor")
            #expect(cancelled.current == ["dropped"])
        }
    }

    @Test func deletedSessionStays404WhileAnotherSessionFillsOrdinaryQuota() async throws {
        let core = legacyServer()
        let release = Observation(false)
        let cancelled = Observation(false)
        try core.register(tool: ToolDefinition(name: "sse-fixture")) { _, context in
            try await withTaskCancellationHandler {
                context.progress(1)
                guard await observe(within: .seconds(8), { release.current }) else {
                    try Task.checkCancellation()
                    throw PeerFailure("active session gate")
                }
                try Task.checkCancellation()
            } onCancel: {
                cancelled.update { $0 = true }
            }
            return .text("unaffected")
        }
        let limits = HTTPServerLimits(maxActiveRequests: 1)
        try await withHTTPServer(core, configuration: .init(limits: limits, enableLegacyPostSSE: true)) { port, _ in
            defer { release.update { $0 = true } }
            let deleted = try await readySession(port)
            let active = try await readySession(port)
            let deletion = try await legacyExchange(port, verb: "DELETE", session: deleted)
            try #require(deletion.status == 204)

            let held = try await openLegacyStream(port, active, callBody("held", id: 2))
            try await checkLegacyProgress(held, "held", 1)

            let stalePing = try await legacyExchange(port, legacyRequest("ping", id: 3), session: deleted)
            #expect(stalePing.status == 404)
            let staleCancellation = try await legacyExchange(port, cancelBody(2), session: deleted)
            #expect(staleCancellation.status == 404)
            let currentPing = try await legacyExchange(port, legacyRequest("ping", id: 3), session: active)
            #expect(currentPing.status == 503)
            #expect(!cancelled.current)

            release.update { $0 = true }
            try await checkLegacyFinal(held, id: 2, text: "unaffected")
            #expect(!cancelled.current)
            try await recoverLegacySlot(port, active, id: 3)
        }
    }

    @Test func oversizedProgressAbortsStreamAndReturnsItsSlot() async throws {
        let core = legacyServer()
        let emit = Observation(false)
        let cancelled = Observation(false)
        try core.register(tool: ToolDefinition(name: "sse-fixture")) { _, context in
            guard await observe(within: .seconds(8), { emit.current }) else { throw PeerFailure("overflow gate") }
            context.progress(1, message: String(repeating: "x", count: 1_024))
            do {
                try await Task.sleep(for: .seconds(12))
            } catch is CancellationError {
                cancelled.update { $0 = true }
                throw CancellationError()
            }
            return .text("unexpected return")
        }
        let limits = HTTPServerLimits(maxActiveRequests: 1, maxSSEEventBytes: 256)
        try await withHTTPServer(core, configuration: .init(limits: limits, enableLegacyPostSSE: true)) { port, _ in
            defer { emit.update { $0 = true } }
            let session = try await readySession(port)
            let peer = try await openLegacyStream(port, session, callBody("overflow", id: 2))
            emit.update { $0 = true }
            let extra = try await peer.next()
            #expect(extra == nil)
            try #require(await observe { cancelled.current })
            try await recoverLegacySlot(port, session, id: 3)
        }
    }
}
