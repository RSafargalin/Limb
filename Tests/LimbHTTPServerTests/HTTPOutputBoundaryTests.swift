import Dispatch
import Foundation
import LimbCore
@testable import LimbHTTPServer
import LimbServer
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

private let requestID = RequestID(51)
private let progress = Array(#"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"head","progress":1}}"#.utf8)
private let missingCapability = Array(
    #"{"jsonrpc":"2.0","id":51,"error":{"code":-32021,"message":"Fixture needs elicitation","data":{"requiredCapabilities":{"elicitation":{}}}}}"#.utf8
)

private func withEventLoop(_ run: @escaping @Sendable (any EventLoop) throws -> Void) throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    defer {
        do { try group.syncShutdownGracefully() }
        catch { Issue.record("fixture event loop shutdown failed: \(error)") }
    }
    let loop = group.next()
    try loop.submit { try run(loop) }.wait()
}

private func attachedOutput(
    on loop: any EventLoop, core: Server, limits: HTTPServerLimits, resources: HTTPResources
) throws -> HTTPOutput {
    let output = HTTPOutput(on: loop, limits: limits, resources: resources, onChange: {})
    let scope = core.connectHTTP(to: output, receivesEvents: false)
    let request = HTTPRequest(
        id: requestID,
        method: "tools/call",
        params: ["name": "fixture", "_meta": ["progressToken": "head"]]
    )
    guard output.attach(connection: scope, request: request) else {
        output.close()
        throw PeerFailure("fixture could not attach HTTP request")
    }
    return output
}

private func selectHead(_ output: HTTPOutput) throws {
    try #require(output.enqueue(progress, key: requestID, urgent: false, replacesProgress: false))
    guard case .head? = output.nextAction() else { throw PeerFailure("expected selected SSE HEAD") }
}

private func checkClaimed(_ claim: HTTPOutput.WriteClaim) throws {
    guard case .claimed = claim else { throw PeerFailure("expected SSE write to be claimed, got \(claim)") }
}

private func checkNextEvent(_ output: HTTPOutput, bytes: [UInt8]) throws {
    guard case .event(let event)? = output.nextAction() else { throw PeerFailure("expected ordered SSE frame") }
    #expect(event.frame == bytes)
    try checkClaimed(output.claimStreamWrite(isHead: false, before: .now() + .seconds(5)))
    output.eventSettled()
}

@Suite(.serialized) struct HTTPOutputBoundaryTests {
    @Test func capabilityErrorReplacesSelectedButUnclaimedHead() throws {
        try withEventLoop { loop in
            let limits = HTTPServerLimits()
            let core = modernServer()
            let output = try attachedOutput(on: loop, core: core, limits: limits, resources: HTTPResources(limits: limits))
            defer { output.close() }
            try selectHead(output)

            output.enqueueResponse(missingCapability, id: requestID)

            let claim = output.claimStreamWrite(isHead: true, before: .now() + .seconds(5))
            guard case .replacedByReply = claim else { throw PeerFailure("expected unary replacement, got \(claim)") }
            guard case .reply(let reply)? = output.nextAction() else { throw PeerFailure("unary replacement was lost") }
            #expect(reply.status == .badRequest)
            #expect(reply.body == missingCapability)
        }
    }

    @Test func capabilityErrorAfterHeadClaimFollowsProgressAsTheFinalSSEFrame() throws {
        try withEventLoop { loop in
            let limits = HTTPServerLimits()
            let core = modernServer()
            let output = try attachedOutput(on: loop, core: core, limits: limits, resources: HTTPResources(limits: limits))
            defer { output.close() }
            try selectHead(output)

            try checkClaimed(output.claimStreamWrite(isHead: true, before: .now() + .seconds(5)))
            output.enqueueResponse(missingCapability, id: requestID)

            try checkNextEvent(output, bytes: progress)
            try checkNextEvent(output, bytes: missingCapability)
            guard case .end? = output.nextAction() else { throw PeerFailure("expected stream end after final SSE frame") }
        }
    }

    @Test func closeOrExpiredDeadlinePreventsPreviouslySelectedHeadFromStarting() throws {
        try withEventLoop { loop in
            let limits = HTTPServerLimits()
            let core = modernServer()
            let resources = HTTPResources(limits: limits)
            let closed = try attachedOutput(on: loop, core: core, limits: limits, resources: resources)
            defer { closed.close() }
            try selectHead(closed)
            closed.close()
            let closedClaim = closed.claimStreamWrite(isHead: true, before: .now() + .seconds(5))
            guard case .unavailable = closedClaim else { throw PeerFailure("closed output claim: \(closedClaim)") }

            let expired = try attachedOutput(on: loop, core: core, limits: limits, resources: resources)
            defer { expired.close() }
            try selectHead(expired)
            let expiredClaim = expired.claimStreamWrite(isHead: true, before: .uptimeNanoseconds(0))
            guard case .expired = expiredClaim else { throw PeerFailure("expired output claim: \(expiredClaim)") }
        }
    }

