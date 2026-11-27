import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

private let logLevelKey = "io.modelcontextprotocol/logLevel"

private func streamingCall(_ name: String, id: Any = 17, arguments: [String: Any] = [:], meta: [String: Any] = [:]) -> ModernHTTPPost {
    ModernHTTPPost(method: "tools/call", id: id, params: ["name": name, "arguments": arguments], meta: meta)
}

private func notification(_ envelope: [String: Any], method: String) throws -> [String: Any] {
    #expect(envelope["method"] as? String == method)
    #expect(envelope["id"] == nil)
    #expect(envelope["result"] == nil)
    #expect(envelope["error"] == nil)
    return try #require(envelope["params"] as? [String: Any])
}

private func checkProgress(_ frame: [String: Any], token: Any, progress: Double, message: String? = nil) throws {
    let params = try notification(frame, method: "notifications/progress")
    checkWireID(params["progressToken"], token)
    #expect(params["progress"] as? Double == progress)
    #expect(params["message"] as? String == message)
}

private func expectDiscoveryStillAnswers(_ port: UInt16) async throws {
    let reply = try await post(port, MCPPost(method: "server/discover"))
    #expect(try isSuccessfulDiscovery(reply))
}

@Suite(.serialized) struct HTTPStreamingContractTests {
    @Test func unaryWithoutOptInAndSSEWithOptInEvenWhenThereAreNoNotifications() async throws {
        let core = modernServer()
        let calls = Observation<[String]>([])
        try core.register(tool: ToolDefinition(name: "representation")) { arguments, context in
            let value = arguments["value"]?.stringValue ?? ""
            calls.update { $0.append(value) }
            if value == "unary" {
                context.progress(1)
                context.log(.error, "unrequested message")
            }
            return .text(value)
        }
        try await withHTTPServer(core) { port, _ in
            let unary = streamingCall("representation", id: "plain-id", arguments: ["value": "unary"])
            let response = try await HTTPReply(exchange(port, unary.wire(port: port)))
            #expect(response.status == 200)
            #expect(try wireText(wireResult(response.json(), id: "plain-id")) == "unary")

            for (value, meta) in [("progress", ["progressToken": 0]), ("logging", [logLevelKey: "debug"])] as [(String, [String: Any])] {
                let peer = try StreamingHTTPPeer(port: port)
                let call = streamingCall("representation", arguments: ["value": value], meta: meta)
                try await peer.write(call.wire(port: port, fields: [
                    ("Mcp-Session-Id", "obsolete-session"), ("Last-Event-ID", "obsolete-event"),
                ]))
                try await peer.head().checkSSE()
                let final = try #require(await peer.next())
                #expect(try wireText(wireResult(final)) == value)
                try await peer.checkEnd()
            }
            let unknown = ModernHTTPPost(method: "fixture/unknown", id: 22, meta: ["progressToken": "unrelated"])
            let failure = try await HTTPReply(exchange(port, unknown.wire(port: port)))
            #expect(failure.status == 404)
            try failure.checkError(-32601, id: 22)
            #expect(calls.current == ["unary", "progress", "logging"])
        }
    }

    @Test func progressCrossesTCPBeforeHandlerReturnsAndLaterValuesIncrease() async throws {
        let core = modernServer()
        let allowFinish = Observation(false)
        let calls = Observation(0)
        try core.register(tool: ToolDefinition(name: "progress")) { _, context in
            calls.update { $0 += 1 }
            context.progress(1.25, total: 4, message: "первый")
            guard await observe(within: .seconds(8), { allowFinish.current }) else { throw PeerFailure("handler barrier") }
            context.progress(1.25, message: "duplicate")
            context.progress(1, message: "regression")
            context.log(.error, "progress opt-in alone must not allow logs")
            context.progress(4)
            return .text("finished")
        }

        try await withHTTPServer(core) { port, _ in
            defer { allowFinish.update { $0 = true } }
            let peer = try StreamingHTTPPeer(port: port)
            let call = streamingCall("progress", id: 23, meta: ["progressToken": "token-🔷"])
            try await peer.write(call.wire(port: port))
            try await peer.head().checkSSE()
            let first = try #require(await peer.next())
            try checkProgress(first, token: "token-🔷", progress: 1.25, message: "первый")
            #expect((first["params"] as? [String: Any])?["total"] as? Double == 4)
            #expect(calls.current == 1)
            allowFinish.update { $0 = true }

            let next = try #require(await peer.next())
            try checkProgress(next, token: "token-🔷", progress: 4)
            let final = try #require(await peer.next())
            #expect(try wireText(wireResult(final, id: 23)) == "finished")
            try await peer.checkEnd()
            #expect(calls.current == 1)
        }
    }

