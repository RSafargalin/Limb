import { createHash } from "node:crypto";
import { linkSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { classifyAttempt, classifyReport } from "./report-qualification.mjs";

const commitPattern = /^[a-f0-9]{40}$/;
const digestPattern = /^[a-f0-9]{64}$/;
const roles = new Set(["client", "server"]);
const codecs = new Set(["default", "FoundationJSON"]);
const reportStatuses = new Set(["passed", "failed", "incomplete"]);
const attemptStatuses = new Set(["passed", "failed", "warning", "revision_mismatch", "unverified"]);
const checkStatuses = new Set(["SUCCESS", "INFO", "WARNING", "FAILURE", "SKIPPED"]);
const runnerFields = ["name", "version", "sha256"];
const environmentFields = ["os", "osVersion", "arch", "swift", "node"];

function requireEvidence(condition, message) {
  if (!condition) throw new Error(message);
}

function isRecord(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function nonempty(value) {
  return typeof value === "string" && value.trim().length > 0;
}

function matches(value, pattern) {
  return typeof value === "string" && pattern.test(value);
}

function isRevision(value) {
  if (!matches(value, /^\d{4}-\d{2}-\d{2}$/) || value.startsWith("0000-")) return false;
  const date = new Date(`${value}T00:00:00Z`);
  return Number.isFinite(date.getTime()) && date.toISOString().slice(0, 10) === value;
}

function readFields(record, fields, label) {
  requireEvidence(isRecord(record), `${label} must be an object`);
  return Object.fromEntries(fields.map((field) => {
    requireEvidence(nonempty(record[field]), `${label}.${field} must be a nonempty string`);
    return [field, record[field]];
  }));
}

function readFixtures(fixtures, commit) {
  requireEvidence(Array.isArray(fixtures), "fixtures must be an array");
  const byId = new Map();
  for (const [index, receipt] of fixtures.entries()) {
    const label = `fixtures[${index}]`;
    const fixture = readFields(receipt, ["id", "role", "codec", "commit", "sha256"], label);
    requireEvidence(!byId.has(fixture.id), `${label} duplicates a fixture ID`);
    requireEvidence(roles.has(fixture.role) && codecs.has(fixture.codec), `${label} has an invalid role or codec`);
    requireEvidence(fixture.commit === commit, `${label} has a mismatched commit`);
    requireEvidence(matches(fixture.sha256, digestPattern), `${label} has an invalid SHA-256`);
    byId.set(fixture.id, fixture);
  }
  return byId;
}

function readVariants(entries, fields, label) {
  requireEvidence(Array.isArray(entries), `${label} must be an array`);
  return entries.map((entry, index) => readFields(entry, fields, `${label}[${index}]`));
}

function readChecks(checks, label) {
  if (checks === null) return null;
  requireEvidence(isRecord(checks), `${label} must be a checks receipt or null`);
  const { path, sha256 } = checks;
  if (path !== undefined) requireEvidence(nonempty(path), `${label} has an invalid path`);
  if (sha256 !== undefined) requireEvidence(matches(sha256, digestPattern), `${label} has an invalid SHA-256`);
  const results = readVariants(checks.results, ["id", "name", "status"], `${label}.results`);
  requireEvidence(results.every(({ status }) => checkStatuses.has(status)), `${label} has an invalid check status`);
  return { path, sha256, results };
}

function readExecution(row, label) {
  const { status, disposition, attemptStatus, exitCode, signal, wireRevision, wireSource, reason } = row;
  requireEvidence(attemptStatus === null || attemptStatuses.has(attemptStatus), `${label} has an invalid attempt status`);
  requireEvidence(exitCode === null || (Number.isInteger(exitCode) && exitCode >= 0), `${label} has an invalid exit code`);
  requireEvidence(signal === null || nonempty(signal), `${label} has an invalid signal`);
  requireEvidence(exitCode === null || signal === null, `${label} has both an exit code and a signal`);
  requireEvidence(wireRevision === null || isRevision(wireRevision), `${label} has an invalid wire revision`);
  requireEvidence(wireRevision === null ? wireSource === null : nonempty(wireSource), `${label} has an invalid wire source`);
  const checks = readChecks(row.checks, `${label}.checks`);
  const hasEvidence = [exitCode, signal, wireRevision, checks].some((value) => value !== null);
  if (reason !== undefined || disposition === "not_run" || disposition === "unsupported_fixture") {
    requireEvidence(nonempty(reason), `${label} requires a nonempty reason`);
  }

  switch (disposition) {
    case null:
      requireEvidence(status === "missing" && attemptStatus === null && !hasEvidence, `${label} has an inconsistent missing status`);
      break;
    case "not_run":
      requireEvidence(status === disposition && attemptStatus === null && !hasEvidence, `${label} has an inconsistent unrun status`);
      break;
    case "unsupported_fixture":
      requireEvidence(status === disposition && (attemptStatus !== null) === hasEvidence, `${label} has an inconsistent unsupported-fixture status`);
      break;
    case "executed":
      requireEvidence(attemptStatus !== null && status === attemptStatus, `${label} has an inconsistent executed status`);
      break;
    default:
      throw new Error(`${label} has an invalid disposition`);
  }

  return { disposition, status, attemptStatus, exitCode, signal, wireRevision, wireSource, reason, checks };
}

function readMatrix(matrix, fixtures) {
  requireEvidence(Array.isArray(matrix), "matrix must be an array");
  const rows = new Map();
  for (const [index, row] of matrix.entries()) {
    const label = `matrix[${index}]`;
    const identity = readFields(row, ["revision", "role", "codec", "scenario"], label);
    const { revision, role, codec, scenario } = identity;
    requireEvidence(isRevision(revision), `${label} has an invalid revision`);
    requireEvidence(roles.has(role) && codecs.has(codec), `${label} has an invalid role or codec`);
    const key = JSON.stringify([revision, role, codec, scenario]);
    requireEvidence(!rows.has(key), `${label} duplicates a row identity`);

    const { fixture, required, wireRequired, wireReason } = row;
    const receipt = fixtures.get(fixture);
    requireEvidence(receipt?.role === role && receipt?.codec === codec, `${label} requires a matching fixture`);
    requireEvidence(typeof required === "boolean" && typeof wireRequired === "boolean", `${label} requires Boolean flags`);
    if (!wireRequired || wireReason !== undefined) {
      requireEvidence(nonempty(wireReason), `${label} requires a nonempty wire reason`);
    }
    const expectedChecks = readVariants(row.expectedChecks, ["id", "name"], `${label}.expectedChecks`);
    const allowedSkips = readVariants(row.allowedSkips, ["id", "name", "reason"], `${label}.allowedSkips`);
    const result = {
      fixture, fixtureSha256: receipt.sha256, required, wireRequired, wireReason, expectedChecks, allowedSkips,
      ...readExecution(row, label),
    };
    if (result.attemptStatus !== null) {
      const observedStatus = classifyAttempt({ revision, wireRequired, expectedChecks, allowedSkips }, result);
      requireEvidence(result.attemptStatus === observedStatus,
        `${label} attempt status disagrees with its evidence (expected ${observedStatus})`);
    }
    rows.set(key, { identity, result });
  }
  return rows;
}

function readReport(input) {
  try {
    const path = realpathSync.native(input);
    requireEvidence(statSync(path).isFile(), "input must be a regular file");
    const bytes = readFileSync(path);
    const sha256 = createHash("sha256").update(bytes).digest("hex");
    const report = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes));
    requireEvidence(isRecord(report) && report.schemaVersion === 1, "report must have schemaVersion 1");
    const { commit, status: reportStatus } = report;
    requireEvidence(matches(commit, commitPattern), "report has an invalid commit");
    requireEvidence(reportStatuses.has(reportStatus), "report has an invalid status");
    const runner = readFields(report.runner, runnerFields, "runner");
    requireEvidence(matches(runner.sha256, digestPattern), "runner has an invalid SHA-256");
    if (report.runner.path !== undefined) {
      requireEvidence(nonempty(report.runner.path), "runner has an invalid path");
      runner.path = report.runner.path;
    }
    const environment = readFields(report.environment, environmentFields, "environment");
    const fixtures = readFixtures(report.fixtures, commit);
    const rows = readMatrix(report.matrix, fixtures);
    const expectedStatus = classifyReport(Array.from(rows.values(), ({ result }) => result));
    requireEvidence(reportStatus === expectedStatus, "report status disagrees with required row outcomes");
    return { receipt: { path, sha256, commit, reportStatus, runner, environment }, rows };
  } catch (error) {
    throw new Error(`${input}: ${error.message}`, { cause: error });
  }
}

