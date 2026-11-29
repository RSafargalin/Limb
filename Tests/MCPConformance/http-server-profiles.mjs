import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdir, readdir, readFile, writeFile } from 'node:fs/promises';
import { createServer } from 'node:net';
import { join, resolve } from 'node:path';

const runnerVersion = '0.2.0-alpha.12';
const portVariable = 'LIMB_CONFORMANCE_PORT';
const resourcesRevisions = ['2025-06-18', '2025-11-25'];
const scenarios = [
  {
    name: 'resources-subscribe',
    revisions: resourcesRevisions,
    checks: ['resources-subscribe', 'wire-schema-valid'],
  },
  {
    name: 'resources-unsubscribe',
    revisions: resourcesRevisions,
    checks: ['resources-unsubscribe', 'wire-schema-valid'],
  },
  {
    name: 'dns-rebinding-protection',
    revisions: ['2025-11-25', '2026-07-28'],
    checks: ['localhost-host-rebinding-rejected', 'localhost-host-valid-accepted'],
    fixedPort: true,
  },
];

function start(command, args, env = process.env) {
  const child = spawn(command, args, { env, stdio: ['pipe', 'pipe', 'pipe'] });
  const result = { command, args, stdout: '', stderr: '' };
  child.stdin.on('error', (error) => { result.stdinError = error.message; });
  child.stdout.setEncoding('utf8').on('data', (chunk) => { result.stdout += chunk; });
  child.stderr.setEncoding('utf8').on('data', (chunk) => { result.stderr += chunk; });
  child.once('error', (error) => { result.spawnError = error.message; });
  const closed = new Promise((done) => child.once('close', (code, signal) => {
    Object.assign(result, { code, signal });
    done(result);
  }));
  return { child, result, closed };
}

async function beforeTimeout(promise, milliseconds) {
  let timer;
  try {
    return await Promise.race([promise, new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(`Timed out after ${milliseconds} ms`)), milliseconds);
    })]);
  } finally {
    clearTimeout(timer);
  }
}

async function finish(process, milliseconds) {
  try {
    await beforeTimeout(process.closed, milliseconds);
  } catch (error) {
    process.result.timeout = error.message;
    process.child.kill('SIGKILL');
    await process.closed;
  }
}

async function run(command, args, milliseconds) {
  const process = start(command, args);
  process.child.stdin.end();
  await finish(process, milliseconds);
  return process.result;
}

async function unusedLoopbackPort() {
  const listener = createServer();
  await new Promise((ready, reject) => {
    listener.once('error', reject);
    listener.listen(0, '127.0.0.1', ready);
  });
  const { port } = listener.address();
  await new Promise((closed, reject) => listener.close((error) => error ? reject(error) : closed()));
  return port;
}

async function fixtureURL(fixture) {
  const firstLine = new Promise((ready) => {
    const readLine = () => {
      const end = fixture.result.stdout.indexOf('\n');
      if (end < 0) return;
      fixture.child.stdout.off('data', readLine);
      ready(fixture.result.stdout.slice(0, end).replace(/\r$/, ''));
    };
    fixture.child.stdout.on('data', readLine);
    readLine();
  });
  const line = await beforeTimeout(Promise.race([
    firstLine,
    fixture.closed.then(() => undefined),
  ]), 10_000);
  assert.match(line ?? '', /^http:\/\/127\.0\.0\.1:[1-9]\d{0,4}\/mcp$/,
    'Fixture must announce its IPv4 loopback MCP URL on its first stdout line');
  return { url: line, boundPort: Number(new URL(line).port || 80) };
}

async function startFixture(binary, revision, fixedPort, report) {
  const env = { ...process.env };
  delete env[portVariable];
  for (let attempt = 0; attempt < 3; attempt++) {
    const port = fixedPort ? await unusedLoopbackPort() : undefined;
    if (port !== undefined) env[portVariable] = String(port);
    const fixture = start(binary, [revision], env);
    report.fixtureAttempts.push({ requestedPort: port ?? null, process: fixture.result });
    try {
      const endpoint = await fixtureURL(fixture);
      return { fixture, port, ...endpoint };
    } catch (error) {
      fixture.child.stdin.end();
      await finish(fixture, 5_000);
      const collision = /EADDRINUSE|address already in use/i.test(fixture.result.stderr);
      if (!fixedPort || !collision || attempt === 2) throw error;
    }
  }
}

