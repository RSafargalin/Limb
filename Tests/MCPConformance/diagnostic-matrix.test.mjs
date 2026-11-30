import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtemp, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const cli = fileURLToPath(new URL("./required-matrix.mjs", import.meta.url));
const [march, june, november, july] = ["2025-03-26", "2025-06-18", "2025-11-25", "2026-07-28"];
const roles = ["server", "client"];
const codecs = ["default", "FoundationJSON"];
const commit = "ad".repeat(20);
const expectedCheck = { id: "exercise", name: "Exercise the fixture" };
const hash = (bytes) => createHash("sha256").update(bytes).digest("hex");
const heading = (role) => role[0].toUpperCase() + role.slice(1) + " scenarios (test against a " + role + "):";
const key = ({ revision, role, scenario }) => [revision, role, scenario].join("/");
const cell = (row) => key(row) + "/" + row.codec;

const frozenCases = [
  { revision: november, role: "server", scenario: "extension-probe", classification: "extension" },
  { revision: november, role: "client", scenario: "new-probe", classification: "added-after-release" },
  { revision: july, role: "server", scenario: "pending-probe", classification: "pending",
    kind: "fixture_unqualified", reason: "No compatible fixture" },
  { revision: july, role: "client", scenario: "draft-probe", classification: "draft",
    kind: "dedicated_driver", reason: "Needs its dedicated driver" },
];
const legacyPins = [march, june].flatMap((revision) => roles.map((role) => ({ revision, role })));
const legacyCases = legacyPins.filter(({ revision, role }) => revision === march || role === "server")
  .map(({ revision, role }) => ({
    revision, role, classification: "historical",
    scenario: role === "server" ? "old-server" : "old-client",
    revisions: role === "server" ? [march, june, november] : [march, july],
  }));
const diagnosticCases = [...frozenCases, ...legacyCases];
const requiredCases = [november, july].flatMap((revision) => roles.map((role) =>
  ({ revision, role, scenario: "required-" + role })));

const runnerProgram = String.raw`
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { appendFileSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const args = process.argv.slice(2);
const [role] = args;
const arg = (flag) => args[args.indexOf(flag) + 1];
appendFileSync(config.calls, JSON.stringify(args) + "\n");
if (role === "--version") {
  console.log("0.2.0-alpha.12");
  process.exit(0);
}
if (role === "list") {
  assert.equal(process.env.NO_COLOR, "1");
  if (args.includes("--requirements")) {
    const revision = arg("--requirements");
    assert.deepEqual(args, ["list", "--requirements", revision]);
    process.stdout.write(config.frozen[revision]);
  } else {
    const revision = arg("--spec-version");
    const direction = args.find((flag) => flag === "--server" || flag === "--client");
    assert.deepEqual(args, ["list", "--spec-version", revision, direction]);
    process.stdout.write(config.legacy[revision + "/" + direction.slice(2)]);
  }
  process.exit(0);
}
const revision = arg("--spec-version");
const scenario = arg("--scenario");
const output = join(arg("--output-dir"), "stock-artifact");
mkdirSync(output, { recursive: true });
if (role === "client") {
  const fixture = spawnSync(arg("--command") + " http://127.0.0.1:9/mcp", {
    shell: true, encoding: "utf8",
    env: { ...process.env, MCP_CONFORMANCE_SCENARIO: scenario, MCP_CONFORMANCE_PROTOCOL_VERSION: revision },
  });
  assert.ifError(fixture.error);
  assert.equal(fixture.status, 0, fixture.stderr);
  writeFileSync(join(output, "stdout.txt"), fixture.stdout);
  writeFileSync(join(output, "stderr.txt"), fixture.stderr);
} else {
  assert.equal(role, "server");
  const modern = revision === "2026-07-28";
  const method = modern ? "tools/list" : "initialize";
  const params = modern ? { _meta: {
    "io.modelcontextprotocol/protocolVersion": revision,
    "io.modelcontextprotocol/clientInfo": { name: "stub", version: "1" },
    "io.modelcontextprotocol/clientCapabilities": {},
  } } : { protocolVersion: revision, clientInfo: { name: "stub", version: "1" }, capabilities: {} };
  const headers = { accept: "application/json, text/event-stream", "content-type": "application/json" };
  if (modern) Object.assign(headers, { "mcp-protocol-version": revision, "mcp-method": method });
  const response = await fetch(arg("--url"), {
    method: "POST", headers, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
  });
  assert.equal(response.status, 200);
  assert.match(await response.text(), modern ? /"tools"/ : /"protocolVersion"/);
}
const failure = scenario === "new-probe";
writeFileSync(join(output, "checks.json"), JSON.stringify([
  { ...config.expectedCheck, status: failure ? "FAILURE" : "SUCCESS" },
  ...(scenario.startsWith("required-") ? [] : [{ id: "optional", name: "Optional check", status: "SKIPPED" }]),
]));
if (failure) process.exitCode = 17;
`;

