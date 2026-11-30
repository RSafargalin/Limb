import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
@_spi(CustomByteBufferAllocator) import NIOCore
import Synchronization

/// Precharges the separate ownership lifetimes. The arm64 macOS class metadata
/// reports 474 B for the stream, 40 B for its account, 53 B per charge, 32 B for
/// the registry entry, 69 B per writer, and 64 B each for disposal, frame and
/// NIO storage. The fixed 64-bit allowances include allocator class padding,
/// retained token and weak storage, and a disposal job or writer wakeup that
/// can still retain its owner after logical invalidation.
enum LegacyReplayFootprint {
    static let streamBytes = 1_792
    static let writerBytes = 512
    // One history node, charge and weak-reference side table.
    static let indexBytes = 256
    // NIO _Storage, its charge, account anchors and bounded numeric formatting.
    private static let backingObjectBytes = 256

    #if os(Linux)
    private static let pageBytes = Int(sysconf(Int32(_SC_PAGESIZE)))
    #endif

    static func backing(storageBytes: Int) -> (allocationBytes: Int, chargeBytes: Int)? {
        #if canImport(Darwin)
        let allocation = malloc_good_size(storageBytes)
        guard allocation >= storageBytes else { return nil }
        #elseif os(Linux)
        // Anonymous mmap uses base pages. Reserve exactly the mapping length
        // before allocating, independent of libc bins or malloc tunables.
        guard pageBytes > 0 else { return nil }
        let (rounded, roundingOverflow) = storageBytes.addingReportingOverflow(pageBytes - 1)
        guard !roundingOverflow else { return nil }
        let allocation = rounded / pageBytes * pageBytes
        #else
        let (padded, paddingOverflow) = storageBytes.addingReportingOverflow(64)
        let (rounded, roundingOverflow) = padded.addingReportingOverflow(65_535)
        guard !paddingOverflow, !roundingOverflow else { return nil }
        let allocation = rounded / 65_536 * 65_536
        #endif
        // Keep fixed backing objects and allocator bookkeeping separate from
        // the raw mapping or malloc size class.
        let (total, overflow) = allocation.addingReportingOverflow(backingObjectBytes + 64)
        return overflow ? nil : (allocation, total)
    }

    static func initialBytes(maximumEventBytes: Int, maximumWriteBytes: Int) -> Int? {
        // At most eight hexadecimal digits for a UInt32 HTTP chunk length.
        let body = min(maximumEventBytes, maximumWriteBytes)
        guard body > 0, UInt32(exactly: body) != nil else { return nil }
        let (framed, overflow) = body.addingReportingOverflow(12)
        guard !overflow else { return nil }
        let raw = min(framed, maximumWriteBytes)
        guard UInt32(exactly: raw) != nil else { return nil }
        let (storage, storageOverflow) = raw.addingReportingOverflow(LegacyReplayBacking.prefixBytes)
        guard !storageOverflow, let backing = backing(storageBytes: storage) else { return nil }
        let (total, totalOverflow) = backing.chargeBytes.addingReportingOverflow(streamBytes + writerBytes + indexBytes)
        return totalOverflow ? nil : total
    }
}

/// Counts both journal ownership and storage retained by the outbound pipeline.
final class LegacyReplayBudget: Sendable {
    final class Account: Sendable {
        fileprivate struct Usage {
            var bytes = 0
            var slots = 0
        }

        fileprivate let usage: Mutex<Usage>

        init() { usage = Mutex(Usage()) }

        fileprivate init(bytes: Int) { usage = Mutex(Usage(bytes: bytes)) }
    }

    enum Pressure: Error {
        case stream
        case session
        case listener
    }

    final class Charge: Sendable {
        private let budget: LegacyReplayBudget
        private let session: Account
        private let stream: Account
        private let bytes: Int
        private let ownsSlot: Mutex<Bool>

        fileprivate init(
            _ budget: LegacyReplayBudget, session: Account, stream: Account, bytes: Int, isMetadata: Bool
        ) {
            self.budget = budget
            self.session = session
            self.stream = stream
            self.bytes = bytes
            ownsSlot = Mutex(isMetadata)
        }