async function verifyChecks(directory, scenario, result, report) {
  assert.equal(result.timeout, undefined);
  assert.equal(result.spawnError, undefined);
  assert.equal(result.signal, null);
  assert.doesNotMatch(result.stdout, /^SKIPPED:/m);
  const entries = await readdir(directory);
  assert.equal(entries.length, 1, 'Expected one stock runner result directory');
  const checks = JSON.parse(await readFile(join(directory, entries[0], 'checks.json'), 'utf8'));
  report.checks = checks;
  for (const check of checks) {
    assert.equal(check.status, 'SUCCESS', `${check.id}: ${check.errorMessage ?? check.status}`);
    assert.equal(check.errorMessage, undefined, `${check.id} emitted an error message`);
  }
  assert.deepEqual(checks.map((check) => check.id).sort(), [...scenario.checks].sort(),
    'Unexpected stock runner check IDs or count');
  assert.equal(result.code, 0, 'Stock conformance runner exited unsuccessfully');
}

async function verifyCell(codec, binary, revision, scenario, runner, root) {
  const label = `${codec}/${revision}/${scenario.name}`;
  const directory = join(root, label);
  const stockOutput = join(directory, 'stock');
  await mkdir(stockOutput, { recursive: true });
  const report = { codec, revision, scenario: scenario.name, fixtureAttempts: [], errors: [] };
  try {
    const { fixture, url, port, boundPort } = await startFixture(binary, revision, scenario.fixedPort, report);
    report.url = url;
    try {
      report.runner = await run(process.execPath, [
        runner, 'server', '--url', url, '--scenario', scenario.name, '--spec-version', revision,
        '--output-dir', stockOutput,
      ], 40_000);
      await verifyChecks(stockOutput, scenario, report.runner, report);
    } catch (error) {
      report.errors.push(error.message);
    } finally {
      fixture.child.stdin.end();
      await finish(fixture, 5_000);
    }
    if (port !== undefined && boundPort !== port) {
      report.errors.push(`Fixture announced ${url} after requesting port ${port}`);
    }
    if (fixture.result.code !== 0 || fixture.result.signal !== null || fixture.result.timeout) {
      report.errors.push(fixture.result.timeout ?? 'Fixture exited unsuccessfully after stdin EOF');
    }
  } catch (error) {
    report.errors.push(error.message);
  }
  await writeFile(join(directory, 'cell.json'), JSON.stringify(report, null, 2) + '\n');
  if (report.errors.length) {
    console.error(`FAIL ${label}\n  ${report.errors.join('\n  ')}`);
    return false;
  }
  console.log(`PASS ${label}`);
  return true;
}

async function verifyInvalidPort(codec, binary, value, root) {
  const revision = '2025-11-25';
  const fixture = start(binary, [revision], { ...process.env, [portVariable]: value });
  // Keep stdin open so an implementation that ignores the variable cannot exit normally via EOF.
  await finish(fixture, 3_000);
  const { code, signal, stdout, timeout, spawnError } = fixture.result;
  const passed = Number.isInteger(code) && code > 0 && signal === null
    && !stdout.trim() && !timeout && !spawnError;
  const report = { codec, revision, requestedPort: value, passed, process: fixture.result };
  await writeFile(join(root, codec, `invalid-port-${value}.json`), JSON.stringify(report, null, 2) + '\n');
  const label = `${codec}/invalid-port/${value}`;
  if (passed) console.log(`PASS ${label}`);
  else console.error(`FAIL ${label}: expected a nonzero exit without announcing readiness`);
  return passed;
}

const args = process.argv.slice(2).map((argument) => resolve(argument));
assert.equal(args.length, 4,
  'usage: http-server-profiles.mjs <conformance dist/index.js> <default fixture> <FoundationJSON fixture> <new report directory>');
const [runner, defaultFixture, foundationFixture, root] = args;
const version = await run(process.execPath, [runner, '--version'], 5_000);
assert.equal(version.code, 0, version.stderr);
assert.equal(version.stdout.trim(), runnerVersion, 'Unexpected stock conformance runner version');
await mkdir(root);
await writeFile(join(root, 'runner-version.json'), JSON.stringify(version, null, 2) + '\n');

let passed = 0;
let total = 0;
let invalidPortsRejected = 0;
let invalidPortCases = 0;
for (const [codec, binary] of [['default', defaultFixture], ['FoundationJSON', foundationFixture]]) {
  for (const scenario of scenarios) {
    for (const revision of scenario.revisions) {
      total++;
      if (await verifyCell(codec, binary, revision, scenario, runner, root)) passed++;
    }
  }
  for (const value of ['0', '65536', 'abc']) {
    invalidPortCases++;
    if (await verifyInvalidPort(codec, binary, value, root)) invalidPortsRejected++;
  }
}
console.log(`${passed}/${total} stock conformance cells passed, ${invalidPortsRejected}/${invalidPortCases} invalid ports rejected`);
console.log(`Reports in ${root}`);
if (passed !== total || invalidPortsRejected !== invalidPortCases) process.exitCode = 1;