    @Test func oneByteShortOfTheSSEEnvelopeRejectsTheEvent() throws {
        try withEventLoop { loop in
            let limits = HTTPServerLimits(maxSSEEventBytes: progress.count + 7)
            let core = modernServer()
            let output = try attachedOutput(on: loop, core: core, limits: limits, resources: HTTPResources(limits: limits))
            defer { output.close() }
            #expect(!output.enqueue(progress, key: requestID, urgent: false, replacesProgress: false))
        }
    }

    @Test func completeSSEEnvelopeCountsAgainstAggregateUntilPendingWriteSettles() throws {
        try withEventLoop { loop in
            // "data: " and two newlines add eight bytes. HTTP chunk framing is outside the limit.
            let bytes = progress.count + 8
            let limits = HTTPServerLimits(
                maxSSEEventBytes: bytes, maxQueuedSSEBytes: bytes, maxBufferedSSEBytes: 2 * bytes - 1
            )
            let core = modernServer()
            let resources = HTTPResources(limits: limits)
            let writer = try attachedOutput(on: loop, core: core, limits: limits, resources: resources)
            defer { writer.close() }
            try selectHead(writer)
            try checkClaimed(writer.claimStreamWrite(isHead: true, before: .now() + .seconds(5)))
            guard case .event(let event)? = writer.nextAction() else { throw PeerFailure("expected reserved SSE frame") }
            #expect(event.frame == progress)
            try checkClaimed(writer.claimStreamWrite(isHead: false, before: .now() + .seconds(5)))

            let competing = try attachedOutput(on: loop, core: core, limits: limits, resources: resources)
            defer { competing.close() }
            #expect(!competing.enqueue(progress, key: requestID, urgent: false, replacesProgress: false))
            competing.close()

            writer.eventSettled()
            let recovery = try attachedOutput(on: loop, core: core, limits: limits, resources: resources)
            defer { recovery.close() }
            try selectHead(recovery)
        }
    }
}

private struct LegacyOutputFixture {
    let loop: any EventLoop
    let limits: HTTPServerLimits
    let resources: HTTPResources
    let registry: LegacyHTTPRegistry
    let owner: LegacyHTTPSession

    init(
        on loop: any EventLoop, limits: HTTPServerLimits, server: Server, enableBackground: Bool = false,
        acknowledge: Bool = true, capabilities: JSONObject = [:], legacyVersions: [ProtocolVersion] = [.v2025_11_25]
    ) throws {
        self.loop = loop
        self.limits = limits
        resources = HTTPResources(
            limits: limits, legacyVersions: legacyVersions, enableLegacyPostSSE: true,
            enableLegacyBackgroundSSE: enableBackground
        )
        registry = try #require(resources.legacy)
        owner = LegacyHTTPSession(server: server, registry: registry)
        let initializeID = RequestID(1)
        let output = HTTPOutput(on: loop, limits: limits, resources: resources, onChange: {})
        defer { output.close() }
        let exchange = LegacyHTTPExchange(registry: registry, session: owner, requestIDs: [initializeID], initialize: true)
        guard case .accepted = output.attachLegacy(exchange, admit: { registry.reserve(exchange, output: output) }) else {
            throw PeerFailure("fixture initialize was not admitted")
        }
        owner.connection.receiveLegacyHTTP(
            id: initializeID, method: "initialize",
            params: ["protocolVersion": "2025-11-25", "capabilities": .object(capabilities), "clientInfo": ["name": "boundary", "version": "1"]],
            bytes: 128, responder: output
        )
        guard case .reply(let reply)? = output.nextAction() else { throw PeerFailure("fixture expected initialize reply") }
        try #require(reply.status == .ok)
        output.close(deliveredSessionID: owner.id)
        if acknowledge { try markInitialized() }
    }

    func markInitialized() throws {
        try #require(registry.notify(owner, method: "notifications/initialized", cancelledID: nil) == .accepted)
    }

