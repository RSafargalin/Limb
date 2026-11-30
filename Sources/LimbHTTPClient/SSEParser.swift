import Foundation
import Synchronization

/// Owns a frame's original reservation after it leaves the parser.
final class SSEFrameReservation: Sendable {
    private let budget: HTTPBufferBudget
    private let size: Int

    fileprivate init(adopting size: Int, in budget: HTTPBufferBudget) {
        self.budget = budget
        self.size = size
    }

    static func reserve(_ size: Int, in budget: HTTPBufferBudget) -> SSEFrameReservation? {
        guard (try? budget.reserve(size)) != nil else { return nil }
        return SSEFrameReservation(adopting: size, in: budget)
    }

    /// Multiple notifications decoded from one frame retain the same byte charge.
    final class Shared: Sendable {
        private let size: Int
        private let budget: HTTPBufferBudget
        private let reservation = Mutex<SSEFrameReservation?>(nil)

        init(size: Int, budget: HTTPBufferBudget) {
            self.size = size
            self.budget = budget
        }

        func retain() -> SSEFrameReservation? {
            reservation.withLock { reservation in
                if reservation == nil {
                    reservation = SSEFrameReservation.reserve(size, in: budget)
                }
                return reservation
            }
        }
    }

    deinit { budget.release(size) }
}

