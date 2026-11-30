import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { once } from 'node:events';
import {
  accessSync, constants, copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync,
  realpathSync, rmSync, symlinkSync, writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const source = fileURLToPath(new URL('../../scripts/check.sh', import.meta.url));
const paths = [
  'first path с пробелом.json',
  '$(touch Q11_SENTINEL); * "quote" \x27single\x27',
  '--output-path',
  ' leading and trailing ',
  'with\na newline',
  'another retry.json',
];

const ci = 'scripts/ci.sh';
const inspector = 'scripts/inspector-ci.sh';
const nodeScript = (name) => `Tests/MCPConformance/${name}.mjs`;
const commands = [
  { name: 'ci', delegate: ci, prefix: ['pr'], counts: [0, 1] },
  { name: 'ci-foundation', delegate: ci, prefix: ['pr-foundation'], counts: [0, 1] },
  { name: 'ci-release', delegate: ci, prefix: ['release'], counts: [1] },
  { name: 'inspector', delegate: inspector, counts: [0, 1] },
  { name: 'inspector-release', delegate: inspector, prefix: ['--release'], counts: [2] },
  { name: 'conformance-matrix', delegate: nodeScript('required-matrix'), counts: [2] },
  { name: 'conformance-report', delegate: nodeScript('release-report'), counts: [2] },
  { name: 'conformance-compare', delegate: nodeScript('compare-reports'), counts: [3, 4, 6] },
  { name: 'conformance-http-server', delegate: nodeScript('http-server-profiles'), counts: [4] },
  { name: 'conformance-sse-polling', delegate: nodeScript('http-sse-polling'), counts: [4] },
  { name: 'conformance-oauth', delegate: nodeScript('auth-pre-registration'), counts: [3] },
  { name: 'conformance-oauth-routing', delegate: nodeScript('auth-pre-registration-routing'), counts: [2] },
];

const delegateCode = `
import { readFileSync, rmSync, writeFileSync } from 'node:fs';
const [,, repoRelativeDelegate, ...args] = process.argv;
const details = {
  delegate: repoRelativeDelegate,
  args,
  cwd: process.cwd(),
  marker: process.env.Q11_MARKER,
  pid: process.pid,
};

if (process.env.Q11_RESOURCE) {
  const resource = process.env.Q11_RESOURCE;
  process.on('SIGTERM', () => {
    rmSync(resource);
    process.stderr.write('delegate handled SIGTERM\\n');
    process.exit(78);
  });
  writeFileSync(resource, 'delegate state');
  setInterval(() => {}, 1000);
  console.log(JSON.stringify(details));
} else {
  details.stdin = readFileSync(0, 'utf8');
  console.log(JSON.stringify(details));
  process.stderr.write('delegate diagnostic\\n');
  process.exit(Number(process.env.Q11_EXIT ?? 0));
}
`;

function fixture(t, { withDelegates = false } = {}) {
  const root = mkdtempSync(join(tmpdir(), 'limb-check-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const repo = join(root, 'checkout [synthetic] ü');
  const cwd = join(root, 'outside checkout [caller]');
  const bin = join(root, 'bin');
  const scratch = join(root, 'scratch');
  const entry = join(repo, 'scripts/check.sh');
  for (const dir of [join(repo, 'scripts'), cwd, bin, scratch]) {
    mkdirSync(dir, { recursive: true });
  }
  assert.ok(existsSync(source), 'public dispatcher scripts/check.sh must exist');
  accessSync(source, constants.X_OK);
  copyFileSync(source, entry);

  // Supply common system utilities without exposing Node, Swift or npm to help.
  for (const name of ['bash', 'basename', 'cat', 'dirname', 'env', 'pwd', 'readlink', 'realpath']) {
    const utility = ['/bin', '/usr/bin'].map((dir) => join(dir, name)).find(existsSync);
    if (utility) symlinkSync(utility, join(bin, name));
  }
  if (withDelegates) {
    symlinkSync(process.execPath, join(bin, 'node'));
    mkdirSync(join(repo, 'Tests/MCPConformance'), { recursive: true });
    const recorder = join(repo, 'record.mjs');
    writeFileSync(recorder, delegateCode);
    for (const delegate of new Set(commands.map((command) => command.delegate))) {
      const destination = join(repo, delegate);
      if (delegate.endsWith('.sh')) {
        writeFileSync(destination, `#!/bin/bash
exec node "$(dirname -- "$0")/../record.mjs" '${delegate}' "$@"
`, { mode: 0o755 });
      } else {
        writeFileSync(destination, `
process.argv.splice(2, 0, ${JSON.stringify(delegate)});
await import('../../record.mjs');
`);
      }
    }
  }
  const env = { PATH: bin, TMPDIR: scratch, Q11_MARKER: 'present ü' };
  return { entry, cwd: realpathSync(cwd), scratch, env };
}

function invoke(layout, args, { input = '', env = {}, bash } = {}) {
  const result = spawnSync(bash ?? layout.entry, bash ? [layout.entry, ...args] : args, {
    cwd: layout.cwd,
    env: { ...layout.env, ...env },
    encoding: 'utf8',
    input,
    timeout: 5_000,
  });
  assert.ifError(result.error);
  assert.equal(result.signal, null);
  return result;
}

function assertUsage(result, status) {
  assert.equal(result.status, status, result.stderr);
  const [output, other] = status === 0
    ? [result.stdout, result.stderr]
    : [result.stderr, result.stdout];
  assert.equal(other, '');
  assert.match(output, /usage/i);
  return output;
}

test('global and command help are available without runtimes or delegates', (t) => {
  const layout = fixture(t);
  for (const args of [[], ['-h'], ['--help']]) {
    const help = assertUsage(invoke(layout, args), 0);
    for (const { name } of commands) {
      assert.match(help, new RegExp(`^\\s*(?:\\S*check\\.sh\\s+)?${name}(?=\\s|$)`, 'm'));
    }
  }
  for (const { name } of commands) {
    for (const flag of ['-h', '--help']) {
      const help = assertUsage(invoke(layout, [name, flag]), 0);
      assert.match(help, new RegExp(`\\b${name}(?=\\s|$)`));
      const unrelated = name.startsWith('ci') ? 'inspector-release' : 'ci-release';
      assert.doesNotMatch(help, new RegExp(`\\b${unrelated}(?=\\s|$)`));
    }
  }
});

test('invalid command shape exits 2 before delegate execution', (t) => {
  const layout = fixture(t, { withDelegates: true });
  const invalid = [
    [''], ['conformance'], ['unknown'], ['--help', 'ci'], ['-h', 'ci'],
    ['conformance-http-server', '--headers', ...paths.slice(0, 4)],
    ['conformance-http-server', '--include-headers', ...paths.slice(0, 3)],
    ['conformance-http-server', '--include-headers', ...paths.slice(0, 5)],
    ['conformance-http-server', '--include-headers', ...paths.slice(0, 3), ''],
    ['conformance-compare', ...paths.slice(0, 4), ''],
  ];
  for (const { name, counts } of commands) {
    for (const flag of ['-h', '--help']) invalid.push([name, flag, 'extra']);
    if (counts[0] > 0) invalid.push([name, ...paths.slice(0, counts[0] - 1)]);
    if (name !== 'conformance-compare') invalid.push([name, ...paths.slice(0, counts.at(-1) + 1)]);
    const args = paths.slice(0, Math.max(1, counts[0]));
    for (let i = 0; i < args.length; i += 1) {
      invalid.push([name, ...args.slice(0, i), '', ...args.slice(i + 1)]);
    }
  }
  for (const args of invalid) {
    try {
      assertUsage(invoke(layout, args), 2);
    } catch (error) {
      throw new Error(`Expected stderr usage and exit 2 for ${JSON.stringify(args)}`, { cause: error });
    }
  }
});

test('each command forwards its exact argv and inherits caller context and status', (t) => {
  const layout = fixture(t, { withDelegates: true });
  function assertRoute(name, delegate, prefix, args, status = 37) {
    const input = 'input from caller ü\n';
    const result = invoke(layout, [name, ...args], {
      bash: '/bin/bash',
      input,
      env: { Q11_EXIT: String(status) },
    });
    assert.equal(result.status, status, result.stderr);
    assert.equal(result.stderr, 'delegate diagnostic\n');
    const { pid, ...details } = JSON.parse(result.stdout);
    assert.ok(pid > 0);
    assert.deepEqual(details, {
      delegate, args: [...prefix, ...args], cwd: layout.cwd, marker: 'present ü', stdin: input,
    });
  }

  for (const { name, delegate, prefix = [], counts } of commands) {
    for (const count of counts) {
      assertRoute(name, delegate, prefix, paths.slice(0, count));
    }
  }
  const http = commands.find(({ name }) => name === 'conformance-http-server');
  assertRoute(http.name, http.delegate, [], ['--include-headers', ...paths.slice(0, 4)], 0);
  assertRoute('ci', ci, ['pr'], ['./-h'], 0);
  assertRoute('ci', ci, ['pr'], [' '], 0);
  assertRoute('ci-foundation', ci, ['pr-foundation'], ['--delegate-option']);
  assertRoute('inspector-release', inspector, ['--release'], [paths[0], '--help']);
  assert.deepEqual(readdirSync(layout.cwd), []);
  assert.deepEqual(readdirSync(layout.scratch), []);
});

for (const command of [
  ['ci'],
  ['conformance-oauth-routing', ...paths.slice(0, 2)],
]) {
  test(`${command[0]} receives SIGTERM at the dispatcher's PID and cleans up`, { timeout: 5_000 }, async (t) => {
    const layout = fixture(t, { withDelegates: true });
    const resource = join(layout.scratch, 'delegate resource');
    const child = spawn(layout.entry, command, {
      cwd: layout.cwd,
      env: { ...layout.env, Q11_RESOURCE: resource },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    t.after(() => {
      if (child.exitCode === null && child.signalCode === null) child.kill('SIGKILL');
    });
    const closed = once(child, 'close');
    let stderr = '';
    child.stderr.setEncoding('utf8');
    child.stderr.on('data', (chunk) => { stderr += chunk; });

    let stdout = '';
    child.stdout.setEncoding('utf8');
    for await (const chunk of child.stdout) {
      stdout += chunk;
      if (stdout.includes('\n')) {
        const details = JSON.parse(stdout.trim());
        if (details.pid !== child.pid) {
          process.kill(details.pid, 'SIGTERM');
        }
        assert.equal(details.pid, child.pid);
        assert.deepEqual(readdirSync(layout.scratch), ['delegate resource']);
        assert.ok(child.kill('SIGTERM'));
        break;
      }
    }
    assert.deepEqual(await closed, [78, null], stderr);
    assert.equal(stderr, 'delegate handled SIGTERM\n');
    assert.deepEqual(readdirSync(layout.scratch), []);
  });
}
