import LimbClient
import LimbCore
import LimbHTTPClient
import Testing

// An existing caller can reference the initializer as a function value.
private func verifyLegacyInitializerFunctionValue() {
    let factory: (
        Implementation, Duration, Int, Int, Int, ClientInputHandlers?, String?, ProtocolVersion?
    ) -> HTTPClientOptions = HTTPClientOptions.init
    _ = factory
}

@Test func httpOptionsDefaultToLimb010ClientIdentity() {
    for options in [HTTPClientOptions(), HTTPClientOptions(authorizationCoordinator: nil)] {
        #expect(options.clientInfo.name == "Limb")
        #expect(options.clientInfo.version == "0.1.0")
    }
}

@Test func httpOptionsPreserveExplicitClientIdentity() {
    let clientInfo = Implementation(name: "custom-http-client", version: "2.3.4-rc.1")
    let options = [
        HTTPClientOptions(clientInfo: clientInfo),
        HTTPClientOptions(clientInfo: clientInfo, authorizationCoordinator: nil),
    ]
    for option in options {
        #expect(option.clientInfo.name == clientInfo.name)
        #expect(option.clientInfo.version == clientInfo.version)
    }
}