    @Test func logsBeforeFinalRespectThresholdAndProgressOptInIsIndependent() async throws {
        let core = modernServer()
        let release = Observation(false)
        let calls = Observation(0)
        try core.register(tool: ToolDefinition(name: "logging")) { _, context in
            calls.update { $0 += 1 }
            context.log(.debug, "omit")
            context.log(.notice, "also omit")
            context.progress(1)
            context.log(.warning, ["phase": "started"], logger: "wire-fixture")
            guard await observe(within: .seconds(8), { release.current }) else { throw PeerFailure("handler barrier") }
            context.log(.error, "at or above")
            return .text("logged")
        }

        try await withHTTPServer(core) { port, _ in
            defer { release.update { $0 = true } }
            let peer = try StreamingHTTPPeer(port: port)
            try await peer.write(streamingCall("logging", meta: [logLevelKey: "warning"]).wire(port: port))
            try await peer.head().checkSSE()
            let warning = try notification(#require(await peer.next()), method: "notifications/message")
            #expect(warning["level"] as? String == "warning")
            #expect(warning["logger"] as? String == "wire-fixture")
            #expect(warning["data"] as? [String: String] == ["phase": "started"])
            release.update { $0 = true }
            let error = try notification(#require(await peer.next()), method: "notifications/message")
            #expect(error["level"] as? String == "error")
            #expect(error["data"] as? String == "at or above")
            let final = try #require(await peer.next())
            #expect(try wireText(wireResult(final)) == "logged")
            try await peer.checkEnd()
            #expect(calls.current == 1)
        }
    }

    @Test func missingCapabilityIsJSONBeforeHeadAndFinalErrorAfterHead() async throws {
        let core = modernServer()
        let allowElicit = Observation(false)
        let calls = Observation<[String]>([])
        try core.register(tool: ToolDefinition(name: "capability")) { arguments, context in
            let value = arguments["value"]?.stringValue ?? ""
            calls.update { $0.append(value) }
            if value == "stream" {
                context.progress(1)
                guard await observe(within: .seconds(8), { allowElicit.current }) else { throw PeerFailure("handler barrier") }
            }
            _ = try await context.elicit("required", message: "Confirm?", schema: ["type": "object", "properties": [:]])
            return .text("unexpected success")
        }

        try await withHTTPServer(core) { port, _ in
            defer { allowElicit.update { $0 = true } }
            let beforeHead = streamingCall("capability", id: 15, arguments: ["value": "before"], meta: ["progressToken": 1])
            let response = try await HTTPReply(exchange(port, beforeHead.wire(port: port)))
            #expect(response.status == 400)
            try checkMissingCapability(response.json(), id: 15)

            let peer = try StreamingHTTPPeer(port: port)
            let afterHead = streamingCall("capability", id: "after", arguments: ["value": "stream"], meta: ["progressToken": "p"])
            try await peer.write(afterHead.wire(port: port))
            try await peer.head().checkSSE()
            try checkProgress(#require(await peer.next()), token: "p", progress: 1)
            allowElicit.update { $0 = true }
            try checkMissingCapability(#require(await peer.next()), id: "after")
            try await peer.checkEnd()
            #expect(calls.current == ["before", "stream"])
        }
    }

    @Test func disconnectCancelsOnlyItsOwnSSEWhenIDsAndTokensMatch() async throws {
        let core = modernServer()
        let entered = Observation<Set<String>>([])
        let cancelled = Observation<Set<String>>([])
        let releaseSurvivor = Observation(false)
        try core.register(tool: ToolDefinition(name: "same")) { arguments, context in
            let value = arguments["value"]?.stringValue ?? ""
            entered.update { _ = $0.insert(value) }
            context.progress(1, message: value)
            do {
                if value == "disconnect" {
                    try await Task.sleep(for: .seconds(10))
                } else {
                    guard await observe(within: .seconds(8), { releaseSurvivor.current }) else {
                        try Task.checkCancellation()
                        throw PeerFailure("handler barrier")
                    }
                    try Task.checkCancellation()
                    context.progress(2, message: value)
                }
            } catch is CancellationError {
                cancelled.update { _ = $0.insert(value) }
                throw CancellationError()
            }
            return .text(value)
        }

        try await withHTTPServer(core) { port, _ in
            defer { releaseSurvivor.update { $0 = true } }
            let dropped = try StreamingHTTPPeer(port: port)
            let survivor = try StreamingHTTPPeer(port: port)
            let dropCall = streamingCall("same", id: "shared", arguments: ["value": "disconnect"], meta: ["progressToken": 7])
            let keepCall = streamingCall("same", id: "shared", arguments: ["value": "survivor"], meta: ["progressToken": 7])
            try await dropped.write(dropCall.wire(port: port))
            try await survivor.write(keepCall.wire(port: port))
            try checkProgress(#require(await dropped.next()), token: 7, progress: 1, message: "disconnect")
            try checkProgress(#require(await survivor.next()), token: 7, progress: 1, message: "survivor")
            #expect(entered.current == Set(["disconnect", "survivor"]))
            dropped.disconnect()
            try #require(await observe { cancelled.current.contains("disconnect") })
            #expect(cancelled.current == Set(["disconnect"]))
            releaseSurvivor.update { $0 = true }
            try checkProgress(#require(await survivor.next()), token: 7, progress: 2, message: "survivor")
            let final = try #require(await survivor.next())
            #expect(try wireText(wireResult(final, id: "shared")) == "survivor")
            try await survivor.checkEnd()
            #expect(cancelled.current == Set(["disconnect"]))
        }
    }

    @Test func recurringProgressDoesNotRenewTheRequestDeadline() async throws {
        let core = modernServer()
        let cancelled = Observation(false)
        try core.register(tool: ToolDefinition(name: "never-final")) { _, context in
            do {
                for step in 1...60 {
                    context.progress(Double(step))
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch is CancellationError {
                cancelled.update { $0 = true }
                throw CancellationError()
            }
            return .text("incorrectly renewed")
        }
        let limits = HTTPServerLimits(maxActiveRequests: 1, requestTimeout: .seconds(1))
        try await withHTTPServer(core, configuration: .init(limits: limits)) { port, _ in
            let peer = try StreamingHTTPPeer(port: port)
            try await peer.write(streamingCall("never-final", meta: ["progressToken": 12]).wire(port: port))
            try await peer.head().checkSSE()
            let first = try #require(await peer.next())
            try checkProgress(first, token: 12, progress: 1)
            try #require(await observe(within: .seconds(3)) { cancelled.current })
            let deadline = ContinuousClock.now + .seconds(2)
            var last = 1.0
            while let frame = try await peer.next(within: ContinuousClock.now.duration(to: deadline)) {
                let params = try notification(frame, method: "notifications/progress")
                let progress = try #require(params["progress"] as? Double)
                #expect(progress > last)
                last = progress
            }
            try await expectDiscoveryStillAnswers(port)
        }
    }

    @Test func oversizedSSEEnvelopeClosesAndCancelsOnlyItsOwnRequest() async throws {
        let core = modernServer()
        let cancelled = Observation(false)
        try core.register(tool: ToolDefinition(name: "oversized")) { _, context in
            let data = String(repeating: "x", count: 255)
            context.log(.error, .string(data))
            do { try await Task.sleep(for: .seconds(8)) }
            catch is CancellationError {
                cancelled.update { $0 = true }
                throw CancellationError()
            }
            return .text("must not succeed")
        }
        let cases: [(String, HTTPServerLimits)] = [
            ("event", .init(maxSSEEventBytes: 255)),
            ("per-stream queue", .init(maxQueuedSSEBytes: 255)),
            ("aggregate queue", .init(maxBufferedSSEBytes: 255)),
        ]
        for (label, limits) in cases {
            cancelled.update { $0 = false }
            try await withHTTPServer(core, configuration: .init(limits: limits)) { port, _ in
                let peer = try HTTPPeer(port: port)
                let request = streamingCall("oversized", meta: [logLevelKey: "error"])
                try await peer.write(request.wire(port: port))
                let raw = try await peer.readToClose()
                #expect(!String(decoding: raw, as: UTF8.self).contains("data:"), Comment(rawValue: label))
                try #require(await observe { cancelled.current }, Comment(rawValue: label))
                try await expectDiscoveryStillAnswers(port)
            }
        }
    }

    @Test func sseBackpressureCannotBlockUnrelatedPostAndReleasesSlowSlot() async throws {
        let core = modernServer {
            $0.budgets.maxResponseBytes = 12 << 20
            $0.budgets.maxOutboundBytes = 16 << 20
        }
        let cancelled = Observation(false)
        let payload = String(repeating: "x", count: 8 << 20)
        try core.register(tool: ToolDefinition(name: "backpressured")) { _, context in
            context.progress(1)
            context.log(.error, .string(payload))
            do { try await Task.sleep(for: .seconds(12)) }
            catch is CancellationError {
                cancelled.update { $0 = true }
                throw CancellationError()
            }
            return .text("must not succeed")
        }
        let limits = HTTPServerLimits(
            maxActiveRequests: 2, responseWriteTimeout: .seconds(2), requestTimeout: .seconds(10),
            maxSSEEventBytes: 10 << 20, maxQueuedSSEBytes: 11 << 20, maxBufferedSSEBytes: 12 << 20)
        try await withHTTPServer(core, configuration: .init(limits: limits)) { port, _ in
            let slow = try StreamingHTTPPeer(port: port, smallReceiveBuffer: true)
            let request = streamingCall("backpressured", meta: ["progressToken": 1, logLevelKey: "error"])
            try await slow.write(request.wire(port: port))
            try await slow.head().checkSSE()
            try checkProgress(#require(await slow.next()), token: 1, progress: 1)

            try await expectDiscoveryStillAnswers(port)
            try #require(await observe(within: .seconds(6)) { cancelled.current }, "backpressured handler was not cancelled before request timeout")
            try await expectDiscoveryStillAnswers(port)
        }
    }
}

private func checkMissingCapability(_ frame: [String: Any], id: Any) throws {
    checkWireID(frame["id"], id)
    #expect(frame["result"] == nil)
    #expect(frame["method"] == nil)
    let error = try #require(frame["error"] as? [String: Any])
    #expect(error["code"] as? Int == -32021)
    let data = try #require(error["data"] as? [String: Any])
    let required = try #require(data["requiredCapabilities"] as? [String: Any])
    #expect(required["elicitation"] != nil)
}
