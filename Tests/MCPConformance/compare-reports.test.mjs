import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtemp, readFile, realpath, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const comparator = fileURLToPath(new URL("./compare-reports.mjs", import.meta.url));
const commit = "ab".repeat(20);
const olderCommit = "cd".repeat(20);
const revision = "2025-11-25";
const digest = (bytes) => createHash("sha256").update(bytes).digest("hex");
const variant = { id: "wire", name: "negotiated" };
const check = (status = "SUCCESS", name = variant.name) => ({ ...variant, name, status });
const checks = (results) => ({ path: "checks.json", sha256: digest(JSON.stringify(results)), results });
const noEvidence = { exitCode: null, signal: null, wireRevision: null, wireSource: null, attemptStatus: null, checks: null };

function row(scenario, fields = {}) {
  const result = {
    scenario, revision, role: "server", codec: "default", fixture: "candidate",
    required: true, wireRequired: true, expectedChecks: [variant], allowedSkips: [],
    disposition: "executed", status: "passed", attemptStatus: "passed",
    exitCode: 0, signal: null, wireRevision: revision, wireSource: "proxy transcript",
    checks: checks([check()]), ...fields,
  };
  if (result.checks) result.checks = { ...result.checks, path: scenario + "-checks.json" };
  return result;
}

function report(matrix, { sha = commit, binary = "fixture", status = "passed" } = {}) {
  const totals = {
    passed: 0, failed: 0, warning: 0, unverified: 0, missing: 0,
    unsupported_fixture: 0, revision_mismatch: 0, not_run: 0,
  };
  for (const cell of matrix) totals[cell.status]++;
  return {
    schemaVersion: 1, commit: sha, status,
    runner: { name: "stock runner", version: "1.2.3", path: "runner", sha256: digest("runner") },
    environment: { os: "macOS", osVersion: "15.6", arch: "arm64", swift: "6.2.3", node: process.version },
    fixtures: [{ id: "candidate", role: "server", codec: "default", commit: sha, path: "fixture", sha256: digest(binary) }],
    matrix, totals,
  };
}

async function session(t) {
  const root = await realpath(await mkdtemp(join(tmpdir(), "limb-compare-reports-")));
  t.after(() => rm(root, { recursive: true, force: true }));
  const output = join(root, "comparison.json");
  const save = async (name, value) => {
    const path = join(root, name + ".json");
    await writeFile(path, JSON.stringify(value) + "\n");
    return path;
  };
  const run = async (status, baseline, first, ...retries) => {
    const result = spawnSync(process.execPath, [comparator, baseline, first, output, ...retries], { cwd: root, encoding: "utf8" });
    assert.ifError(result.error);
    assert.equal(result.signal, null);
    assert.equal(result.status, status, result.stdout + result.stderr);
    if (status !== 2) return JSON.parse(await readFile(output, "utf8"));
  };
  return { root, output, save, run };
}

test("compares every attempt to the baseline and retains all result snapshots", async (t) => {
  const s = await session(t);
  const missing = row("becomes-available", { ...noEvidence, disposition: null, status: "missing" });
  const failed = row("regression", {
    status: "failed", attemptStatus: "failed", exitCode: 1, checks: checks([check("FAILURE")]),
  });
  const unavailable = row("unavailable", {
    ...noEvidence, disposition: "not_run", status: "not_run", reason: "fixture not loaded",
  });
  const unsupported = row("unsupported", {
    ...noEvidence, disposition: "unsupported_fixture", status: "unsupported_fixture", reason: "feature disabled",
  });
  const attemptedUnsupported = row("unsupported", {
    ...failed, scenario: "unsupported", disposition: "unsupported_fixture",
    status: "unsupported_fixture", reason: "unsupported after launch",
  });
  const baseline = await s.save("baseline", report([
    row("regression"), row("unavailable"), missing, row("absent"), unsupported,
  ], { status: "incomplete" }));
  const first = await s.save("first", report([
    unavailable, failed, row("becomes-available"), row("new"), unsupported,
  ], { status: "failed" }));
  const retry = await s.save("retry", report([
    row("regression"), row("unavailable"), row("absent"), row("retry-only"), attemptedUnsupported,
  ], { status: "incomplete" }));

  const out = await s.run(1, baseline, first, retry);
  assert.equal(out.schemaVersion, 1);
  assert.equal(out.status, "changed");
  assert.deepEqual(out.totals, { matched: 3, changed: 1, missing: 6, unbaselined: 4 });
  assert.deepEqual(out.matrix.map(({ scenario, attempts }) => [scenario, ...attempts.map((item) => item.comparison)]), [
    ["regression", "changed", "matched"],
    ["unavailable", "missing", "matched"],
    ["becomes-available", "unbaselined", "missing"],
    ["absent", "missing", "matched"],
    ["unsupported", "missing", "unbaselined"],
    ["new", "unbaselined", "missing"],
    ["retry-only", "missing", "unbaselined"],
  ]);
  const [regression, skipped, recovered, absent, unsupportedRow, added] = out.matrix;
  assert.equal(regression.baseline.status, "passed");
  assert.equal(regression.attempts[0].result.status, "failed");
  assert.equal(regression.attempts[0].result.exitCode, 1);
  assert.equal(regression.attempts[1].result.status, "passed");
  assert.equal(skipped.attempts[0].result.reason, unavailable.reason);
  assert.equal(recovered.baseline.status, "missing");
  assert.equal(recovered.attempts[1].result, null);
  assert.equal(absent.attempts[0].result, null);
  assert.equal(unsupportedRow.attempts[0].result.reason, unsupported.reason);
  assert.equal(unsupportedRow.attempts[1].result.attemptStatus, "failed");
  assert.equal(added.baseline, null);
  assert.equal(out.baseline.reportStatus, "incomplete");
  assert.deepEqual(out.attempts.map(({ kind, reportStatus }) => [kind, reportStatus]), [
    ["initial", "failed"], ["retry", "incomplete"],
  ]);
  for (const [receipt, path] of [[out.baseline, baseline], [out.attempts[0], first], [out.attempts[1], retry]]) {
    assert.equal(receipt.path, path);
    assert.equal(receipt.sha256, digest(await readFile(path)));
  }
});