        func releaseSlot() {
            let release = ownsSlot.withLock { held in
                defer { held = false }
                return held
            }
            if release { budget.releaseSlot(session: session) }
        }

        deinit {
            releaseSlot()
            budget.release(session: session, stream: stream, bytes: bytes)
        }
    }

    private struct State {
        var bytes = 0
        var streamCount = 0
    }

    private let limits: HTTPServerLimits
    // The listener lock serializes account updates. Account counters live with
    // their leases so dictionary capacity cannot outlive the bytes that paid for it.
    private let state = Mutex(State())

    init(limits: HTTPServerLimits) { self.limits = limits }

    func reserveStream(session: Account, originBytes: Int = 0) throws(Pressure) -> (account: Account, metadata: Charge, writer: Charge) {
        try state.withLock { state throws(Pressure) in
            try session.usage.withLock { sessionUsage throws(Pressure) in
                let bytes = LegacyReplayFootprint.streamBytes + LegacyReplayFootprint.writerBytes + originBytes
                guard bytes <= limits.maxLegacyReplayBytesPerStream else { throw .stream }
                guard bytes <= limits.maxLegacyReplayBytesPerSession - sessionUsage.bytes,
                    sessionUsage.slots < limits.maxLegacyReplayStreamsPerSession else { throw .session }
                guard bytes <= limits.maxBufferedLegacyReplayBytes - state.bytes,
                    state.streamCount < limits.maxLegacyReplayStreams else { throw .listener }
                state.streamCount += 1
                sessionUsage.slots += 1
                state.bytes += bytes
                sessionUsage.bytes += bytes
                // No replay-owned heap object for this stream exists before
                // its bytes and both slot counters have been charged.
                let account = Account(bytes: bytes)
                return (
                    account,
                    Charge(self, session: session, stream: account,
                        bytes: LegacyReplayFootprint.streamBytes + originBytes, isMetadata: true),
                    Charge(self, session: session, stream: account,
                        bytes: LegacyReplayFootprint.writerBytes, isMetadata: false)
                )
            }
        }
    }

    func reserve(session: Account, stream: Account, bytes: Int) throws(Pressure) -> Charge {
        try state.withLock { state throws(Pressure) in
            try session.usage.withLock { sessionUsage throws(Pressure) in
                try stream.usage.withLock { streamUsage throws(Pressure) in
                    guard bytes <= limits.maxLegacyReplayBytesPerStream - streamUsage.bytes else { throw .stream }
                    guard bytes <= limits.maxLegacyReplayBytesPerSession - sessionUsage.bytes else { throw .session }
                    guard bytes <= limits.maxBufferedLegacyReplayBytes - state.bytes else { throw .listener }
                    state.bytes += bytes
                    sessionUsage.bytes += bytes
                    streamUsage.bytes += bytes
                    return Charge(self, session: session, stream: stream, bytes: bytes, isMetadata: false)
                }
            }
        }
    }

    private func releaseSlot(session: Account) {
        state.withLock { state in
            state.streamCount -= 1
            session.usage.withLock { $0.slots -= 1 }
        }
    }

    private func release(session: Account, stream: Account, bytes: Int) {
        state.withLock { state in
            state.bytes -= bytes
            session.usage.withLock { $0.bytes -= bytes }
            stream.usage.withLock { $0.bytes -= bytes }
        }
    }
}

/// The raw chunk is immutable after publication. TCP only moves reader indexes
/// on copies of the buffer. The allocator releases the charge at backing deinit,
/// even if an evicted chunk is still retained by NIO.
private enum LegacyReplayBacking {
    private struct Header {
        let charge: UnsafeRawPointer
        #if os(Linux)
        let allocationBytes: Int
        #endif
    }