    func admitted(_ id: RequestID = requestID) throws -> HTTPOutput {
        let lease = try #require(resources.admit(allowControlReserve: false))
        let output = HTTPOutput(
            on: loop, limits: limits, resources: resources, requestDeadline: .now() + .seconds(5),
            requestLease: lease, onChange: {}
        )
        let exchange = LegacyHTTPExchange(registry: registry, session: owner, requestIDs: [id], usesEvents: true)
        guard case .accepted = output.attachLegacy(exchange, admit: {
            registry.admit(exchange, method: "tools/call", output: output)
        }) else {
            output.close()
            throw PeerFailure("fixture tool call was not admitted")
        }
        return output
    }

    func attachBackground(to output: HTTPOutput) -> LegacyHTTPRegistry.Admission {
        let background = LegacyHTTPBackground(registry: registry, session: owner)
        return output.attachLegacyBackground(background, acceptsEvents: true, hasResumeID: false)
    }

    func admittedBackground() throws -> HTTPOutput {
        let output = HTTPOutput(on: loop, limits: limits, resources: resources, onChange: {})
        guard case .accepted = attachBackground(to: output) else {
            output.close()
            throw PeerFailure("fixture background GET was not admitted")
        }
        return output
    }

    func changeSubscription(_ method: String, uri: String, id: RequestID) throws {
        let lease = try #require(resources.admit(allowControlReserve: false))
        let output = HTTPOutput(
            on: loop, limits: limits, resources: resources, requestDeadline: .now() + .seconds(5),
            requestLease: lease, onChange: {}
        )
        defer { output.close() }
        let exchange = LegacyHTTPExchange(registry: registry, session: owner, requestIDs: [id], usesEvents: false)
        guard case .accepted = output.attachLegacy(exchange, admit: {
            registry.admit(exchange, method: method, output: output)
        }) else {
            throw PeerFailure("fixture subscription POST was not admitted")
        }
        owner.connection.receiveLegacyHTTP(id: id, method: method, params: ["uri": .string(uri)], bytes: 128, responder: output)
        guard case .reply(let reply)? = output.nextAction() else {
            throw PeerFailure("expected unary response to subscription POST")
        }
        try #require(reply.status == .ok)
        let envelope = try #require(JSONSerialization.jsonObject(with: Data(reply.body)) as? [String: Any])
        try #require(envelope["error"] == nil)
        try #require(envelope["result"] is [String: Any])
    }
}

private final class RetiringReverseWriter: LegacyHTTPResponder {
    let generationLive = Observation(true)
    let retireOnWriterCheck = Observation(false)
    let reverseRequest = Observation<RequestID?>(nil)
    let requestEnqueued = DispatchSemaphore(value: 0)

    var isAwaitingLegacyReply: Bool {
        if retireOnWriterCheck.current {
            generationLive.update { $0 = false }
        }
        return true
    }

    func completeLegacyReply(_ frame: [UInt8], profile: RevisionProfile?) -> Bool { true }

    func enqueueLegacyEvent(_ bytes: [UInt8], replacesProgress: Bool) -> Bool {
        if let frame = try? JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any],
           frame["method"] as? String == "roots/list" {
            let id = (frame["id"] as? String).map { RequestID($0) }
                ?? (frame["id"] as? Int).map { RequestID($0) }
            reverseRequest.update { $0 = id }
            requestEnqueued.signal()
        }
        return true
    }
}

@Suite(.serialized) struct HTTPLegacyOutputBoundaryTests {
    @Test func wrongRevisionCannotReapIdleSession() throws {
        try withEventLoop { loop in
            let versions: [ProtocolVersion] = [.v2025_06_18, .v2025_11_25]
            let core = modernServer { $0.supportedVersions = versions }
            let fixture = try LegacyOutputFixture(
                on: loop, limits: .init(legacySessionIdleTimeout: .seconds(1)), server: core, legacyVersions: versions
            )
            defer { fixture.registry.stop() }
            try #require(fixture.owner.isLive)

            // The fixture has no listener or sweeper. Wait past the idle deadline without looking up the session.
            _ = DispatchSemaphore(value: 0).wait(timeout: .now() + .milliseconds(1150))
            guard case .failure(let mismatch) = fixture.registry.lookup(fixture.owner.id, version: "2025-06-18") else {
                Issue.record("A mismatched revision acquired the session")
                return
            }
            #expect(mismatch.status == .badRequest)
            #expect(fixture.owner.isLive)

            guard case .failure(let expired) = fixture.registry.lookup(fixture.owner.id, version: "2025-11-25") else {
                Issue.record("A matching revision acquired the expired session")
                return
            }
            #expect(expired.status == .notFound)
            #expect(!fixture.owner.isLive)
        }
    }

