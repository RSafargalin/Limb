import LimbCore
import Synchronization

/// A transport-local cache. The lock is never held across a catalog request.
final class HTTPToolMappingCache: Sendable {
    private static let entryLimit = 128
    private static let byteLimit = 256 * 1024

    enum Lookup {
        case hit([HTTPToolHeader])
        case miss(UInt64)
        case uncached
    }

    struct Entry {
        let mappings: [HTTPToolHeader]
        let receivedAt: ContinuousClock.Instant
        let freshUntil: ContinuousClock.Instant
        let bytes: Int

        init?(mappings: [HTTPToolHeader], name: ExactString, ttl: JSONNumber, receivedAt: ContinuousClock.Instant) {
            // The wire accepts all JSON integers, including values outside Int64.
            let milliseconds = ttl.int64Value ?? (ttl.lexeme.utf8.first == 0x2D ? 0 : Int64.max)
            guard milliseconds > 0 else { return nil }
            let freshUntil = receivedAt + .milliseconds(milliseconds)

            var bytes = 64 + name.text.utf8.count
            for mapping in mappings {
                bytes += 64 + mapping.name.utf8.count
                guard bytes <= HTTPToolMappingCache.byteLimit else { return nil }
                for component in mapping.path {
                    bytes += 32 + component.utf8.count
                    guard bytes <= HTTPToolMappingCache.byteLimit else { return nil }
                }
            }
            self.mappings = mappings
            self.receivedAt = receivedAt
            self.freshUntil = freshUntil
            self.bytes = bytes
        }
    }

    private struct Pending {
        var count = 0
        // Keep the ordering while older lookups are outstanding, even if an entry is evicted.
        var latest: ContinuousClock.Instant?
    }

    private struct State {
        var generation: UInt64 = 0
        var closed = false
        var entries: [ExactString: Entry] = [:]
        var pending: [ExactString: Pending] = [:]
        var bytes = 0

        mutating func remove(_ name: ExactString) {
            bytes -= entries.removeValue(forKey: name)?.bytes ?? 0
        }
    }

    private let state = Mutex(State())

    func lookup(_ name: ExactString, refresh: Bool) -> Lookup {
        guard name.text.utf8.count <= Self.byteLimit - 64 else { return .uncached }
        return state.withLock { state in
            guard !state.closed else { return .uncached }
            if let entry = state.entries[name], !refresh {
                if ContinuousClock.now < entry.freshUntil { return .hit(entry.mappings) }
                state.remove(name)
            }
            state.pending[name, default: Pending()].count += 1
            return .miss(state.generation)
        }
    }

    func finish(
        _ name: ExactString, generation: UInt64, observedAt: ContinuousClock.Instant?, entry: Entry?
    ) {
        state.withLock { state in
            guard state.generation == generation, var pending = state.pending[name] else { return }
            if let observedAt, pending.latest.map({ $0 <= observedAt }) ?? true,
               state.entries[name].map({ $0.receivedAt <= observedAt }) ?? true {
                pending.latest = observedAt
                state.remove(name)
                if let entry, ContinuousClock.now < entry.freshUntil {
                    while state.entries.count >= Self.entryLimit || entry.bytes > Self.byteLimit - state.bytes {
                        guard let evicted = state.entries.keys.first else { break }
                        state.remove(evicted)
                    }
                    state.entries[name] = entry
                    state.bytes += entry.bytes
                }
            }
            pending.count -= 1
            state.pending[name] = pending.count == 0 ? nil : pending
        }
    }

    func invalidate(closing: Bool = false) {
        state.withLock { state in
            state.generation &+= 1
            state.closed = state.closed || closing
            state.entries.removeAll()
            state.pending.removeAll()
            state.bytes = 0
        }
    }
}