    static let prefixBytes = MemoryLayout<Header>.stride
    static let allocator = ByteBufferAllocator(
        allocate: { _ in preconditionFailure("Replay backing must be explicitly reserved") },
        reallocate: { _, _, _ in preconditionFailure("Replay backing is immutable") },
        deallocate: { bytes in
            let base = bytes.advanced(by: -prefixBytes)
            let header = base.load(as: Header.self)
            #if os(Linux)
            // If the kernel cannot remove this mapping, keep its charge.
            guard munmap(base, header.allocationBytes) == 0 else { return }
            #else
            free(base)
            #endif
            Unmanaged<LegacyReplayBudget.Charge>.fromOpaque(header.charge).release()
        },
        copy: { destination, source, count in
            destination.copyMemory(from: source, byteCount: count)
        }
    )

    static func allocate(
        bytes: Int, storageBytes: Int, allocationBytes: Int, charge: LegacyReplayBudget.Charge
    ) -> ByteBuffer? {
        // The allocation takes ownership of a retained charge only on success.
        #if os(Linux)
        guard let base = mmap(nil, allocationBytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0),
            base != MAP_FAILED else { return nil }
        let header = Header(
            charge: UnsafeRawPointer(Unmanaged.passRetained(charge).toOpaque()), allocationBytes: allocationBytes)
        #else
        guard let base = malloc(storageBytes) else { return nil }
        let header = Header(charge: UnsafeRawPointer(Unmanaged.passRetained(charge).toOpaque()))
        #endif
        base.storeBytes(of: header, as: Header.self)
        return ByteBuffer(
            takingOwnershipOf: .init(start: base.advanced(by: prefixBytes), count: bytes),
            allocator: allocator, writerIndex: 0)
    }
}

final class LegacyReplayStream: Sendable {
    final class Writer: Sendable {
        let loop: any EventLoop
        let wake: @Sendable () -> Void

        private let charge = Mutex<LegacyReplayBudget.Charge?>(nil)

        init(loop: any EventLoop, wake: @escaping @Sendable () -> Void) {
            self.loop = loop
            self.wake = wake
        }

        fileprivate func retain(_ reservation: LegacyReplayBudget.Charge) {
            charge.withLock { value in
                precondition(value == nil)
                value = reservation
            }
        }

        private let wakePending = Mutex(false)

        func schedule() {
            let scheduled = wakePending.withLock { pending in
                guard !pending else { return false }
                pending = true
                return true
            }
            if scheduled {
                loop.execute { [self] in
                    wakePending.withLock { $0 = false }
                    wake()
                }
            }
        }
    }

    enum Read {
        case frame(ByteBuffer)
        case waiting
        case end
        case lost
    }

    /// Access is serialized by the stream lock. A node's index charge is dropped
    /// with the node, while its raw backing charge can outlive it in a socket.
    fileprivate final class Frame: @unchecked Sendable {
        let sequence: UInt64
        let bytes: ByteBuffer
        let indexCharge: LegacyReplayBudget.Charge
        let origin: OutputOrigin?
        var next: Frame?

        init(sequence: UInt64, bytes: ByteBuffer, indexCharge: LegacyReplayBudget.Charge, origin: OutputOrigin?) {
            self.sequence = sequence
            self.bytes = bytes
            self.indexCharge = indexCharge
            self.origin = origin
        }
    }

    /// After the stream lock detaches a chain, only this work item can mutate
    /// its links. Outbound writers own ByteBuffer backing, never history nodes.
    final class Disposal: Sendable {
        private let journal: Mutex<Frame?>
        private let metadata: LegacyReplayBudget.Charge
        private let writer: Writer?
        private let loop: any EventLoop

        fileprivate init(
            _ first: Frame?, metadata: LegacyReplayBudget.Charge, writer: Writer?, loop: any EventLoop
        ) {
            journal = Mutex(first)
            self.metadata = metadata
            self.writer = writer
            self.loop = loop
        }

        func finish(reclaiming: Bool = false) {
            writer?.schedule()
            guard journal.withLock({ $0 != nil }) else { return }
            if reclaiming && !loop.inEventLoop {
                releaseJournal()
            } else {
                Task.detached { [self] in releaseJournal() }
            }
        }

