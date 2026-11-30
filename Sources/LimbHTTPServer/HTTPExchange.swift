import LimbCore
import LimbServer
import NIOCore
import NIOHTTP1

/// Counts raw request-head octets before NIO accumulates them. Both this handler and the
/// exchange that controls it run on the same socket's event loop.
final class HTTPHeaderGate: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    private enum Stage { case headers, body, discard }

    private enum Field {
        case start
        case name([UInt8], next: Int)
        case framingValue
        case other

        private static let contentLength = Array("content-length:".utf8)
        private static let transferEncoding = Array("transfer-encoding:".utf8)

        mutating func needsParserSpace(_ byte: UInt8) -> Bool {
            switch self {
            case .start:
                switch byte {
                case 67, 99: self = .name(Self.contentLength, next: 1)
                case 84, 116: self = .name(Self.transferEncoding, next: 1)
                default: self = .other
                }
            case .name(let name, let next):
                let folded = (65...90).contains(byte) ? byte + 32 : byte
                if folded == name[next] {
                    let offset = next + 1
                    self = offset == name.count ? .framingValue : .name(name, next: offset)
                } else {
                    self = .other
                }
            case .framingValue:
                return byte == 9
            case .other:
                break
            }
            return false
        }
    }

    private let limits: HTTPServerLimits
    private var stage = Stage.headers
    private var field = Field.start
    private var bytes = 0
    private var count = 0
    private var startLine = true
    private var lineIsEmpty = true
    private var sawCR = false
    private var rawBodyGap = 0
    private var deliveredBody = false

    init(limits: HTTPServerLimits) {
        self.limits = limits
    }

    func discardInbound() {
        stage = .discard
    }

    func didReceiveBody() {
        deliveredBody = true
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard stage != .discard else { return }
        let buffer = unwrapInboundIn(data)
        var parserBuffer: ByteBuffer?
        var wireBodyBytes = buffer.readableBytes
        if stage == .headers {
            for byte in buffer.readableBytesView {
                wireBodyBytes -= 1
                guard bytes < limits.maxHeaderBytes else { return reject(.requestHeaderFieldsTooLarge, context) }
                bytes += 1
                if sawCR {
                    guard byte == 10 else { return reject(.badRequest, context) }
                    if lineIsEmpty {
                        guard !startLine else { return reject(.badRequest, context) }
                        stage = .body
                        break
                    }
                    startLine = false
                    sawCR = false
                    lineIsEmpty = true
                    field = .start
                } else if byte == 13 {
                    sawCR = true
                } else {
                    guard byte != 10 else { return reject(.badRequest, context) }
                    if lineIsEmpty, !startLine {
                        guard byte != 32, byte != 9 else { return reject(.badRequest, context) }
                        guard count < limits.maxHeaderCount else {
                            return reject(.requestHeaderFieldsTooLarge, context)
                        }
                        count += 1
                    }
                    if !startLine, field.needsParserSpace(byte) {
                        // llhttp accepts SP as trailing OWS for these two framing fields.
                        // Preserve raw limits and offsets by replacing HTAB one byte at a time.
                        // Interior whitespace still fails the framing field's value grammar.
                        if parserBuffer == nil { parserBuffer = buffer }
                        parserBuffer?.setInteger(UInt8(32), at: buffer.writerIndex - wireBodyBytes - 1)
                    }
                    lineIsEmpty = false
                }
            }
        }
        deliveredBody = false
        context.fireChannelRead(parserBuffer.map(wrapInboundOut) ?? data)
        guard stage == .body else { return }
        // The decoder may buffer chunk extensions and trailers without producing a body
        // part. Limit wire data scanned between body parts as well as the decoded body.
        if deliveredBody {
            rawBodyGap = 0
        } else if wireBodyBytes > limits.maxHeaderBytes - rawBodyGap {
            reject(.requestHeaderFieldsTooLarge, context)
        } else {
            rawBodyGap += wireBodyBytes
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event as? ChannelEvent == .inputClosed, stage != .discard {
            // A partial request has no response path to preserve.
            context.close(promise: nil)
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    private func reject(_ status: HTTPResponseStatus, _ context: ChannelHandlerContext) {
        discardInbound()
        context.fireErrorCaught(HTTPHeadError(status))
    }
}

final class HTTPExchangeHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    static let responseEncoderName = "limb-http-response-encoder"

    private enum Stage {
        case headers
        case body(HTTPHead, session: LegacyHTTPSession?)
        case processing
        case streaming
        case responding
        case closed
    }

    private let server: Server
    private let configuration: HTTPServerConfiguration
    private let resources: HTTPResources
    private let acceptedAt: NIODeadline
    private let requestDeadline: NIODeadline
    private let headerGate: HTTPHeaderGate
    private var stage = Stage.headers
    private var active: HTTPRequestLease?
    private var legacySSECandidate = false
    private var protectedGET = false
    private var reserved = 0
    private var body: [UInt8] = []
    private var output: HTTPOutput?
    private var bodyDeadline = NIODeadline.distantFuture
    private var readTimer: Scheduled<Void>?
    private var processingTask: Task<Void, Never>?
    private var authorizationTimer: Task<Void, Never>?
    private var deliveryTask: Task<Void, Never>?
    private var requestTimer: Scheduled<Void>?
    private var writeTimer: Scheduled<Void>?
    private var lifetimeTimer: Scheduled<Void>?
    private var drainTimer: Scheduled<Void>?
    private var drainDeadline: NIODeadline?
    private var acknowledged = false
    private var finishingSubscription = false
    private var writing = false
    private struct TerminalWrite {
        enum Part: Int {
            case head = 1, body = 2, end = 4
        }
        var next = Part.head
        var completed = 0
        var deadline: NIODeadline
        var submitting = true
    }
    private var terminalWrite: TerminalWrite?

    init(
        server: Server, configuration: HTTPServerConfiguration, resources: HTTPResources,
        acceptedAt: NIODeadline, headerGate: HTTPHeaderGate
    ) {
        self.server = server
        self.configuration = configuration
        self.resources = resources
        self.acceptedAt = acceptedAt
        requestDeadline = acceptedAt + configuration.limits.requestTimeout.nioTime
        self.headerGate = headerGate
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let isolated = NIOLoopBound((self, context), eventLoop: context.eventLoop)
        readTimer = context.eventLoop.scheduleTask(
            deadline: acceptedAt + configuration.limits.headerReadTimeout.nioTime
        ) {
            let (handler, context) = isolated.value
            handler.respond(HTTPReply(.requestTimeout), context)
        }
        requestTimer = context.eventLoop.scheduleTask(deadline: requestDeadline) {
            let (handler, context) = isolated.value
            handler.requestExpired(context)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // Ignore pipelined messages once the first message is complete.
        switch (stage, unwrapInboundIn(data)) {
        case (.headers, .head(let head)): receiveHead(head, context)
        case (.body(let head, _), .body(let bytes)): receiveBody(bytes, head, context)
        case (.body(let head, let session), .end(let trailers)):
            guard trailers == nil || trailers?.isEmpty == true else { return respond(HTTPReply(.badRequest), context) }
            completeBody(head, session: session, context)
        default: break
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        switch stage {
        case .headers, .body:
            if let headError = error as? HTTPHeadError {
                respond(HTTPReply(headError.status), context)
            } else if let parseError = error as? HTTPParserError {
                respond(HTTPReply(parseError == .headerOverflow ? .requestHeaderFieldsTooLarge : .badRequest), context)
            } else {
                context.close(promise: nil)
            }
        case .processing, .streaming:
            // The decoder may already have received the next pipelined head in the same read.
            if !(error is HTTPParserError) { abort(context, socketLost: true) }
        case .responding, .closed: break
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event as? ChannelEvent == .inputClosed {
            // A GET error response can already be in flight when the read half closes.
            if protectedGET, case .responding = stage { return }
            if legacySSECandidate || output?.isLegacyBackground == true || output?.isReplayWriter == true,
                output?.receiveInputFIN() == true { return }
            return abort(context, socketLost: true)
        }
        guard let stopping = event as? HTTPListenerStopping else {
            return context.fireUserInboundEventTriggered(event)
        }
        guard case .streaming = stage, acknowledged, output?.isLegacyBackground != true,
            output?.isReplayWriter != true else {
            return abort(context)
        }
        finishSubscription(reason: "server is shutting down", by: stopping.deadline, context)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finishExchange(socketLost: true)
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        // A child can be closed during bootstrap, before it ever became active.
        finishExchange(socketLost: true)
    }

    private func finishExchange(socketLost: Bool) {
        closeExchange(socketLost: socketLost)
        stage = .closed
        writeTimer?.cancel()
        writeTimer = nil
        terminalWrite = nil
        endActiveRequest()
    }

    private func endActiveRequest() {
        active = nil
    }

    private var maxBodyBytes: Int {
        min(configuration.limits.maxBodyBytes, server.configuration.budgets.maxFrameBytes)
    }

    private func receiveHead(_ head: HTTPRequestHead, _ context: ChannelHandlerContext) {
        let receivedAt = NIODeadline.now()
        if receivedAt >= acceptedAt + configuration.limits.headerReadTimeout.nioTime {
            return respond(HTTPReply(.requestTimeout), context)
        }
        let legacy = resources.legacy
        let modernEnabled = server.configuration.supportedVersions.contains(.v2026_07_28)

        func rejectHead(_ error: HTTPHeadError) {
            var allowedMethods = "POST"
            if error.status == .methodNotAllowed, let legacy {
                let versions = head.headers[LegacyHTTPRegistry.versionHeader]
                let selectsModern = modernEnabled && versions.count == 1
                    && HTTPHead.trimOWS(versions[0][...]) == ProtocolVersion.v2026_07_28.rawValue
                if !selectsModern {
                    allowedMethods = legacy.enableBackgroundSSE || legacy.enableReplay ? "POST, GET, DELETE" : "POST, DELETE"
                }
            }
            respond(HTTPReply(error.status), context, allowedMethods: error.allowedMethods ?? allowedMethods)
        }

        let checked: HTTPHead
        switch HTTPHead.validate(
            head, port: context.channel.localAddress?.port, configuration: configuration,
            legacyEnabled: legacy != nil
        ) {
        case .failure(let error): return rejectHead(error)
        case .success(let head): checked = head
        }

        var session: LegacyHTTPSession?
        if let legacy, checked.method != .POST, checked.publication == nil, resources.authorization == nil {
            switch legacy.prepareControl(checked, modernEnabled: modernEnabled) {
            case .failure(let error): return rejectHead(error)
            case .success(let owner): session = owner
            }
        }
        if checked.method == .GET, let length = checked.length, length != 0 {
            return respond(HTTPReply(.badRequest), context)
        }
        if let length = checked.length {
            guard length <= maxBodyBytes else { return respond(HTTPReply(.payloadTooLarge), context) }
            guard resources.reserveBody(length) else { return respond(HTTPReply(.serviceUnavailable), context) }
            reserved = length
        }
        let expect = checked.headers["expect"]
        if !expect.isEmpty, expect.count != 1 || expect[0].lowercased() != "100-continue" {
            return respond(HTTPReply(.expectationFailed), context)
        }
        stage = .body(checked, session: session)

        let isolated = NIOLoopBound((self, context), eventLoop: context.eventLoop)
        readTimer?.cancel()
        bodyDeadline = receivedAt + configuration.limits.bodyReadTimeout.nioTime
        readTimer = context.eventLoop.scheduleTask(deadline: bodyDeadline) {
            let (handler, context) = isolated.value
            handler.respond(HTTPReply(.requestTimeout), context)
        }

        if !expect.isEmpty {
            context.writeAndFlush(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .continue))), promise: nil)
        }
    }

    private func receiveBody(_ bytes: ByteBuffer, _ head: HTTPHead, _ context: ChannelHandlerContext) {
        guard NIODeadline.now() < bodyDeadline else { return respond(HTTPReply(.requestTimeout), context) }
        if head.method == .GET, bytes.readableBytes != 0 {
            return respond(HTTPReply(.badRequest), context)
        }
        guard bytes.readableBytes <= maxBodyBytes - body.count else {
            return respond(HTTPReply(.payloadTooLarge), context)
        }
        if head.length == nil {
            guard resources.reserveBody(bytes.readableBytes) else {
                return respond(HTTPReply(.serviceUnavailable), context)
            }
            reserved += bytes.readableBytes
        }
        body.append(contentsOf: bytes.readableBytesView)
        headerGate.didReceiveBody()
    }

    private func completeBody(_ head: HTTPHead, session: LegacyHTTPSession?, _ context: ChannelHandlerContext) {
        guard NIODeadline.now() < bodyDeadline else { return respond(HTTPReply(.requestTimeout), context) }
        if let expected = head.length, body.count != expected {
            return respond(HTTPReply(.badRequest), context)
        }
        guard NIODeadline.now() < requestDeadline else {
            return respond(HTTPReply(.gatewayTimeout), context)
        }
        if let publication = head.publication {
            return respond(body.isEmpty ? publication.reply : HTTPReply(.badRequest), context)
        }
        let legacy = resources.legacy
        if head.method == .GET, let session, let legacy {
            return openLegacyBackground(head, background: .init(registry: legacy, session: session), context)
        }
        let modernEnabled = server.configuration.supportedVersions.contains(.v2026_07_28)
        let postPreflight = head.method == .POST
            ? legacy?.preflightPost(head.headers, modernEnabled: modernEnabled) : nil
        let authorizer = resources.authorization
        if authorizer == nil, !modernEnabled, case .invalidVersion? = postPreflight {
            return respond(HTTPReply(.badRequest), context)
        }
        let postLookup: Result<LegacyHTTPSession, HTTPHeadError>?
        if authorizer == nil, case .session(let id, let version)? = postPreflight, let legacy, legacy.allowsPostControlLookup(for: id) {
            // The body can still select the modern profile on a mixed listener.
            postLookup = legacy.inspect(id, version: version)
        } else {
            postLookup = nil
        }
        legacySSECandidate = postLookup != nil
        let protectedControlCandidate = authorizer != nil && legacy != nil
            && (head.method == .DELETE || postPreflight != nil)
        let isControlCandidate = protectedControlCandidate || (try? postLookup?.get()) != nil
            || legacy?.allowsStreaming == true && session != nil && body.isEmpty
        let protectedGET = authorizer != nil && head.method == .GET
        let active = protectedGET ? nil : resources.admit(allowControlReserve: isControlCandidate)
        let saturatedLegacyStatus: HTTPResponseStatus?
        if active != nil || authorizer != nil {
            saturatedLegacyStatus = nil
        } else if case .failure(let error)? = postLookup {
            saturatedLegacyStatus = error.status
        } else {
            switch postPreflight {
            case .invalidVersion?: saturatedLegacyStatus = .badRequest
            case .session(let id, let version)? where postLookup == nil:
                if case .failure(let error)? = legacy?.inspect(id, version: version) {
                    saturatedLegacyStatus = error.status
                } else {
                    saturatedLegacyStatus = nil
                }
            default: saturatedLegacyStatus = nil
            }
        }
        guard protectedGET || active != nil || saturatedLegacyStatus != nil else {
            return respond(HTTPReply(.serviceUnavailable), context)
        }
        self.active = active
        self.protectedGET = protectedGET
        let controlOnly = active?.controlOnly == true
        if authorizer != nil && (head.method == .GET || postPreflight != nil) { legacySSECandidate = true }
        let output = startProcessing(context, requestLease: active)
        let eventLoop = context.eventLoop
        let isolated = NIOLoopBound((self, context), eventLoop: eventLoop)
        let rejectAdmission: @Sendable (HTTPReply) -> Void = { reply in
            if protectedGET {
                eventLoop.execute {
                    let (handler, context) = isolated.value
                    guard handler.output === output, case .processing = handler.stage else { return }
                    handler.respond(reply, context)
                }
            } else {
                output.reject(reply)
            }
        }
        // Parsing and building a list may do substantial work. Keep the event loop free
        // to handle disconnects and deadlines while the bounded body is in use.
        processingTask = Task.detached { [server, body, reserved, resources, requestDeadline] in
            defer { resources.releaseBody(reserved) }
            guard !output.isClosed else { return }
            let admission: OperationAdmission?
            if let authorizer {
                let deadline = authorizer.deadline()
                do {
                    let verified = try await authorizer.verify(head.headers, deadline: deadline)
                    guard !Task.isCancelled, output.configureAuthorization(verified, authority: authorizer) else { return }
                    admission = OperationAdmission(authorizer: authorizer, request: verified, deadline: deadline, registry: server.snapshot)
                    eventLoop.execute {
                        let (handler, context) = isolated.value
                        handler.scheduleAuthorizationExpiry(verified, output: output, context)
                    }
                } catch {
                    return rejectAdmission(authorizer.reply(error))
                }
            } else {
                admission = nil
            }
            if let admission, head.method != .POST, let legacy = resources.legacy {
                let identity = LegacySessionIdentity.verified(admission.request.access.principal)
                let owner: LegacyHTTPSession
                switch legacy.prepareControl(head, modernEnabled: modernEnabled, identity: identity) {
                case .failure(let failure):
                    return rejectAdmission(HTTPReply(failure.status))
                case .success(let session):
                    owner = session
                }
                guard body.isEmpty else { return rejectAdmission(HTTPReply(.badRequest)) }
                let cursors = head.headers["last-event-id"]
                let resume = head.method == .GET && cursors.contains { !$0.isEmpty }
                let action: VerifiedTransportAction.Kind = head.method == .DELETE ? .deleteSession : resume ? .resume : .openStream
                let expectedReplay: LegacyReplayStream?
                if resume {
                    guard let stream = legacy.replayForAuthorization(owner, cursors: cursors), stream.origin != nil else {
                        return rejectAdmission(HTTPReply(.badRequest))
                    }
                    expectedReplay = stream
                } else {
                    expectedReplay = nil
                }
                let origin = expectedReplay?.origin
                if let rejection = await admission.authorize([.init(
                    action, originatingOperation: origin?.operations.first, originatingTransportKind: origin?.transportKind
                )]) { return rejectAdmission(rejection) }
                if let origin, !origin.operations.isEmpty, let rejection = await admission.authorize(origin.operations) {
                    return rejectAdmission(rejection)
                }
                guard !output.isClosed, owner.isLive else { return rejectAdmission(HTTPReply(.notFound)) }
                if head.method == .DELETE {
                    return rejectAdmission(HTTPReply(legacy.delete(owner, request: admission.request) ? .noContent : .notFound))
                }
                output.configureOrigin([], session: owner, transport: action)
                eventLoop.execute {
                    let (handler, context) = isolated.value
                    guard !output.isClosed else { return }
                    handler.openLegacyBackground(
                        head, background: .init(registry: legacy, session: owner), context, output: output,
                        expectedReplay: expectedReplay)
                }
                return
            }
            if let session, let legacy = resources.legacy {
                guard body.isEmpty else { return output.reject(HTTPReply(.badRequest)) }
                guard NIODeadline.now() < requestDeadline else { return }
                output.reject(HTTPReply(legacy.delete(session) ? .noContent : .notFound))
                return
            }
            if let saturatedLegacyStatus, !modernEnabled {
                return output.reject(HTTPReply(saturatedLegacyStatus))
            }
            let parsed = HTTPRequest.parse(body: body, configuration: server.configuration)
            guard !output.isClosed, NIODeadline.now() < requestDeadline else { return }
            let selectsLegacy = resources.legacy != nil && LegacyHTTPRegistry.selectsLegacy(
                headers: head.headers, parsed: parsed, modernEnabled: modernEnabled)
            if let saturatedLegacyStatus {
                // Parse only to let a modern body select its profile. Never dispatch with no lease.
                return output.reject(HTTPReply(selectsLegacy ? saturatedLegacyStatus : .serviceUnavailable))
            }
            if let legacy = resources.legacy, selectsLegacy {
                await legacy.handlePost(
                    parsed, headers: head.headers, bytes: body.count, server: server, output: output,
                    controlOnly: controlOnly, admission: admission)
                return
            }
            guard !controlOnly else { return output.reject(HTTPReply(.serviceUnavailable)) }
            let validated = parsed.flatMap {
                HTTPRequest.validate($0, headers: head.headers, configuration: server.configuration)
            }
            switch validated {
            case .failure(let error): output.reject(error.reply)
            case .success(let request):
                guard NIODeadline.now() < requestDeadline else {
                    output.reject(HTTPReply(.gatewayTimeout))
                    return
                }
                if let admission {
                    if request.method == "tools/call", let name = request.params["name"]?.stringValue,
                        let mappings = admission.registry.httpToolHeaders(named: name),
                        let mismatch = request.validateToolHeaders(mappings, in: head.headers)
                    {
                        return output.reject(HTTPReply(.badRequest, id: request.id, error: mismatch))
                    }
                    let operation = VerifiedOperation(method: request.method, params: request.params,
                                                      isNotification: false, registry: admission.registry)
                    if let rejection = await admission.authorize([operation]) { return output.reject(rejection) }
                    output.configureOrigin([operation])
                }
                guard !output.isClosed else { return }
                let connection = server.connectHTTP(to: output, receivesEvents: request.isSubscription)
                guard output.attach(connection: connection, request: request) else {
                    connection.cancelHTTP(id: request.id)
                    return
                }
                if let error = connection.receiveHTTP(
                    id: request.id, method: request.method, params: request.params, bytes: body.count,
                    snapshot: admission?.registry, access: admission?.request.access.requestContext,
                    validateToolHeaders: { request.validateToolHeaders($0, in: head.headers) }
                ) {
                    output.reject(HTTPReply(.badRequest, id: request.id, error: error))
                }
            }
        }
        reserved = 0
        body = []
    }

    private func startProcessing(
        _ context: ChannelHandlerContext, requestLease: HTTPRequestLease? = nil
    ) -> HTTPOutput {
        stage = .processing
        headerGate.discardInbound()
        readTimer?.cancel()
        readTimer = nil
        let isolated = NIOLoopBound((self, context), eventLoop: context.eventLoop)
        let output = HTTPOutput(
            on: context.eventLoop, limits: configuration.limits, resources: resources,
            requestDeadline: requestDeadline, requestLease: requestLease
        ) {
            let (handler, context) = isolated.value
            handler.writeNext(context)
        }
        self.output = output
        return output
    }

    private func openLegacyBackground(
        _ head: HTTPHead, background: LegacyHTTPBackground, _ context: ChannelHandlerContext,
        output existing: HTTPOutput? = nil, expectedReplay: LegacyReplayStream? = nil
    ) {
        let output = existing ?? startProcessing(context)
        let cursors = head.headers["last-event-id"]
        let acceptsEvents = HTTPHead.allows("text", "event-stream", head.headers["accept"])
        let hasResumeID = cursors.contains { !$0.isEmpty }
        if background.registry.enableReplay, !hasResumeID {
            guard let job = resources.admitReplayBackgroundJob() else {
                return respond(HTTPReply(.serviceUnavailable), context)
            }
            legacySSECandidate = true
            // Reclamation may dispose of a large completed journal. New streams
            // can admit off-loop; only resume needs to fence an existing writer on it.
            let eventLoop = context.eventLoop
            let isolated = NIOLoopBound((self, context), eventLoop: eventLoop)
            Task.detached {
                let preparation = output.prepareReplayBackground(background, acceptsEvents: acceptsEvents)
                eventLoop.execute {
                    defer { withExtendedLifetime(job) {} }
                    let (handler, context) = isolated.value
                    let admission: LegacyHTTPRegistry.Admission
                    switch preparation {
                    case .closed: admission = .closed
                    case .rejected(let status): admission = .rejected(status)
                    case .prepared(let stream, let writer, let pending):
                        admission = output.installReplayBackground(
                            background, stream: stream, writer: writer, pending: pending)
                    }
                    handler.finishBackgroundAdmission(admission, context)
                }
            }
            return
        }
        let admission = background.registry.enableReplay
            ? output.attachReplay(background, cursors: cursors, acceptsEvents: acceptsEvents, expected: expectedReplay)
            : output.attachLegacyBackground(background, acceptsEvents: acceptsEvents, hasResumeID: hasResumeID)
        finishBackgroundAdmission(admission, context)
    }

    private func finishBackgroundAdmission(
        _ admission: LegacyHTTPRegistry.Admission, _ context: ChannelHandlerContext
    ) {
        // A complete GET can still receive a status after its peer closes the
        // write half. The generic asynchronous POST rejection path drops it.
        switch admission {
        case .accepted:
            break
        case .rejected(let status, let retirement):
            retirement?.terminate()
            respond(HTTPReply(status), context)
        case .closed:
            requestExpired(context)
        }
    }

    private func scheduleAuthorizationExpiry(
        _ request: AuthorizedRequest, output: HTTPOutput, _ context: ChannelHandlerContext
    ) {
        guard self.output === output else { return }
        let loop = context.eventLoop
        let isolated = NIOLoopBound((self, context), eventLoop: loop)
        authorizationTimer = Task.detached {
            do {
                try await ContinuousClock().sleep(until: request.deadline)
                loop.execute {
                    let (handler, context) = isolated.value
                    guard handler.output === output else { return }
                    handler.expireAuthorization(output, context)
                }
            } catch {}
        }
    }

    private func expireAuthorization(_ output: HTTPOutput, _ context: ChannelHandlerContext) {
        output.expireReplayProducer()
        switch stage {
        case .processing:
            let reply = output.expireAuthorization()
            if let reply { respond(reply, context, bypassOutputClaim: true) }
        case .streaming:
            abort(context)
        default:
            break
        }
    }

    private func requestExpired(_ context: ChannelHandlerContext) {
        guard !acknowledged else { return }
        switch stage {
        case .processing where output?.usesLegacyEvents == true || output?.isLegacyBackground == true,
            .streaming: abort(context)
        case .headers, .body, .processing: respond(HTTPReply(.gatewayTimeout), context)
        case .responding where active?.controlOnly == true:
            requestTimer = nil
            endActiveRequest()
        case .responding, .closed: break
        }
    }

    private func writeNext(_ context: ChannelHandlerContext) {
        guard let output else { return }
        if output.authorizationExpired { return expireAuthorization(output, context) }
        if output.hasFailed { return abort(context) }
        guard !writing, canWrite(output, context) else { return }
        switch output.nextAction() {
        case .reply(let reply):
            respond(reply, context)
        case .head:
            writeStreamPart(.head(streamHead()), output: output, context: context)
        case .terminalStream(let event):
            writeTerminalStream(event, output: output, context: context)
        case .event(let event):
            authorizeDelivery(event.origin, output: output, context) { handler, context in
                handler.writeStreamPart(
                    handler.streamBody(event, context), output: output, context: context,
                    acknowledges: event.isAcknowledgment)
            }
        case .replayFrame(let buffer, let origin):
            authorizeDelivery(origin, output: output, context) { handler, context in
                handler.writeStreamPart(.body(.byteBuffer(buffer)), output: output, context: context, rawChunk: buffer)
            }
        case .end:
            writeStreamPart(.end(nil), output: output, context: context)
        case nil:
            if output.hasFailed { abort(context) }
        }
    }

    private func streamHead() -> HTTPResponseHead {
        var head = HTTPResponseHead(version: .http1_1, status: .ok)
        head.headers.add(name: "connection", value: "close")
        head.headers.add(name: "content-type", value: "text/event-stream")
        head.headers.add(name: "transfer-encoding", value: "chunked")
        head.headers.add(name: "x-accel-buffering", value: "no")
        return head
    }

    private func streamBody(_ event: HTTPOutput.Event, _ context: ChannelHandlerContext) -> HTTPServerResponsePart {
        var buffer = context.channel.allocator.buffer(capacity: event.envelopeBytes)
        buffer.writeStaticString("data: ")
        buffer.writeBytes(event.frame)
        buffer.writeStaticString("\n\n")
        return .body(.byteBuffer(buffer))
    }

    private func writeTerminalStream(_ event: HTTPOutput.Event, output: HTTPOutput, context: ChannelHandlerContext) {
        let head = streamHead()
        let body = streamBody(event, context)
        guard canWrite(output, context) else { return }
        let deadline = terminalPartDeadline(from: .now())
        guard output.claimTerminalStream(before: deadline) else {
            if canWrite(output, context) { abort(context, socketLost: true) }
            return
        }
        stage = .streaming
        writing = true
        terminalWrite = TerminalWrite(deadline: deadline)
        let isolated = NIOLoopBound((self, context), eventLoop: context.eventLoop)

        func submit(_ part: HTTPServerResponsePart, as kind: TerminalWrite.Part) -> Bool {
            guard let terminalWrite else { return false }
            guard NIODeadline.now() < terminalWrite.deadline else {
                abort(context, socketLost: true)
                return false
            }
            let promise = context.eventLoop.makePromise(of: Void.self)
            promise.futureResult.whenComplete { result in
                let (handler, context) = isolated.value
                if kind == .body { output.eventSettled() }
                handler.terminalPartWritten(kind, result, output: output, context: context)
            }
            let wrapped = wrapOutboundOut(part)
            if kind == .end {
                context.writeAndFlush(wrapped, promise: promise)
            } else {
                context.write(wrapped, promise: promise)
            }
            return true
        }

        guard submit(.head(head), as: .head), submit(body, as: .body) else {
            // No body promise owns its charge when submission stops before the body.
            output.eventSettled()
            return
        }
        _ = submit(.end(nil), as: .end)
        // Synchronous promise callbacks can complete the batch during the flush.
        // The event loop cannot run a scheduled timeout during this submission.
        if let pending = terminalWrite {
            terminalWrite?.submitting = false
            armTerminalWriteTimer(pending.deadline, context)
        }
    }

    private func terminalPartDeadline(from now: NIODeadline) -> NIODeadline {
        min(requestDeadline, now + configuration.limits.responseWriteTimeout.nioTime)
    }

    private func armTerminalWriteTimer(_ deadline: NIODeadline, _ context: ChannelHandlerContext) {
        writeTimer?.cancel()
        let isolated = NIOLoopBound((self, context), eventLoop: context.eventLoop)
        writeTimer = context.eventLoop.scheduleTask(deadline: deadline) {
            let (handler, context) = isolated.value
            guard let pending = handler.terminalWrite, pending.deadline == deadline else { return }
            handler.abort(context, socketLost: true)
        }
    }

    private func terminalPartWritten(
        _ part: TerminalWrite.Part, _ result: Result<Void, any Error>, output: HTTPOutput, context: ChannelHandlerContext
    ) {
        guard self.output === output, var pending = terminalWrite else { return }
        let now = NIODeadline.now()
        guard case .success = result, now < pending.deadline else {
            return abort(context, socketLost: true)
        }
        pending.completed |= part.rawValue
        guard pending.completed & pending.next.rawValue != 0 else {
            // An aggregate encoder promise may notify later than the promise for END.
            terminalWrite = pending
            return
        }
        while pending.completed & pending.next.rawValue != 0 {
            switch pending.next {
            case .head: pending.next = .body
            case .body: pending.next = .end
            case .end: return abort(context)
            }
        }
        // Only successful progress grants the next part its own write budget.
        pending.deadline = terminalPartDeadline(from: now)
        terminalWrite = pending
        if !pending.submitting { armTerminalWriteTimer(pending.deadline, context) }
    }

    private func authorizeDelivery(
        _ origin: OutputOrigin?, output: HTTPOutput, _ context: ChannelHandlerContext,
        write: @escaping @Sendable (HTTPExchangeHandler, ChannelHandlerContext) -> Void
    ) {
        guard output.requiresDeliveryAuthorization else { return write(self, context) }
        writing = true
        let eventLoop = context.eventLoop
        let isolated = NIOLoopBound((self, context), eventLoop: eventLoop)
        deliveryTask = Task.detached {
            let allowed = await output.authorizeDelivery(origin)
            eventLoop.execute {
                let (handler, context) = isolated.value
                guard handler.output === output else { return }
                handler.deliveryTask = nil
                handler.writing = false
                guard allowed else {
                    output.eventSettled()
                    return handler.abort(context)
                }
                write(handler, context)
            }
        }
    }

    private func canWrite(_ output: HTTPOutput, _ context: ChannelHandlerContext) -> Bool {
        let now = NIODeadline.now()
        if output.hasFailed || drainDeadline.map({ now >= $0 }) == true {
            abort(context)
            return false
        }
        if !acknowledged, now >= requestDeadline {
            requestExpired(context)
            return false
        }
        if !finishingSubscription, let lifetime = output.subscriptionDeadline {
            if now >= lifetime {
                subscriptionExpired(at: lifetime, context)
                return self.output != nil
            }
            if lifetimeTimer == nil {
                let isolated = NIOLoopBound((self, context), eventLoop: context.eventLoop)
                lifetimeTimer = context.eventLoop.scheduleTask(deadline: lifetime) {
                    let (handler, context) = isolated.value
                    handler.subscriptionExpired(at: lifetime, context)
                }
            }
        }
        return true
    }

    private func subscriptionExpired(at lifetime: NIODeadline, _ context: ChannelHandlerContext) {
        if output?.isLegacyBackground == true { return abort(context) }
        guard acknowledged else { return requestExpired(context) }
        finishSubscription(reason: "subscription lifetime expired", by: lifetimeDrainDeadline(lifetime), context)
    }

    private func lifetimeDrainDeadline(_ lifetime: NIODeadline) -> NIODeadline {
        lifetime + configuration.limits.responseWriteTimeout.nioTime
    }

    private func finishSubscription(reason: String, by deadline: NIODeadline, _ context: ChannelHandlerContext) {
        guard let output else { return }
        let lifetimeCap = output.subscriptionDeadline.map(lifetimeDrainDeadline) ?? .distantFuture
        let cap = min(deadline, lifetimeCap, drainDeadline ?? .distantFuture)
        guard NIODeadline.now() < cap else { return abort(context) }
        if drainDeadline != cap {
            drainDeadline = cap
            drainTimer?.cancel()
            let isolated = NIOLoopBound((self, context), eventLoop: context.eventLoop)
            drainTimer = context.eventLoop.scheduleTask(deadline: cap) {
                let (handler, context) = isolated.value
                handler.abort(context)
            }
        }
        guard !finishingSubscription else { return }
        finishingSubscription = true
        lifetimeTimer?.cancel()
        lifetimeTimer = nil
        output.finishSubscription(reason: reason)
    }

    private func writeStreamPart(
        _ part: HTTPServerResponsePart, output: HTTPOutput, context: ChannelHandlerContext,
        acknowledges: Bool = false, rawChunk: ByteBuffer? = nil
    ) {
        guard canWrite(output, context) else { return output.eventSettled() }
        let isHead: Bool
        if case .head = part { isHead = true } else { isHead = false }
        let writeDeadline = NIODeadline.now() + configuration.limits.responseWriteTimeout.nioTime
        let lifetime = output.subscriptionDeadline
        let openingDeadline = acknowledged ? NIODeadline.distantFuture : min(requestDeadline, lifetime ?? .distantFuture)
        let lifetimeCap = lifetime.map(lifetimeDrainDeadline) ?? .distantFuture
        let deadline = min(writeDeadline, openingDeadline, lifetimeCap, drainDeadline ?? .distantFuture)
        let wrapped = wrapOutboundOut(part)
        let written = context.eventLoop.makePromise(of: Void.self)

        let claim = output.claimStreamWrite(isHead: isHead, before: deadline)
        guard case .claimed = claim else {
            written.fail(ChannelError.ioOnClosedChannel)
            output.eventSettled()
            switch claim {
            case .replacedByReply: writeNext(context)
            case .expired:
                if output.authorizationExpired { expireAuthorization(output, context) }
                else if canWrite(output, context) { abort(context, socketLost: true) }
            case .unavailable: abort(context)
            case .claimed: break
            }
            return
        }
        if isHead { stage = .streaming }
        writing = true
        if let rawChunk {
            do {
                // The replay backing already includes HTTP chunk framing.
                let encoder = try context.pipeline.syncOperations.context(name: Self.responseEncoderName)
                encoder.writeAndFlush(NIOAny(IOData.byteBuffer(rawChunk)), promise: written)
            } catch {
                written.fail(error)
            }
        } else {
            context.writeAndFlush(wrapped, promise: written)
        }

        let isolated = NIOLoopBound((self, context), eventLoop: context.eventLoop)
        if case .streaming = stage {
            writeTimer = context.eventLoop.scheduleTask(deadline: deadline) {
                let (handler, context) = isolated.value
                handler.abort(context, socketLost: true)
            }
        }
        written.futureResult.whenComplete { result in
            let (handler, context) = isolated.value
            output.eventSettled()
            handler.writing = false
            handler.writeTimer?.cancel()
            handler.writeTimer = nil
            guard case .streaming = handler.stage else { return }
            guard case .success = result, NIODeadline.now() < deadline else {
                return handler.abort(context, socketLost: true)
            }
            // The promise marks NIO write completion. The peer might still disconnect
            // before it reads the bytes that the operating system accepted.
            let openedBackground = isHead && (output.isLegacyBackground || output.isReplayWriter)
            if !openedBackground, !handler.canWrite(output, context) { return }
            if acknowledges || openedBackground {
                handler.acknowledged = true
                handler.requestTimer?.cancel()
                handler.requestTimer = nil
                if !output.isReplayWriter { output.releaseRequestLease() }
                handler.endActiveRequest()
            }
            if case .end = part {
                handler.abort(context)
            } else {
                context.eventLoop.execute {
                    let (handler, context) = isolated.value
                    handler.writeNext(context)
                }
            }
        }
    }

    private func abort(_ context: ChannelHandlerContext, socketLost: Bool = false) {
        finishExchange(socketLost: socketLost)
        context.close(promise: nil)
    }

    private func respond(
        _ proposed: HTTPReply, _ context: ChannelHandlerContext, allowedMethods: String = "POST",
        bypassOutputClaim: Bool = false
    ) {
        switch stage {
        case .headers, .body, .processing: break
        case .streaming, .responding, .closed: return
        }
        if let output, !bypassOutputClaim {
            if output.authorizationExpired { return expireAuthorization(output, context) }
            if !output.claimReply() {
                if output.authorizationExpired { return expireAuthorization(output, context) }
                return abort(context)
            }
        }
        let expired = NIODeadline.now() >= requestDeadline
        let reply = expired ? HTTPReply(.gatewayTimeout) : proposed
        stage = .responding
        let legacyWrite = !bypassOutputClaim && reply.status != .gatewayTimeout && output?.hasLegacyExchange == true
            ? output : nil
        let usesControlReserve = active?.controlOnly == true
        // A control lease expires even if the status write is still pending.
        closeExchange(keepingOutput: legacyWrite != nil, keepingRequestTimer: usesControlReserve && !expired)
        if usesControlReserve && expired { endActiveRequest() }
        let isolated = NIOLoopBound(context, eventLoop: context.eventLoop)
        writeTimer = context.eventLoop.scheduleTask(in: configuration.limits.responseWriteTimeout.nioTime) {
            isolated.value.close(promise: nil)
        }
        var head = HTTPResponseHead(version: .http1_1, status: reply.status)
        head.headers.add(name: "connection", value: "close")
        if reply.status != .noContent {
            head.headers.add(name: "content-length", value: String(reply.body.count))
        }
        if reply.status == .methodNotAllowed {
            head.headers.add(name: "allow", value: allowedMethods)
        }
        if let id = reply.sessionID { head.headers.add(name: "mcp-session-id", value: id) }
        if let challenge = reply.challenge { head.headers.add(name: "www-authenticate", value: challenge) }
        if !reply.body.isEmpty { head.headers.add(name: "content-type", value: "application/json") }
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        if !reply.body.isEmpty {
            var buffer = context.channel.allocator.buffer(capacity: reply.body.count)
            buffer.writeBytes(reply.body)
            context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        }
        let written = context.eventLoop.makePromise(of: Void.self)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: written)
        written.futureResult.whenComplete { result in
            if case .success = result {
                legacyWrite?.close(deliveredSessionID: reply.sessionID)
            } else {
                legacyWrite?.close()
            }
            isolated.value.close(promise: nil)
        }
    }

    private func closeExchange(
        keepingOutput: Bool = false, keepingRequestTimer: Bool = false, socketLost: Bool = false
    ) {
        headerGate.discardInbound()
        processingTask?.cancel()
        processingTask = nil
        authorizationTimer?.cancel()
        authorizationTimer = nil
        if let deliveryTask {
            deliveryTask.cancel()
            output?.eventSettled()
            self.deliveryTask = nil
        }
        readTimer?.cancel()
        if !keepingRequestTimer {
            requestTimer?.cancel()
            requestTimer = nil
        }
        lifetimeTimer?.cancel()
        drainTimer?.cancel()
        readTimer = nil
        lifetimeTimer = nil
        drainTimer = nil
        drainDeadline = nil
        body = []
        if reserved > 0 {
            resources.releaseBody(reserved)
            reserved = 0
        }
        if !keepingOutput {
            output?.close(socketLost: socketLost)
            output = nil
        }
    }
}
