export const scenario = "auth/scope-retry-limit";
export const revision = "2026-07-28";
export const revisionKey = "io.modelcontextprotocol/protocolVersion";
export const scope = "mcp:admin";
export const outcome = "Scope retry limit stopped after three protected operation visits and three authorization requests with HTTP 403";
export const stdout = `${outcome}\nCompleted ${scenario}\n`;
const resource = "http://localhost:8502/mcp";
const metadataPath = "/.well-known/oauth-protected-resource/mcp";
const limitID = "scope-retry-limit";
export const attemptID = "scope-retry-auth-attempt";

function event(id, method, path, details = {}) {
  return { id, name: id, status: "INFO", details: { method, path, ...details } };
}

export function discovery(statusCode) {
  const mcpMethod = "server/discover";
  const error = statusCode === 401 ? "invalid_token" : "insufficient_scope";
  const scopeError = statusCode === 401 ? "" : `error="${error}", `;
  const challenge = `Bearer ${scopeError}scope="${scope}", resource_metadata="http://localhost:8502${metadataPath}"`;
  return [
    event("incoming-request", "POST", "/mcp", {
      mcpMethod,
      body: { jsonrpc: "2.0", id: "limb-http-discovery", method: mcpMethod, params: { _meta: { [revisionKey]: revision } } },
    }),
    event("outgoing-response", "POST", "/mcp", {
      mcpMethod, statusCode, headers: { "www-authenticate": challenge }, body: { error },
    }),
  ];
}

function metadata() {
  return [
    event("incoming-request", "GET", metadataPath),
    { id: "prm-pathbased-requested", name: "PRMPathBasedRequested", status: "SUCCESS" },
    event("outgoing-response", "GET", metadataPath, { statusCode: 200, body: {
      resource, authorization_servers: ["http://localhost:8501"],
    } }),
  ];
}

function authorization(attemptNumber) {
  const issuer = "http://localhost:8501";
  return [
    event("incoming-auth-request", "GET", "/.well-known/oauth-authorization-server"),
    { id: "authorization-server-metadata", name: "AuthorizationServerMetadata", status: "SUCCESS" },
    event("outgoing-auth-response", "GET", "/.well-known/oauth-authorization-server", {
      statusCode: 200, body: { issuer, authorization_endpoint: `${issuer}/authorize`, token_endpoint: `${issuer}/token` },
    }),
    event("incoming-auth-request", "GET", "/authorize", {
      query: { scope, resource, code_challenge_method: "S256" },
    }),
    { id: "authorization-request", name: "AuthorizationRequest", status: "SUCCESS" },
    { id: "pkce-code-challenge-sent", name: "PKCE Code Challenge", status: "SUCCESS" },
    { id: "pkce-s256-method-used", name: "PKCE S256 Method", status: "SUCCESS" },
    { id: attemptID, name: `Authorization attempt ${attemptNumber}`, status: "INFO", details: { attemptNumber, requestedScope: scope } },
    event("outgoing-auth-response", "GET", "/authorize", { statusCode: 302 }),
    event("incoming-auth-request", "POST", "/token", { body: { resource, grant_type: "authorization_code" } }),
    { id: "token-request", name: "TokenRequest", status: "SUCCESS" },
    { id: "pkce-code-verifier-sent", name: "PKCE Code Verifier", status: "SUCCESS" },
    { id: "pkce-verifier-matches-challenge", name: "PKCE Verifier Validation", status: "SUCCESS" },
    event("outgoing-auth-response", "POST", "/token", { statusCode: 200, body: { scope } }),
  ];
}

export function trace(attempts = 3) {
  const checks = [...metadata(), ...discovery(401)];
  for (let number = 1; number <= attempts; number++) {
    checks.push(...metadata(), ...authorization(number), ...discovery(403));
  }
  checks.push({ id: limitID, name: "Client retry limit for scope escalation", status: "SUCCESS", details: { authorizationAttempts: attempts, maxAllowed: 3 } });
  return checks;
}
