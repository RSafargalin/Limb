import Foundation
import struct LimbCore.ExactString
#if LIMB_OAUTH_CONFORMANCE
import Synchronization

// The stock runner assigns the resource and issuer separate local ports.
package enum OAuthConformanceOrigins {
    private struct Pins {
        let resource: ExactString
        let issuer: ExactString
        var origins: Set<ExactString>
        var didMigrate = false
    }

    private static let pins = Mutex<Pins?>(nil)

    package static func install(resource: String, issuer: String) {
        let allowed = [resource, issuer].compactMap(loopbackOrigin)
        pins.withLock { pins in
            precondition(pins == nil, "OAuth conformance origins are already installed")
            pins = Pins(resource: ExactString(resource), issuer: ExactString(issuer), origins: Set(allowed))
        }
    }

    package static func allowMigratedIssuer(resource: String, previousIssuer: String, issuer: String) -> Bool {
        guard let issuerOrigin = loopbackOrigin(issuer), issuerOrigin == ExactString(issuer) else { return false }
        return pins.withLock { pins in
            guard var initial = pins, !initial.didMigrate, initial.origins.count == 2,
                  initial.resource == ExactString(resource), initial.issuer == ExactString(previousIssuer),
                  initial.origins.insert(issuerOrigin).inserted else { return false }
            initial.didMigrate = true
            pins = initial
            return true
        }
    }

    private static func loopbackOrigin(_ value: String) -> ExactString? {
        guard let url = URL(string: value), url.scheme == "http", url.host == "localhost", let port = url.port,
              (1...65_535).contains(port), url.user == nil, url.password == nil else { return nil }
        return ExactString("http://localhost:\(port)")
    }

    static func contains(_ origin: String) -> Bool {
        pins.withLock { $0?.origins.contains(ExactString(origin)) == true }
    }

    static var loopbackDNSOverride: [String: String] {
        pins.withLock { $0?.origins.isEmpty == false ? ["localhost": "127.0.0.1"] : [:] }
    }
}
#endif

enum OAuthLimits {
    static let uri = 8_192
    static let secret = 16_384
    static let form = 128 * 1_024
    static let responseBody = 64 * 1_024
    static let issuerCount = 16
    static let metadataRedirects = 4

    static func validIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 1_024 && !value.utf8.contains { $0 < 32 || $0 == 127 }
    }
}

struct OAuthNetworkURL: Sendable {
    let original: String
    let url: URL
    let origin: String
    let path: String
    let query: String?
    let destination: OAuthTransportDestination

    init?(_ original: String, allowsLocalhost: Bool = false) {
        guard !original.isEmpty, original.utf8.count <= OAuthLimits.uri,
              !original.contains("\\"), !original.contains("#"),
              !original.unicodeScalars.contains(where: { $0.value < 33 || $0.value == 127 }),
              let delimiter = original.range(of: "://"),
              let suppliedURL = URL(string: original),
              let url = URL(string: suppliedURL.absoluteString, encodingInvalidCharacters: false),
              url.user == nil, url.password == nil, let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }

        let tail = original[delimiter.upperBound...]
        let endOfAuthority = tail.firstIndex { $0 == "/" || $0 == "?" } ?? tail.endIndex
        let authority = tail[..<endOfAuthority]
        let pathAndQuery = tail[endOfAuthority...].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let rawPath = String(pathAndQuery[0])
        let rawQuery = pathAndQuery.count == 2 ? String(pathAndQuery[1]) : nil
        guard !authority.isEmpty, !authority.contains("@"),
              rawPath == components.percentEncodedPath, rawQuery == components.percentEncodedQuery,
              let bareHost = Self.host(host, for: authority), Self.validPort(url.port, in: authority) else { return nil }
        let origin = String(original[..<endOfAuthority])
        let permitsLocalhost: Bool
        #if LIMB_OAUTH_CONFORMANCE
        permitsLocalhost = allowsLocalhost || OAuthConformanceOrigins.contains(origin)
        #else
        permitsLocalhost = allowsLocalhost
        #endif
        guard scheme == "https" || (scheme == "http" && (Self.isNumericalLoopback(bareHost)
                  || (permitsLocalhost && bareHost == "localhost"))) else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)

        // Match AHC 1.33's URL decomposition for the actual request URL.
        let wirePath = url.path.isEmpty ? "/" : components.percentEncodedPath
        let wireQuery = url.query.map { "?" + $0 } ?? ""
        self.original = original
        self.url = url
        self.origin = origin
        self.path = rawPath
        self.query = rawQuery
        self.destination = OAuthTransportDestination(
            scheme: scheme, asciiHost: bareHost, effectivePort: port, pathAndQuery: wirePath + wireQuery)
    }

    private static func host(_ host: String, for authority: Substring) -> String? {
        let ascii = host.lowercased()
        if authority.first == "[" {
            let bare = ascii.first == "[" && ascii.last == "]" ? String(ascii.dropFirst().dropLast()) : ascii
            guard bare.contains(":"), bare.utf8.allSatisfy({
                (48...57).contains($0) || (97...102).contains($0) || $0 == 46 || $0 == 58
            }) else { return nil }
            return bare
        }
        guard ascii.utf8.allSatisfy({
            (48...57).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46
        }) else { return nil }
        return ascii
    }

    private static func validPort(_ port: Int?, in authority: Substring) -> Bool {
        let suffix: Substring
        if authority.first == "[" {
            guard let bracket = authority.firstIndex(of: "]") else { return false }
            suffix = authority[authority.index(after: bracket)...]
        } else {
            suffix = authority.firstIndex(of: ":").map { authority[$0...] } ?? ""
        }
        if suffix.isEmpty { return port == nil }
        let digits = suffix.dropFirst()
        return suffix.first == ":" && !digits.isEmpty && digits.utf8.allSatisfy { (48...57).contains($0) }
            && port.map { (1...65_535).contains($0) } == true
    }

    private static func isNumericalLoopback(_ host: String) -> Bool {
        host == "127.0.0.1" || host == "::1"
    }

    func redirected(to reference: String) -> Self? {
        guard !reference.isEmpty, reference.utf8.count <= OAuthLimits.uri, !reference.contains("\\"),
              !reference.contains("#"), !reference.unicodeScalars.contains(where: { $0.value < 33 || $0.value == 127 })
        else { return nil }
        if let absolute = Self(reference) { return absolute }
        if reference.hasPrefix("//") { return Self(destination.scheme + ":" + reference) }
        guard URL(string: reference, encodingInvalidCharacters: false) != nil,
              let relative = URL(string: reference, relativeTo: url) else { return nil }
        return Self(relative.absoluteURL.absoluteString)
    }

    func wellKnown(_ name: String, trimTrailingPathSlash: Bool = false) -> String {
        let suffix = path == "/" || (trimTrailingPathSlash && path.hasSuffix("/")) ? String(path.dropLast()) : path
        return origin + "/.well-known/" + name + suffix + (query.map { "?" + $0 } ?? "")
    }
}

