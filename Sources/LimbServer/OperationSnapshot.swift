package import LimbCore

/// The immutable request data retained across authorization and dispatch.
package struct OperationSnapshot: Sendable {
    package let method: String
    package let resolvedNameOrURI: String?
    package let arguments: JSONValue?
    package let isNotification: Bool

    package init(method: String, params: JSONObject, isNotification: Bool, registry: RegistrySnapshot? = nil) {
        self.method = method
        self.isNotification = isNotification
        switch method {
        case "tools/call":
            let name = params["name"]?.stringValue
            resolvedNameOrURI = registry.map { snapshot in name.flatMap { snapshot.tool(named: $0)?.definition.name } } ?? name
            arguments = params["arguments"]
        case "prompts/get":
            let name = params["name"]?.stringValue
            resolvedNameOrURI = registry.map { snapshot in name.flatMap { snapshot.prompt(named: $0)?.definition.name } } ?? name
            arguments = params["arguments"]
        case "resources/read", "resources/subscribe", "resources/unsubscribe":
            resolvedNameOrURI = params["uri"]?.stringValue
            arguments = nil
        case "completion/complete":
            let invocation = try? CompletionInvocation(params)
            resolvedNameOrURI = invocation?.target.identifier
            arguments = invocation?.policyArguments
        default:
            resolvedNameOrURI = nil
            arguments = .object(params)
        }
    }

    package var storageBytes: Int {
        func retainedBytes(_ value: JSONValue) -> Int {
            switch value {
            case .null, .bool: 32
            case .string(let text): 64 + text.utf8.count
            case .number(let number): 64 + number.lexeme.utf8.count
            case .array(let values): values.reduce(64) { $0 + retainedBytes($1) }
            case .object(let members):
                members.reduce(64) { total, entry in
                    total + 96 + entry.0.utf8.count + retainedBytes(entry.1)
                }
            }
        }
        return 256 + method.utf8.count + (resolvedNameOrURI?.utf8.count ?? 0) + (arguments.map(retainedBytes) ?? 0)
    }
}

/// Provenance for events delivered outside the original legacy POST response.
package enum LegacyBackgroundOrigin: Sendable {
    case operation(OperationSnapshot)
    case stream
}

/// Uses the same reference and argument decoding for dispatch and authorization.
struct CompletionInvocation: Sendable {
    enum Target: Sendable {
        case prompt(String)
        case resource(String)

        var identifier: String {
            switch self {
            case .prompt(let name), .resource(let name): name
            }
        }
    }

    let target: Target
    let request: CompletionRequest

    init(_ params: JSONObject) throws(MCPError) {
        guard let reference = params["ref"]?.objectValue, let kind = reference["type"]?.stringValue else {
            throw .invalidParams("ref: missing required field")
        }
        guard let argument = params["argument"]?.objectValue,
              let name = argument["name"]?.stringValue, let value = argument["value"]?.stringValue
        else { throw .invalidParams("argument: expected an object with string \"name\" and \"value\"") }
        switch kind {
        case "ref/prompt":
            guard let name = reference["name"]?.stringValue else { throw .invalidParams("ref: unknown prompt") }
            target = .prompt(name)
        case "ref/resource":
            guard let uri = reference["uri"]?.stringValue else { throw .invalidParams("ref.uri: missing required field") }
            target = .resource(uri)
        default:
            throw .invalidParams("ref.type: expected \"ref/prompt\" or \"ref/resource\"")
        }
        var resolved: [String: String] = [:]
        if case .object(let object) = params["context"]?["arguments"] {
            for (key, value) in object { resolved[key] = value.stringValue }
        }
        request = CompletionRequest(argumentName: name, value: value, resolvedArguments: resolved)
    }

    var policyArguments: JSONValue {
        var resolved = JSONObject()
        for (name, value) in request.resolvedArguments { resolved[name] = .string(value) }
        let reference: JSONObject
        switch target {
        case .prompt(let name):
            reference = ["type": "ref/prompt", "name": .string(name)]
        case .resource(let uri):
            reference = ["type": "ref/resource", "uri": .string(uri)]
        }
        return .object([
            "ref": .object(reference),
            "argument": .object(["name": .string(request.argumentName), "value": .string(request.value)]),
            "context": .object(["arguments": .object(resolved)]),
        ])
    }
}
