extension String {
    @inlinable
    func withUTF8ByteSpan<Output, Failure: Error>(
        _ body: (Span<UInt8>) throws(Failure) -> Output
    ) throws(Failure) -> Output {
        // The 32-bit watchOS standard library requires the withUTF8 path.
        #if !os(watchOS) || !(arch(arm64_32) || arch(arm))
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            return try body(utf8Span.span)
        }
        #endif
        var text = self
        return try text.withUTF8 { buffer in
            // In Swift 6.2 withUTF8 is rethrows. Carry the typed failure out of its closure.
            Result { () throws(Failure) in
                try body(unsafe Span(_unsafeElements: buffer))
            }
        }.get()
    }
}
