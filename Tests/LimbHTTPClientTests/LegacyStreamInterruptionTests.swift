import AsyncHTTPClient
@testable import LimbHTTPClient
import NIOSSL
import Testing

#if canImport(Network) && canImport(Security)
import Security
#endif

struct LegacyStreamInterruptionTests {
    @Test func nioSSLClassifiesUncleanShutdownAsInterruption() {
        #expect(HTTPClientConfiguration.isLegacyStreamInterruption(NIOSSLError.uncleanShutdown))
        #expect(!HTTPClientConfiguration.isLegacyStreamInterruption(NIOSSLError.unableToValidateCertificate))
        #expect(!HTTPClientConfiguration.isLegacyStreamInterruption(NIOSSLError.handshakeFailed(.sslError([]))))
    }

    #if canImport(Network) && canImport(Security)
    @Test func networkTLSClassifiesClosureWithoutNotificationAsInterruption() {
        let closed = HTTPClient.NWTLSError(errSSLClosedNoNotify, reason: "Closed without TLS notification")
        let untrusted = HTTPClient.NWTLSError(errSSLUnknownRootCert, reason: "Unknown root certificate")
        #expect(HTTPClientConfiguration.isLegacyStreamInterruption(closed))
        #expect(!HTTPClientConfiguration.isLegacyStreamInterruption(untrusted))
    }
    #endif
}
