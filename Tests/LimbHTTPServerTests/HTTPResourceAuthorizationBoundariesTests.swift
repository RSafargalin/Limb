import Foundation
import LimbCore
import LimbHTTPServer
import LimbServer
import Testing

private let completionRevision = "2025-06-18"

private func completionCall(
    type: String, name: String?, uri: String?, tenant: String, id: Int
) throws -> String {
    var reference = ["type": type]
    reference["name"] = name
    reference["uri"] = uri
    let params: [String: Any] = [
        "ref": reference,
        "argument": ["name": "item", "value": "bo"],
        "context": ["arguments": ["tenant": tenant]],
    ]
    let body = try JSONSerialization.data(withJSONObject: params)
    return legacyRequest("completion/complete", id: id, params: String(decoding: body, as: UTF8.self))
}

private func completionValues(_ reply: HTTPReply, id: Int) throws -> [String] {
    let result = try legacyResult(reply, id: id)
    let completion = try #require(result["completion"] as? [String: Any])
    return try #require(completion["values"] as? [String])
}

private func checkCompletionRejection(_ reply: HTTPReply, id: Int) throws {
    if reply.status == 200 {
        let envelope = try reply.json()
        #expect(envelope["id"] as? Int == id)
        #expect(envelope["result"] == nil)
        let error = try #require(envelope["error"] as? [String: Any])
        let code = try #require(error["code"] as? Int)
        #expect(code == -32602 || code == -32600)
    } else {
        #expect((400..<500).contains(reply.status))
    }
}

