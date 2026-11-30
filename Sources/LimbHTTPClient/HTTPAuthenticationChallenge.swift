import Foundation

/// A bounded RFC 9110 challenge parser. Each challenge owns its parameters.
func parseAuthenticationChallenges(_ headers: [String]) -> (raw: [String], challenges: [HTTPAuthenticationChallenge], truncated: Bool) {
    let snapshot = UUID()
    var budget = 16 * 1024
    var raw: [String] = []
    var truncated = false
    for header in headers {
        guard raw.count < 32, header.utf8.count <= budget else { truncated = true; break }
        raw.append(header); budget -= header.utf8.count
    }
    var results: [HTTPAuthenticationChallenge] = []
    func token(_ c: UInt8) -> Bool {
        (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c) || Array("!#$%&'*+-.^_`|~".utf8).contains(c)
    }
    func token68Base(_ c: UInt8) -> Bool {
        (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c) || Array("-._~+/".utf8).contains(c)
    }
    func quotedByte(_ c: UInt8) -> Bool { c == 9 || c == 32 || (33...126).contains(c) || c >= 128 }

    // Repeated field lines form one list (RFC 9110 §5.2). Keep the physical
    // values above for diagnostics, but do not reset parameter ownership here.
    let bytes = Array(raw.joined(separator: ",").utf8)
    var i = 0
    func spaces() { while i < bytes.count && (bytes[i] == 32 || bytes[i] == 9) { i += 1 } }
    func word() -> String {
        let start = i
        while i < bytes.count && token(bytes[i]) { i += 1 }
        return String(decoding: bytes[start..<i], as: UTF8.self)
    }
    func skipMalformedMember() {
        var quoted = false
        while i < bytes.count {
            let c = bytes[i]
            if !quoted && c == 44 { return }
            i += 1
            if quoted && c == 92 { if i < bytes.count { i += 1 } }
            else if c == 34 { quoted.toggle() }
        }
    }
    while i < bytes.count {
        spaces()
        if i == bytes.count { break }
        if bytes[i] == 44 { i += 1; continue }
        let scheme = word()
        guard !scheme.isEmpty else { skipMalformedMember(); continue }
        var valid = true
        var params: [String: String] = [:]
        let separatorStart = i
        spaces()
        // Only 1*SP separates a scheme from credentials. OWS is still allowed
        // around list delimiters and on a bare challenge.
        let hasPayloadSeparator = i > separatorStart && bytes[separatorStart..<i].allSatisfy { $0 == 32 }
        var hasParameters = false

        // token68 is an opaque alternative to #auth-param, not a parameter
        // prefix. RFC 6750 Bearer recovery requires its auth-param form.
        let payloadStart = i
        var end = i
        while end < bytes.count && token68Base(bytes[end]) { end += 1 }
        let baseEnd = end
        while end < bytes.count && bytes[end] == 61 { end += 1 }
        var afterToken68 = end
        while afterToken68 < bytes.count && (bytes[afterToken68] == 32 || bytes[afterToken68] == 9) { afterToken68 += 1 }
        let opaque = baseEnd > payloadStart && (afterToken68 == bytes.count || bytes[afterToken68] == 44)
        if opaque {
            valid = hasPayloadSeparator && scheme.lowercased() != "bearer"
            i = afterToken68
        } else {
            while i < bytes.count {
                if bytes[i] == 44 {
                    let comma = i
                    // Empty list members do not terminate parameter ownership.
                    repeat { i += 1; spaces() } while i < bytes.count && bytes[i] == 44
                    let next = i
                    let nextName = word(); spaces()
                    let parameter = !nextName.isEmpty && i < bytes.count && bytes[i] == 61
                    i = parameter ? next : comma
                    if !parameter { break }
                }
                if !hasParameters && !hasPayloadSeparator { valid = false }
                hasParameters = true
                let name = word().lowercased(); spaces()
                guard !name.isEmpty, i < bytes.count, bytes[i] == 61 else {
                    valid = false; skipMalformedMember(); break
                }
                i += 1; spaces()
                var value = ""
                if i < bytes.count && bytes[i] == 34 {
                    i += 1; var data: [UInt8] = []; var ended = false
                    while i < bytes.count {
                        let c = bytes[i]; i += 1
                        if c == 34 { ended = true; break }
                        if c == 92 {
                            guard i < bytes.count else { valid = false; break }
                            if !quotedByte(bytes[i]) { valid = false }
                            data.append(bytes[i]); i += 1
                        } else {
                            if !quotedByte(c) { valid = false }
                            data.append(c)
                        }
                    }
                    if !ended { valid = false }
                    value = String(decoding: data, as: UTF8.self)
                } else { value = word(); if value.isEmpty { valid = false } }
                if params.updateValue(value, forKey: name) != nil { valid = false }
                spaces()
                if i < bytes.count && bytes[i] != 44 { valid = false; skipMalformedMember() }
            }
        }
        guard results.count < 64 else { truncated = true; break }
        results.append(HTTPAuthenticationChallenge(selector: ChallengeSelector(snapshot: snapshot, index: results.count),
            scheme: scheme, parameters: params, valid: valid))
    }
    return (raw, results, truncated)
}