    @Test func retirementDuringWriterEligibilityCheckRejectsTheReverseResponse() throws {
        try withEventLoop { loop in
            let core = legacyServer()
            try core.register(tool: ToolDefinition(name: "fixture")) { _, context in
                .text(try await context.roots("workspace").map(\.uri).joined(separator: ","))
            }
            let fixture = try LegacyOutputFixture(
                on: loop, limits: .init(), server: core, capabilities: ["roots": [:]]
            )
            defer { fixture.registry.stop() }
            let writer = RetiringReverseWriter()
            fixture.owner.connection.receiveLegacyHTTP(
                id: requestID, method: "tools/call", params: ["name": "fixture"], bytes: 75, responder: writer
            )
            try #require(writer.requestEnqueued.wait(timeout: .now() + .seconds(4)) == .success)
            let reverseID = try #require(writer.reverseRequest.current)
            try #require(writer.generationLive.current)
            writer.retireOnWriterCheck.update { $0 = true }

            let accepted = fixture.owner.connection.receiveLegacyHTTPResponses(
                [(reverseID, .success(["roots": [["uri": "file:///fixture"]]]))]
            ) {
                writer.generationLive.current
            }
            try #require(!writer.generationLive.current, "the eligible pending writer was examined")
            #expect(!accepted)
        }
    }

    @Test func reverseResponseKeepsItsAcknowledgementAfterTheLiveObservation() throws {
        try withEventLoop { loop in
            let fixture = try LegacyOutputFixture(on: loop, limits: .init(), server: legacyServer())
            defer { fixture.registry.stop() }
            let unknownID = RequestID(913)
            let reply: Result<JSONValue, MCPError> = .success(["roots": []])
            let live = Observation(true)

            // The generation is live at the admission check and retired afterwards.
            let accepted = fixture.owner.connection.receiveLegacyHTTPResponses([(unknownID, reply)]) {
                var wasLive = false
                live.update {
                    wasLive = $0
                    $0 = false
                }
                return wasLive
            }
            #expect(accepted)
            #expect(!live.current)

            let rejected = fixture.owner.connection.receiveLegacyHTTPResponses([(unknownID, reply)]) { false }
            #expect(!rejected)
        }
    }

    @Test func cancellationAfterAdmissionPreventsLateCoreRegistrationAndHeadClaim() throws {
        try withEventLoop { loop in
            let core = legacyServer()
            let entered = Observation(false)
            try core.register(tool: ToolDefinition(name: "fixture")) { _, _ in
                entered.update { $0 = true }
                return .text("must not run")
            }
            let fixture = try LegacyOutputFixture(on: loop, limits: .init(maxActiveRequests: 1), server: core)
            defer { fixture.registry.stop() }
            let output = try fixture.admitted()
            defer { output.close() }
            guard case .head? = output.nextAction() else { throw PeerFailure("fixture expected selected SSE head") }
            try #require(output.isAwaitingLegacyReply)
            try #require(fixture.registry.notify(fixture.owner, method: "notifications/cancelled", cancelledID: requestID) == .accepted)

            #expect(!output.isAwaitingLegacyReply)
            fixture.owner.connection.receiveLegacyHTTP(
                id: requestID, method: "tools/call", params: ["name": "fixture"], bytes: 75, responder: output
            )
            #expect(!entered.current)
            guard case .unavailable = output.claimStreamWrite(isHead: true, before: .now() + .seconds(5)) else {
                throw PeerFailure("cancelled response could claim its selected head")
            }
            #expect(!output.enqueueLegacyEvent(progress, replacesProgress: true))
            _ = try #require(fixture.resources.admit(allowControlReserve: false))
        }
    }

    @Test func socketLossBeforeHeadKeepsExchangeAndOrdinaryLeaseUntilDetachedTerminal() throws {
        try withEventLoop { loop in
            let fixture = try LegacyOutputFixture(on: loop, limits: .init(maxActiveRequests: 1), server: legacyServer())
            defer { fixture.registry.stop() }
            let output = try fixture.admitted()
            defer { output.close() }
            output.close(socketLost: true)
            try #require(output.isAwaitingLegacyReply)
            #expect(fixture.resources.admit(allowControlReserve: false) == nil)
            guard case .unavailable = output.claimStreamWrite(isHead: true, before: .now() + .seconds(5)) else {
                throw PeerFailure("detached output could claim its head")
            }
            _ = output.enqueueLegacyEvent(progress, replacesProgress: true)
            _ = output.completeLegacyReply(missingCapability, profile: nil)
            #expect(!output.isAwaitingLegacyReply)
            _ = try #require(fixture.resources.admit(allowControlReserve: false))
        }
    }

