import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { closeSync, constants, createWriteStream, openSync } from 'node:fs';
import { access, mkdir, readFile, readdir, realpath, stat, symlink, writeFile } from 'node:fs/promises';
import { createServer, isIP } from 'node:net';
import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { clientReceipts, serverObserver, summarizeWire } from './required-matrix-wire.mjs';

const revisions = ['2025-11-25', '2026-07-28'];
const roles = ['server', 'client'];
const codecs = ['default', 'FoundationJSON'];
const statusNames = ['SUCCESS', 'INFO', 'WARNING', 'FAILURE', 'SKIPPED'];
const oauthScenario = 'auth/pre-registration';
const dnsScenario = 'dns-rebinding-protection';
const node = process.execPath;
const reporter = fileURLToPath(new URL('./release-report.mjs', import.meta.url));
const clientWrapper = fileURLToPath(new URL('./required-matrix-client.mjs', import.meta.url));
const active = new Set();
let stopping = false;

function digest(bytes) {
  return createHash('sha256').update(bytes).digest('hex');
}

function nonempty(value) {
  return typeof value === 'string' && value.trim().length > 0;
}

function record(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function parseJSON(bytes) {
  return JSON.parse(new TextDecoder('utf8', { fatal: true, ignoreBOM: true }).decode(bytes));
}

function save(path, data) {
  return writeFile(path, JSON.stringify(data, null, 2) + '\n', { flag: 'wx' });
}

function processEnvironment() {
  const env = { ...process.env };
  for (const key of [
    'LIMB_CONFORMANCE_PORT', 'LIMB_CONFORMANCE_SSE_POLLING', 'MCP_CONFORMANCE_CONTEXT',
    'MCP_CONFORMANCE_SCENARIO', 'MCP_CONFORMANCE_PROTOCOL_VERSION',
  ]) delete env[key];
  return env;
}

function killGroup(pid) {
  if (!pid) return;
  try {
    process.kill(-pid, 'SIGKILL');
  } catch (error) {
    if (error.code !== 'ESRCH') throw error;
  }
}

function start(command, args, { cwd, env, stdout, stderr, keepInput = false } = {}) {
  assert.ok(!stopping, 'Matrix execution interrupted');
  let out;
  let err;
  let child;
  try {
    out = stdout ? openSync(stdout, 'wx') : 'pipe';
    err = stderr ? openSync(stderr, 'wx') : 'pipe';
    child = spawn(command, args, { cwd, env, detached: true, stdio: ['pipe', out, err] });
  } finally {
    if (typeof out === 'number') closeSync(out);
    if (typeof err === 'number') closeSync(err);
  }
  active.add(child);
  const result = { command, args, cwd, exitCode: null, signal: null };
  const closed = new Promise((done) => child.once('close', (exitCode, signal) => {
    active.delete(child);
    Object.assign(result, { exitCode, signal });
    done(result);
  }));
  child.on('error', (error) => { result.error = error.message; });
  child.stdin.on('error', (error) => { result.stdinError = error.message; });
  if (!keepInput) child.stdin.end();
  return { child, closed, result };
}

async function waitFor(process, milliseconds) {
  let timer;
  try {
    return await Promise.race([
      process.closed,
      new Promise((done) => { timer = setTimeout(() => done(null), milliseconds); }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

async function finish(process, milliseconds) {
  try {
    if (await waitFor(process, milliseconds) === null) {
      process.result.timedOut = true;
      killGroup(process.child.pid);
    }
    return await process.closed;
  } finally {
    // A timed-out stock client can leave its shell descendants behind.
    killGroup(process.child.pid);
  }
}

async function runNode(args, directory, prefix, timeout, env = processEnvironment()) {
  const command = start(node, args, {
    cwd: directory, env, stdout: join(directory, `${prefix}.stdout`), stderr: join(directory, `${prefix}.stderr`),
  });
  const result = await finish(command, timeout);
  await save(join(directory, `${prefix}-process.json`), result);
  return result;
}

function parseInventory(stdout, revision) {
  const lines = stdout.split(/\r?\n/);
  const heading = new RegExp(`^Required for ${revision} \\(([1-9]\\d*) scenarios, frozen; run at the ${revision} wire\\):$`);
  const count = Number(heading.exec(lines.shift())?.[1]);
  assert.ok(Number.isSafeInteger(count), `Missing or malformed frozen heading for ${revision}`);

  const separator = lines.indexOf('Run and reported, but never scored:');
  assert.ok(separator !== -1, `Missing frozen inventory separator for ${revision}`);
  const inventory = new Map();
  let role;
  for (const line of lines.slice(0, separator)) {
    if (line === '') continue;
    const nextRole = roles.find((name) => line === `${name[0].toUpperCase()}${name.slice(1)} scenarios (test against a ${name}):`);
    if (nextRole) {
      assert.ok(!inventory.has(nextRole), `Repeated ${nextRole} inventory for ${revision}`);
      role = nextRole;
      inventory.set(role, new Set());
      continue;
    }
    const name = /^  - ([a-z0-9_-]+(?:\/[a-z0-9_-]+)*)$/.exec(line)?.[1];
    assert.ok(role && name && !inventory.get(role).has(name), `Malformed or duplicate inventory line for ${revision}: ${line}`);
    inventory.get(role).add(name);
  }
  assert.ok(roles.every((name) => inventory.get(name)?.size > 0), `Missing role inventory for ${revision}`);
  const cells = [...inventory].flatMap(([role, scenarios]) =>
    [...scenarios].map((scenario) => ({ revision, role, scenario })));
  assert.equal(cells.length, count, `Frozen inventory count mismatch for ${revision}`);
  return cells;
}

const scopeKey = ({ revision, role, scenario }) => JSON.stringify([revision, role, scenario]);
const profileKey = ({ role, codec, profile }) => JSON.stringify([role, codec, profile]);

function declarations(items, scope, label, validate) {
  assert.ok(Array.isArray(items), `${label} must be an array`);
  const keyed = new Map();
  for (const item of items) {
    assert.ok(record(item), `${label} declaration must be an object`);
    const key = scopeKey(item);
    assert.ok(scope.has(key) && !keyed.has(key), `Duplicate or unplanned ${label} declaration: ${key}`);
    validate(item);
    keyed.set(key, item);
  }
  return keyed;
}

function validateOracle(oracle) {
  assert.ok(Array.isArray(oracle.expectedChecks) &&
    oracle.expectedChecks.every((check) => record(check) && nonempty(check.id) && nonempty(check.name)),
  'Oracle expectedChecks must contain ID and name variants');
  if (oracle.allowedSkips !== undefined) {
    assert.ok(Array.isArray(oracle.allowedSkips) &&
      oracle.allowedSkips.every((check) => record(check) && nonempty(check.id) && nonempty(check.name) && nonempty(check.reason)),
    'Oracle allowedSkips must contain ID, name, and reason variants');
  }
}

async function readArtifact(sourceDirectory, receipt, label) {
  assert.ok(record(receipt) && nonempty(receipt.path) && typeof receipt.sha256 === 'string' &&
    /^[0-9a-f]{64}$/.test(receipt.sha256), `Invalid ${label} receipt`);
  const path = await realpath(resolve(sourceDirectory, receipt.path));
  assert.ok((await stat(path)).isFile(), `${label} must be a regular file`);
  const bytes = await readFile(path);
  assert.equal(digest(bytes), receipt.sha256, `${label} SHA-256 mismatch`);
  return { path, bytes };
}

async function prepare(receiptPath, output) {
  const receipt = parseJSON(await readFile(receiptPath));
  assert.ok(record(receipt) && typeof receipt.commit === 'string' && /^[0-9a-f]{40}$/.test(receipt.commit), 'Invalid receipt commit');
  assert.ok(record(receipt.environment) &&
    ['os', 'osVersion', 'arch', 'swift', 'node'].every((field) => nonempty(receipt.environment[field])),
  'Invalid environment receipt');
  assert.ok(record(receipt.runner) && nonempty(receipt.runner.name) && nonempty(receipt.runner.version), 'Invalid runner receipt');
  assert.ok(Array.isArray(receipt.fixtures), 'Fixture receipts must be an array');
  const timeoutMs = receipt.timeoutMs === undefined ? 30_000 : receipt.timeoutMs;
  const jobs = receipt.jobs === undefined ? 4 : receipt.jobs;
  assert.ok(Number.isSafeInteger(timeoutMs) && timeoutMs > 0 && timeoutMs <= 2_147_473_647, 'Invalid timeoutMs');
  assert.ok(Number.isSafeInteger(jobs) && jobs > 0, 'Invalid jobs');

  const sourceDirectory = dirname(receiptPath);
  const runnerArtifact = await readArtifact(sourceDirectory, receipt.runner, 'Runner');
  const runner = { ...receipt.runner, path: 'artifacts/runner.js' };
  assert.ok(Array.isArray(runner.frozenInventories) && runner.frozenInventories.length === revisions.length,
    'Runner must pin both frozen inventory digests');
  const inventoryHashes = new Map();
  for (const pin of runner.frozenInventories) {
    assert.ok(record(pin) && revisions.includes(pin.revision) && !inventoryHashes.has(pin.revision)
      && typeof pin.sha256 === 'string' && /^[0-9a-f]{64}$/.test(pin.sha256), 'Invalid frozen inventory pin');
    inventoryHashes.set(pin.revision, pin.sha256);
  }
  const fixtures = [];
  const profiles = new Map();
  const ids = new Set();

  await mkdir(output);
  await mkdir(join(output, 'artifacts'));
  await mkdir(join(output, 'inventory'));
  await writeFile(join(output, runner.path), runnerArtifact.bytes, { flag: 'wx' });
  for (const [index, fixture] of receipt.fixtures.entries()) {
    assert.ok(record(fixture) && nonempty(fixture.id) && !ids.has(fixture.id), 'Invalid or duplicate fixture ID');
    assert.ok(roles.includes(fixture.role) && codecs.includes(fixture.codec) &&
      (fixture.profile === 'ordinary' || fixture.profile === 'oauth'), `Invalid fixture profile for ${fixture.id}`);
    assert.equal(fixture.commit, receipt.commit, `Fixture commit mismatch for ${fixture.id}`);
    const key = profileKey(fixture);
    assert.ok(!profiles.has(key), `Duplicate fixture profile ${key}`);
    const { path, bytes } = await readArtifact(sourceDirectory, fixture, `Fixture ${fixture.id}`);
    await access(path, constants.X_OK);
    const archived = { ...fixture, path: `artifacts/fixture-${index}` };
    await writeFile(join(output, archived.path), bytes, { mode: (await stat(path)).mode & 0o777, flag: 'wx' });
    fixtures.push(archived);
    profiles.set(key, archived);
    ids.add(fixture.id);
  }
  for (const role of roles) {
    for (const codec of codecs) {
      assert.ok(profiles.has(profileKey({ role, codec, profile: 'ordinary' })), `Missing ordinary fixture for ${role}/${codec}`);
    }
  }

  // The stock entrypoint expects its package dependencies and data beside it.
  // Archive its bytes and verify that the original entrypoint remains sealed.
  const runnerPath = runnerArtifact.path;
  async function checkRunnerHash() {
    assert.equal(digest(await readFile(runnerPath)), runner.sha256, 'Runner changed during matrix execution');
  }
  const inventoryDirectory = join(output, 'inventory');
  const version = await runNode([runnerPath, '--version'], inventoryDirectory, 'version', 15_000);
  assert.ok(!version.timedOut && version.exitCode === 0, 'Stock runner --version failed or timed out');
  assert.equal((await readFile(join(inventoryDirectory, 'version.stdout'), 'utf8')).trim(), runner.version, 'Stock runner version mismatch');
  const inventory = [];
  await save(join(inventoryDirectory, 'pins.json'), runner.frozenInventories);
  for (const revision of revisions) {
    const env = { ...processEnvironment(), NO_COLOR: '1' };
    const result = await runNode([runnerPath, 'list', '--requirements', revision], inventoryDirectory, revision, 15_000, env);
    assert.ok(!result.timedOut && result.exitCode === 0, `Stock inventory failed or timed out for ${revision}`);
    const stdout = await readFile(join(inventoryDirectory, `${revision}.stdout`));
    assert.equal(digest(stdout), inventoryHashes.get(revision), `Frozen inventory SHA-256 mismatch for ${revision}`);
    inventory.push(...parseInventory(stdout.toString('utf8'), revision));
  }
  await checkRunnerHash();

  const scope = new Set(inventory.map(scopeKey));
  const oracles = declarations(receipt.oracles === undefined ? [] : receipt.oracles, scope, 'oracle', validateOracle);
  const gaps = declarations(receipt.fixtureGaps === undefined ? [] : receipt.fixtureGaps, scope, 'fixture gap',
    (gap) => assert.ok(nonempty(gap.reason), 'Fixture gap must include a reason'));
  const matrix = inventory.flatMap((scenario) => codecs.map((codec) => {
    const { role } = scenario;
    const key = scopeKey(scenario);
    const profile = role === 'client' && scenario.scenario === oauthScenario ? 'oauth' : 'ordinary';
    const fixture = profiles.get(profileKey({ role, codec, profile }));
    assert.ok(fixture, `Missing ${profile} fixture for ${role}/${codec}`);
    const wireRequired = !(role === 'server' && scenario.scenario === dnsScenario);
    const { expectedChecks = [], allowedSkips } = oracles.get(key) ?? {};
    return {
      ...scenario, codec, fixture: fixture.id, required: true, wireRequired,
      ...(wireRequired ? {} : { wireReason: 'Direct DNS-rebinding transport probe may never negotiate MCP' }),
      expectedChecks, ...(allowedSkips === undefined ? {} : { allowedSkips }),
    };
  }));
  return { commit: receipt.commit, environment: receipt.environment, runner, runnerPath, fixtures, jobs, timeoutMs, matrix, gaps, checkRunnerHash };
}

async function reservePort() {
  const listener = createServer();
  await new Promise((ready, reject) => {
    listener.once('error', reject);
    listener.listen(0, '127.0.0.1', ready);
  });
  const { port } = listener.address();
  await new Promise((done) => listener.close(done));
  return port;
}

async function announce(fixture, milliseconds) {
  const stream = fixture.child.stdout;
  let firstLine = '';
  let timer;
  let receive;
  try {
    const announced = new Promise((done) => {
      receive = (chunk) => {
        firstLine += chunk;
        const end = firstLine.indexOf('\n');
        if (end !== -1) done(firstLine.slice(0, end).replace(/\r$/, ''));
        else if (firstLine.length > 4096) done('');
      };
      stream.on('data', receive);
    });
    const line = await Promise.race([
      announced, fixture.closed.then(() => ''),
      new Promise((done) => { timer = setTimeout(() => done(''), milliseconds); }),
    ]);
    assert.match(line, /^http:\/\/(?:[0-9.]+|\[[a-f0-9:]+\]):[1-9][0-9]{0,4}\/[!-~]*$/i,
      'Fixture must announce a numeric HTTP loopback endpoint on its first stdout line');
    const endpoint = new URL(line);
    const host = endpoint.hostname;
    assert.ok((isIP(host) === 4 && host.startsWith('127.')) || host === '[::1]', 'Fixture announced a non-loopback address');
    assert.ok(!endpoint.hash && !endpoint.username && !endpoint.password, 'Malformed fixture endpoint');
    return endpoint;
  } finally {
    clearTimeout(timer);
    stream.off('data', receive);
  }
}

async function runServer(cell, binary, settings, directory, args, receipts) {
  const direct = !cell.wireRequired;
  const env = processEnvironment();
  let runnerResult;
  let fixtureResult;
  let issue;
  for (let attempt = 1; attempt <= (direct ? 3 : 1); ++attempt) {
    const expectedPort = direct ? await reservePort() : null;
    if (direct) env.LIMB_CONFORMANCE_PORT = String(expectedPort);
    const prefix = attempt === 1 ? 'fixture' : `fixture-retry-${attempt}`;
    const fixture = start(binary, [cell.revision], {
      cwd: directory, env, keepInput: true, stderr: join(directory, `${prefix}.stderr`),
    });
    const log = createWriteStream(join(directory, `${prefix}.stdout`), { flags: 'wx' });
    let logError;
    const logClosed = new Promise((ready) => {
      log.once('close', ready);
      log.on('error', (error) => {
        logError = `Could not preserve fixture stdout: ${error.message}`;
        fixture.child.stdout.resume();
      });
    });
    fixture.child.stdout.pipe(log);
    let relay;
    let racingPort = false;
    issue = undefined;
    try {
      const backend = await announce(fixture, 10_000);
      if (direct) assert.equal(Number(backend.port || 80), expectedPort, 'Fixture did not bind the selected DNS probe port');
      else relay = await serverObserver(backend, receipts);
      args.push('--url', relay?.url ?? backend.href);
      await save(join(directory, 'command.json'), { command: node, args, fixture: binary });
      runnerResult = await runNode(args, directory, 'runner', settings.timeoutMs + 10_000, env);
      if (fixture.child.exitCode !== null || fixture.child.signalCode !== null || fixture.result.error) {
        issue = 'Server fixture exited before runner teardown';
      }
    } catch (error) {
      issue = error.message;
    } finally {
      try {
        if (relay) await relay.close();
      } finally {
        fixture.child.stdin.end();
        fixtureResult = await finish(fixture, 2_000);
        await logClosed;
        if (logError) {
          fixtureResult.stdoutError = logError;
          issue = issue ? `${issue}. ${logError}` : logError;
        }
        await save(join(directory, `${prefix}-process.json`), fixtureResult);
      }
    }
    if (direct && !logError && !runnerResult && fixtureResult.exitCode !== 0) {
      const log = await readFile(join(directory, `${prefix}.stderr`), 'utf8');
      racingPort = /EADDRINUSE|address already in use/i.test(log);
    }
    if (!racingPort) break;
  }
  return { runnerResult, fixtureResult, issue };
}

async function readIfPresent(path) {
  try {
    return await readFile(path);
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
    return null;
  }
}

async function runClient(cell, binary, settings, directory, args) {
  await symlink(binary, join(directory, 'fixture'));
  await symlink(node, join(directory, 'node'));
  await symlink(clientWrapper, join(directory, 'client.mjs'));
  args.push('--command', `./node ./client.mjs ${cell.revision}`);
  await save(join(directory, 'command.json'), { command: node, args, fixture: binary });
  const env = { ...processEnvironment(), MCP_CONFORMANCE_PROTOCOL_VERSION: cell.revision };
  const runnerResult = await runNode(args, directory, 'runner', settings.timeoutMs + 10_000, env);
  const processReceipt = await readIfPresent(join(directory, 'fixture-process.json'));
  if (!processReceipt) return { runnerResult, issue: 'Client fixture did not record process completion' };
  const { code, signal, issue } = parseJSON(processReceipt);
  return { runnerResult, fixtureResult: { exitCode: code, signal }, issue };
}

async function stockChecks(directory, output) {
  const found = [];
  async function walk(path) {
    for (const entry of await readdir(path, { withFileTypes: true })) {
      const child = join(path, entry.name);
      assert.ok(!entry.isSymbolicLink(), `Unexpected symlink in stock evidence: ${child}`);
      if (entry.isDirectory()) await walk(child);
      else if (entry.name === 'checks.json') {
        assert.ok(entry.isFile(), `Stock checks must be a regular file: ${child}`);
        found.push(child);
      }
    }
  }
  await walk(directory);
  assert.ok(found.length <= 1, `Expected at most one stock checks.json beneath ${directory}`);
  if (!found.length) return { checks: null, counts: null };
  const [path] = found;
  const bytes = await readFile(path);
  const values = parseJSON(bytes);
  assert.ok(Array.isArray(values), `Stock checks must be an array: ${path}`);
  const counts = Object.fromEntries(statusNames.map((name) => [name, 0]));
  for (const value of values) {
    assert.ok(record(value) && nonempty(value.id) && nonempty(value.name) && statusNames.includes(value.status), `Malformed stock check in ${path}`);
    ++counts[value.status];
  }
  return { checks: { path: relative(output, path), sha256: digest(bytes) }, counts, path };
}

async function runCell(cell, index, settings, output, fixtures) {
  const directory = join(output, 'cells', String(index + 1).padStart(4, '0'));
  await mkdir(directory);
  await mkdir(join(directory, 'stock'));
  await save(join(directory, 'plan.json'), cell);

  const fixture = fixtures.get(cell.fixture);
  const binary = join(output, fixture.path);
  const args = [
    settings.runnerPath, cell.role, '--scenario', cell.scenario, '--spec-version', cell.revision,
    '--output-dir', 'stock', '--timeout', String(settings.timeoutMs),
  ];
  const receipts = [];
  const { runnerResult, fixtureResult, issue } = cell.role === 'server'
    ? await runServer(cell, binary, settings, directory, args, receipts)
    : await runClient(cell, binary, settings, directory, args);
  const { checks, counts, path } = await stockChecks(join(directory, 'stock'), output);
  if (cell.role === 'client') {
    const raw = await readIfPresent(join(directory, 'fixture.stdout'));
    const stock = path ? await readIfPresent(join(dirname(path), 'stdout.txt')) : null;
    if (raw) clientReceipts(raw.toString('utf8'), cell, receipts, 'fixture stdout limb-client-negotiation');
    if (stock) clientReceipts(stock.toString('utf8'), cell, receipts, 'stock stdout.txt limb-client-negotiation');
  }
  const { wireRevision, wireSource, issue: wireIssue } = summarizeWire(receipts);
  await save(join(directory, 'wire.json'), { receipts, wireRevision, wireSource, issue: wireIssue });

  const fixtureFailed = Boolean(issue || fixtureResult?.error || fixtureResult?.timedOut ||
    (fixtureResult && (fixtureResult.signal || fixtureResult.exitCode !== 0)));
  const runnerFailed = Boolean(runnerResult && (runnerResult.error || runnerResult.signal || runnerResult.timedOut || runnerResult.exitCode !== 0));
  const execution = runnerFailed ? runnerResult : fixtureFailed ? fixtureResult : runnerResult;
  const signal = execution?.signal ?? null;
  const exitCode = signal ? null : Number.isInteger(execution?.exitCode) && execution.exitCode >= 0
    ? ((fixtureFailed || execution.timedOut) && execution.exitCode === 0 ? null : execution.exitCode)
    : null;
  const gap = settings.gaps.get(scopeKey(cell));
  const failedAttempt = fixtureFailed || runnerFailed || counts?.FAILURE > 0;
  const unavailable = Boolean(gap && receipts.length === 0 && failedAttempt);
  const { revision, role, codec, scenario } = cell;
  const observation = {
    revision, role, codec, scenario, commit: settings.commit, runnerSha256: settings.runner.sha256,
    fixtureSha256: fixture.sha256, disposition: unavailable ? 'unsupported_fixture' : 'executed',
    exitCode, signal, wireRevision, wireSource, checks,
    ...(unavailable ? { reason: gap.reason } : {}),
  };
  const stockPassed = !runnerFailed && runnerResult?.exitCode === 0 && counts?.SUCCESS > 0 && counts.FAILURE === 0 && counts.WARNING === 0;
  const stockResult = {
    revision, role, codec, scenario, exitCode: runnerResult?.exitCode ?? null, signal: runnerResult?.signal ?? null,
    fixtureFailed, counts, stockPassed: Boolean(stockPassed),
    issue: [issue, runnerResult?.timedOut ? 'Stock runner watchdog expired' : undefined].filter(Boolean).join('. ') || undefined,
  };
  await save(join(directory, 'stock-result.json'), stockResult);
  await save(join(directory, 'observation.json'), observation);
  return { observation, stockResult };
}

async function main() {
  const [receipt, directory, ...extra] = process.argv.slice(2);
  assert.ok(receipt && directory && !extra.length, 'Usage: required-matrix.mjs RECEIPT.json NEW-DIRECTORY');
  const output = resolve(directory);
  const settings = await prepare(resolve(receipt), output);
  await save(join(output, 'matrix-plan.json'), settings.matrix);
  await mkdir(join(output, 'cells'));
  const fixtures = new Map(settings.fixtures.map((fixture) => [fixture.id, fixture]));
  const results = [];
  const errors = [];
  let nextCell = 0;
  async function worker() {
    while (!stopping && nextCell < settings.matrix.length) {
      const index = nextCell++;
      const cell = settings.matrix[index];
      try {
        results[index] = await runCell(cell, index, settings, output, fixtures);
      } catch (error) {
        errors.push(`${cell.revision}/${cell.role}/${cell.codec}/${cell.scenario}: ${error.message}`);
      }
    }
  }
  const concurrency = Math.min(settings.jobs, settings.matrix.length, 32);
  await Promise.all(Array.from({ length: concurrency }, worker));
  assert.ok(!stopping, 'Matrix execution interrupted');
  await settings.checkRunnerHash();
  if (errors.length) throw new Error(errors.join('\n'));

  const { commit, environment, runner, matrix } = settings;
  const observations = results.map((result) => result.observation);
  const stock = results.map((result) => result.stockResult);
  const runnerPassed = stock.filter((result) => result.stockPassed).length;
  const passed = stock.filter((result) => result.stockPassed && !result.fixtureFailed).length;
  await save(join(output, 'stock-metrics.json'), { cells: stock.length, runnerPassed, passed, results: stock });
  const manifest = join(output, 'manifest.json');
  const outputReport = join(output, 'report.json');
  await save(manifest, { schemaVersion: 1, commit, environment, runner, fixtures: settings.fixtures, matrix, observations });

  const reportResult = await runNode([reporter, manifest, outputReport], output, 'reporter', 30_000);
  assert.ok(!reportResult.timedOut && [0, 1, 2].includes(reportResult.exitCode), 'Release reporter timed out or did not return a Q04 exit code');
  if (reportResult.exitCode === 2) process.stderr.write(await readFile(join(output, 'reporter.stderr')));
  process.exitCode = reportResult.exitCode;
}

for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, () => {
    stopping = true;
    for (const child of active) killGroup(child.pid);
  });
}

try {
  await main();
} catch (error) {
  console.error(error.message);
  process.exitCode = 2;
}