        private func releaseJournal() {
            // Holding metadata through this walk bounds the queued disposal count
            // even after all its logical slots have become reusable.
            defer { withExtendedLifetime(metadata) {} }
            var cursor = journal.withLock { journal in
                defer { journal = nil }
                return journal
            }
            while let frame = cursor {
                cursor = frame.next
                frame.next = nil
            }
        }
    }

    private struct Attachment {
        let writer: Writer
        var next: UInt64
        weak var nextFrame: Frame?
        var notified = false
    }

    private struct Completion {
        let completedAt: NIODeadline
        let expiresAt: NIODeadline
    }

    private struct State {
        var first: Frame?
        var last: Frame?
        var count = 0
        var lastPublished: UInt64?
        var writer: Attachment?
        var completion: Completion?
        var retired = false
    }

    private enum Append {
        case accepted
        case pressure(LegacyReplayBudget.Pressure)
        case failed
    }

    private static let tokenBytes = 32
    static let maximumCursorBytes = tokenBytes + 1 + 20
    static let maximumEnvelopeBytes = maximumCursorBytes + 29

    let origin: OutputOrigin?
    var generationID: ObjectIdentifier { session.generationID }
    let token: String
    let deadline: NIODeadline
    private let session: LegacyHTTPSession
    private let limits: HTTPServerLimits
    private let loop: any EventLoop
    private let budget: LegacyReplayBudget
    private let account: LegacyReplayBudget.Account
    private let metadata: LegacyReplayBudget.Charge
    private let state = Mutex(State())

    static func make(
        session: LegacyHTTPSession, limits: HTTPServerLimits, budget: LegacyReplayBudget,
        deadline: NIODeadline, writer: Writer, reclaim: (LegacyReplayBudget.Pressure) -> Bool
    ) -> LegacyReplayStream? {
        make(session: session, limits: limits, budget: budget, deadline: deadline, reclaim: reclaim) { writer }?.stream
    }

    static func make(
        session: LegacyHTTPSession, limits: HTTPServerLimits, budget: LegacyReplayBudget,
        deadline: NIODeadline, loop: any EventLoop, wake: @escaping @Sendable () -> Void,
        origin: OutputOrigin? = nil, reclaim: (LegacyReplayBudget.Pressure) -> Bool
    ) -> (stream: LegacyReplayStream, writer: Writer)? {
        make(session: session, limits: limits, budget: budget, deadline: deadline, origin: origin, reclaim: reclaim) {
            Writer(loop: loop, wake: wake)
        }
    }

    private static func make(
        session: LegacyHTTPSession, limits: HTTPServerLimits, budget: LegacyReplayBudget,
        deadline: NIODeadline, origin: OutputOrigin? = nil, reclaim: (LegacyReplayBudget.Pressure) -> Bool, writer makeWriter: () -> Writer
    ) -> (stream: LegacyReplayStream, writer: Writer)? {
        var remaining = limits.maxLegacyReplayStreams
        while true {
            do {
                let reservation = try budget.reserveStream(session: session.replayAccount, originBytes: origin?.storageBytes ?? 0)
                let writer = makeWriter()
                let stream = LegacyReplayStream(
                    session: session, limits: limits, budget: budget, account: reservation.account,
                    metadata: reservation.metadata, deadline: deadline, writer: writer, origin: origin)
                guard stream.store(nil, terminal: false, firstWriter: writer, origin: origin, reclaim: reclaim) else { return nil }
                writer.retain(reservation.writer)
                return (stream, writer)
            } catch {
                guard remaining > 0, reclaim(error) else { return nil }
                remaining -= 1
            }
        }
    }