    @Test(arguments: [false, true])
    func claimedLegacyEventRetainsBudgetThroughDetachAndTermination(_ stop: Bool) throws {
        try withEventLoop { loop in
            let bytes = progress.count + 8
            let limits = HTTPServerLimits(maxActiveRequests: 1, maxBufferedSSEBytes: 2 * bytes)
            let fixture = try LegacyOutputFixture(on: loop, limits: limits, server: legacyServer())
            defer { fixture.registry.stop() }
            let output = try fixture.admitted()
            defer { output.close() }

            guard case .head? = output.nextAction() else { throw PeerFailure("fixture expected SSE head") }
            try checkClaimed(output.claimStreamWrite(isHead: true, before: .now() + .seconds(5)))
            try #require(output.enqueueLegacyEvent(progress, replacesProgress: true))
            guard case .event(let pending)? = output.nextAction() else { throw PeerFailure("fixture expected queued event") }
            #expect(pending.frame == progress)
            try checkClaimed(output.claimStreamWrite(isHead: false, before: .now() + .seconds(5)))
            try #require(output.enqueueLegacyEvent(progress, replacesProgress: false))
            #expect(!fixture.resources.adjustEventBytes(by: 1))
            output.close(socketLost: true)
            // Only the unclaimed event is refunded by detach. Fill that space
            // independently so an erroneous refund of the pending frame is observable.
            try #require(fixture.resources.adjustEventBytes(by: bytes))
            defer { _ = fixture.resources.adjustEventBytes(by: -bytes) }
            #expect(!fixture.resources.adjustEventBytes(by: 1))
            if stop {
                fixture.registry.stop()
            } else {
                try #require(fixture.registry.delete(fixture.owner))
            }
            #expect(!output.isAwaitingLegacyReply)
            _ = try #require(fixture.resources.admit(allowControlReserve: false))
            #expect(!fixture.resources.adjustEventBytes(by: 1))

            let writerPromise = loop.makePromise(of: Void.self)
            writerPromise.futureResult.whenComplete { _ in output.eventSettled() }
            writerPromise.fail(PeerFailure("fixture write failed"))
            // The promise settles on its owning event loop. Resource checks happen on
            // that same loop, after the callback, so a detach cannot masquerade as settlement.
            try #require(fixture.resources.adjustEventBytes(by: bytes))
            defer { _ = fixture.resources.adjustEventBytes(by: -bytes) }
            output.close(socketLost: true)
            #expect(!fixture.resources.adjustEventBytes(by: 1))
        }
    }

    @Test func exactlyTwoControlLeasesRemainWhenPrimaryIsFull() throws {
        let limits = HTTPServerLimits(maxActiveRequests: 1)
        let resources = HTTPResources(limits: limits, legacyVersions: [.v2025_11_25], enableLegacyPostSSE: true)
        var ordinary = resources.admit(allowControlReserve: true)
        try #require(ordinary?.controlOnly == false)
        var first = resources.admit(allowControlReserve: true)
        let second = try #require(resources.admit(allowControlReserve: true))
        defer { withExtendedLifetime(second) {} }
        try #require(first?.controlOnly == true)
        try #require(second.controlOnly)
        #expect(resources.admit(allowControlReserve: false) == nil)
        #expect(resources.admit(allowControlReserve: true) == nil)

        first = nil
        let recycledControl = try #require(resources.admit(allowControlReserve: true))
        try #require(recycledControl.controlOnly)
        defer { withExtendedLifetime(recycledControl) {} }
        #expect(resources.admit(allowControlReserve: true) == nil)

        ordinary = nil
        let recycledPrimary = try #require(resources.admit(allowControlReserve: false))
        #expect(!recycledPrimary.controlOnly)
        withExtendedLifetime(recycledPrimary) {
            #expect(resources.admit(allowControlReserve: true) == nil)
        }
    }
}