/// Incremental WHATWG event-stream parsing. The limit covers the retained UTF-8 payload plus
/// the current raw line. UTF-8 replacement is also bounded in the resulting payload.
package struct SSEParser {
    private let limit: Int
    private let budget: HTTPBufferBudget?
    private let distinguishBudgetOverflow: Bool
    private var line: [UInt8] = []
    private var data: [UInt8] = []
    private var hasData = false
    private var isMessage = true
    private var firstLine = true
    private var afterCR = false
    private var deliveredBytes = 0
    private(set) var resume: SSEResumeState?
    private let defersCursor: Bool
    private enum CursorUpdate {
        case set(String)
        case reset
    }

    private var receivedID: CursorUpdate?
    private var pendingID: String?
    private var hasID = false

    struct SSEResumeState {
        var cursor: String?
        var committedCursor = false
        var retry: Duration = .milliseconds(250)
        var admittedJSON = false
    }

    package init(maxFrameBytes: Int) {
        self.init(maxFrameBytes: maxFrameBytes, budget: nil)
    }

    init(
        maxFrameBytes: Int, budget: HTTPBufferBudget?, resume: SSEResumeState? = nil,
        distinguishBudgetOverflow: Bool = false, defersCursor: Bool = false
    ) {
        limit = maxFrameBytes
        self.budget = budget
        self.distinguishBudgetOverflow = distinguishBudgetOverflow
        self.resume = resume
        self.defersCursor = defersCursor
    }

    package mutating func push(_ byte: UInt8) throws -> [UInt8]? {
        releaseFrame()
        if afterCR {
            afterCR = false
            if byte == 0x0A { return nil }
        }

        if byte == 0x0A || byte == 0x0D {
            afterCR = byte == 0x0D
            return try endLine()
        }
        try appendLineBytes(CollectionOfOne(byte))
        return nil
    }

    /// Append a run with no CR or LF from one transport chunk.
    mutating func appendLineBytes(_ bytes: some Collection<UInt8>) throws {
        let count = bytes.count
        guard count > 0 else { return }
        afterCR = false
        guard count <= limit - data.count - line.count else { throw HTTPExchangeFailure.protocolViolation }
        try reserve(count)
        line.append(contentsOf: bytes)
    }

    private func reserve(_ count: Int, replacing reserved: Int = 0) throws {
        do { try budget?.replace(reserved, with: count) }
        catch {
            if distinguishBudgetOverflow { throw HTTPBackgroundEventsError.bufferOverflow }
            throw error
        }
    }

    mutating func acceptEvent(admittedJSON: Bool = false) {
        if admittedJSON { resume?.admittedJSON = true }
        guard let receivedID else { return }
        switch receivedID {
        case .set(let id):
            resume?.cursor = id
            resume?.committedCursor = true
        case .reset: resume?.cursor = nil
        }
        self.receivedID = nil
    }

    mutating func takeFrameReservation() -> SSEFrameReservation? {
        guard let budget, deliveredBytes != 0 else { return nil }
        let reservation = SSEFrameReservation(adopting: deliveredBytes, in: budget)
        deliveredBytes = 0
        return reservation
    }

    mutating func releaseFrame() {
        budget?.release(deliveredBytes)
        deliveredBytes = 0
    }

    mutating func discard() {
        budget?.release(line.count + data.count + deliveredBytes)
        line = []
        data = []
        deliveredBytes = 0
    }

    private mutating func endLine() throws -> [UInt8]? {
        let start = firstLine && line.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        firstLine = false
        var transferredLine = false
        defer {
            if !transferredLine { budget?.release(line.count) }
            line.removeAll(keepingCapacity: false)
        }
        let fields = line[start...]
        if fields.isEmpty {
            defer {
                hasData = false
                isMessage = true
                data = []
                hasID = false
                pendingID = nil
            }
            // Legacy priming carries an explicit empty data field. ID-only blocks
            // still update the cursor independently, including an empty ID reset.
            if let resume, hasData, data.isEmpty {
                guard isMessage, !resume.admittedJSON, hasID, pendingID != nil else {
                    throw HTTPExchangeFailure.protocolViolation
                }
            }
            if hasID {
                receivedID = pendingID.map(CursorUpdate.set) ?? .reset
                if !defersCursor { acceptEvent() }
            }
            if isMessage && hasData {
                deliveredBytes = data.count
                return data
            }
            budget?.release(data.count)
            return nil
        }

        let colon = fields.firstIndex(of: 0x3A) ?? fields.endIndex
        let name = fields[..<colon]
        var valueStart = colon
        if valueStart != fields.endIndex { valueStart += 1 }
        if valueStart != fields.endIndex && fields[valueStart] == 0x20 { valueStart += 1 }
        let value = fields[valueStart...]
        if name.elementsEqual("event".utf8) {
            isMessage = value.isEmpty || value.elementsEqual("message".utf8)
        } else if name.elementsEqual("data".utf8) {
            // Background accounting follows the bytes from raw line into the payload.
            let replaced = distinguishBudgetOverflow ? line.count : 0
            try appendData(value, replacing: replaced)
            transferredLine = replaced != 0
        } else if resume != nil {
            if name.elementsEqual("id".utf8), !value.contains(0) {
                hasID = true
                pendingID = resumeID(value)
            } else if name.elementsEqual("retry".utf8), let retry = Self.retryDelay(value) {
                resume?.retry = retry
            }
        }
        return nil
    }

    private func resumeID(_ value: ArraySlice<UInt8>) -> String? {
        guard !value.isEmpty, value.count <= min(4096, limit),
              value.first != 0x20, value.last != 0x20,
              let id = String(bytes: value, encoding: .utf8),
              id.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control }) else { return nil }
        return id
    }

    private static func retryDelay(_ value: ArraySlice<UInt8>) -> Duration? {
        guard !value.isEmpty else { return nil }
        var milliseconds: Int64 = 0
        for byte in value {
            guard (0x30...0x39).contains(byte) else { return nil }
            let digit = Int64(byte - 0x30)
            if milliseconds > (Int64.max - digit) / 10 {
                milliseconds = .max
            } else {
                milliseconds = milliseconds * 10 + digit
            }
        }
        return .milliseconds(milliseconds)
    }

    private mutating func appendData(_ value: ArraySlice<UInt8>, replacing reserved: Int) throws {
        let separator = hasData ? 1 : 0
        let available = limit - data.count
        guard separator <= available else { throw HTTPExchangeFailure.protocolViolation }
        let capacity = available - separator
        if value.allSatisfy({ $0 < 0x80 }) {
            guard value.count <= capacity else { throw HTTPExchangeFailure.protocolViolation }
            try reserve(value.count + separator, replacing: reserved)
            if hasData { data.append(0x0A) }
            hasData = true
            data.append(contentsOf: value)
            return
        }
        // Count replacement bytes before allocating or reserving the decoded copy.
        var size = 0
        var index = value.startIndex
        while index < value.endIndex {
            let (width, valid) = Self.nextUTF8(in: value, at: index)
            let added = valid ? width : 3
            guard added <= capacity - size else { throw HTTPExchangeFailure.protocolViolation }
            size += added
            index += width
        }
        try reserve(size + separator, replacing: reserved)
        if hasData { data.append(0x0A) }
        hasData = true
        index = value.startIndex
        while index < value.endIndex {
            let (width, valid) = Self.nextUTF8(in: value, at: index)
            if valid {
                data.append(contentsOf: value[index..<(index + width)])
            } else {
                data.append(contentsOf: [0xEF, 0xBF, 0xBD])
            }
            index += width
        }
    }

    /// In an invalid sequence, consume its longest valid prefix. The offending byte
    /// then starts the next sequence, as it does in the WHATWG UTF-8 decoder.
    private static func nextUTF8(in bytes: ArraySlice<UInt8>, at index: Int) -> (Int, Bool) {
        let first = bytes[index]
        let width: Int
        var second: ClosedRange<UInt8> = 0x80...0xBF
        switch first {
        case 0x00...0x7F: return (1, true)
        case 0xC2...0xDF: width = 2
        case 0xE0...0xEF:
            width = 3
            if first == 0xE0 { second = 0xA0...0xBF }
            if first == 0xED { second = 0x80...0x9F }
        case 0xF0...0xF4:
            width = 4
            if first == 0xF0 { second = 0x90...0xBF }
            if first == 0xF4 { second = 0x80...0x8F }
        default: return (1, false)
        }
        for offset in 1..<width {
            let allowed = offset == 1 ? second : 0x80...0xBF
            guard offset < bytes.endIndex - index, allowed.contains(bytes[index + offset]) else {
                return (offset, false)
            }
        }
        return (width, true)
    }
}