    private init(
        session: LegacyHTTPSession, limits: HTTPServerLimits, budget: LegacyReplayBudget,
        account: LegacyReplayBudget.Account, metadata: LegacyReplayBudget.Charge, deadline: NIODeadline, writer: Writer,
        origin: OutputOrigin?
    ) {
        var random = SystemRandomNumberGenerator()
        let alphabet: StaticString = "0123456789abcdef"
        token = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: Self.tokenBytes) { token in
            alphabet.withUTF8Buffer { alphabet in
                for index in token.indices {
                    token[index] = alphabet[Int.random(in: alphabet.indices, using: &random)]
                }
            }
            return String(decoding: token, as: UTF8.self)
        }
        self.account = account
        self.origin = origin
        self.metadata = metadata
        self.session = session
        self.limits = limits
        self.budget = budget
        self.deadline = deadline
        loop = writer.loop
    }

    static func parseCursor(_ cursor: String, maxBytes: Int) -> (String, UInt64)? {
        guard cursor.utf8.count <= maxBytes, cursor.utf8.count <= maximumCursorBytes,
            let separator = cursor.firstIndex(of: ".")
        else { return nil }
        let token = cursor[..<separator]
        let ordinal = cursor[cursor.index(after: separator)...]
        guard token.utf8.count == tokenBytes, !ordinal.isEmpty,
            token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
            ordinal.utf8.allSatisfy({ (48...57).contains($0) }), let sequence = UInt64(ordinal),
            ordinal == String(sequence)
        else { return nil }
        return (String(token), sequence)
    }

    enum AttachFailure: Error {
        case invalidCursor
        case capacity
    }

    func attach(_ writer: Writer, after cursor: UInt64) -> Bool {
        (try? replaceWriter(on: writer.loop, after: cursor) { writer }) != nil
    }

    func attach(
        on loop: any EventLoop, wake: @escaping @Sendable () -> Void, after cursor: UInt64
    ) throws(AttachFailure) -> Writer {
        try replaceWriter(on: loop, after: cursor) { Writer(loop: loop, wake: wake) }
    }

    /// All listener sockets use this one event loop. Attach and each synchronous
    /// claim/write run on it, so replacing the writer is itself the fence barrier.
    private func replaceWriter(
        on loop: any EventLoop, after cursor: UInt64, makeWriter: () -> Writer
    ) throws(AttachFailure) -> Writer {
        precondition(loop === self.loop && loop.inEventLoop)
        let (writer, previous) = try state.withLock { state throws(AttachFailure) -> (Writer, Writer?) in
            guard available(state), let last = state.lastPublished, cursor <= last else { throw .invalidCursor }
            let watermark = state.first.map { $0.sequence == 0 ? 0 : $0.sequence - 1 } ?? last
            guard cursor >= watermark else { throw .invalidCursor }
            guard let charge = try? budget.reserve(
                session: session.replayAccount, stream: account, bytes: LegacyReplayFootprint.writerBytes)
            else { throw .capacity }
            let writer = makeWriter()
            writer.retain(charge)
            var next = state.first
            while let frame = next, frame.sequence <= cursor { next = frame.next }
            let previous = state.writer?.writer
            state.writer = Attachment(writer: writer, next: cursor + 1, nextFrame: next)
            return (writer, previous)
        }
        previous?.schedule()
        return writer
    }

    func allowsWrite(_ writer: Writer) -> Bool {
        precondition(writer.loop === loop && loop.inEventLoop)
        return state.withLock { available($0) && $0.writer?.writer === writer }
    }

    func read(_ writer: Writer) -> Read { readWithOrigin(writer).0 }

    func readWithOrigin(_ writer: Writer) -> (Read, OutputOrigin?) {
        precondition(writer.loop === loop && loop.inEventLoop)
        return state.withLock { state in
            guard available(state), let attachment = state.writer, attachment.writer === writer else { return (.lost, nil) }
            if let frame = attachment.nextFrame {
                state.writer?.next += 1
                state.writer?.nextFrame = frame.next
                return (.frame(frame.bytes), frame.origin)
            }
            if let last = state.lastPublished, attachment.next <= last { return (.lost, nil) }
            state.writer?.notified = false
            return (state.completion == nil ? .waiting : .end, nil)
        }
    }

    func detach(_ writer: Writer) {
        state.withLock { state in
            if state.writer?.writer === writer { state.writer = nil }
        }
    }

    func publish(
        _ payload: [UInt8]?, terminal: Bool, origin: OutputOrigin? = nil, reclaim: (LegacyReplayBudget.Pressure) -> Bool
    ) -> Bool {
        store(payload, terminal: terminal, origin: origin, reclaim: reclaim)
    }

    var isOnWriterLoop: Bool { loop.inEventLoop }

    private func store(
        _ payload: [UInt8]?, terminal: Bool, firstWriter: Writer? = nil, origin: OutputOrigin? = nil,
        reclaim: (LegacyReplayBudget.Pressure) -> Bool
    ) -> Bool {
        var remaining = limits.maxLegacyReplayStreams
        var trimOwnWindow = false
        while true {
            let (result, writer, disposal): (Append, Writer?, Disposal?) = state.withLock { state in
                guard available(state), state.completion == nil else { return (.failed, nil, nil) }
                if payload != nil || firstWriter != nil {
                    switch append(payload, origin: origin, trimOwnWindow: trimOwnWindow, &state) {
                    case .accepted: break
                    case .failed: return (.failed, nil, detachForRetirement(&state))
                    case .pressure(let pressure): return (.pressure(pressure), nil, nil)
                    }
                }
                if let firstWriter {
                    state.writer = Attachment(writer: firstWriter, next: 0, nextFrame: state.first)
                    return (.accepted, nil, nil)
                }
                if terminal {
                    let now = NIODeadline.now()
                    state.completion = Completion(completedAt: now, expiresAt: now + limits.legacyReplayRetention.nioTime)
                }
                if let evicted = fenceIfBehind(&state) { return (.accepted, evicted, nil) }
                guard state.writer?.notified == false else { return (.accepted, nil, nil) }
                state.writer?.notified = true
                return (.accepted, state.writer?.writer, nil)
            }
            writer?.schedule()
            disposal?.finish()
            switch result {
            case .accepted: return true
            case .failed: return false
            case .pressure(let pressure):
                // A registry sweep may take other stream locks. Drop this stream lock
                // first, then revalidate the journal before spending reclaimed capacity.
                if remaining > 0, reclaim(pressure) {
                    remaining -= 1
                    continue
                }
                trimOwnWindow = true
            }
        }
    }

    private func fenceIfBehind(_ state: inout State) -> Writer? {
        guard let attachment = state.writer, attachment.nextFrame == nil,
            let last = state.lastPublished, attachment.next <= last else { return nil }
        state.writer = nil
        return attachment.writer
    }

    func retire(reclaiming: Bool = false) {
        detachForRetirement()?.finish(reclaiming: reclaiming)
    }

    /// May run under the registry lock, before unlinking this journal from its
    /// session index. Caller completes the returned work after releasing locks.
    func detachForRetirement() -> Disposal? {
        state.withLock { detachForRetirement(&$0) }
    }

    func finishBackground(at completedAt: NIODeadline? = nil) {
        let writer = state.withLock { state -> Writer? in
            guard !state.retired, session.isLive, state.completion == nil else { return nil }
            state.completion = Completion(
                completedAt: completedAt ?? deadline, expiresAt: (completedAt ?? deadline) + limits.legacyReplayRetention.nioTime)
            return state.writer?.writer
        }
        writer?.schedule()
    }

    var completionOrder: (time: NIODeadline, expired: Bool)? {
        state.withLock { state in
            if state.retired { return (.uptimeNanoseconds(0), true) }
            guard let completion = state.completion else { return nil }
            return (completion.completedAt, NIODeadline.now() >= completion.expiresAt)
        }
    }

    private func available(_ state: State) -> Bool {
        !state.retired && session.isLive && NIODeadline.now() < (state.completion?.expiresAt ?? deadline)
    }

    private func dropFirst(_ state: inout State) {
        guard let first = state.first else { return }
        state.first = first.next
        // Unlink iteratively so dropping a large journal cannot recurse through Swift ARC.
        first.next = nil
        state.count -= 1
        if state.count == 0 { state.last = nil }
    }

    private func detachForRetirement(_ state: inout State) -> Disposal? {
        guard !state.retired else { return nil }
        state.retired = true
        let disposal = Disposal(state.first, metadata: metadata, writer: state.writer?.writer, loop: loop)
        state.first = nil
        state.last = nil
        state.count = 0
        state.writer = nil
        metadata.releaseSlot()
        return disposal
    }

    private static func digits(_ value: UInt64, radix: UInt64) -> Int {
        var value = value
        var count = 1
        while value >= radix {
            value /= radix
            count += 1
        }
        return count
    }

    private func append(_ payload: [UInt8]?, origin: OutputOrigin?, trimOwnWindow: Bool, _ state: inout State) -> Append {
        let sequence: UInt64
        if let previous = state.lastPublished {
            guard previous < UInt64.max - 1 else { return .failed }
            sequence = previous + 1
        } else {
            sequence = 0
        }
        let cursorBytes = Self.tokenBytes + 1 + Self.digits(sequence, radix: 10)
        let control: StaticString = "retry: 100\ndata:\n\n"
        let count = payload?.count ?? 0
        let envelopeBytes = 5 + cursorBytes + (payload == nil ? control.utf8CodeUnitCount : 8)
        guard cursorBytes <= limits.maxLegacyEventIDBytes,
            envelopeBytes <= limits.maxSSEEventBytes, count <= limits.maxSSEEventBytes - envelopeBytes
        else { return .failed }
        let bodyBytes = count + envelopeBytes
        let (bytes, chunkOverflow) = bodyBytes.addingReportingOverflow(Self.digits(UInt64(bodyBytes), radix: 16) + 4)
        guard !chunkOverflow, UInt32(exactly: bytes) != nil,
            bytes <= limits.maxQueuedSSEBytes, bytes <= limits.maxBufferedSSEBytes
        else { return .failed }
        let (storageBytes, storageOverflow) = bytes.addingReportingOverflow(LegacyReplayBacking.prefixBytes)
        guard !storageOverflow, let footprint = LegacyReplayFootprint.backing(storageBytes: storageBytes)
        else { return .failed }
        while true {
            do {
                // Own the history node separately from the raw backing retained by NIO.
                let index = try budget.reserve(session: session.replayAccount, stream: account, bytes: LegacyReplayFootprint.indexBytes + (origin === self.origin ? 0 : origin?.storageBytes ?? 0))
                let backing = try budget.reserve(session: session.replayAccount, stream: account, bytes: footprint.chargeBytes)
                guard var buffer = LegacyReplayBacking.allocate(
                    bytes: bytes, storageBytes: storageBytes, allocationBytes: footprint.allocationBytes, charge: backing)
                else { return .failed }
                buffer.writeString(String(bodyBytes, radix: 16))
                buffer.writeStaticString("\r\nid: ")
                buffer.writeString(token)
                buffer.writeStaticString(".")
                buffer.writeString(String(sequence))
                buffer.writeStaticString("\n")
                if let payload {
                    buffer.writeStaticString("data: ")
                    buffer.writeBytes(payload)
                    buffer.writeStaticString("\n\n")
                } else {
                    buffer.writeStaticString(control)
                }
                buffer.writeStaticString("\r\n")
                if state.count == limits.maxLegacyReplayFramesPerStream { dropFirst(&state) }
                let frame = Frame(sequence: sequence, bytes: buffer, indexCharge: index, origin: origin)
                if let last = state.last { last.next = frame } else { state.first = frame }
                state.last = frame
                state.lastPublished = sequence
                state.count += 1
                if state.writer?.next == sequence { state.writer?.nextFrame = frame }
                return .accepted
            } catch {
                // External reclamation sees the old window intact. The final
                // local trim commits with append or retirement under this lock.
                guard trimOwnWindow else { return .pressure(error) }
                guard state.first != nil else { return .failed }
                dropFirst(&state)
            }
        }
    }
}