extension HTTPLegacyOutputBoundaryTests {
    @Test func newBackgroundEventSkipsExpiredOldestStreamBeforeTimerCleanup() throws {
        try withEventLoop { loop in
            let core = legacyServer()
            try core.register(tool: ToolDefinition(name: "initial")) { _, _ in .text("initial") }
            let limits = HTTPServerLimits(maxSubscriptions: 2, subscriptionLifetime: .seconds(2))
            let fixture = try LegacyOutputFixture(on: loop, limits: limits, server: core, enableBackground: true)
            defer { fixture.registry.stop() }

            let oldest = try fixture.admittedBackground()
            defer { oldest.close() }
            guard case .head? = oldest.nextAction() else { throw PeerFailure("expected oldest SSE HEAD") }
            try checkClaimed(oldest.claimStreamWrite(isHead: true, before: .now() + .seconds(5)))
            let oldestDeadline = try #require(oldest.subscriptionDeadline)

            // This fixture runs as one event-loop task. Hold that task through expiry so
            // the oldest GET stays registered and its timer and writer cannot clean it up.
            while NIODeadline.now() + .seconds(1) < oldestDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            try #require(NIODeadline.now() < oldestDeadline)
            let younger = try fixture.admittedBackground()
            defer { younger.close() }
            guard case .head? = younger.nextAction() else { throw PeerFailure("expected younger SSE HEAD") }
            try checkClaimed(younger.claimStreamWrite(isHead: true, before: .now() + .seconds(5)))
            let youngerDeadline = try #require(younger.subscriptionDeadline)
            while NIODeadline.now() < oldestDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            try #require(NIODeadline.now() < youngerDeadline)

            try core.register(tool: ToolDefinition(name: "changed-after-expiry")) { _, _ in .text("new") }
            guard case .event(let event)? = younger.nextAction() else {
                throw PeerFailure("live background GET did not receive an event published after the oldest GET expired")
            }
            let message = try #require(JSONSerialization.jsonObject(with: Data(event.frame)) as? [String: Any])
            #expect(message["method"] as? String == "notifications/tools/list_changed")
            #expect(message["id"] == nil)
            try checkClaimed(younger.claimStreamWrite(isHead: false, before: .now() + .seconds(5)))
            younger.eventSettled()
        }
    }
}


extension HTTPLegacyOutputBoundaryTests {
    @Test(arguments: [false, true])
    func backgroundAdmissionRequiresAckAndRetirementPreventsHeadClaim(_ stop: Bool) throws {
        try withEventLoop { loop in
            let limits = HTTPServerLimits(maxSubscriptions: 1)
            let fixture = try LegacyOutputFixture(
                on: loop, limits: limits, server: legacyServer(), enableBackground: true, acknowledge: false
            )
            defer { fixture.registry.stop() }
            let beforeAck = HTTPOutput(on: loop, limits: limits, resources: fixture.resources, onChange: {})
            defer { beforeAck.close() }
            guard case .rejected(.badRequest, retirement: _) = fixture.attachBackground(to: beforeAck) else {
                throw PeerFailure("expected bad request for background GET before initialized ACK")
            }
            try #require(beforeAck.nextAction() == nil)

            try fixture.markInitialized()
            let afterAck = try fixture.admittedBackground()
            defer { afterAck.close() }
            guard case .head? = afterAck.nextAction() else { throw PeerFailure("expected SSE HEAD after initialized ACK") }
            if stop {
                fixture.registry.stop()
            } else {
                try #require(fixture.registry.delete(fixture.owner))
            }
            guard case .unavailable = afterAck.claimStreamWrite(isHead: true, before: .now() + .seconds(5)) else {
                throw PeerFailure("retired background GET could claim its selected HEAD")
            }
        }
    }

