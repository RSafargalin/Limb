import { createHash } from "node:crypto";
import { linkSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { dirname, isAbsolute, join, relative, sep } from "node:path";

const roles = new Set(["client", "server"]);
const codecs = new Set(["default", "FoundationJSON"]);
const dispositions = new Set(["executed", "not_run", "unsupported_fixture"]);
const checkStatuses = new Set(["SUCCESS", "INFO", "WARNING", "FAILURE", "SKIPPED"]);
const requiredFailures = new Set(["failed", "warning", "revision_mismatch"]);
const commitPattern = /^[a-f0-9]{40}$/;
const digestPattern = /^[a-f0-9]{64}$/;
const revisionPattern = /^\d{4}-\d{2}-\d{2}$/;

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
  if (!matches(value, revisionPattern) || value.startsWith("0000-")) return false;
  const date = new Date(`${value}T00:00:00Z`);
  return Number.isFinite(date.getTime()) && date.toISOString().slice(0, 10) === value;
}

function parseJSON(bytes, label) {
  try {
    return JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes));
  } catch (error) {
    throw new Error(`${label} is not valid UTF-8 JSON: ${error.message}`);
  }
}

function artifactWithin(directory, path) {
  const fromDirectory = relative(directory, path);
  return fromDirectory !== "" && fromDirectory !== ".."
    && !fromDirectory.startsWith(`..${sep}`) && !isAbsolute(fromDirectory);
}

function readArtifact(directory, receipt, label) {
  requireEvidence(isRecord(receipt), `${label} must be an object`);
  const { path, sha256 } = receipt;
  requireEvidence(nonempty(path) && !isAbsolute(path), `${label} path must be relative`);
  requireEvidence(matches(sha256, digestPattern), `${label} has an invalid SHA-256`);

  requireEvidence(artifactWithin(directory, join(directory, path)), `${label} path escapes the manifest directory`);
  const realPath = realpathSync.native(`${directory}${sep}${path}`);
  requireEvidence(artifactWithin(directory, realPath), `${label} path escapes the manifest directory`);
  requireEvidence(statSync(realPath).isFile(), `${label} must be a regular file`);
  const bytes = readFileSync(realPath);
  requireEvidence(createHash("sha256").update(bytes).digest("hex") === sha256, `${label} SHA-256 mismatch`);
  return { path, sha256, realPath, bytes };
}

function readEnvironment(environment) {
  requireEvidence(isRecord(environment), "environment must be an object");
  const { os, osVersion, arch, swift, node } = environment;
  requireEvidence([os, osVersion, arch, swift, node].every(nonempty), "environment fields must be nonempty strings");
  return { os, osVersion, arch, swift, node };
}

function readRunner(directory, runner) {
  requireEvidence(isRecord(runner), "runner must be an object");
  const { name, version } = runner;
  requireEvidence(nonempty(name) && nonempty(version), "runner name and version must be nonempty strings");
  const { path, sha256 } = readArtifact(directory, runner, "runner");
  return { name, version, path, sha256 };
}

function readFixtures(directory, fixtures, commit) {
  requireEvidence(Array.isArray(fixtures), "fixtures must be an array");
  const byId = new Map();
  for (const [index, fixture] of fixtures.entries()) {
    const label = `fixtures[${index}]`;
    requireEvidence(isRecord(fixture), `${label} must be an object`);
    const { id, role, codec } = fixture;
    requireEvidence(nonempty(id) && !byId.has(id), `${label} has an invalid or duplicate ID`);
    requireEvidence(roles.has(role) && codecs.has(codec), `${label} has an invalid role or codec`);
    requireEvidence(fixture.commit === commit, `${label} commit mismatch`);
    const { path, sha256 } = readArtifact(directory, fixture, label);
    byId.set(id, { id, role, codec, commit, path, sha256 });
  }
  return byId;
}

function cellIdentity(record, label) {
  requireEvidence(isRecord(record), `${label} must be an object`);
  const { revision, role, codec, scenario } = record;
  requireEvidence(isRevision(revision), `${label} has an invalid revision`);
  requireEvidence(roles.has(role) && codecs.has(codec), `${label} has an invalid role or codec`);
  requireEvidence(nonempty(scenario), `${label} must name a scenario`);
  return JSON.stringify([revision, role, codec, scenario]);
}

