import LimbCore
@testable import LimbHTTPClient
import Testing

@Suite
struct HTTPToolMappingCacheTests {
    @Test(arguments: [false, true])
    func newerUncacheableObservationSuppressesAnOlderPositiveCompletion(_ observedCatalog: Bool) throws {
        let cache = HTTPToolMappingCache()
        let name = ExactString("cached")
        guard case .miss(let earlier) = cache.lookup(name, refresh: false),
              case .miss(let later) = cache.lookup(name, refresh: false) else {
            Issue.record("Expected both lookups to miss before either catalog completed")
            return
        }

        let newerInstant = ContinuousClock.now
        let olderInstant = newerInstant - .milliseconds(1)
        let olderEntry = try #require(HTTPToolMappingCache.Entry(
            mappings: [], name: name, ttl: JSONNumber(Int64(60_000)), receivedAt: olderInstant
        ))
        cache.finish(name, generation: later, observedAt: observedCatalog ? newerInstant : nil, entry: nil)
        cache.finish(name, generation: earlier, observedAt: olderInstant, entry: olderEntry)

        switch cache.lookup(name, refresh: false) {
        case .miss:
            #expect(observedCatalog, "A lookup with no catalog observation should leave the older positive TTL usable")
        case .hit(let mappings):
            #expect(!observedCatalog, "A newer catalog observation should prevent the older mapping from being reused")
            #expect(mappings.isEmpty)
        case .uncached:
            Issue.record("Expected a normal lookup after both catalog operations finished")
        }
    }

    @Test func retainsAtMost128SmallMappings() throws {
        let cache = HTTPToolMappingCache()
        let names = (0..<129).map { ExactString("tool-\($0)") }
        for name in names {
            try store(name, in: cache)
        }

        let reusable = names.count { isCached($0, in: cache) }
        #expect(reusable == 128)
    }

    @Test func aggregateBudgetEvictsAndIndividuallyOversizedMappingsAreNeverReusable() throws {
        let cache = HTTPToolMappingCache()
        let first = ExactString("first")
        let second = ExactString("second")
        let largeMapping = try mappings(propertyBytes: 140 * 1024)
        try store(first, in: cache, mappings: largeMapping)
        #expect(isCached(first, in: cache))
        try store(second, in: cache, mappings: largeMapping)
        #expect([first, second].count { isCached($0, in: cache) } == 1)

        let oversized = ExactString("oversized")
        let oversizedMapping = try mappings(propertyBytes: 256 * 1024 + 1)
        try store(oversized, in: cache, mappings: oversizedMapping)
        #expect(!isCached(oversized, in: cache))
    }

    @Test func oversizedToolNameBypassesTracking() {
        let cache = HTTPToolMappingCache()
        let name = ExactString(String(repeating: "x", count: 256 * 1024 + 1))
        guard case .uncached = cache.lookup(name, refresh: false) else {
            Issue.record("Expected an oversized tool name to bypass cache tracking")
            return
        }
    }

    private func mappings(propertyBytes: Int) throws -> [HTTPToolHeader] {
        let property = String(repeating: "x", count: propertyBytes)
        let properties: JSONObject = [property: ["type": "string", "x-mcp-header": "Label"]]
        let schema: JSONValue = ["type": "object", "properties": .object(properties)]
        let compiled = try JSONSchema.compiling(schema, registeredSchemas: [:], collectingAnnotation: "x-mcp-header")
        let mappings = try #require(HTTPToolHeader.mappings(at: compiled.sites))
        #expect(mappings.count == 1)
        return mappings
    }

    @Test func expiredCatalogCannotPublishOrLetAnOlderObservationPublish() throws {
        let cache = HTTPToolMappingCache()
        let name = ExactString("cached")
        let earlier = try ticket(for: name, in: cache)
        let later = try ticket(for: name, in: cache)
        let expired = ContinuousClock.now - .seconds(2)
        let older = expired - .milliseconds(1)
        let olderEntry = try #require(HTTPToolMappingCache.Entry(
            mappings: [], name: name, ttl: JSONNumber(Int64(60_000)), receivedAt: older
        ))
        let expiredEntry = HTTPToolMappingCache.Entry(
            mappings: [], name: name, ttl: JSONNumber(Int64(100)), receivedAt: expired
        )
        cache.finish(name, generation: later, observedAt: expired, entry: expiredEntry)
        #expect(!isCached(name, in: cache))
        cache.finish(name, generation: earlier, observedAt: older, entry: olderEntry)
        #expect(!isCached(name, in: cache))
    }

    @Test(arguments: ["9223372036854775807", "9223372036854775808"])
    func largeTTLRemainsReusableWithoutClockOverflow(_ lexeme: String) throws {
        let cache = HTTPToolMappingCache()
        let name = ExactString("cached")
        let ttl = try #require(JSONNumber(lexeme: lexeme))
        try store(name, in: cache, ttl: ttl)
        #expect(isCached(name, in: cache))
    }

    private func store(
        _ name: ExactString, in cache: HTTPToolMappingCache, mappings: [HTTPToolHeader] = [],
        ttl: JSONNumber = JSONNumber(Int64(60_000))
    ) throws {
        let generation = try ticket(for: name, in: cache)
        let receivedAt = ContinuousClock.now
        let entry = HTTPToolMappingCache.Entry(mappings: mappings, name: name, ttl: ttl, receivedAt: receivedAt)
        cache.finish(name, generation: generation, observedAt: receivedAt, entry: entry)
    }

    private func ticket(for name: ExactString, in cache: HTTPToolMappingCache) throws -> UInt64 {
        let lookup = cache.lookup(name, refresh: false)
        guard case .miss(let generation) = lookup else {
            struct ExpectedMiss: Error {}
            Issue.record("Expected a cache miss before storing the catalog observation")
            throw ExpectedMiss()
        }
        return generation
    }

    private func isCached(_ name: ExactString, in cache: HTTPToolMappingCache) -> Bool {
        switch cache.lookup(name, refresh: false) {
        case .hit: return true
        case .miss(let generation):
            cache.finish(name, generation: generation, observedAt: nil, entry: nil)
            return false
        case .uncached:
            Issue.record("Expected a hit or a tracked cache miss")
            return false
        }
    }
}
