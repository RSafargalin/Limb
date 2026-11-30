/// The statically known mapping captured with a tool's schema and handler.
package struct HTTPToolHeader: Sendable {
    package enum ValueType: String, Sendable {
        case string, integer, boolean
    }

    package let name: String
    package let path: [String]
    package let type: ValueType

    /// Nil means the tool is unavailable to HTTP. An empty mapping is valid.
    package static let annotation = "x-mcp-header"
    package static let safeInteger: ClosedRange<Int64> = -9_007_199_254_740_991...9_007_199_254_740_991

    package static func mappings(at sites: [JSONSchema.AnnotationSite]?) -> [HTTPToolHeader]? {
        guard let sites else { return nil }
        var names: Set<String> = []
        var mappings: [HTTPToolHeader] = []
        for site in sites {
            guard let path = site.propertiesPath, !path.isEmpty, let suffix = site.value.stringValue, isToken(suffix),
                names.insert(suffix.lowercased()).inserted,
                let type = site.schema["type"]?.stringValue.flatMap(ValueType.init(rawValue:))
            else { return nil }
            mappings.append(HTTPToolHeader(name: "Mcp-Param-" + suffix, path: path, type: type))
        }
        return mappings
    }

    private static func isToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                || "!#$%&'*+-.^`_|~".utf8.contains(byte)
        }
    }
}