function checkVariant(record, label) {
  requireEvidence(isRecord(record), `${label} must be an object`);
  const { id, name } = record;
  requireEvidence(nonempty(id) && nonempty(name), `${label} ID and name must be nonempty strings`);
  return { id, name };
}

function readMatrix(matrix, fixtures) {
  requireEvidence(Array.isArray(matrix), "matrix must be an array");
  const cells = new Map();
  for (const [index, entry] of matrix.entries()) {
    const label = `matrix[${index}]`;
    const key = cellIdentity(entry, label);
    requireEvidence(!cells.has(key), `${label} duplicates a planned cell`);
    const {
      revision, role, codec, scenario, fixture, required, wireRequired, wireReason, expectedChecks, allowedSkips = [],
    } = entry;
    const receipt = fixtures.get(fixture);
    requireEvidence(receipt?.role === role && receipt?.codec === codec, `${label} requires a matching fixture`);
    requireEvidence(typeof required === "boolean" && typeof wireRequired === "boolean", `${label} requires Boolean flags`);
    if (!wireRequired || wireReason !== undefined) {
      requireEvidence(nonempty(wireReason), `${label} requires a nonempty wire reason`);
    }
    requireEvidence(Array.isArray(expectedChecks), `${label} expectedChecks must be an array`);
    requireEvidence(Array.isArray(allowedSkips), `${label} allowedSkips must be an array`);
    cells.set(key, {
      revision, role, codec, scenario, fixture, required, wireRequired, wireReason,
      expectedChecks: expectedChecks.map((check, index) => checkVariant(check, `${label}.expectedChecks[${index}]`)),
      allowedSkips: allowedSkips.map((check, index) => {
        const skipLabel = `${label}.allowedSkips[${index}]`;
        const variant = checkVariant(check, skipLabel);
        requireEvidence(nonempty(check.reason), `${skipLabel} requires a nonempty reason`);
        return { ...variant, reason: check.reason };
      }),
    });
  }
  return cells;
}

function readChecks(directory, receipt, seenChecks, label) {
  if (receipt === null) return null;
  const { path, sha256, realPath, bytes } = readArtifact(directory, receipt, label);
  requireEvidence(!seenChecks.has(realPath), `${label} reuses another row's checks file`);
  seenChecks.add(realPath);

  const records = parseJSON(bytes, label);
  requireEvidence(Array.isArray(records), `${label} must contain an array`);
  const results = records.map((record, index) => {
    const recordLabel = `${label}[${index}]`;
    const variant = checkVariant(record, recordLabel);
    const { status } = record;
    requireEvidence(checkStatuses.has(status), `${recordLabel} has an invalid status`);
    return { ...variant, status };
  });
  return { path, sha256, results };
}

function readObservations(directory, records, cells, commit, runner, fixtures) {
  requireEvidence(Array.isArray(records), "observations must be an array");
  const observations = new Map();
  const seenChecks = new Set();
  for (const [index, record] of records.entries()) {
    const label = `observations[${index}]`;
    const key = cellIdentity(record, label);
    const cell = cells.get(key);
    requireEvidence(cell && !observations.has(key), `${label} is unplanned or duplicates a cell`);
    requireEvidence(record.commit === commit, `${label} commit mismatch`);
    requireEvidence(record.runnerSha256 === runner.sha256, `${label} runner SHA-256 mismatch`);
    requireEvidence(record.fixtureSha256 === fixtures.get(cell.fixture).sha256, `${label} fixture SHA-256 mismatch`);

    const { disposition, exitCode, signal, wireRevision, wireSource, checks, reason } = record;
    requireEvidence(dispositions.has(disposition), `${label} has an invalid disposition`);
    requireEvidence(exitCode === null || (Number.isInteger(exitCode) && exitCode >= 0), `${label} has an invalid exit code`);
    requireEvidence(signal === null || nonempty(signal), `${label} has an invalid signal`);
    requireEvidence(exitCode === null || signal === null, `${label} has both an exit code and a signal`);
    requireEvidence(wireRevision === null || isRevision(wireRevision), `${label} has an invalid wire revision`);
    requireEvidence(wireRevision === null ? wireSource === null : nonempty(wireSource), `${label} has an invalid wire source`);
    if (disposition !== "executed" || reason !== undefined) {
      requireEvidence(nonempty(reason), `${label} requires a nonempty reason`);
    }
    const hasExecutionEvidence = [exitCode, signal, wireRevision, wireSource, checks].some((field) => field !== null);
    requireEvidence(disposition !== "not_run" || !hasExecutionEvidence, `${label} has execution evidence for an unrun cell`);
    observations.set(key, {
      disposition, exitCode, signal, wireRevision, wireSource, reason,
      attempted: disposition === "executed" || hasExecutionEvidence,
      checks: readChecks(directory, checks, seenChecks, `${label}.checks`),
    });
  }
  return observations;
}