test("different commits expose fixture bytes without classifying a row as changed", async (t) => {
  const s = await session(t);
  const baseline = await s.save("baseline", report([row("negotiation")], { sha: olderCommit, binary: "old" }));
  const first = await s.save("first", report([row("negotiation")], { binary: "new" }));
  const out = await s.run(0, baseline, first);
  assert.equal(out.status, "unchanged");
  const { attempts } = out.matrix[0];
  assert.equal(attempts[0].result.fixtureSha256, digest("new"));
  assert.equal(attempts[0].fixtureDigestChanged, true);
  assert.equal(attempts[0].fixtureChangedFromFirst, false);
  assert.equal(attempts[0].comparison, "matched");
  assert.deepEqual(attempts[0].changedFields, []);
});

test("fixture byte changes across retries can change the aggregate without a changed row", async (t) => {
  const s = await session(t);
  const baseline = await s.save("baseline", report([row("negotiation")], { sha: olderCommit }));
  const first = await s.save("first", report([row("negotiation")]));
  const retry = await s.save("retry", report([row("negotiation")], { binary: "rebuilt" }));
  const out = await s.run(1, baseline, first, retry);
  assert.equal(out.status, "changed");
  assert.deepEqual(out.totals, { matched: 2, changed: 0, missing: 0, unbaselined: 0 });
  assert.deepEqual(out.matrix[0].attempts.map((item) => [
    item.fixtureDigestChanged, item.fixtureChangedFromFirst,
  ]), [[false, false], [true, true]]);
});

test("fixture byte changes on the same commit are semantic changes", async (t) => {
  const s = await session(t);
  const same = await s.save("same", report([row("negotiation")]));
  const retry = await s.save("retry", report([row("negotiation")], { binary: "rebuilt" }));
  const out = await s.run(1, same, same, retry);
  const [first, second] = out.matrix[0].attempts;
  assert.equal(first.comparison, "matched");
  assert.equal(second.comparison, "changed");
  assert.equal(second.fixtureDigestChanged, true);
  assert.equal(second.fixtureChangedFromFirst, true);
  assert.deepEqual(second.changedFields, ["fixtureSha256"]);
});

test("reports actual runner and environment changes per attempt", async (t) => {
  const s = await session(t);
  const original = report([row("negotiation")]);
  const same = await s.save("same", original);
  const changed = structuredClone(original);
  changed.runner.version = "2.0.0";
  changed.runner.sha256 = digest("updated runner");
  changed.environment.arch = "x86_64";
  changed.environment.swift = "6.3";
  const retry = await s.save("retry", changed);
  const out = await s.run(1, same, same, retry);
  assert.deepEqual(out.attempts[0].provenanceChanges, []);
  assert.deepEqual(new Set(out.attempts[1].provenanceChanges), new Set([
    "runner.version", "runner.sha256", "environment.arch", "environment.swift",
  ]));
  assert.equal(out.attempts[1].runner.version, "2.0.0");
  assert.deepEqual(out.attempts[1].environment, changed.environment);
  assert.deepEqual(out.totals, { matched: 2, changed: 0, missing: 0, unbaselined: 0 });
});