    @Test(arguments: [false, true])
    func retirementRefundsQueuedBackgroundBytesButKeepsClaimedWriteCharged(_ stop: Bool) throws {
        try withEventLoop { loop in
            let core = legacyServer()
            try core.register(tool: ToolDefinition(name: "seed")) { _, _ in .text("seed") }
            let capacity = 4096
            let limits = HTTPServerLimits(maxBufferedSSEBytes: capacity, maxSubscriptions: 1)
            let fixture = try LegacyOutputFixture(on: loop, limits: limits, server: core, enableBackground: true)
            defer { fixture.registry.stop() }
            let output = try fixture.admittedBackground()
            defer { output.close() }
            guard case .head? = output.nextAction() else { throw PeerFailure("expected SSE HEAD") }
            try checkClaimed(output.claimStreamWrite(isHead: true, before: .now() + .seconds(5)))

            try core.register(tool: ToolDefinition(name: "first-change")) { _, _ in .text("first") }
            guard case .event(let pending)? = output.nextAction() else { throw PeerFailure("expected first tool change") }
            try checkClaimed(output.claimStreamWrite(isHead: false, before: .now() + .seconds(5)))
            try core.register(tool: ToolDefinition(name: "second-change")) { _, _ in .text("second") }
            // Both list-change frames have the same bytes, including their SSE envelope.
            let charge = pending.frame.count + 8
            let spare = capacity - 2 * charge
            try #require(spare > 0)
            try #require(fixture.resources.adjustEventBytes(by: spare))
            defer { _ = fixture.resources.adjustEventBytes(by: -spare) }
            try #require(!fixture.resources.adjustEventBytes(by: 1))

            if stop {
                fixture.registry.stop()
            } else {
                try #require(fixture.registry.delete(fixture.owner))
            }
            try core.register(tool: ToolDefinition(name: "after-retirement")) { _, _ in .text("retired") }
            try #require(fixture.resources.adjustEventBytes(by: charge))
            defer { _ = fixture.resources.adjustEventBytes(by: -charge) }
            try #require(!fixture.resources.adjustEventBytes(by: 1))
            guard case .unavailable = output.claimStreamWrite(isHead: false, before: .now() + .seconds(5)) else {
                throw PeerFailure("retired background GET could claim a new event")
            }

            let write = loop.makePromise(of: Void.self)
            write.futureResult.whenComplete { _ in output.eventSettled() }
            write.fail(PeerFailure("fixture pending background write failed"))
            try #require(fixture.resources.adjustEventBytes(by: charge))
            defer { _ = fixture.resources.adjustEventBytes(by: -charge) }
            #expect(!fixture.resources.adjustEventBytes(by: 1))
        }
    }

    @Test func unsubscribeLetsTheClaimedUpdateSettleAndExcludesNewUpdates() throws {
        try withEventLoop { loop in
            let core = legacyServer()
            let uri = "fixture://precommitted"
            let marker = "fixture://marker"
            try core.register(resource: ResourceDefinition(uri: uri, name: "precommitted")) { _, _ in [] }
            let fixture = try LegacyOutputFixture(on: loop, limits: .init(), server: core, enableBackground: true)
            defer { fixture.registry.stop() }
            try fixture.changeSubscription("resources/subscribe", uri: uri, id: RequestID(2))
            try fixture.changeSubscription("resources/subscribe", uri: marker, id: RequestID(3))

            let output = try fixture.admittedBackground()
            defer { output.close() }
            guard case .head? = output.nextAction() else { throw PeerFailure("expected SSE HEAD") }
            try checkClaimed(output.claimStreamWrite(isHead: true, before: .now() + .seconds(5)))

            core.notifyResourceUpdated(uri: uri)
            guard case .event(let pending)? = output.nextAction() else { throw PeerFailure("expected precommitted update") }
            try checkClaimed(output.claimStreamWrite(isHead: false, before: .now() + .seconds(5)))
            let write = loop.makePromise(of: Void.self)
            let delivered = Observation<String?>(nil)
            let pendingBytes = Data(pending.frame)
            write.futureResult.whenSuccess {
                let message = try? JSONSerialization.jsonObject(with: pendingBytes) as? [String: Any]
                let params = message?["params"] as? [String: Any]
                delivered.update { $0 = params?["uri"] as? String }
                output.eventSettled()
            }

            try fixture.changeSubscription("resources/unsubscribe", uri: uri, id: RequestID(4))
            #expect(delivered.current == nil)
            core.notifyResourceUpdated(uri: uri)
            core.notifyResourceUpdated(uri: marker)
            write.succeed(())
            try #require(delivered.current == uri)
            guard case .event(let next)? = output.nextAction() else { throw PeerFailure("expected marker update") }
            let message = try #require(JSONSerialization.jsonObject(with: Data(next.frame)) as? [String: Any])
            #expect(message["method"] as? String == "notifications/resources/updated")
            #expect((message["params"] as? [String: Any])?["uri"] as? String == marker)
            try checkClaimed(output.claimStreamWrite(isHead: false, before: .now() + .seconds(5)))
            output.eventSettled()
            #expect(output.nextAction() == nil)
        }
    }
}

@Suite(.serialized) struct HTTPLegacyReplayOutputBoundaryTests {
    @Test func retainedByteBufferSliceKeepsTheBudgetChargedUntilItsLastRelease() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let loop = group.next()
        let capacity = 4 << 20
        var configuration = HTTPServerLimits()
        configuration.maxLegacyReplayBytesPerStream = capacity
        configuration.maxLegacyReplayBytesPerSession = capacity
        configuration.maxBufferedLegacyReplayBytes = capacity
        let limits = configuration
        let budget = LegacyReplayBudget(limits: limits)
        let probeSession = LegacyReplayBudget.Account()
        let probeStream = LegacyReplayBudget.Account()

