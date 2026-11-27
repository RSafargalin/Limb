import LimbClient
import LimbCore
import LimbHTTPClient

// An existing caller can reference the initializer as a function value.
private func verifyLegacyInitializerFunctionValue() {
    let factory: (
        Implementation, Duration, Int, Int, Int, ClientInputHandlers?, String?, ProtocolVersion?
    ) -> HTTPClientOptions = HTTPClientOptions.init
    _ = factory
}