function compareProvenance(baseline, attempt) {
  const changes = [];
  for (const [group, fields] of [["runner", runnerFields], ["environment", environmentFields]]) {
    for (const field of fields) {
      if (baseline[group][field] !== attempt[group][field]) changes.push(`${group}.${field}`);
    }
  }
  return changes;
}

function sameVariants(first, second) {
  const encode = (variants) => JSON.stringify(variants.map((variant) => JSON.stringify(variant)).sort());
  return encode(first) === encode(second);
}

function substantiveChecks(result) {
  return result.checks?.results.filter(({ status }) => status !== "INFO") ?? [];
}

function compareResults(baseline, result, sameCommit, first) {
  const fixtureDigestChanged = baseline !== null && result !== null && baseline.fixtureSha256 !== result.fixtureSha256;
  const fixtureChangedFromFirst = first != null && result !== null
    && (first.fixture !== result.fixture || first.fixtureSha256 !== result.fixtureSha256);
  const changedFields = [];
  let comparison;
  if (result === null || result.attemptStatus === null) {
    comparison = "missing";
  } else if (baseline === null || baseline.attemptStatus === null) {
    comparison = "unbaselined";
  } else {
    const scalarFields = [
      "fixture", "required", "wireRequired", "wireReason", "disposition", "status",
      "attemptStatus", "exitCode", "signal", "wireRevision", "wireSource", "reason",
    ];
    changedFields.push(...scalarFields.filter((field) => baseline[field] !== result[field]));
    if (sameCommit && fixtureDigestChanged) changedFields.push("fixtureSha256");
    for (const field of ["expectedChecks", "allowedSkips"]) {
      if (!sameVariants(baseline[field], result[field])) changedFields.push(field);
    }
    if (!sameVariants(substantiveChecks(baseline), substantiveChecks(result))) changedFields.push("checks");
    comparison = changedFields.length > 0 ? "changed" : "matched";
  }
  return { result, comparison, changedFields, fixtureDigestChanged, fixtureChangedFromFirst };
}

