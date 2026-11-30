import assert from 'node:assert/strict';

const classes = new Set(['extension', 'added-after-release', 'pending', 'draft']);
const scenarioPattern = '[a-z0-9_-]+(?:/[a-z0-9_-]+)*';
const frozenRow = new RegExp(`^    - (${scenarioPattern}) \\[(server|client)\\]$`);
const legacyRow = new RegExp(`^  - (${scenarioPattern}) \\[([^\\]]+)\\]$`);

export const diagnosticSeparator = 'Run and reported, but never scored:';

function isRevision(value) {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(value) || value.startsWith('0000-')) return false;
  const date = new Date(`${value}T00:00:00Z`);
  return Number.isFinite(date.getTime()) && date.toISOString().slice(0, 10) === value;
}

export function parseFrozenDiagnostics(stdout, revision, required) {
  const lines = stdout.split(/\r?\n/);
  const rows = [];
  const known = new Set(required.map(({ role, scenario }) => `${role}/${scenario}`));
  const groups = new Set();
  let group;
  function checkCount() {
    if (group) assert.equal(group.seen, group.count, `Frozen ${group.classification} count mismatch for ${revision}`);
  }

  for (const line of lines.slice(lines.indexOf(diagnosticSeparator) + 1)) {
    if (line === '') continue;
    const heading = /^  ([a-z-]+) \((0|[1-9]\d*)\):$/.exec(line);
    if (heading) {
      checkCount();
      const [, classification, declared] = heading;
      const count = Number(declared);
      assert.ok(classes.has(classification) && Number.isSafeInteger(count) && !groups.has(classification),
        `Invalid or duplicate frozen diagnostic group for ${revision}: ${line}`);
      group = { classification, count, seen: 0 };
      groups.add(classification);
      continue;
    }
    const row = frozenRow.exec(line);
    assert.ok(group && row, `Malformed frozen diagnostic line for ${revision}: ${line}`);
    const [, scenario, role] = row;
    const key = `${role}/${scenario}`;
    assert.ok(!known.has(key), `Duplicate diagnostic or required scenario for ${revision}: ${key}`);
    known.add(key);
    ++group.seen;
    rows.push({
      revision, role, scenario, classification: group.classification,
      applicability: { source: 'frozen_not_scored', revisions: [revision] },
    });
  }
  checkCount();
  return rows;
}

export function parseLegacyDiagnostics(stdout, revision, role) {
  const lines = stdout.split(/\r?\n/);
  const heading = `${role[0].toUpperCase()}${role.slice(1)} scenarios (test against a ${role}):`;
  assert.equal(lines.shift(), heading, `Invalid legacy inventory heading for ${revision}/${role}`);
  const known = new Set();
  const rows = [];
  for (const line of lines) {
    if (line === '') continue;
    const row = legacyRow.exec(line);
    assert.ok(row, `Malformed legacy inventory line for ${revision}/${role}: ${line}`);
    const [, scenario, listed] = row;
    const revisions = listed.split(',');
    assert.ok(revisions.every(isRevision) && revisions.includes(revision) && new Set(revisions).size === revisions.length,
      `Invalid legacy applicability for ${revision}/${role}/${scenario}`);
    assert.ok(!known.has(scenario), `Duplicate legacy scenario for ${revision}/${role}/${scenario}`);
    known.add(scenario);
    rows.push({ revision, role, scenario, classification: 'historical', applicability: { source: 'legacy_list', revisions } });
  }
  return rows;
}