const serverProgram = String.raw`
import { createServer } from "node:http";
const [revision] = process.argv.slice(2);
const modern = revision === "2026-07-28";
const server = createServer(async (request, response) => {
  const chunks = [];
  for await (const chunk of request) chunks.push(chunk);
  const { id } = JSON.parse(Buffer.concat(chunks));
  const message = JSON.stringify({ jsonrpc: "2.0", id,
    result: modern ? { tools: [] } : { protocolVersion: revision } });
  response.setHeader("content-type", modern ? "application/json" : "text/event-stream");
  response.end(modern ? message : "data: " + message + "\n\n");
});
server.listen(0, "127.0.0.1", () => console.log("http://127.0.0.1:" + server.address().port + "/mcp"));
process.stdin.on("end", () => server.close());
process.stdin.resume();
`;

const clientProgram = String.raw`
import assert from "node:assert/strict";
assert.equal(process.argv[2], "http://127.0.0.1:9/mcp");
const revision = process.env.MCP_CONFORMANCE_PROTOCOL_VERSION;
console.log(JSON.stringify({
  kind: "limb-client-negotiation", scenario: process.env.MCP_CONFORMANCE_SCENARIO,
  requestedProtocolVersion: revision, actualProtocolVersion: revision,
}));
`;

async function session(t, mutateLists = () => {}) {
  const root = await mkdtemp(join(tmpdir(), "limb-diagnostic-test-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const archive = async (path, source, mode) => {
    await writeFile(join(root, path), source, { mode });
    return { path, sha256: hash(source) };
  };
  const frozen = Object.fromEntries([november, july].map((revision) => [revision, [
    "Required for " + revision + " (2 scenarios, frozen; run at the " + revision + " wire):",
    "", heading("server"), "  - required-server", "", heading("client"), "  - required-client",
    "", "Run and reported, but never scored:",
    ...frozenCases.filter((item) => item.revision === revision).flatMap(({ classification, scenario, role }) =>
      ["  " + classification + " (1):", "    - " + scenario + " [" + role + "]"]),
    "",
  ].join("\n")]));
  const legacy = Object.fromEntries(legacyPins.map(({ revision, role }) => {
    const entry = legacyCases.find((item) => item.revision === revision && item.role === role);
    return [revision + "/" + role, heading(role) + "\n" +
      (entry ? "  - " + entry.scenario + " [" + entry.revisions.join(",") + "]\n" : "")];
  }));
  mutateLists(frozen, legacy);
  const calls = join(root, "calls.jsonl");
  const config = { calls, frozen, legacy, expectedCheck };
  const runner = {
    name: "stock test runner", version: "0.2.0-alpha.12",
    frozenInventories: [november, july].map((revision) => ({ revision, sha256: hash(frozen[revision]) })),
    legacyInventories: legacyPins.map((pin) => ({ ...pin, sha256: hash(legacy[pin.revision + "/" + pin.role]) })),
    ...await archive("runner.mjs", "const config = " + JSON.stringify(config) + ";\n" + runnerProgram),
  };
  const fixtures = [];
  for (const role of roles) {
    for (const codec of codecs) {
      const id = role + "-" + codec;
      fixtures.push({ id, role, codec, profile: "ordinary", commit,
        ...await archive(id + ".mjs", "#!/usr/bin/env node\n" + (role === "server" ? serverProgram : clientProgram), 0o755),
      });
    }
  }
  const receipt = { scope: "diagnostic", commit, runner, fixtures, jobs: 4, timeoutMs: 3000,
    environment: { os: process.platform, osVersion: "local", arch: process.arch, swift: "6.3", node: process.version },
  };
  const output = join(root, "output");
  const input = join(root, "receipt.json");
  return {
    receipt, output, inventories: [...Object.values(frozen), ...Object.values(legacy)],
    async read(name) { return JSON.parse(await readFile(join(output, name), "utf8")); },
    async calls() {
      const bytes = await readFile(calls, "utf8").catch((error) => {
        if (error.code === "ENOENT") return "";
        throw error;
      });
      return bytes.trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
    },
    async run(status) {
      await writeFile(input, JSON.stringify(receipt));
      const result = spawnSync(process.execPath, [cli, input, output], { cwd: root, encoding: "utf8", timeout: 45_000 });
      assert.ifError(result.error);
      assert.equal(result.signal, null);
      assert.equal(result.status, status, result.stdout + result.stderr);
    },
  };
}

test("collects diagnostic classifications, raw evidence and deliberate skips separately from qualification", async (t) => {
  const s = await session(t);
  s.receipt.diagnosticSkips = frozenCases.filter(({ kind }) => kind)
    .map(({ revision, role, scenario, kind, reason }) => ({ revision, role, scenario, kind, reason }));
  await s.run(0);
  const report = await s.read("diagnostic-report.json");
  const qualification = await s.read("report.json");
  const stock = await s.read("stock-metrics.json");
  assert.equal(report.schemaVersion, 1);
  assert.equal(report.commit, commit);
  assert.equal(report.status, "collected");
  assert.equal(report.qualificationStatus, "incomplete");
  assert.equal(report.qualificationStatus, qualification.status);
  assert.deepEqual(report.matrix.map(cell).sort(), diagnosticCases.flatMap((entry) =>
    codecs.map((codec) => cell({ ...entry, codec }))).sort());
  assert.equal(report.totals.cells, 14);
  assert.equal(report.totals.executed, 10);
  assert.equal(report.totals.skipped, 4);

  const qualificationRows = new Map(qualification.matrix.map((row) => [cell(row), row]));
  const stockRows = new Map(stock.results.map((row) => [cell(row), row]));
  for (const row of report.matrix) {
    const entry = diagnosticCases.find((item) => key(item) === key(row));
    assert.equal(row.required, false);
    assert.equal(row.classification, entry.classification);
    assert.equal(row.pending, entry.classification === "pending");
    assert.deepEqual(row.applicability, {
      source: entry.revisions ? "legacy_list" : "frozen_not_scored",
      revisions: entry.revisions ?? [entry.revision],
    });
    for (const [field, value] of Object.entries(qualificationRows.get(cell(row)))) {
      assert.deepEqual(row[field], value, cell(row) + " field " + field);
    }
    const stockRow = stockRows.get(cell(row));
    assert.ok(stockRow);
    if (entry.kind) {
      assert.equal(row.status, "not_run");
      assert.equal(row.reason, entry.reason);
      assert.equal(row.fixtureState, entry.kind);
      for (const field of ["exitCode", "signal", "wireRevision", "wireSource", "attemptStatus", "checks"]) {
        assert.equal(row[field], null, cell(row) + " field " + field);
      }
      assert.equal(stockRow.stockPassed, false);
    } else {
      assert.equal(row.fixtureState, "executed");
      assert.equal(row.fixture, row.role + "-" + row.codec);
      assert.equal(row.exitCode, row.scenario === "new-probe" ? 17 : 0);
      assert.equal(row.wireRevision, row.revision);
      assert.equal(row.checks.results[1].status, "SKIPPED");
      assert.equal(hash(await readFile(join(s.output, row.checks.path))), row.checks.sha256);
      assert.ok(Object.values(row).some((value) => JSON.stringify(value) === JSON.stringify(stockRow)),
        "retain the associated stock result for " + cell(row));
    }
  }

  const calls = await s.calls();
  const actualAttempts = calls.filter(([role]) => roles.includes(role)).map((args) => key({
    role: args[0], revision: args[args.indexOf("--spec-version") + 1],
    scenario: args[args.indexOf("--scenario") + 1],
  }));
  assert.deepEqual(actualAttempts.sort(), diagnosticCases.filter(({ kind }) => !kind)
    .flatMap((entry) => codecs.map(() => key(entry))).sort());
  const files = await readdir(s.output, { recursive: true, withFileTypes: true });
  const capturedHashes = new Set(await Promise.all(files.filter((entry) => entry.isFile())
    .map(async (entry) => hash(await readFile(join(entry.parentPath ?? entry.path, entry.name))))));
  for (const inventory of s.inventories) {
    assert.ok(capturedHashes.has(hash(inventory)), "preserve the exact pinned inventory bytes");
  }
  await s.run(2);
  assert.deepEqual(await s.read("diagnostic-report.json"), report);
});

test("leaves required scope as the default and scores its own scenarios only", async (t) => {
  const s = await session(t);
  delete s.receipt.scope;
  delete s.receipt.runner.legacyInventories;
  s.receipt.oracles = requiredCases.map((entry) => ({ ...entry, expectedChecks: [expectedCheck] }));
  await s.run(0);
  const report = await s.read("report.json");
  assert.deepEqual(report.matrix.map(cell).sort(), requiredCases.flatMap((entry) =>
    codecs.map((codec) => cell({ ...entry, codec }))).sort());
  assert.ok(report.matrix.every(({ required, status }) => required && status === "passed"));
  assert.deepEqual(report.totals, { passed: 8 });
  await assert.rejects(s.read("diagnostic-report.json"), { code: "ENOENT" });
  assert.ok((await s.calls()).filter(([role]) => role === "list").every((args) => args.includes("--requirements")));
});

test("rejects invalid diagnostic provenance and policy before executing any cell", async (t) => {
  const skip = (({ revision, role, scenario, kind, reason }) => ({ revision, role, scenario, kind, reason }))(frozenCases[2]);
  for (const [name, change, mutateLists] of [
    ["wrong legacy digest", (receipt) => { receipt.runner.legacyInventories[0].sha256 = "00".repeat(32); }],
    ["wrong frozen digest", (receipt) => { receipt.runner.frozenInventories[0].sha256 = "00".repeat(32); }],
    ["missing legacy role pin", (receipt) => { receipt.runner.legacyInventories.pop(); }],
    ["duplicate legacy pin", (receipt) => { receipt.runner.legacyInventories[3] = receipt.runner.legacyInventories[0]; }],
    ["wrong frozen group count", null, (frozen) => { frozen[november] = frozen[november].replace("extension (1)", "extension (2)"); }],
    ["overlap with required", null, (frozen) => { frozen[november] = frozen[november].replace("extension-probe", "required-server"); }],
    ["duplicates across frozen groups", null, (frozen) => { frozen[november] = frozen[november].replace("new-probe [client]", "extension-probe [server]"); }],
    ["unknown frozen group", null, (frozen) => { frozen[november] = frozen[november].replace("extension (1)", "other (1)"); }],
    ["wrong legacy role heading", null, (_, legacy) => { legacy[march + "/server"] = legacy[march + "/server"].replace(heading("server"), heading("client")); }],
    ["legacy applicability omits requested revision", null, (_, legacy) => { legacy[march + "/server"] = legacy[march + "/server"].replace(march + ",", ""); }],
    ["legacy applicability repeats a revision", null, (_, legacy) => { legacy[march + "/server"] = legacy[march + "/server"].replace(march, march + "," + march); }],
    ["legacy applicability contains an invalid date", null, (_, legacy) => { legacy[march + "/server"] = legacy[march + "/server"].replace(november, "invalid"); }],
    ["skip in required scope", (receipt) => { receipt.scope = "required"; receipt.diagnosticSkips = [skip]; }],
    ["skip outside diagnostic scope", (receipt) => { receipt.diagnosticSkips = [{ ...skip, scenario: "required-server" }]; }],
    ["duplicate skip", (receipt) => { receipt.diagnosticSkips = [skip, skip]; }],
    ["empty skip reason", (receipt) => { receipt.diagnosticSkips = [{ ...skip, reason: "" }]; }],
    ["unknown skip kind", (receipt) => { receipt.diagnosticSkips = [{ ...skip, kind: "optional" }]; }],
  ]) {
    await t.test(name, async (subtest) => {
      const s = await session(subtest, mutateLists);
      change?.(s.receipt);
      await s.run(2);
      assert.ok(!(await s.calls()).some(([role]) => roles.includes(role)));
      await assert.rejects(s.read("diagnostic-report.json"), { code: "ENOENT" });
    });
  }
});