test("compares checks as multisets while retaining INFO and planned variants", async (t) => {
  const s = await session(t);
  const success = check();
  const extra = check("SUCCESS", "secondary");
  const info = check("INFO", "new trace");
  const warning = check("WARNING", "diagnostic");
  const planned = { wireRequired: false, wireReason: "optional for this case", allowedSkips: [{ ...variant, reason: "older revision" }] };
  const comparisonRows = ["info", "multiplicity", "variant", "warning", "planned"];
  const baseline = await s.save("baseline", report(comparisonRows.map((name) => row(name, {
    ...planned, checks: checks([success, extra, extra, check("INFO", "old trace")]),
  }))));
  const first = await s.save("first", report([
    row("info", { ...planned, checks: checks([extra, info, success, extra]) }),
    row("multiplicity", { ...planned, checks: checks([success, extra]) }),
    row("variant", { ...planned, checks: checks([success, extra, check("SUCCESS", "different")]) }),
    row("warning", { ...planned, status: "warning", attemptStatus: "warning", checks: checks([success, extra, extra, warning]) }),
    row("planned", {
      ...planned, wireReason: "optional after setup", allowedSkips: [{ ...variant, reason: "legacy feature" }],
      checks: checks([success, extra, extra]),
    }),
  ], { status: "failed" }));
  const out = await s.run(1, baseline, first);
  const attempts = out.matrix.map((cell) => cell.attempts[0]);
  assert.deepEqual(attempts.map(({ comparison }) => comparison), ["matched", "changed", "changed", "changed", "changed"]);
  for (const item of attempts.slice(1, 4)) assert.ok(item.changedFields.includes("checks"));
  assert.deepEqual(new Set(attempts[4].changedFields), new Set(["wireReason", "allowedSkips"]));
  assert.deepEqual(attempts[4].result.allowedSkips, [{ ...variant, reason: "legacy feature" }]);
  assert.match(JSON.stringify(attempts[0].result), /new trace/);
  assert.match(JSON.stringify(out.matrix[0].baseline), /old trace/);
});

test("rejects invalid reports and retries without publishing", async (t) => {
  for (const [label, mutate] of [
    ["contradictory report status", (r) => { r.status = "incomplete"; }],
    ["duplicate row", (r) => r.matrix.push(structuredClone(r.matrix[0]))],
    ["unknown fixture", (r) => { r.matrix[0].fixture = "other"; }],
    ["fixture codec mismatch", (r) => { r.fixtures[0].codec = "FoundationJSON"; }],
    ["fixture role mismatch", (r) => { r.fixtures[0].role = "client"; }],
    ["fixture digest invalid", (r) => { r.fixtures[0].sha256 = "not a digest"; }],
    ["fixture commit mismatch", (r) => { r.fixtures[0].commit = olderCommit; }],
    ["invalid check status", (r) => { r.matrix[0].checks = checks([check("PASSED")]); }],
    ["missing with attempt", (r) => { r.matrix[0].status = "missing"; r.matrix[0].disposition = null; }],
    ["not run with evidence", (r) => { Object.assign(r.matrix[0], { disposition: "not_run", status: "not_run", reason: "unavailable" }); }],
    ["unsupported without reason", (r) => { Object.assign(r.matrix[0], { disposition: "unsupported_fixture", status: "unsupported_fixture" }); }],
    ["executed status mismatch", (r) => { r.matrix[0].status = "failed"; }],
    ["executed missing attempt status", (r) => { r.matrix[0].attemptStatus = null; }],
    ["passed despite nonzero exit", (r) => { r.matrix[0].exitCode = 1; }],
    ["passed despite missing planned check multiplicity", (r) => { r.matrix[0].expectedChecks = [variant, variant]; }],
    ["unsupported attempt claimed passed despite a failure check", (r) => {
      const unsupported = row("negotiation", {
        disposition: "unsupported_fixture", status: "unsupported_fixture",
        reason: "feature unavailable", checks: checks([check(), check("FAILURE", "diagnostic")]),
      });
      Object.assign(r, report([unsupported], { status: "incomplete" }));
    }],
    ["unsupported attempt claimed failed despite successful evidence", (r) => {
      const unsupported = row("negotiation", {
        disposition: "unsupported_fixture", status: "unsupported_fixture",
        reason: "feature unavailable", attemptStatus: "failed",
      });
      Object.assign(r, report([unsupported], { status: "incomplete" }));
    }],
    ["exit and signal", (r) => { r.matrix[0].signal = "SIGTERM"; }],
  ]) {
    await t.test(label, async (subtest) => {
      const s = await session(subtest);
      const input = report([row("negotiation")]);
      const baseline = await s.save("baseline", input);
      mutate(input);
      const first = await s.save("invalid", input);
      await s.run(2, baseline, first);
      await assert.rejects(readFile(s.output), { code: "ENOENT" });
    });
  }

  await t.test("retry paths and commits", async (subtest) => {
    const s = await session(subtest);
    const first = await s.save("first", report([row("negotiation")]));
    const otherCommit = await s.save("other", report([row("negotiation")], { sha: olderCommit }));
    const alias = join(s.root, "alias.json");
    await symlink(first, alias);
    await s.run(2, first, first, alias);
    await s.run(2, first, first, otherCommit);
    await assert.rejects(readFile(s.output), { code: "ENOENT" });
  });
});

test("preserves existing output bytes", async (t) => {
  const s = await session(t);
  const same = await s.save("same", report([row("negotiation")]));
  const existing = Buffer.from([0, 255, 17, 10]);
  await writeFile(s.output, existing);
  await s.run(2, same, same);
  assert.deepEqual(await readFile(s.output), existing);
});

test("an empty union is changed despite empty totals", async (t) => {
  const s = await session(t);
  const same = await s.save("same", report([], { status: "incomplete" }));
  const out = await s.run(1, same, same);
  assert.equal(out.status, "changed");
  assert.deepEqual(out.matrix, []);
  assert.deepEqual(out.totals, { matched: 0, changed: 0, missing: 0, unbaselined: 0 });
});