        var slice: ByteBuffer? = try loop.submit {
            let fixture = try LegacyOutputFixture(on: loop, limits: limits, server: legacyServer())
            defer { fixture.registry.stop() }
            return try Self.retiredFrameSlice(fixture: fixture, budget: budget)
        }.wait()
        // Off-loop retirement queues a final wake. Cross the event loop after it
        // runs so the held slice is the only frame storage affecting admission.
        try loop.submit {}.wait()

        withExtendedLifetime(slice) {
            let reserved = try? budget.reserve(session: probeSession, stream: probeStream, bytes: capacity)
            #expect(reserved == nil)
        }
        slice = nil
        _ = try budget.reserve(session: probeSession, stream: probeStream, bytes: capacity)
    }

    private static func retiredFrameSlice(
        fixture: LegacyOutputFixture, budget: LegacyReplayBudget
    ) throws -> ByteBuffer {
        let writer = LegacyReplayStream.Writer(loop: fixture.loop, wake: {})
        let stream = try #require(LegacyReplayStream.make(
            session: fixture.owner, limits: fixture.limits, budget: budget,
            deadline: .now() + .seconds(10), writer: writer, reclaim: { _ in false }
        ))
        let original = try frame(from: stream, writer: writer)
        try #require(original.readableBytes > 1)
        let slice = try #require(original.getSlice(at: original.readerIndex + 1, length: original.readableBytes - 1))
        let disposed = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            stream.detachForRetirement()?.finish(reclaiming: true)
            disposed.signal()
        }
        try #require(disposed.wait(timeout: .now() + .seconds(2)) == .success)
        return slice
    }

    @Test func sameLoopReplacementFencesAFrameReadByThePriorWriter() throws {
        try withEventLoop { loop in
            let limits = HTTPServerLimits()
            let fixture = try LegacyOutputFixture(on: loop, limits: limits, server: legacyServer())
            defer { fixture.registry.stop() }

            let oldWriter = LegacyReplayStream.Writer(loop: loop, wake: {})
            let stream = try #require(LegacyReplayStream.make(
                session: fixture.owner, limits: limits, budget: LegacyReplayBudget(limits: limits),
                deadline: .now() + .seconds(10), writer: oldWriter, reclaim: { _ in false }
            ))
            defer { stream.retire() }
            let selected = try Self.frame(from: stream, writer: oldWriter)
            try #require(stream.allowsWrite(oldWriter))

            try #require(stream.publish(progress, terminal: false, reclaim: { _ in false }))
            let replacement = LegacyReplayStream.Writer(loop: loop, wake: {})
            try #require(stream.attach(replacement, after: 0))
            withExtendedLifetime(selected) {
                #expect(!stream.allowsWrite(oldWriter))
            }
            let resumedFrame = try Self.frame(from: stream, writer: replacement)
            let resumedText = String(decoding: resumedFrame.readableBytesView, as: UTF8.self)
            #expect(resumedText.contains(String(decoding: progress, as: UTF8.self)))
            #expect(stream.allowsWrite(replacement))
        }
    }

    @Test func offLoopRetirementInvalidatesASelectedWriteBeforeItsFinalClaim() throws {
        try withEventLoop { loop in
            let limits = HTTPServerLimits()
            let fixture = try LegacyOutputFixture(on: loop, limits: limits, server: legacyServer())
            defer { fixture.registry.stop() }

            let writer = LegacyReplayStream.Writer(loop: loop, wake: {})
            let stream = try #require(LegacyReplayStream.make(
                session: fixture.owner, limits: limits, budget: LegacyReplayBudget(limits: limits),
                deadline: .now() + .seconds(10), writer: writer, reclaim: { _ in false }
            ))
            defer { stream.retire() }
            let selected = try Self.frame(from: stream, writer: writer)
            try #require(stream.allowsWrite(writer))

            // Keep the event loop inside this task while retirement runs
            // elsewhere, so a queued wake cannot advance the writer first.
            let retired = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                stream.retire()
                retired.signal()
            }
            try #require(retired.wait(timeout: .now() + .seconds(2)) == .success)
            withExtendedLifetime(selected) {
                #expect(!stream.allowsWrite(writer))
            }
        }
    }

    private static func frame(
        from stream: LegacyReplayStream, writer: LegacyReplayStream.Writer
    ) throws -> ByteBuffer {
        guard case .frame(let buffer) = stream.read(writer) else {
            throw PeerFailure("expected a production replay frame")
        }
        return buffer
    }
}
