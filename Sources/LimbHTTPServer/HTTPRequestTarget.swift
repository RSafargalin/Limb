import NIOCore

/// HTTP/1.1 requires a syntactically valid Host field in both supported forms.
/// For absolute-form, the request target supplies the authority used for routing.
struct HTTPRequestTarget {
    private let pathAndQuery: Substring

    init?(_ rawTarget: String, hosts: [String], boundPort: Int) {
        guard hosts.count == 1, let host = Authority(hosts[0][...]) else { return nil }

        let pathAndQuery: Substring
        let authority: Authority
        if rawTarget.utf8.first == 47 {
            authority = host
            pathAndQuery = rawTarget[...]
        } else {
            let scheme = "http://"
            guard Self.isASCII(rawTarget),
                rawTarget.utf8.prefix(scheme.utf8.count).map(Self.asciiLowercase).elementsEqual(scheme.utf8)
            else {
                return nil
            }
            let rest = rawTarget.dropFirst(scheme.count)
            let endOfAuthority = rest.firstIndex(where: { $0 == "/" || $0 == "?" }) ?? rest.endIndex
            guard let targetAuthority = Authority(rest[..<endOfAuthority]) else { return nil }
            authority = targetAuthority
            pathAndQuery = rest[endOfAuthority...]
        }
        guard authority.host == "127.0.0.1", authority.effectivePort == boundPort else { return nil }

        self.pathAndQuery = pathAndQuery
    }

    var path: Substring? {
        guard Self.isASCII(pathAndQuery) else { return nil }
        let pieces = pathAndQuery.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = pieces.first ?? ""
        guard Self.validPath(path), pieces.count < 2 || Self.validURIBytes(pieces[1], extra: "/?:@") else { return nil }
        return path.isEmpty ? "/" : path
    }

    static func validEndpoint(_ path: String) -> Bool {
        !path.isEmpty && validPath(path)
    }

    private static func validPath(_ path: some StringProtocol) -> Bool {
        (path.isEmpty || path.utf8.first == 47) && validURIBytes(path, extra: "/:@")
    }

    private struct Authority {
        let host: Substring
        let port: Substring?

        var effectivePort: Int? {
            guard let port, !port.isEmpty else { return 80 }
            return Int(port)
        }

        init?(_ text: Substring) {
            guard HTTPRequestTarget.isASCII(text) else { return nil }
            let portAndSeparator: Substring
            if text.utf8.first == 91 {
                guard let closing = text.firstIndex(of: "]") else { return nil }
                let literal = text[text.index(after: text.startIndex)..<closing]
                guard Self.isIPLiteral(literal) else { return nil }
                host = text[...closing]
                portAndSeparator = text[text.index(after: closing)...]
            } else {
                let endOfHost = text.firstIndex(of: ":") ?? text.endIndex
                host = text[..<endOfHost]
                guard !host.isEmpty, HTTPRequestTarget.validURIBytes(host, extra: "") else { return nil }
                portAndSeparator = text[endOfHost...]
            }
            if portAndSeparator.isEmpty {
                port = nil
            } else {
                guard portAndSeparator.utf8.first == 58 else { return nil }
                let digits = portAndSeparator.dropFirst()
                guard digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
                port = digits
            }
        }

        private static func isIPLiteral(_ value: Substring) -> Bool {
            if value.utf8.first == 118 || value.utf8.first == 86 {
                let pieces = value.dropFirst().split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
                return pieces.count == 2 && !pieces[0].isEmpty && pieces[0].utf8.allSatisfy(HTTPRequestTarget.isHex)
                    && !pieces[1].isEmpty && pieces[1].utf8.allSatisfy {
                        $0 == 58 || HTTPRequestTarget.isUnreservedOrSubDelimiter($0)
                    }
            }
            guard value.utf8.contains(58), value.utf8.allSatisfy({ isHex($0) || $0 == 58 || $0 == 46 }) else { return false }
            return (try? SocketAddress(ipAddress: String(value), port: 0)) != nil
        }
    }

    // Only slice URI delimiters after establishing that no Unicode scalar can
    // form one grapheme with an ASCII scheme, host or path character.
    private static func isASCII(_ value: some StringProtocol) -> Bool {
        value.utf8.allSatisfy { $0 < 128 }
    }

    private static func validURIBytes(_ value: some StringProtocol, extra: String) -> Bool {
        var bytes = value.utf8.makeIterator()
        while let byte = bytes.next() {
            if byte == 37 {
                guard let high = bytes.next(), let low = bytes.next(), isHex(high), isHex(low) else { return false }
            } else if !isUnreservedOrSubDelimiter(byte) && !extra.utf8.contains(byte) {
                return false
            }
        }
        return true
    }

    private static func isUnreservedOrSubDelimiter(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            || "-._~!$&'()*+,;=".utf8.contains(byte)
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }

    private static func asciiLowercase(_ byte: UInt8) -> UInt8 {
        (65...90).contains(byte) ? byte + 32 : byte
    }
}
