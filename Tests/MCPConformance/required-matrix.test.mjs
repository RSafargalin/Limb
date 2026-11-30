import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { isAbsolute, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import {
  scenario as scopeRetryScenario, stdout as scopeRetryStdout, trace as scopeRetryTrace,
} from "./auth-scope-retry-limit.test-fixture.mjs";

const cli = fileURLToPath(new URL("./required-matrix.mjs", import.meta.url));
const versions = ["2025-11-25", "2026-07-28"];
const codecs = ["default", "FoundationJSON"];
const roles = ["server", "client"];
const oauthScenarios = [
  "auth/pre-registration",
  "auth/basic-cimd",
  "auth/scope-step-up",
  scopeRetryScenario,
  "auth/scope-from-www-authenticate",
  "auth/scope-from-scopes-supported",
  "auth/scope-omitted-when-undefined",
  "auth/token-endpoint-auth-basic",
  "auth/token-endpoint-auth-post",
  "auth/token-endpoint-auth-none",
  "auth/metadata-default",
  "auth/metadata-var1",
  "auth/metadata-var2",
  "auth/metadata-var3",
];
const modernOAuthScenarios = [
  "auth/offline-access-scope",
  "auth/offline-access-not-supported",
  "auth/iss-supported",
  "auth/iss-not-advertised",
];
const migrationScenario = "auth/authorization-server-migration";
const rejectionScenario = "auth/metadata-issuer-mismatch";
const rejectionVerdict = "sep-2468-client-validate-metadata-issuer";
const inventory = {
  server: ["tools-list", "dns-rebinding-protection"],
  client: ["tools_call", ...oauthScenarios.filter((scenario) => scenario !== scopeRetryScenario), "auth/missing-client-id"],
};
const expected = { id: "test", name: "expected success" };
const commit = "ab".repeat(20);
const digest = (bytes) => createHash("sha256").update(bytes).digest("hex");
const readJSON = async (path) => JSON.parse(await readFile(path, "utf8"));

const stub = String.raw`
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { appendFileSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const args = process.argv.slice(2);
const role = args[0];
const get = (flag) => args[args.indexOf(flag) + 1];
appendFileSync(config.calls, JSON.stringify(args) + "\n");
if (role === "--version") {
  console.log("0.2.0-alpha.12");
  process.exit(0);
}
if (role === "list") {
  const revision = get("--requirements");
  assert.ok(config.versions.includes(revision));
  assert.equal(process.env.NO_COLOR, "1");
  process.stdout.write(config.frozen[revision]);
  process.exit(0);
}

const revision = get("--spec-version");
const scenario = get("--scenario");
const output = join(get("--output-dir"), scenario + "-stub");
assert.ok(config.versions.includes(revision));
assert.ok(config.inventory[revision][role].includes(scenario));
assert.equal(get("--timeout"), config.mode === "watchdog" ? "1000" : "2000");
assert.ok(!args.includes("--allow-unsupported-revision"));
assert.ok(!args.includes("--baseline"));
mkdirSync(output, { recursive: true });

const copiedNegotiation = config.mode === "missing-process" && role === "client"
  && revision === config.versions[0] && scenario === "tools_call";
if (copiedNegotiation) {
  writeFileSync(join(output, "stdout.txt"), JSON.stringify({
    kind: "limb-client-negotiation", scenario,
    requestedProtocolVersion: revision, actualProtocolVersion: revision,
  }) + "\n");
} else if (role === "client") {
  const url = "http://127.0.0.1:9/mcp";
  const [program, ...words] = get("--command").split(" ");
  const child = spawnSync(program, [...words, url], {
    shell: true,
    encoding: "utf8",
    env: { ...process.env, MCP_CONFORMANCE_SCENARIO: scenario, MCP_CONFORMANCE_PROTOCOL_VERSION: revision },
  });
  assert.ifError(child.error);
  const changedStdout = revision === config.versions[1]
    && ((config.mode === "rejection-stdout" && scenario === config.rejectionScenario)
      || (config.mode === "scope-retry-stdout" && scenario === config.scopeRetryScenario));
  writeFileSync(join(output, "stdout.txt"), child.stdout + (changedStdout ? "\n" : ""));
  writeFileSync(join(output, "stderr.txt"), child.stderr);
  assert.equal(child.status, 0, child.stderr);
  if (config.mode === "failures" && revision === config.versions[0] && scenario === "auth/pre-registration") {
    process.exit(17);
  }
} else {
  const url = new URL(get("--url"));
  if (scenario === "dns-rebinding-protection") {
    const headers = { origin: url.origin, "x-stock-probe": "direct" };
    const answer = await fetch(url, { headers });
    assert.equal(await answer.text(), url.href);
  } else {
    const modern = revision === config.versions[1];
    const method = modern ? "tools/list" : "initialize";
    const params = modern ? { _meta: {
      "io.modelcontextprotocol/protocolVersion": revision,
      "io.modelcontextprotocol/clientInfo": { name: "stub", version: "1" },
      "io.modelcontextprotocol/clientCapabilities": {},
    }} : { protocolVersion: revision, clientInfo: { name: "stub", version: "1" }, capabilities: {} };
    const request = { jsonrpc: "2.0", id: 1, method, params };
    const headers = {
      accept: "application/json, text/event-stream", "content-type": "application/json",
      origin: "http://127.0.0.1:21345", authorization: "Bearer stub", "x-stock-probe": "ordinary",
    };
    if (modern) Object.assign(headers, { "mcp-protocol-version": revision, "mcp-method": method });
    if (config.mode === "failures" && modern) {
      request.params._meta["io.modelcontextprotocol/protocolVersion"] = config.versions[0];
    }
    const answer = await fetch(url, { method: "POST", headers, body: JSON.stringify(request) });
    assert.equal(answer.status, 200);
    assert.equal(answer.headers.get("x-fixture-probe"), "relay");
    assert.notEqual(answer.headers.get("x-fixture-address"), url.host);
    const openCRStream = !modern && config.mode === "open-cr-stream";
    let bytes;
    if (openCRStream) {
      const reader = answer.body.getReader();
      const chunks = [];
      try {
        let body = "";
        while (!body.endsWith("\r\r")) {
          const { done, value } = await reader.read();
          assert.equal(done, false, "fixture must keep its stream open past the event");
          chunks.push(value);
          body = Buffer.concat(chunks).toString();
        }
        bytes = Buffer.concat(chunks);
      } finally {
        await reader.cancel();
      }
    } else {
      bytes = Buffer.from(await answer.arrayBuffer());
    }
    if (!modern && config.mode === "bom") {
      assert.deepEqual([...bytes.subarray(0, 3)], [0xEF, 0xBB, 0xBF]);
    }
    const body = new TextDecoder().decode(bytes);
    if (modern) {
      assert.equal(JSON.parse(body).result.tools.length, 0);
    } else if (openCRStream || config.mode === "split-crlf") {
      const delimiter = openCRStream ? /\r\r$/ : /\r\n$/;
      assert.match(body, /^data: [^\r\n]+[\r\n]{2}$/);
      assert.match(body, delimiter);
      assert.equal(JSON.parse(body.slice(6, -2)).result.protocolVersion, revision);
    } else {
      const dataLine = body.split("\n")[config.mode === "bom" ? 0 : 1];
      assert.ok(dataLine.startsWith("data: "));
      assert.equal(body.endsWith("\n\n"), config.mode !== "failures");
      assert.equal(JSON.parse(dataLine.slice(6)).result.protocolVersion, revision);
    }
  }
}
const checks = [
  { ...config.expected, status: "SUCCESS", details: { private: true } },
  { id: "trace", name: "diagnostics", status: "INFO" },
];
if (config.mode === "missing-process" && role === "server"
    && revision === config.versions[1] && scenario === "tools-list") {
  checks.push({ id: "warning", name: "check warning", status: "WARNING" });
}
if (role === "client" && scenario === config.rejectionScenario && revision === config.versions[1]) {
  const prmPath = "/.well-known/oauth-protected-resource/mcp";
  const asPath = "/.well-known/oauth-authorization-server";
  const resourceOrigin = "http://127.0.0.1:8111";
  const issuer = "http://127.0.0.1:8112";
  const metadataIssuer = "https://attacker.example.com";
  const trace = (id, method, path, fields = {}) => ({
    id, name: id, status: "INFO", details: { method, path, ...fields },
  });
  checks.push(
    trace("incoming-request", "POST", "/mcp", {
      mcpMethod: "server/discover",
      body: { jsonrpc: "2.0", id: 1, method: "server/discover", params: {
        _meta: { "io.modelcontextprotocol/protocolVersion": revision },
      } },
    }),
    trace("outgoing-response", "POST", "/mcp", {
      statusCode: 401, mcpMethod: "server/discover",
      headers: { "www-authenticate": 'Bearer resource_metadata="' + resourceOrigin + prmPath + '"' },
    }),
    trace("incoming-request", "GET", prmPath),
    trace("outgoing-response", "GET", prmPath, {
      statusCode: 200, body: { resource: resourceOrigin + "/mcp", authorization_servers: [issuer] },
    }),
    trace("incoming-auth-request", "GET", asPath),
    trace("outgoing-auth-response", "GET", asPath, {
      statusCode: 200,
      body: {
        issuer: metadataIssuer,
        authorization_endpoint: issuer + "/mismatched-as/authorize",
        token_endpoint: issuer + "/mismatched-as/token",
        registration_endpoint: issuer + "/mismatched-as/register",
        response_types_supported: ["code"],
        grant_types_supported: ["authorization_code"],
        token_endpoint_auth_methods_supported: ["none"],
        code_challenge_methods_supported: ["S256"],
        authorization_response_iss_parameter_supported: true,
      },
    }),
    { id: config.rejectionVerdict, name: "Client validates metadata issuer", status: "SUCCESS", details: {
      expectedIssuer: issuer, metadataIssuer, metadataRequested: true, metadataEndpointsUsed: false,
      propertyReached: true, stopReason: "declined-poisoned-metadata",
    } },
  );
}
if (role === "client" && scenario === config.scopeRetryScenario && revision === config.versions[1]) {
  checks.push(...config.scopeRetryChecks);
}
writeFileSync(join(output, "checks.json"), JSON.stringify(checks));
if (config.mode === "invalid-check" && role === "client" && revision === config.versions[0]
    && scenario === "tools_call") {
  writeFileSync(join(output, "checks.json"), JSON.stringify([{ ...config.expected, status: "UNKNOWN" }]));
}
if (config.mode === "watchdog" && role === "server" && revision === config.versions[0]
    && scenario === "dns-rebinding-protection") {
  setInterval(() => {}, 1000);
}
`;

const clientFixture = String.raw`
import assert from "node:assert/strict";
const [url] = process.argv.slice(2);
assert.equal(process.argv.length, 3);
const scenario = process.env.MCP_CONFORMANCE_SCENARIO;
assert.equal(url, "http://127.0.0.1:9/mcp");
const revision = process.env.MCP_CONFORMANCE_PROTOCOL_VERSION;
const rejection = scenario === ${JSON.stringify(rejectionScenario)} && revision === "2026-07-28";
const migration = scenario === ${JSON.stringify(migrationScenario)} && revision === "2026-07-28";
const oauth = migration || rejection || ${JSON.stringify([...oauthScenarios, ...modernOAuthScenarios])}.includes(scenario);
assert.equal(oauth ? "oauth" : "ordinary", profile);
assert.ok(revision === "2025-11-25" || revision === "2026-07-28");
const legacyFailureMode = mode === "failures" && revision === "2025-11-25"
  && ["tools_call", "auth/pre-registration"].includes(scenario);
if (scenario === ${JSON.stringify(scopeRetryScenario)} && revision === "2026-07-28") {
  process.stdout.write(${JSON.stringify(scopeRetryStdout)});
} else if (rejection) {
  if (mode !== "rejection-invalid" || codec === "default") {
    console.log("limb-client-expected-oauth-rejection " + JSON.stringify({
      scenario, requestedProtocolVersion: revision,
      error: mode === "rejection-invalid" ? "invalidCallback" : "invalidMetadata",
    }));
  }
} else if (!legacyFailureMode || profile !== "oauth") {
  console.log(JSON.stringify({
    kind: "limb-client-negotiation", scenario, requestedProtocolVersion: revision,
    actualProtocolVersion: legacyFailureMode ? "2026-07-28" : revision,
  }));
}
`;

const serverFixture = String.raw`
import assert from "node:assert/strict";
import { appendFileSync } from "node:fs";
import { createServer } from "node:http";
import { setTimeout as delay } from "node:timers/promises";
const [revision] = process.argv.slice(2);
const port = Number(process.env.LIMB_CONFORMANCE_PORT || 0);
const teardownFailure = mode === "failures" && revision === "2026-07-28"
  && codec === "FoundationJSON" && port !== 0;
const server = createServer(async (request, response) => {
  try {
    assert.equal(request.url, "/mcp");
    const address = "127.0.0.1:" + server.address().port;
    assert.equal(request.headers.host, address);
    if (request.headers["x-stock-probe"] === "direct") {
      assert.equal(port, server.address().port);
      assert.equal(request.headers.origin, "http://" + address);
      response.end("http://" + address + request.url);
      return;
    }
    assert.equal(port, 0);
    assert.equal(request.headers["x-stock-probe"], "ordinary");
    assert.equal(request.headers.origin, "http://127.0.0.1:21345");
    assert.equal(request.headers.authorization, "Bearer stub");
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const body = JSON.parse(Buffer.concat(chunks));
    const modern = revision === "2026-07-28";
    assert.equal(body.method, modern ? "tools/list" : "initialize");
    if (modern) {
      assert.equal(request.headers["mcp-protocol-version"], revision);
      assert.equal(request.headers["mcp-method"], body.method);
      assert.ok(body.params._meta["io.modelcontextprotocol/protocolVersion"]);
    } else {
      assert.equal(body.params.protocolVersion, revision);
    }
    response.setHeader("x-fixture-probe", "relay");
    response.setHeader("x-fixture-address", address);
    response.setHeader("content-type", modern ? "application/json" : "text/event-stream");
    const message = JSON.stringify({ jsonrpc: "2.0", id: body.id,
      result: modern ? { tools: [] } : { protocolVersion: revision } });
    const delimiter = mode === "failures" ? "\n" : "\n\n";
    if (!modern && mode === "open-cr-stream") {
      response.write("data: " + message + "\r\r");
    } else if (!modern && mode === "split-crlf") {
      response.write("data: " + message + "\r");
      await delay(15);
      response.end("\n");
    } else if (!modern && mode === "bom") {
      const bom = Buffer.from([0xEF, 0xBB, 0xBF]);
      response.write(bom.subarray(0, 1));
      await delay(15);
      response.write(bom.subarray(1));
      await delay(15);
      response.write("da");
      await delay(15);
      response.end("ta: " + message + delimiter);
    } else {
      response.end(modern ? message : "event: message\ndata: " + message + delimiter);
    }
  } catch (error) {
    console.error(error);
    response.writeHead(500).end(error.message);
  }
});
server.listen(port, "127.0.0.1", () => {
  appendFileSync(lifecycle, JSON.stringify({ pid: process.pid, event: "started", codec }) + "\n");
  console.log("http://127.0.0.1:" + server.address().port + "/mcp");
});
process.stdin.on("end", () => {
  server.close(() => {
    appendFileSync(lifecycle, JSON.stringify({ pid: process.pid, event: "stopped", codec }) + "\n");
    if (teardownFailure) process.exitCode = 19;
  });
});
process.stdin.resume();
`;

async function session(t, mode = "valid", modernOAuth = false) {
  const root = await mkdtemp(join(tmpdir(), "limb matrix 'studio'-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const calls = join(root, "calls");
  const lifecycle = join(root, "lifecycle");
  const inventories = Object.fromEntries(versions.map((revision) => [revision, {
    ...inventory,
    client: mode.startsWith("rejection") ? ["tools_call", rejectionScenario]
      : mode.startsWith("scope-retry") ? ["tools_call", scopeRetryScenario]
      : mode === "migration" ? ["tools_call", migrationScenario]
      : modernOAuth && revision === versions[1] ? [...inventory.client, ...modernOAuthScenarios] : inventory.client,
  }]));
  const frozen = Object.fromEntries(versions.map((revision) => {
    const { server, client } = inventories[revision];
    const count = server.length + client.length + Number(mode === "bad-count");
    return [revision, [
      "Required for " + revision + " (" + count + " scenarios, frozen; run at the " + revision + " wire):",
      "",
      "Server scenarios (test against a server):",
      ...server.map((scenario) => "  - " + scenario),
      "",
      "Client scenarios (test against a client):",
      ...client.map((scenario) => "  - " + scenario),
      "",
      ...(mode === "missing-inventory-marker" ? [] : [
        "Run and reported, but never scored:",
        "  extension (1):",
        "    - outside-matrix [client]",
      ]),
      "",
    ].join("\n")];
  }));
  const scopeRetryChecks = mode.startsWith("scope-retry") ? scopeRetryTrace(mode === "scope-retry-short" ? 2 : 3) : [];
  const config = {
    mode, calls, inventory: inventories, versions, expected, frozen, rejectionScenario, rejectionVerdict,
    scopeRetryScenario, scopeRetryChecks,
  };
  const archive = async (path, source, options) => {
    await writeFile(join(root, path), source, options);
    return { path, sha256: digest(source) };
  };
  const runner = {
    name: "stock stub", version: "0.2.0-alpha.12",
    frozenInventories: versions.map((revision) => ({ revision, sha256: digest(frozen[revision]) })),
    ...await archive("runner 'stub'.mjs", "const config = " + JSON.stringify(config) + ";\n" + stub),
  };
  const fixtures = [];
  for (const role of roles) {
    for (const codec of codecs) {
      const profiles = role === "client" ? ["ordinary", "oauth"] : ["ordinary"];
      for (const profile of profiles) {
        const id = [role, codec, profile].join("-");
        const source = "#!/usr/bin/env node\n"
          + "const profile = " + JSON.stringify(profile) + ";\n"
          + "const codec = " + JSON.stringify(codec) + ";\n"
          + "const mode = " + JSON.stringify(mode) + ";\n"
          + "const lifecycle = " + JSON.stringify(lifecycle) + ";\n"
          + (role === "client" ? clientFixture : serverFixture);
        fixtures.push({
          id, role, codec, profile, commit,
          ...await archive(id + " 'fixture'.mjs", source, { mode: 0o755 }),
        });
      }
    }
  }
  const identities = versions.flatMap((revision) => roles.flatMap((role) =>
    inventories[revision][role].map((scenario) => ({ revision, role, scenario }))));
  const receipt = {
    commit,
    environment: { os: process.platform, osVersion: "local", arch: process.arch, swift: "6.3", node: process.version },
    runner, fixtures, jobs: 4, timeoutMs: 2000,
    oracles: identities.map((identity) => ({
      ...identity,
      expectedChecks: identity.scenario === scopeRetryScenario && identity.revision === versions[1]
        ? scopeRetryChecks.filter(({ status }) => status === "SUCCESS").map(({ id, name }) => ({ id, name }))
        : [expected],
    })),
  };
  const input = join(root, "receipt.json");
  const output = join(root, "new output");
  const run = async (status) => {
    await writeFile(input, JSON.stringify(receipt));
    const result = spawnSync(process.execPath, [cli, input, output], {
      cwd: root, encoding: "utf8", timeout: 60_000,
      env: { ...process.env, LIMB_CONFORMANCE_PORT: "1" },
    });
    assert.ifError(result.error);
    assert.equal(result.signal, null);
    if (status !== undefined) assert.equal(result.status, status, result.stdout + result.stderr);
    return result.status;
  };
  const logged = async (path) => (await readFile(path, "utf8")).trim().split("\n").map((line) => JSON.parse(line));
  return { calls, lifecycle, identities, logged, output, receipt, run };
}

test("runs both frozen role inventories with both codecs and qualifies only preserved evidence", async (t) => {
  const s = await session(t);
  await s.run(0);
  const report = await readJSON(join(s.output, "report.json"));
  const manifest = await readJSON(join(s.output, "manifest.json"));
  const count = s.identities.length * codecs.length;
  assert.deepEqual(report.totals, { passed: count });
  assert.equal(manifest.observations.length, count);
  assert.equal(report.matrix.length, count);
  for (const entry of [manifest.runner, ...manifest.fixtures]) {
    assert.equal(isAbsolute(entry.path), false);
    assert.equal(digest(await readFile(join(s.output, entry.path))), entry.sha256);
  }
  const calls = await s.logged(s.calls);
  assert.deepEqual(calls.filter(([role]) => role === "list").map((args) => args.slice(1).join(" ")).sort(),
    versions.map((revision) => "--requirements " + revision));
  assert.equal(calls.filter(([role]) => roles.includes(role)).length, count);
  for (const { revision, role, scenario } of s.identities) {
    for (const codec of codecs) {
      const row = report.matrix.find((item) => item.revision === revision && item.codec === codec
        && item.role === role && item.scenario === scenario);
      assert.ok(row, JSON.stringify({ revision, role, codec, scenario }));
      const dns = scenario === "dns-rebinding-protection";
      assert.equal(row.required, true);
      assert.equal(row.wireRequired, !dns);
      assert.equal(row.wireRevision, dns ? null : revision);
      if (dns) assert.ok(row.wireReason);
      else assert.ok(row.wireSource);
      const oauth = oauthScenarios.includes(scenario);
      assert.equal(row.fixture, [role, codec, oauth ? "oauth" : "ordinary"].join("-"));
      assert.deepEqual(row.checks.results, [
        { ...expected, status: "SUCCESS" },
        { id: "trace", name: "diagnostics", status: "INFO" },
      ]);
      assert.equal(digest(await readFile(join(s.output, row.checks.path))), row.checks.sha256);
    }
  }
  const processes = await s.logged(s.lifecycle);
  const started = processes.filter(({ event }) => event === "started");
  const stopped = processes.filter(({ event }) => event === "stopped");
  assert.equal(started.length, versions.length * codecs.length * inventory.server.length);
  assert.deepEqual(started.map(({ pid }) => pid).sort(), stopped.map(({ pid }) => pid).sort());
  const rawReport = await readFile(join(s.output, "report.json"));
  await s.run(2);
  assert.deepEqual(await readFile(join(s.output, "report.json")), rawReport);
});

test("retains isolated failures, observed mismatches, missing oracles and attempted fixture gaps", async (t) => {
  const s = await session(t, "failures");
  const old = versions[0];
  const modern = versions[1];
  s.receipt.fixtureGaps = [
    { revision: old, role: "client", scenario: "auth/pre-registration", reason: "fixture unavailable" },
    { revision: modern, role: "client", scenario: "auth/pre-registration", reason: "stale fixture note" },
  ];
  s.receipt.oracles = s.receipt.oracles.filter(({ revision, scenario }) =>
    revision !== modern || scenario !== "tools_call");
  await s.run(1);
  const report = await readJSON(join(s.output, "report.json"));
  assert.equal(report.matrix.length, s.identities.length * codecs.length);
  const rows = (revision, scenario) => report.matrix.filter((row) => row.revision === revision && row.scenario === scenario);
  for (const row of rows(old, "auth/pre-registration")) {
    assert.equal(row.status, "unsupported_fixture");
    assert.equal(row.attemptStatus, "failed");
    assert.equal(row.exitCode, 17);
    assert.equal(row.checks, null);
    assert.equal(row.reason, "fixture unavailable");
  }
  for (const row of rows(old, "tools_call")) {
    assert.equal(row.status, "revision_mismatch");
    assert.equal(row.wireRevision, modern);
  }
  for (const row of rows(modern, "tools-list")) {
    assert.equal(row.status, "unverified");
    assert.equal(row.wireRevision, null);
  }
  for (const row of rows(old, "tools-list")) {
    assert.equal(row.status, "unverified");
    assert.deepEqual(row.expectedChecks, [expected]);
    assert.equal(row.wireRevision, null);
    assert.equal(row.exitCode, 0);
  }
  for (const row of rows(modern, "tools_call")) {
    assert.equal(row.status, "unverified");
    assert.deepEqual(row.expectedChecks, []);
    assert.equal(row.wireRevision, modern);
  }
  for (const row of rows(modern, "auth/pre-registration")) assert.equal(row.status, "passed");
  const dns = rows(modern, "dns-rebinding-protection");
  assert.equal(dns.find(({ codec }) => codec === "default").status, "passed");
  assert.notEqual(dns.find(({ codec }) => codec === "FoundationJSON").status, "passed");
  const metrics = await readJSON(join(s.output, "stock-metrics.json"));
  const failedFixture = metrics.results.find(({ revision, codec, scenario }) =>
    revision === modern && codec === "FoundationJSON" && scenario === "dns-rebinding-protection");
  assert.equal(failedFixture.stockPassed, true);
  assert.equal(failedFixture.fixtureFailed, true);
  const count = s.identities.length * codecs.length;
  assert.equal(metrics.passed, count - codecs.length - 1);
  assert.equal(metrics.runnerPassed, count - codecs.length);
});

test("rejects invalid provenance, inconsistent inventory and unknown oracles before running cells", async (t) => {
  for (const [name, mode, change] of [
    ["artifact digest", "valid", (receipt) => { receipt.fixtures[0].sha256 = "ba".repeat(32); }],
    ["artifact commit", "valid", (receipt) => { receipt.fixtures[0].commit = "cd".repeat(20); }],
    ["runner version", "valid", (receipt) => { receipt.runner.version = "different"; }],
    ["inventory count", "bad-count", () => {}],
    ["inventory end marker", "missing-inventory-marker", () => {}],
    ["inventory digest", "valid", (receipt) => { receipt.runner.frozenInventories[0].sha256 = "ba".repeat(32); }],
    ["oracle key", "valid", (receipt) => { receipt.oracles[0].scenario = "outside-matrix"; }],
  ]) {
    await t.test(name, async (subtest) => {
      const s = await session(subtest, mode);
      change(s.receipt);
      await s.run(2);
      await assert.rejects(readFile(join(s.output, "report.json")), { code: "ENOENT" });
      const calls = await s.logged(s.calls).catch((error) => {
        if (error.code === "ENOENT") return [];
        throw error;
      });
      assert.ok(!calls.some(([role]) => roles.includes(role)));
    });
  }
});

test("rejects invalid stock checks without discarding independent cells", async (t) => {
  const s = await session(t, "invalid-check");
  await s.run(2);
  await assert.rejects(readFile(join(s.output, "report.json")), { code: "ENOENT" });
  const calls = await s.logged(s.calls);
  assert.equal(calls.filter(([role]) => roles.includes(role)).length, s.identities.length * codecs.length);
});

test("requires client process evidence and excludes warning attempts from raw stock passes", async (t) => {
  const s = await session(t, "missing-process");
  await s.run(1);
  const report = await readJSON(join(s.output, "report.json"));
  const metrics = await readJSON(join(s.output, "stock-metrics.json"));
  const isSpoofed = ({ revision, role, scenario }) =>
    revision === versions[0] && role === "client" && scenario === "tools_call";
  const isWarned = ({ revision, role, scenario }) =>
    revision === versions[1] && role === "server" && scenario === "tools-list";
  const spoofed = report.matrix.filter(isSpoofed);
  const warned = report.matrix.filter(isWarned);
  assert.equal(spoofed.length, codecs.length);
  assert.equal(warned.length, codecs.length);
  for (const row of spoofed) {
    assert.notEqual(row.status, "passed");
    assert.equal(row.checks.results[0].status, "SUCCESS");
  }
  for (const row of warned) assert.equal(row.status, "warning");
  const spoofedMetrics = metrics.results.filter(isSpoofed);
  const warnedMetrics = metrics.results.filter(isWarned);
  assert.equal(spoofedMetrics.length, codecs.length);
  assert.equal(warnedMetrics.length, codecs.length);
  for (const row of spoofedMetrics) {
    assert.equal(row.stockPassed, true);
    assert.equal(row.fixtureFailed, true);
    assert.match(row.issue, /fixture|process/i);
  }
  for (const row of warnedMetrics) {
    assert.equal(row.stockPassed, false);
    assert.equal(row.fixtureFailed, false);
  }
  const count = s.identities.length * codecs.length;
  assert.equal(metrics.passed, count - 2 * codecs.length);
  assert.equal(metrics.runnerPassed, count - codecs.length);
});

test("observes legacy initialize across fragmented SSE with one leading UTF-8 BOM", async (t) => {
  const s = await session(t, "bom");
  await s.run(0);
  const report = await readJSON(join(s.output, "report.json"));
  const rows = report.matrix.filter(({ revision, role, scenario }) =>
    revision === versions[0] && role === "server" && scenario === "tools-list");
  assert.equal(rows.length, codecs.length);
  for (const row of rows) {
    assert.equal(row.wireRevision, versions[0]);
    assert.equal(row.status, "passed");
  }
});

test("retains watchdog termination and excludes hung runner successes", async (t) => {
  const s = await session(t, "watchdog");
  s.receipt.timeoutMs = 1000;
  await s.run(1);
  const report = await readJSON(join(s.output, "report.json"));
  const metrics = await readJSON(join(s.output, "stock-metrics.json"));
  const affected = ({ revision, role, scenario }) =>
    revision === versions[0] && role === "server" && scenario === "dns-rebinding-protection";
  const rows = report.matrix.filter(affected);
  assert.equal(rows.length, codecs.length);
  for (const row of rows) {
    assert.equal(row.status, "failed");
    assert.ok(row.signal, "retain the runner termination signal");
    assert.equal(row.checks.results[0].status, "SUCCESS");
  }
  const stockRows = metrics.results.filter(affected);
  assert.equal(stockRows.length, codecs.length);
  for (const row of stockRows) assert.equal(row.stockPassed, false);
  const count = s.identities.length * codecs.length;
  assert.equal(metrics.passed, count - codecs.length);
  assert.equal(metrics.runnerPassed, count - codecs.length);
});

test("observes a complete CR-only SSE frame without waiting for stream EOF", async (t) => {
  const s = await session(t, "open-cr-stream");
  await s.run(0);
  const report = await readJSON(join(s.output, "report.json"));
  const rows = report.matrix.filter(({ revision, role, scenario }) =>
    revision === versions[0] && role === "server" && scenario === "tools-list");
  assert.equal(rows.length, codecs.length);
  for (const row of rows) {
    assert.equal(row.wireRevision, versions[0]);
    assert.equal(row.status, "passed");
  }
});

test("does not mistake a split CRLF before EOF for a complete SSE frame", async (t) => {
  const s = await session(t, "split-crlf");
  await s.run(1);
  const report = await readJSON(join(s.output, "report.json"));
  const rows = report.matrix.filter(({ revision, role, scenario }) =>
    revision === versions[0] && role === "server" && scenario === "tools-list");
  assert.equal(rows.length, codecs.length);
  for (const row of rows) {
    assert.equal(row.wireRevision, null);
    assert.equal(row.exitCode, 0);
    assert.equal(row.status, "unverified");
  }
});

test("routes the four modern-only positive OAuth scenarios to the OAuth client for both codecs", async (t) => {
  const s = await session(t, "valid", true);
  await s.run(0);
  const report = await readJSON(join(s.output, "report.json"));
  const rows = report.matrix.filter(({ scenario }) => modernOAuthScenarios.includes(scenario));
  assert.equal(rows.length, modernOAuthScenarios.length * codecs.length);
  for (const scenario of modernOAuthScenarios) {
    for (const codec of codecs) {
      const row = rows.find((entry) => entry.codec === codec && entry.scenario === scenario);
      assert.ok(row);
      assert.equal(row.revision, versions[1]);
      assert.equal(row.role, "client");
      assert.equal(row.fixture, ["client", codec, "oauth"].join("-"));
      assert.equal(row.wireRevision, versions[1]);
      assert.equal(row.status, "passed");
    }
  }
});

test("qualifies only the modern early-rejection row without negotiated wire evidence", async (t) => {
  const s = await session(t, "rejection");
  await s.run(0);
  const report = await readJSON(join(s.output, "report.json"));
  const rows = report.matrix.filter(({ role }) => role === "client");
  assert.equal(rows.length, 8);
  for (const row of rows) {
    const expectedRejection = row.scenario === rejectionScenario && row.revision === versions[1];
    assert.equal(row.status, "passed");
    assert.equal(row.wireRequired, !expectedRejection);
    assert.equal(row.wireRevision, expectedRejection ? null : row.revision);
    if (expectedRejection) assert.match(row.wireReason, /rejection|refus/i);
  }
});

test("rejects wrong and absent markers even with a clean runner exit and stock success", async (t) => {
  const s = await session(t, "rejection-invalid");
  await s.run(1);
  const report = await readJSON(join(s.output, "report.json"));
  const isRejection = ({ revision, scenario }) => revision === versions[1] && scenario === rejectionScenario;
  const metrics = await readJSON(join(s.output, "stock-metrics.json"));
  const rows = report.matrix.filter(isRejection);
  assert.equal(rows.length, codecs.length);
  for (const row of rows) {
    assert.ok(["failed", "unverified"].includes(row.status), JSON.stringify(row));
    const stock = metrics.results.find((result) => isRejection(result) && result.codec === row.codec);
    assert.equal(stock.exitCode, 0);
    assert.equal(stock.stockPassed, true);
    assert.equal(row.wireRevision, null);
    assert.equal(row.checks.results.find(({ id }) => id === rejectionVerdict).status, "SUCCESS");
  }
  assert.ok(report.matrix.filter((row) => !isRejection(row)).every(({ status }) => status === "passed"));
});

test("requires the stock rejection output to match the observed fixture output byte for byte", async (t) => {
  const s = await session(t, "rejection-stdout");
  await s.run(1);
  const report = await readJSON(join(s.output, "report.json"));
  const isRejection = ({ revision, scenario }) => revision === versions[1] && scenario === rejectionScenario;
  const rows = report.matrix.filter(isRejection);
  assert.equal(rows.length, codecs.length);
  for (const row of rows) {
    assert.ok(["failed", "unverified"].includes(row.status), JSON.stringify(row));
    assert.match(row.reason, /stdout/i);
  }
  assert.ok(report.matrix.filter((row) => !isRejection(row)).every(({ status }) => status === "passed"));
});

test("qualifies scope retry early completion only for the modern client route", async (t) => {
  const s = await session(t, "scope-retry");
  const exitCode = await s.run();
  const report = await readJSON(join(s.output, "report.json"));
  const rows = report.matrix.filter(({ role, scenario }) => role === "client" && scenario === scopeRetryScenario);
  assert.equal(rows.length, versions.length * codecs.length);
  for (const row of rows) {
    const modern = row.revision === versions[1];
    assert.equal(row.wireRequired, !modern, `${row.revision}/${row.codec} wire requirement`);
    assert.equal(row.wireRevision, modern ? null : row.revision);
    assert.equal(row.status, "passed", row.reason);
  }
  assert.equal(exitCode, 0);
});

for (const mode of ["scope-retry-short", "scope-retry-stdout"]) {
  test(`rejects ${mode} despite clean stock exit and successful verdict`, async (t) => {
    const s = await session(t, mode);
    await s.run(1);
    const report = await readJSON(join(s.output, "report.json"));
    const metrics = await readJSON(join(s.output, "stock-metrics.json"));
    const isModernScope = ({ revision, role, scenario }) => revision === versions[1]
      && role === "client" && scenario === scopeRetryScenario;
    const rows = report.matrix.filter(isModernScope);
    assert.equal(rows.length, codecs.length);
    for (const row of rows) {
      assert.ok(["failed", "unverified"].includes(row.status), JSON.stringify(row));
      assert.equal(row.wireRequired, false);
      assert.equal(row.wireRevision, null);
      const stock = metrics.results.find((result) => isModernScope(result) && result.codec === row.codec);
      assert.equal(stock.exitCode, 0);
      assert.equal(stock.stockPassed, true);
    }
    assert.ok(report.matrix.filter((row) => !isModernScope(row)).every(({ status }) => status === "passed"));
  });
}

test("routes issuer migration by revision and requires more than negotiation and stock success", async (t) => {
  const s = await session(t, "migration");
  const exitCode = await s.run();
  const report = await readJSON(join(s.output, "report.json"));
  const metrics = await readJSON(join(s.output, "stock-metrics.json"));
  const rows = report.matrix.filter(({ scenario }) => scenario === migrationScenario);
  assert.equal(rows.length, versions.length * codecs.length);
  for (const revision of versions) {
    for (const codec of codecs) {
      const row = rows.find((entry) => entry.revision === revision && entry.codec === codec);
      assert.ok(row);
      assert.equal(row.role, "client");
      assert.equal(row.fixture, ["client", codec, revision === versions[1] ? "oauth" : "ordinary"].join("-"));
      assert.equal(row.wireRequired, true);
      const stock = metrics.results.find((result) =>
        result.scenario === migrationScenario && result.revision === revision && result.codec === codec);
      assert.equal(stock.exitCode, 0);
      assert.equal(stock.stockPassed, true);
      assert.equal(stock.fixtureFailed, false);
      assert.equal(row.checks.results.find(({ id }) => id === expected.id).status, "SUCCESS");
      if (revision === versions[1]) {
        assert.ok(["failed", "unverified"].includes(row.status), JSON.stringify(row));
        assert.match(row.reason, /migration/i);
      } else {
        assert.equal(row.wireRevision, revision);
        assert.equal(row.status, "passed");
      }
    }
  }
  assert.ok(report.matrix.filter(({ scenario }) => scenario !== migrationScenario)
    .every(({ status }) => status === "passed"));
  assert.equal(exitCode, 1);
});
