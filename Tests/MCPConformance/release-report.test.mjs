import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdir, mkdtemp, readFile, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const reporter = fileURLToPath(new URL("./release-report.mjs", import.meta.url));
const commit = "ab".repeat(20);
const otherCommit = "cd".repeat(20);
const digest = (bytes) => createHash("sha256").update(bytes).digest("hex");
const expected = { id: "wire", name: "negotiated" };
const check = (status, fields = expected) => ({ ...fields, status, details: { private: true } });

async function session(t) {
  const root = await mkdtemp(join(tmpdir(), "limb-conformance-report-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const directory = join(root, "receipts");
  await mkdir(directory);
  const archive = async (path, contents) => {
    await writeFile(join(directory, path), contents);
    return { path, sha256: digest(contents) };
  };
  const runner = { name: "stock runner", version: "1.2.3", ...await archive("runner", "runner bytes") };
  const fixture = {
    id: "candidate", role: "server", codec: "default", commit,
    ...await archive("fixture", "fixture bytes"),
  };
  const manifest = {
    schemaVersion: 1,
    commit,
    environment: { os: "macOS", osVersion: "15.6", arch: "arm64", swift: "6.2.3", node: process.version },
    runner,
    fixtures: [fixture],
    matrix: [],
    observations: [],
  };
  const add = async (scenario, { planned = {}, observed = {}, results = [check("SUCCESS")] } = {}) => {
    const identity = { revision: "2025-11-25", role: fixture.role, codec: fixture.codec, scenario };
    const cell = { ...identity, fixture: fixture.id, required: true, wireRequired: true, expectedChecks: [expected], ...planned };
    manifest.matrix.push(cell);
    if (observed === null) return { cell };
    const checks = results === null
      ? null
      : await archive("checks-" + manifest.matrix.length + ".json", JSON.stringify(results));
    const observation = {
      ...identity, commit, runnerSha256: runner.sha256, fixtureSha256: fixture.sha256,
      disposition: "executed", exitCode: 0, signal: null, wireRevision: identity.revision,
      wireSource: "independent wire transcript", checks, ...observed,
    };
    manifest.observations.push(observation);
    return { cell, observation };
  };
  const input = join(directory, "manifest.json");
  const output = join(root, "report.json");
  const run = async (exitCode) => {
    await writeFile(input, JSON.stringify(manifest));
    const result = spawnSync(process.execPath, [reporter, input, output], { cwd: root, encoding: "utf8" });
    assert.ifError(result.error);
    assert.equal(result.signal, null);
    assert.equal(result.status, exitCode, result.stdout + result.stderr);
    if (exitCode !== 2) return JSON.parse(await readFile(output, "utf8"));
  };
  return { archive, add, directory, manifest, output, root, run };
}

test("preserves order and execution evidence while gating on required rows", async (t) => {
  const s = await session(t);
  const passed = await s.add("required/start", {
    planned: { expectedChecks: [expected, expected] },
    results: [check("SUCCESS"), check("INFO", { id: "log", name: "trace" }), check("SUCCESS")],
  });
  await s.add("failure", {
    planned: { required: false },
    observed: { wireRevision: "2025-06-18" },
    results: [check("WARNING"), check("FAILURE")],
  });
  await s.add("warning", {
    planned: { required: false },
    observed: { wireRevision: "2025-06-18" },
    results: [check("SUCCESS"), check("WARNING")],
  });
  await s.add("info-only", { planned: { required: false }, results: [check("INFO")] });
  await s.add("missing", { planned: { required: false }, observed: null });
  const unsupported = await s.add("unsupported-attempt", {
    planned: { required: false },
    observed: { disposition: "unsupported_fixture", exitCode: null, signal: "SIGTERM", reason: "fixture lacks feature" },
  });
  await s.add("optional-wire-mismatch", {
    planned: { required: false, wireRequired: false, wireReason: "negotiation is optional for this scenario" },
    observed: { wireRevision: "2025-06-18" },
  });
  await s.add("partial-oracle", {
    planned: { required: false, expectedChecks: [expected, { id: expected.id, name: "other variant" }] },
    results: [check("SUCCESS"), check("SUCCESS", { id: "extra", name: "extra" })],
  });
  await s.add("duplicate-oracle", {
    planned: { required: false, expectedChecks: [expected, expected] },
    results: [check("SUCCESS"), check("INFO")],
  });
  await s.add("empty-oracle", { planned: { required: false, expectedChecks: [] } });
  await s.add("skipped", { planned: { required: false }, results: [check("SUCCESS"), check("SKIPPED")] });
  await s.add("missing-wire", {
    planned: { required: false },
    observed: { wireRevision: null, wireSource: null },
  });
  await s.add("no-negotiation", {
    planned: { wireRequired: false, wireReason: "the scenario ends before negotiation" },
    observed: { wireRevision: null, wireSource: null },
  });
  await s.add("not-run", {
    planned: { required: false },
    observed: { disposition: "not_run", exitCode: null, signal: null, wireRevision: null, wireSource: null, reason: "unavailable" },
    results: null,
  });

  const report = await s.run(0);
  assert.equal(report.schemaVersion, 1);
  for (const field of ["commit", "environment", "runner", "fixtures"]) {
    assert.deepEqual(report[field], s.manifest[field]);
  }
  assert.equal(report.status, "passed");
  assert.deepEqual(report.totals, {
    passed: 2, failed: 1, warning: 1, unverified: 6, missing: 1,
    unsupported_fixture: 1, revision_mismatch: 1, not_run: 1,
  });
  assert.deepEqual(report.matrix.map(({ scenario, status }) => [scenario, status]), [
    ["required/start", "passed"], ["failure", "failed"], ["warning", "warning"],
    ["info-only", "unverified"], ["missing", "missing"], ["unsupported-attempt", "unsupported_fixture"],
    ["optional-wire-mismatch", "revision_mismatch"], ["partial-oracle", "unverified"],
    ["duplicate-oracle", "unverified"], ["empty-oracle", "unverified"], ["skipped", "unverified"],
    ["missing-wire", "unverified"], ["no-negotiation", "passed"], ["not-run", "not_run"],
  ]);
  const row = report.matrix[0];
  for (const [key, value] of Object.entries(passed.cell)) assert.deepEqual(row[key], value);
  for (const field of ["disposition", "exitCode", "signal", "wireRevision", "wireSource"]) {
    assert.equal(row[field], passed.observation[field]);
  }
  assert.equal(row.attemptStatus, "passed");
  assert.deepEqual(row.checks, {
    ...passed.observation.checks,
    results: [
      { ...expected, status: "SUCCESS" },
      { id: "log", name: "trace", status: "INFO" },
      { ...expected, status: "SUCCESS" },
    ],
  });
  const attempted = report.matrix[5];
  assert.equal(attempted.attemptStatus, "failed");
  assert.equal(attempted.signal, "SIGTERM");
  assert.equal(attempted.reason, unsupported.observation.reason);
  assert.equal(attempted.checks.sha256, unsupported.observation.checks.sha256);
  assert.equal(report.matrix[6].wireRevision, "2025-06-18");
  assert.equal(report.matrix[7].attemptStatus, "unverified");
  for (const unavailable of [report.matrix[4], report.matrix.at(-1)]) {
    for (const field of ["exitCode", "signal", "wireRevision", "wireSource", "attemptStatus", "checks"]) {
      assert.equal(unavailable[field], null, field);
    }
  }
  assert.equal(report.matrix.at(-1).reason, "unavailable");
});

test("reports failed and incomplete required matrices", async (t) => {
  for (const [label, add, status] of [
    ["warning", (s) => s.add("required", { results: [check("WARNING")] }), "failed"],
    ["nonzero exit", (s) => s.add("required", { observed: { exitCode: 7 }, results: [check("WARNING")] }), "failed"],
    ["mismatch", (s) => s.add("required", { observed: { wireRevision: "2025-06-18" } }), "failed"],
    ["missing", (s) => s.add("required", { observed: null }), "incomplete"],
    ["unverified", (s) => s.add("required", { results: [check("INFO")] }), "incomplete"],
    ["optional-only", (s) => s.add("optional", { planned: { required: false } }), "incomplete"],
    ["unsupported", (s) => s.add("required", {
      observed: { disposition: "unsupported_fixture", exitCode: null, wireRevision: null, wireSource: null, reason: "unavailable" },
      results: null,
    }), "incomplete"],
  ]) {
    await t.test(label, async (subtest) => {
      const s = await session(subtest);
      await add(s);
      const report = await s.run(1);
      assert.equal(report.status, status);
      if (label === "unsupported") {
        assert.equal(report.matrix[0].status, "unsupported_fixture");
        assert.equal(report.matrix[0].attemptStatus, null);
      }
    });
  }
});

test("rejects invalid receipts and observations without publishing", async (t) => {
  for (const [label, mutate] of [
    ["uppercase commit", ({ manifest }) => { manifest.commit = commit.toUpperCase(); }],
    ["fixture commit differs", ({ manifest }) => { manifest.fixtures[0].commit = otherCommit; }],
    ["observation commit differs", (_, observation) => { observation.commit = otherCommit; }],
    ["observation runner digest differs", (_, observation) => { observation.runnerSha256 = digest("other runner"); }],
    ["observation fixture digest differs", (_, observation) => { observation.fixtureSha256 = digest("other fixture"); }],
    ["runner bytes changed", (s) => s.archive("runner", "changed")],
    ["fixture bytes changed", (s) => s.archive("fixture", "changed")],
    ["checks bytes changed", (s, observation) => s.archive(observation.checks.path, "[]")],
    ["checks file missing", (s, observation) => rm(join(s.directory, observation.checks.path))],
    ["invalid stock checks status", async (s, observation) => {
      observation.checks = await s.archive("invalid.json", JSON.stringify([check("PASSED")]));
    }],
    ["invalid stock checks JSON", async (s, observation) => {
      observation.checks = await s.archive("invalid.json", "{");
    }],
    ["foreign observation", (_, observation) => { observation.scenario = "base/foreign"; }],
    ["duplicate observation", ({ manifest }, observation) => { manifest.observations.push({ ...observation }); }],
    ["duplicate planned identity", ({ manifest }) => { manifest.matrix.push({ ...manifest.matrix[0] }); }],
    ["duplicate fixture identity", ({ manifest }) => { manifest.fixtures.push({ ...manifest.fixtures[0] }); }],
    ["fixture role disagrees with plan", ({ manifest }) => { manifest.matrix[0].role = "client"; }],
    ["wire source missing", (_, observation) => { observation.wireSource = null; }],
    ["exit and signal both present", (_, observation) => { observation.signal = "SIGTERM"; }],
    ["not-run execution evidence", (_, observation) => {
      observation.disposition = "not_run";
      observation.reason = "unavailable";
    }],
  ]) {
    await t.test(label, async (subtest) => {
      const s = await session(subtest);
      const { observation } = await s.add("base");
      await mutate(s, observation);
      await s.run(2);
      await assert.rejects(readFile(s.output), { code: "ENOENT" });
    });
  }
});

test("uses real paths to enforce archive boundaries and detect reused checks", async (t) => {
  for (const receipt of ["runner", "fixture", "checks"]) {
    await t.test(receipt + " symlink escapes manifest directory", async (subtest) => {
      const s = await session(subtest);
      const { observation } = await s.add("base");
      const artifact = { runner: s.manifest.runner, fixture: s.manifest.fixtures[0], checks: observation.checks }[receipt];
      const original = join(s.directory, artifact.path);
      const sibling = join(s.root, "receipts-outside");
      await mkdir(sibling);
      const outside = join(sibling, "artifact");
      await writeFile(outside, await readFile(original));
      await rm(original);
      await symlink(outside, original);
      await s.run(2);
      await assert.rejects(readFile(s.output), { code: "ENOENT" });
    });
  }
  await t.test("a checks symlink stays inside the manifest directory", async (subtest) => {
    const s = await session(subtest);
    const { observation } = await s.add("base");
    const path = "alias.json";
    await symlink(observation.checks.path, join(s.directory, path));
    observation.checks.path = path;
    const report = await s.run(0);
    assert.equal(report.matrix[0].checks.path, path);
  });
  await t.test("checks file aliases another row's real path", async (subtest) => {
    const s = await session(subtest);
    const first = await s.add("first");
    const second = await s.add("second");
    const path = second.observation.checks.path;
    await rm(join(s.directory, path));
    await symlink(first.observation.checks.path, join(s.directory, path));
    await s.run(2);
    await assert.rejects(readFile(s.output), { code: "ENOENT" });
  });
});

test("preserves bytes of an existing output", async (t) => {
  const s = await session(t);
  await s.add("base");
  const existing = Buffer.from([0, 255, 17, 10]);
  await writeFile(s.output, existing);
  await s.run(2);
  assert.deepEqual(await readFile(s.output), existing);
});

test("permits only applicable SKIPPED variants within the declared multiplicity", async (t) => {
  const s = await session(t);
  const skipVariant = { id: "capability", name: "legacy negotiation" };
  const skipped = check("SKIPPED", skipVariant);
  const allowedSkips = [{ ...skipVariant, reason: "removed in this protocol revision" }];
  await s.add("applicable", { planned: { allowedSkips }, results: [check("SUCCESS"), skipped] });
  await s.add("unmatched-variant", {
    planned: { required: false, allowedSkips },
    results: [check("SUCCESS"), check("SKIPPED", { ...skipVariant, name: "different variant" })],
  });
  await s.add("excess", {
    planned: { required: false, allowedSkips },
    results: [check("SUCCESS"), skipped, skipped],
  });
  await s.add("missing-required-success", {
    planned: { required: false, expectedChecks: [expected, skipVariant], allowedSkips },
    results: [check("SUCCESS"), skipped],
  });

  const report = await s.run(0);
  assert.deepEqual(report.matrix.map(({ status }) => status), ["passed", "unverified", "unverified", "unverified"]);
  assert.deepEqual(report.matrix[0].allowedSkips, allowedSkips);
  assert.deepEqual(report.matrix[0].checks.results[1], { ...skipVariant, status: "SKIPPED" });
});

test("validates requested and observed revision dates against the Gregorian calendar", async (t) => {
  for (const [label, revision] of [
    ["day overflow", "2026-04-31"],
    ["month overflow", "2026-13-01"],
    ["ordinary nonleap year", "2026-02-29"],
    ["nonleap century", "2100-02-29"],
  ]) {
    for (const use of ["requested and observed", "observed only"]) {
      await t.test(label + " / " + use, async (subtest) => {
        const s = await session(subtest);
        const { cell, observation } = await s.add("base");
        if (use === "requested and observed") {
          cell.revision = revision;
          observation.revision = revision;
        }
        observation.wireRevision = revision;
        await s.run(2);
        await assert.rejects(readFile(s.output), { code: "ENOENT" });
      });
    }
  }

  await t.test("future Gregorian leap dates", async (subtest) => {
    const s = await session(subtest);
    for (const revision of ["2096-02-29", "2400-02-29"]) {
      const { cell, observation } = await s.add(revision);
      cell.revision = revision;
      observation.revision = revision;
      observation.wireRevision = revision;
    }
    const report = await s.run(0);
    assert.deepEqual(report.matrix.map(({ status }) => status), ["passed", "passed"]);
  });
});
