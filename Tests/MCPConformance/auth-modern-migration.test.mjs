import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";
import { verifyModernMigration, verifyModernMigrationHeaders } from "./auth-modern-migration.mjs";

function observations() {
  return ["A", "B"].flatMap(() => [
    ["GET", "/.well-known/oauth-authorization-server"],
    ["POST", "/register"],
    ["GET", "/authorize"],
    ["POST", "/token"],
  ].map(([method, path]) => ({ method, path, authorization: false })));
}

function jsonl(rows) {
  return rows.map((row) => JSON.stringify(row) + "\n").join("");
}

test("accepts the ordered header observations from both issuers", () => {
  assert.doesNotThrow(() => verifyModernMigrationHeaders(jsonl(observations())));
});

test("rejects Authorization on every issuer request", () => {
  for (const [index, { method, path }] of observations().entries()) {
    const rows = observations();
    rows[index].authorization = true;
    assert.throws(() => verifyModernMigrationHeaders(jsonl(rows)), `${index < 4 ? "A" : "B"} ${method} ${path}`);
  }
});

test("rejects incomplete, repeated, and reordered issuer requests", () => {
  const rows = observations();
  const [first, second, ...rest] = rows;
  const cases = [
    rows.slice(1),
    rows.slice(0, -1),
    [...rows, first],
    [second, first, ...rest],
    [...rows.slice(0, 4), rows[5], rows[4], ...rows.slice(6)],
  ];
  for (const candidate of cases) {
    assert.throws(() => verifyModernMigrationHeaders(jsonl(candidate)));
  }
});

test("rejects malformed observation records and non-boolean header flags", () => {
  const rows = observations();
  const [first, ...rest] = rows;
  for (const invalid of [null, {}, { ...first, method: "POST" },
    { ...first, path: "/authorize" }, { ...first, authorization: undefined },
    { ...first, authorization: "false" }, { ...first, authorization: 0 },
  ]) {
    assert.throws(() => verifyModernMigrationHeaders(jsonl([invalid, ...rest])));
  }
  assert.throws(() => verifyModernMigrationHeaders("{\n" + jsonl(rest)));
});

const revision = "2026-07-28";
const scenario = "authorization-server-migration";
const host = "http://localhost:9000";
const resource = host + "/mcp";
const prmPath = "/.well-known/oauth-protected-resource/mcp";
const metadataPath = "/.well-known/oauth-authorization-server";
const redirect = "http://127.0.0.1:8765/callback";
const scope = "mcp:basic";
const issuerA = { url: "http://localhost:9001", client: "test-client-a", token: "test-token-111111" };
const issuerB = { url: "http://localhost:9002", client: "test-client-b", token: "test-token-as2-222222" };
const stdout = JSON.stringify({
  actualProtocolVersion: revision, kind: "limb-client-negotiation",
  requestedProtocolVersion: revision, scenario: "auth/" + scenario,
}) + "\nCompleted auth/" + scenario + "\n";

const info = (id, method, path, details = {}) => ({ id, status: "INFO", details: { method, path, ...details } });
const success = (id, details = null) => ({ id, status: "SUCCESS", details });

function protectedMetadata(issuer) {
  return [
    info("incoming-request", "GET", prmPath),
    success("prm-pathbased-requested", { url: prmPath, path: prmPath }),
    info("outgoing-response", "GET", prmPath, {
      statusCode: 200, body: { resource, authorization_servers: [issuer.url] },
    }),
  ];
}

function oauth(issuer) {
  const verifier = issuer.client.padEnd(43, "x");
  const challenge = createHash("sha256").update(verifier).digest("base64url");
  const state = "state-" + issuer.client;
  const code = "test-auth-code";
  const query = {
    response_type: "code", client_id: issuer.client, redirect_uri: redirect,
    code_challenge_method: "S256", code_challenge: challenge, state, resource, scope,
  };
  return [
    info("incoming-auth-request", "GET", metadataPath),
    success("authorization-server-metadata", { url: metadataPath, path: metadataPath }),
    info("outgoing-auth-response", "GET", metadataPath, { statusCode: 200, body: {
      issuer: issuer.url, authorization_endpoint: issuer.url + "/authorize",
      token_endpoint: issuer.url + "/token", registration_endpoint: issuer.url + "/register",
      response_types_supported: ["code"], grant_types_supported: ["authorization_code", "refresh_token"],
      code_challenge_methods_supported: ["S256"], authorization_response_iss_parameter_supported: true,
      token_endpoint_auth_methods_supported: ["none"],
    } }),
    info("incoming-auth-request", "POST", "/register", { body: {
      client_name: "Limb Conformance", token_endpoint_auth_method: "none",
      redirect_uris: [redirect], application_type: "native",
    } }),
    success("client-registration", { endpoint: "/register", clientName: "Limb Conformance" }),
    success("sep-837-application-type-present", { application_type: "native" }),
    info("outgoing-auth-response", "POST", "/register", { statusCode: 201, body: {
      client_id: issuer.client, client_secret: "secret-" + issuer.client,
      client_name: "Limb Conformance", redirect_uris: [redirect],
    } }),
    info("incoming-auth-request", "GET", "/authorize", { query }),
    success("authorization-request", { query: { ...query } }),
    success("pkce-code-challenge-sent"),
    success("pkce-s256-method-used", { method: "S256" }),
    info("outgoing-auth-response", "GET", "/authorize", { statusCode: 302, headers: {
      location: redirect + "?" + new URLSearchParams({ code, state, iss: issuer.url }),
    } }),
    info("incoming-auth-request", "POST", "/token", { body: {
      grant_type: "authorization_code", code, redirect_uri: redirect,
      code_verifier: verifier, resource, client_id: issuer.client,
    } }),
    success("token-request", { endpoint: "/token", grantType: "authorization_code" }),
    success("pkce-code-verifier-sent"),
    success("pkce-verifier-matches-challenge", { matches: true, storedChallenge: challenge, computedChallenge: challenge }),
    info("outgoing-auth-response", "POST", "/token", { statusCode: 200, body: {
      access_token: issuer.token, token_type: "Bearer", expires_in: 3600, scope,
    } }),
  ];
}

