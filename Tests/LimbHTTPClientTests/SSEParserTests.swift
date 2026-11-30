import LimbHTTPClient
import Testing

struct SSEParserTests {
    @Test func framingAcrossBytesAndRecoveryAfterIgnoredLines() throws {
        var parser = SSEParser(maxFrameBytes: 256)
        let wire = Array("\u{FEFF}: invalid".utf8) + [0xFF]
            + Array("\r\nevent: ignored\r\ndata: discard\r\n\r\nid: replay-key\rretry: 100\rData: uppercase\rdata: é\rdata:  second\r\r\ndata: unfinished\n".utf8)
        let frames = try wire.compactMap { try parser.push($0) }
        #expect(frames == [Array("é\n second".utf8)])
    }

    @Test func emptyDataFieldAndReplacement() throws {
        var parser = SSEParser(maxFrameBytes: 128)
        let wire = Array("event: message\ndata\n\ndata: ".utf8) + [0xFF] + [10, 10]
        let frames = try wire.compactMap { try parser.push($0) }
        #expect(frames == [[], Array("�".utf8)])
    }

    @Test func boundsAnUnterminatedLineAndMultilineEvent() throws {
        let line = "data: 1234\n"
        var boundary = SSEParser(maxFrameBytes: 64)
        let frames = try (String(repeating: line, count: 12) + "\n").utf8.compactMap { try boundary.push($0) }
        let payload = Array(repeating: "1234", count: 12).joined(separator: "\n")
        #expect(frames == [Array(payload.utf8)])

        for wire in [String(repeating: "x", count: 65), String(repeating: line, count: 14)] {
            var parser = SSEParser(maxFrameBytes: 64)
            #expect(throws: (any Error).self) {
                for byte in wire.utf8 { _ = try parser.push(byte) }
            }
        }
    }
}