function coversVariants(available, needed) {
  const counts = new Map();
  for (const { id, name } of available) {
    const key = JSON.stringify([id, name]);
    counts.set(key, (counts.get(key) ?? 0) + 1);
  }
  for (const { id, name } of needed) {
    const key = JSON.stringify([id, name]);
    const count = counts.get(key) ?? 0;
    if (count === 0) return false;
    counts.set(key, count - 1);
  }
  return true;
}

function classifyAttempt(cell, observation) {
  const { exitCode, signal, wireRevision, checks } = observation;
  const results = checks?.results ?? [];
  const statuses = new Set(results.map(({ status }) => status));
  if ((exitCode !== null && exitCode !== 0) || signal !== null || statuses.has("FAILURE")) return "failed";
  if (statuses.has("WARNING")) return "warning";
  if (wireRevision !== null && wireRevision !== cell.revision) return "revision_mismatch";
  if (exitCode !== 0 || (cell.wireRequired && wireRevision === null) || cell.expectedChecks.length === 0) {
    return "unverified";
  }
  const successes = results.filter(({ status }) => status === "SUCCESS");
  const skips = results.filter(({ status }) => status === "SKIPPED");
  if (!coversVariants(successes, cell.expectedChecks) || !coversVariants(cell.allowedSkips, skips)) return "unverified";
  return "passed";
}

function reportRow(cell, observation) {
  const disposition = observation?.disposition ?? null;
  const attemptStatus = observation?.attempted ? classifyAttempt(cell, observation) : null;
  const status = disposition === "executed" ? attemptStatus : disposition ?? "missing";
  return {
    ...cell,
    status,
    disposition,
    exitCode: observation?.exitCode ?? null,
    signal: observation?.signal ?? null,
    wireRevision: observation?.wireRevision ?? null,
    wireSource: observation?.wireSource ?? null,
    attemptStatus,
    checks: observation?.checks ?? null,
    reason: observation?.reason,
  };
}

function buildReport(manifestPath) {
  const manifest = parseJSON(readFileSync(manifestPath), "manifest");
  requireEvidence(isRecord(manifest) && manifest.schemaVersion === 1, "manifest must have schemaVersion 1");
  const { schemaVersion, commit } = manifest;
  requireEvidence(matches(commit, commitPattern), "manifest has an invalid commit");
  const directory = realpathSync.native(dirname(manifestPath));
  const environment = readEnvironment(manifest.environment);
  const runner = readRunner(directory, manifest.runner);
  const fixtures = readFixtures(directory, manifest.fixtures, commit);
  const cells = readMatrix(manifest.matrix, fixtures);
  const observations = readObservations(directory, manifest.observations, cells, commit, runner, fixtures);
  const matrix = Array.from(cells, ([key, cell]) => reportRow(cell, observations.get(key)));

  const totals = {};
  for (const row of matrix) {
    totals[row.status] = (totals[row.status] ?? 0) + 1;
  }
  const required = matrix.filter((row) => row.required);
  let status = "incomplete";
  if (required.some((row) => requiredFailures.has(row.status))) {
    status = "failed";
  } else if (required.length > 0 && required.every((row) => row.status === "passed")) {
    status = "passed";
  }
  return { schemaVersion, commit, environment, runner, fixtures: Array.from(fixtures.values()), status, totals, matrix };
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

const [manifest, output] = process.argv.slice(2);
try {
  requireEvidence(process.argv.length === 4 && manifest && output,
    "Usage: node release-report.mjs <manifest.json> <report.json>");
  const report = buildReport(manifest);
  publish(output, report);
  process.exitCode = report.status === "passed" ? 0 : 1;
} catch (error) {
  console.error(error.message);
  process.exitCode = 2;
}