function mcp(mcpMethod, id, { issuer, result, changed = false } = {}) {
  const params = { _meta: {
    "io.modelcontextprotocol/protocolVersion": revision,
    "io.modelcontextprotocol/clientInfo": { name: "Limb", version: "0.0.1" },
    "io.modelcontextprotocol/clientCapabilities": {},
  } };
  if (mcpMethod === "tools/call") params.name = "test-tool";
  const response = result ? { statusCode: 200, body: { jsonrpc: "2.0", id, result } } : {
    statusCode: 401,
    headers: { "www-authenticate": `Bearer scope="${scope}", resource_metadata="${host}${prmPath}"` },
    body: { error: "invalid_token", ...(changed && { error_description: "authorization server has changed" }) },
  };
  return [
    info("incoming-request", "POST", "/mcp", { mcpMethod, body: { jsonrpc: "2.0", id, method: mcpMethod, params } }),
    ...(issuer ? [success("valid-bearer-token", { token: issuer.token.slice(0, 15) + "...", scopes: [scope] })] : []),
    info("outgoing-response", "POST", "/mcp", { mcpMethod, ...response }),
  ];
}

// The stock runner records a host PRM read and a separate SDK PRM read at each issuer.
function migrationChecks() {
  const resultFields = { resultType: "complete", ttlMs: 0, cacheScope: "private" };
  const list = { ...resultFields, tools: [{ name: "test-tool", inputSchema: { type: "object" } }] };
  return [
    ...protectedMetadata(issuerA),
    ...mcp("server/discover", "limb-http-discovery"),
    ...protectedMetadata(issuerA), ...oauth(issuerA),
    ...mcp("server/discover", "limb-http-discovery", { issuer: issuerA, result: {
      ...resultFields, supportedVersions: [revision], capabilities: { tools: {} },
      _meta: { "io.modelcontextprotocol/serverInfo": { name: "conformance-mock-server", version: "1.0.0" } },
    } }),
    ...mcp("tools/list", 1, { issuer: issuerA, changed: true }),
    ...protectedMetadata(issuerB), ...protectedMetadata(issuerB), ...oauth(issuerB),
    ...mcp("tools/list", 2, { issuer: issuerB, result: list }),
    ...mcp("tools/list", "limb-http-3-catalog-0-0", { issuer: issuerB, result: list }),
    ...mcp("tools/call", 3, { issuer: issuerB, result: {
      resultType: "complete", content: [{ type: "text", text: "test" }],
    } }),
    success("sep-2352-reregister-on-as-change"),
    success("sep-2352-no-reuse-on-as-change", {
      previousClientId: issuerA.client, seenAtAuthorize: false, seenAtToken: false,
    }),
    success("sep-2352-no-cross-as-credential-reuse"),
  ];
}

test("requires the challenged transition, issuer B identity, and final protected result", async (t) => {
  const verify = (checks) => verifyModernMigration(checks, stdout, scenario, revision);
  assert.doesNotThrow(() => verify(migrationChecks()));
  for (const [name, mutate] of [
    ["second 401 is absent", (checks) => {
      checks.splice(checks.findIndex(({ details }) =>
        details?.mcpMethod === "tools/list" && details.statusCode === 401), 1);
    }],
    ["issuer B authorization reuses client A", (checks) => {
      checks.find(({ id, details }) => id === "incoming-auth-request"
        && details.query?.client_id === issuerB.client).details.query.client_id = issuerA.client;
    }],
    ["final tool result is absent", (checks) => {
      checks.splice(checks.findIndex(({ id, details }) =>
        id === "outgoing-response" && details.mcpMethod === "tools/call"), 1);
    }],
  ]) {
    await t.test(name, () => {
      const checks = migrationChecks();
      mutate(checks);
      assert.throws(() => verify(checks));
    });
  }
});