private func validBoundaryVerifier(_ token: String) -> AuthorizationVerifier {
    AuthorizationVerifier { credential, _ in
        try credential.withValue { value in
            guard value == token else { return .invalidToken }
            return .valid(try authorizationAccess())
        }
    }
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct HTTPResourceAuthorizationBoundariesTests {
    @Test func mixedReferenceMembersCannotAuthorizeTheWrongCompletionTarget() async throws {
        let token = fixtureCredential()
        let privateResource = "completion://private/{item}"
        let publicResource = "completion://public/{item}"
        let selectedTargets = Observation<[String]>([])
        let invoked = Observation<[String]>([])
        let core = modernServer { $0.supportedVersions = [.v2025_06_18] }
        for (name, uri) in [("public", publicResource), ("private", privateResource)] {
            try core.register(
                resourceTemplate: ResourceTemplateDefinition(uriTemplate: uri, name: name),
                complete: { _, _ in
                    invoked.update { $0.append(uri) }
                    return CompletionResult(values: [uri])
                }
            ) { _, _ in [] }
            let prompt = name + "-prompt"
            try core.register(prompt: PromptDefinition(name: prompt), complete: { _, _ in
                invoked.update { $0.append(prompt) }
                return CompletionResult(values: [prompt])
            }) { _, _ in PromptResult(messages: []) }
        }
        let policy = AuthorizationPolicy(rpc: { operation, _ in
            guard operation.method == "completion/complete" else { return .allow }
            let target = operation.resolvedNameOrURI ?? "<missing>"
            selectedTargets.update { $0.append(target) }
            return target == "public-prompt" || target == publicResource ? .allow : .deny
        })
        let configuration = try authorizationConfig(
            publication: authorizationPublication(), verifier: validBoundaryVerifier(token), policy: policy
        )
        try await withHTTPServer(core, configuration: configuration) { port, _ in
            let session = try await authorizationSession(port, version: completionRevision, token: token)
            func complete(type: String, name: String?, uri: String?, id: Int) async throws -> HTTPReply {
                let request = try completionCall(type: type, name: name, uri: uri, tenant: "tenant-a", id: id)
                return try await authorizationLegacy(port, request, token: token, session: session, version: completionRevision)
            }

            let resource = try await complete(type: "ref/resource", name: "public-prompt", uri: privateResource, id: 11)
            try checkCompletionRejection(resource, id: 11)
            #expect(invoked.current.isEmpty)
            #expect(selectedTargets.current == [] || selectedTargets.current == [privateResource])

            selectedTargets.update { $0.removeAll() }
            let prompt = try await complete(type: "ref/prompt", name: "private-prompt", uri: publicResource, id: 12)
            try checkCompletionRejection(prompt, id: 12)
            #expect(invoked.current.isEmpty)
            #expect(selectedTargets.current == [] || selectedTargets.current == ["private-prompt"])

            let publicResourceResult = try await complete(type: "ref/resource", name: nil, uri: publicResource, id: 13)
            #expect(try completionValues(publicResourceResult, id: 13) == [publicResource])
            let publicPromptResult = try await complete(type: "ref/prompt", name: "public-prompt", uri: nil, id: 14)
            #expect(try completionValues(publicPromptResult, id: 14) == ["public-prompt"])
            #expect(invoked.current == [publicResource, "public-prompt"])
        }
    }

    @Test func completionPolicySeesNormalizedArgumentsAndCanRejectResolvedContext() async throws {
        let token = fixtureCredential()
        let resource = "completion://items/{tenant}/{item}"
        let captured = Observation<[JSONValue?]>([])
        let invoked = Observation<[String]>([])
        let core = modernServer { $0.supportedVersions = [.v2025_06_18] }
        try core.register(
            resourceTemplate: ResourceTemplateDefinition(uriTemplate: resource, name: "items"),
            complete: { request, context in
                let tenant = try #require(request.resolvedArguments["tenant"])
                #expect(context.access?.principal.tenant == tenant)
                invoked.update { $0.append(tenant) }
                return CompletionResult(values: [request.argumentName, request.value, tenant])
            }
        ) { _, _ in [] }
        let policy = AuthorizationPolicy(rpc: { operation, access in
            guard operation.method == "completion/complete" else { return .allow }
            let arguments = operation.arguments
            captured.update { $0.append(arguments) }
            guard operation.resolvedNameOrURI == resource,
                  arguments?["argument"]?["name"]?.stringValue == "item",
                  arguments?["argument"]?["value"]?.stringValue == "bo",
                  let tenant = arguments?["context"]?["arguments"]?["tenant"]?.stringValue,
                  tenant == access.principal.tenant
            else { return .deny }
            return .allow
        })
        let configuration = try authorizationConfig(
            publication: authorizationPublication(), verifier: validBoundaryVerifier(token), policy: policy
        )
        try await withHTTPServer(core, configuration: configuration) { port, _ in
            let session = try await authorizationSession(port, version: completionRevision, token: token)
            func complete(tenant: String, id: Int) async throws -> HTTPReply {
                let request = try completionCall(type: "ref/resource", name: nil, uri: resource, tenant: tenant, id: id)
                return try await authorizationLegacy(port, request, token: token, session: session, version: completionRevision)
            }

            let denied = try await complete(tenant: "tenant-b", id: 21)
            #expect(denied.status == 403)
            #expect(invoked.current.isEmpty)
            let allowed = try await complete(tenant: "tenant-a", id: 22)
            #expect(try completionValues(allowed, id: 22) == ["item", "bo", "tenant-a"])
            #expect(invoked.current == ["tenant-a"])
            let expected: [JSONValue?] = ["tenant-b", "tenant-a"].map { tenant -> JSONValue in
                [
                    "ref": ["type": "ref/resource", "uri": .string(resource)],
                    "argument": ["name": "item", "value": "bo"],
                    "context": ["arguments": ["tenant": .string(tenant)]],
                ]
            }
            #expect(captured.current == expected)
        }
    }

    @Test func completionGrantForResourceDoesNotAuthorizePromptWithTheSameIdentifier() async throws {
        let token = fixtureCredential()
        let shared = "completion://shared/{item}"
        let observedTargets = Observation<[String]>([])
        let observedReferences = Observation<[JSONValue?]>([])
        let invoked = Observation<[String]>([])
        let core = modernServer { $0.supportedVersions = [.v2025_06_18] }
        try core.register(
            resourceTemplate: ResourceTemplateDefinition(uriTemplate: shared, name: "shared"),
            complete: { _, _ in
                invoked.update { $0.append("resource") }
                return CompletionResult(values: ["resource"])
            }
        ) { _, _ in [] }
        try core.register(
            prompt: PromptDefinition(name: shared, arguments: [PromptArgument(name: "item")]),
            complete: { _, _ in
                invoked.update { $0.append("prompt") }
                return CompletionResult(values: ["prompt"])
            }
        ) { _, _ in PromptResult(messages: []) }

        let policy = AuthorizationPolicy(rpc: { operation, _ in
            guard operation.method == "completion/complete" else { return .allow }
            let reference = operation.arguments?["ref"]
            observedTargets.update { $0.append(operation.resolvedNameOrURI ?? "<missing>") }
            observedReferences.update { $0.append(reference) }
            let permitted: JSONValue = ["type": "ref/resource", "uri": .string(shared)]
            return operation.resolvedNameOrURI == shared && reference == permitted ? .allow : .deny
        })
        let configuration = try authorizationConfig(
            publication: authorizationPublication(), verifier: validBoundaryVerifier(token), policy: policy
        )
        try await withHTTPServer(core, configuration: configuration) { port, _ in
            let session = try await authorizationSession(port, version: completionRevision, token: token)
            let resource = try completionCall(
                type: "ref/resource", name: nil, uri: shared, tenant: "tenant-a", id: 23
            )
            let prompt = try completionCall(
                type: "ref/prompt", name: shared, uri: nil, tenant: "tenant-a", id: 24
            )
            let allowed = try await authorizationLegacy(
                port, resource, token: token, session: session, version: completionRevision
            )
            #expect(try completionValues(allowed, id: 23) == ["resource"])
            let denied = try await authorizationLegacy(
                port, prompt, token: token, session: session, version: completionRevision
            )
            #expect(denied.status == 403)
            #expect(invoked.current == ["resource"])
            #expect(observedTargets.current == [shared, shared])
            let expected: [JSONValue?] = [
                ["type": "ref/resource", "uri": .string(shared)],
                ["type": "ref/prompt", "name": .string(shared)],
            ]
            #expect(observedReferences.current == expected)
        }
    }

    @Test func getHalfCloseAfterFullRequestStillReceivesTransportDenial() async throws {
        let token = fixtureCredential()
        let entered = Observation(false)
        let release = Observation(false)
        let revision = "2025-11-25"
        let policy = AuthorizationPolicy(transport: { action, _ in
            guard case .openStream = action.kind else { return .deny }
            entered.update { $0 = true }
            guard await observe({ release.current }) else { throw PeerFailure("fixture did not release transport policy") }
            return .deny
        })
        var configuration = try authorizationConfig(
            publication: authorizationPublication(), verifier: validBoundaryVerifier(token), policy: policy
        )
        configuration.enableLegacyBackgroundSSE = true

        try await withHTTPServer(legacyServer(), configuration: configuration) { port, _ in
            defer { release.update { $0 = true } }
            let session = try await authorizationSession(port, version: revision, token: token)
            let ping = legacyRequest("ping", id: 31)
            let ready = try await authorizationLegacy(port, ping, token: token, session: session, version: revision)
            _ = try legacyResult(ready, id: 31)

            let peer = try HTTPPeer(port: port)
            let wire = legacyWire(port, verb: "GET", session: session, version: revision,
                                  fields: [("Accept", "text/event-stream")] + authorizationFields(token))
            try await peer.write(wire)
            try #require(await observe { entered.current })
            try peer.finishSending()
            // Keep policy suspended while the server can observe the write-side FIN.
            try await Task.sleep(for: .milliseconds(100))
            release.update { $0 = true }
            let reply = try await HTTPReply(peer.readToClose(within: .seconds(2)))
            #expect(reply.status == 403)
            #expect(reply.headers["content-type"]?.hasPrefix("text/event-stream") != true)

            let finalPing = legacyRequest("ping", id: 32)
            let stillReady = try await authorizationLegacy(port, finalPing, token: token, session: session, version: revision)
            _ = try legacyResult(stillReady, id: 32)
        }
    }

    @Test func nonCooperativeTimedOutVerifierStillOccupiesAdmissionQuota() async throws {
        let stalled = fixtureCredential()
        let valid = fixtureCredential()
        let verifications = Observation(0)
        let pending = Observation<CheckedContinuation<Void, Never>?>(nil)
        let exits = Observation(false)
        let handlers = Observation(0)
        let verifier = AuthorizationVerifier { credential, _ in
            verifications.update { $0 += 1 }
            if credential.withValue({ $0 == stalled }) {
                await withCheckedContinuation { pendingTask in
                    pending.update { $0 = pendingTask }
                }
                exits.update { $0 = true }
            }
            return try credential.withValue { value in
                guard value == valid || value == stalled else { return .invalidToken }
                return .valid(try authorizationAccess())
            }
        }
        func releaseStall() {
            pending.update { continuation in
                let held = continuation
                continuation = nil
                held?.resume()
            }
        }
        let core = modernServer()
        try core.register(tool: ToolDefinition(name: "quota")) { _, _ in
            handlers.update { $0 += 1 }
            return .text("admitted")
        }
        var configuration = HTTPServerConfiguration()
        configuration.authorization = try ResourceAuthorizationConfiguration(
            resource: authorizationResource, publication: authorizationPublication(), verifier: verifier,
            policy: AuthorizationPolicy(), maxConcurrentAdmissions: 1, admissionTimeout: .milliseconds(350)
        )
        try await withHTTPServer(core, configuration: configuration) { port, _ in
            defer { releaseStall() }
            let call = MCPPost(method: "tools/call", name: "quota")
            func send(_ token: String) async throws -> HTTPReply {
                let peer = try HTTPPeer(port: port)
                try await peer.write(call.wire(port: port, fields: authorizationFields(token)))
                return try await HTTPReply(peer.readToClose(within: .seconds(2)))
            }

            let expired = try await send(stalled)
            try #require(expired.status == 503)
            try #require(pending.current != nil)
            #expect(!exits.current)
            let busy = try await send(valid)
            #expect(busy.status == 503)
            #expect(verifications.current == 1)
            #expect(handlers.current == 0)

            releaseStall()
            try #require(await observe { exits.current })
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                let recovered = try await send(valid)
                if recovered.status == 503 {
                    try await Task.sleep(for: .milliseconds(20))
                    continue
                }
                #expect(try firstText(recovered) == "admitted")
                #expect(verifications.current == 2)
                #expect(handlers.current == 1)
                return
            }
            Issue.record("admission quota did not reopen after the held verifier returned")
        }
    }
}