enum OAuthForm {
    private static let hex = Array("0123456789ABCDEF".utf8)
    static let callbackFields: Set<String> = ["state", "code", "error", "iss", "error_description", "error_uri"]

    static func encode(_ pairs: [(String, String)]) -> String {
        pairs.map { encode($0.0) + "=" + encode($0.1) }.joined(separator: "&")
    }

    static func encode(_ value: String) -> String {
        var bytes: [UInt8] = []
        for byte in value.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E:
                bytes.append(byte)
            case 0x20:
                bytes.append(0x2B)
            default:
                bytes.append(contentsOf: [0x25, hex[Int(byte >> 4)], hex[Int(byte & 0x0F)]])
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func decode(_ query: String) -> [(String, String)]? {
        if query.isEmpty { return [] }
        let fields = query.split(separator: "&", omittingEmptySubsequences: false)
        guard fields.count <= 128 else { return nil }
        var result: [(String, String)] = []
        for field in fields {
            let pieces = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let name = decodeField(pieces[0]), !name.isEmpty else { return nil }
            guard let value = pieces.count == 2 ? decodeField(pieces[1]) : "" else { return nil }
            result.append((name, value))
        }
        return result
    }

    private static func decodeField(_ value: Substring) -> String? {
        let input = Array(value.utf8)
        var output: [UInt8] = []
        var index = 0
        while index < input.count {
            switch input[index] {
            case 0x2B:
                output.append(0x20)
            case 0x25:
                guard index + 2 < input.count, let high = hexValue(input[index + 1]),
                      let low = hexValue(input[index + 2]) else { return nil }
                output.append((high << 4) | low)
                index += 2
            default:
                output.append(input[index])
            }
            index += 1
        }
        return String(bytes: output, encoding: .utf8)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }
}

struct OAuthRedirect: Sendable {
    let url: URL
    let target: String
    let query: String?
    private let registeredNames: Set<ExactString>

    init?(_ redirectURI: String) {
        guard redirectURI.utf8.count <= OAuthLimits.uri,
              let url = URL(string: redirectURI, encodingInvalidCharacters: false), url.fragment == nil,
              url.user == nil, url.password == nil, url.absoluteString == redirectURI,
              OAuthNetworkURL(redirectURI, allowsLocalhost: true) != nil else { return nil }
        let components = redirectURI.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let query = components.count == 2 ? String(components[1]) : nil
        guard let queryItems = OAuthForm.decode(query ?? ""),
              queryItems.allSatisfy({ !OAuthForm.callbackFields.contains($0.0) }) else { return nil }
        self.url = url
        self.target = String(components[0])
        self.query = query
        self.registeredNames = Set(queryItems.map { ExactString($0.0) })
    }

    func responseParameters(from callback: URL) throws -> [String: String] {
        let response = callback.absoluteString
        guard response.utf8.count <= OAuthLimits.uri, !response.contains("#") else { throw OAuthError.invalidCallback }
        let prefix = target + "?" + (query.map { $0.isEmpty ? "" : $0 + "&" } ?? "")
        guard response.utf8.starts(with: prefix.utf8),
              let fields = OAuthForm.decode(String(decoding: response.utf8.dropFirst(prefix.utf8.count), as: UTF8.self))
        else { throw OAuthError.invalidCallback }

        var responseParameters: [String: String] = [:]
        for (name, value) in fields {
            guard !registeredNames.contains(ExactString(name)) else { throw OAuthError.invalidCallback }
            if OAuthForm.callbackFields.contains(name) {
                guard responseParameters.updateValue(value, forKey: name) == nil else { throw OAuthError.invalidCallback }
            }
        }
        return responseParameters
    }
}
