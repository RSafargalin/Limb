const requiredFailures = new Set(["failed", "warning", "revision_mismatch"]);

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

export function classifyAttempt(cell, observation) {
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

export function classifyReport(rows) {
  const required = rows.filter((row) => row.required);
  if (required.some((row) => requiredFailures.has(row.status))) return "failed";
  if (required.length > 0 && required.every((row) => row.status === "passed")) return "passed";
  return "incomplete";
}