function compareReports(baseline, attempts) {
  const first = attempts[0];
  const paths = new Set();
  const identities = new Map();
  const totals = { matched: 0, changed: 0, missing: 0, unbaselined: 0 };
  for (const attempt of attempts) {
    const { path, commit } = attempt.receipt;
    requireEvidence(commit === first.receipt.commit, `${path}: retry commit differs from the first attempt`);
    requireEvidence(!paths.has(path), `${path}: attempts must have distinct real file paths`);
    paths.add(path);
  }
  for (const { rows } of [baseline, ...attempts]) {
    for (const [key, { identity }] of rows) {
      if (!identities.has(key)) identities.set(key, identity);
    }
  }

  const receipts = attempts.map(({ receipt }, index) => ({
    ...receipt,
    kind: index === 0 ? "initial" : "retry",
    provenanceChanges: compareProvenance(baseline.receipt, receipt),
  }));
  let changed = identities.size === 0 || receipts.some(({ provenanceChanges }) => provenanceChanges.length > 0);
  const matrix = Array.from(identities, ([key, identity]) => {
    const original = baseline.rows.get(key)?.result ?? null;
    const firstResult = first.rows.get(key)?.result ?? null;
    const results = attempts.map(({ rows, receipt }, index) => {
      const result = rows.get(key)?.result ?? null;
      const comparison = compareResults(original, result, baseline.receipt.commit === receipt.commit,
        index === 0 ? null : firstResult);
      totals[comparison.comparison] += 1;
      if (comparison.comparison !== "matched" || comparison.fixtureChangedFromFirst) changed = true;
      return comparison;
    });
    return { ...identity, baseline: original, attempts: results };
  });
  return {
    schemaVersion: 1,
    status: changed ? "changed" : "unchanged",
    baseline: baseline.receipt,
    attempts: receipts,
    totals,
    matrix,
  };
}

function publish(path, report) {
  const temporary = mkdtempSync(join(realpathSync.native(dirname(path)), ".limb-conformance-"));
  const pending = join(temporary, "report.json");
  try {
    writeFileSync(pending, JSON.stringify(report, null, 2) + "\n");
    linkSync(pending, path);
  } finally {
    rmSync(temporary, { recursive: true, force: true });
  }
}

const [baseline, first, output, ...retries] = process.argv.slice(2);
try {
  requireEvidence(baseline && first && output && retries.every(nonempty),
    "Usage: node compare-reports.mjs BASELINE.json FIRST.json OUT.json [RETRY.json ...]");
  const report = compareReports(readReport(baseline), [first, ...retries].map(readReport));
  publish(output, report);
  process.exitCode = report.status === "unchanged" ? 0 : 1;
} catch (error) {
  console.error(error.message);
  process.exitCode = 2;
}
