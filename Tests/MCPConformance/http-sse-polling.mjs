// Run the stock MCP conformance scenario against both sealed fixture builds.
// Usage: node http-sse-polling.mjs RUNNER DEFAULT_FIXTURE FOUNDATION_FIXTURE NEW_REPORT_DIR
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdir, readdir, readFile, writeFile } from 'node:fs/promises';
import { createServer, request } from 'node:http';
import { join, resolve } from 'node:path';
import { createInterface } from 'node:readline';

const runnerVersion = '0.2.0-alpha.12';
const revision = '2025-11-25';
const scenario = 'server-sse-polling';
const successText = 'Reconnection test completed successfully';
const loopback = '127.0.0.1';
const requiredChecks = [
  'server-sse-priming-event',
  'server-sse-retry-field',
  'server-sse-disconnect-resume',
];

function launch(command, args, env = process.env) {
  const child = spawn(command, args, { env });
  const result = { command, args, stdout: '', stderr: '' };
  child.stdout.setEncoding('utf8').on('data', (data) => { result.stdout += data; });
  child.stderr.setEncoding('utf8').on('data', (data) => { result.stderr += data; });
  child.on('error', (error) => { result.spawnError = error.message; });
  child.stdin.on('error', (error) => { result.stdinError = error.message; });
  const closed = new Promise((done) => child.once('close', (code, signal) => {
    Object.assign(result, { code, signal });
    done(result);
  }));
  return { child, result, closed };
}

async function within(promise, milliseconds, operation) {
  let timer;
  try {
    return await Promise.race([promise, new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(`Timed out waiting for ${operation}`)), milliseconds);
    })]);
  } finally {
    clearTimeout(timer);
  }
}

async function stop(process) {
  if (!process) return;
  if (!process.child.stdin.writableEnded) process.child.stdin.end();
  try {
    await within(process.closed, 1000, 'child shutdown');
  } catch {
    process.child.kill('SIGKILL');
    await process.closed;
  }
}

async function endpoint(fixture) {
  const lines = createInterface({ input: fixture.child.stdout });
  try {
    return await within(new Promise((done, reject) => {
      lines.on('line', (line) => {
        if (/^http:\/\/127\.0\.0\.1:\d+\/mcp$/.test(line)) done(new URL(line));
      });
      fixture.closed.then(() => reject(new Error('Fixture exited before announcing its MCP endpoint')));
    }), 5000, 'fixture endpoint');
  } finally {
    lines.close();
    fixture.child.stdout.resume();
  }
}

function endToEnd(headers) {
  const connectionTokens = (headers.connection ?? '').toLowerCase().split(',').map((x) => x.trim());
  const hopByHop = new Set([
    'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization',
    'te', 'trailer', 'transfer-encoding', 'upgrade', ...connectionTokens,
  ]);
  return Object.fromEntries(Object.entries(headers).filter(([name]) => !hopByHop.has(name)));
}

function isSSE(response) {
  return response.statusCode === 200 &&
    /^text\/event-stream(?:\s*;|$)/i.test(response.headers['content-type'] ?? '');
}

function requestContext(headers) {
  return {
    session: headers['mcp-session-id'],
    revision: headers['mcp-protocol-version'],
    cursor: headers['last-event-id'],
  };
}

// Map SSE fields while retaining the original bytes for forwarding. An SSE data
// field can have a single optional space after the colon.
function firstEvent(bytes) {
  const wire = bytes.toString('latin1');
  const separator = /\r?\n\r?\n/g;
  let start = 0;
  for (const match of wire.matchAll(separator)) {
    const fields = new Map();
    for (const line of bytes.subarray(start, match.index).toString('utf8').split(/\r?\n/)) {
      const field = /^(data|id|retry)(?:: ?(.*))?$/.exec(line);
      if (!field) continue;
      const values = fields.get(field[1]) ?? [];
      values.push(field[2] ?? '');
      fields.set(field[1], values);
    }
    const end = match.index + match[0].length;
    if (fields.has('data')) return { end, fields };
    start = end;
  }
}

function relayPost(upstream, outgoing, call) {
  let buffered = Buffer.alloc(0);
  function onData(chunk) {
    if (call.cut) return;
    buffered = Buffer.concat([buffered, chunk]);
    const event = firstEvent(buffered);
    if (!event) return;
    const { end, fields } = event;
    const id = fields.get('id')?.at(-1);
    const retry = fields.get('retry')?.filter((value) => /^\d+$/.test(value)).at(-1);
    const data = fields.get('data').join('\n');
    if (data === '' && id && !id.includes('\0') && retry !== undefined) {
      call.cut = { cursor: id, retry: Number(retry), wire: buffered.subarray(0, end).toString('utf8') };
      // Only the downstream HTTP framing ends normally. The backend observes
      // a lost connection, and the stock runner observes EOF after the priming event.
      outgoing.end(buffered.subarray(0, end));
      upstream.destroy();
    } else {
      call.firstEvent = buffered.subarray(0, end).toString('utf8');
      upstream.removeListener('data', onData);
      outgoing.write(buffered);
      buffered = Buffer.alloc(0);
      upstream.pipe(outgoing);
    }
  }
  upstream.on('data', onData);
  upstream.once('end', () => {
    if (!call.firstEvent && !outgoing.writableEnded) outgoing.end(buffered);
  });
}

function relay(backend, fixture, trace) {
  return createServer(async (incoming, outgoing) => {
    try {
      if (incoming.url !== '/mcp') {
        outgoing.writeHead(404).end();
        return;
      }
      const body = [];
      for await (const chunk of incoming) body.push(chunk);
      const bytes = Buffer.concat(body);
      let rpc;
      if (incoming.method === 'POST' && bytes.length) rpc = JSON.parse(bytes.toString('utf8'));
      const targeted = rpc?.method === 'tools/call' && rpc.params?.name === 'test_reconnection';
      const context = requestContext(incoming.headers);
      let call;
      if (targeted) {
        call = { request: rpc, context };
        trace.posts.push(call);
      }
      let reconnect;
      if (incoming.method === 'GET' && context.cursor !== undefined) {
        reconnect = { context };
        trace.reconnects.push(reconnect);
      }
      const headers = endToEnd(incoming.headers);
      headers.host = backend.host;
      if (bytes.length) headers['content-length'] = bytes.length;
      const forward = request(backend, {
        method: incoming.method, headers, agent: false,
      }, (upstream) => {
        const responseHeaders = endToEnd(upstream.headers);
        if (call) call.response = { status: upstream.statusCode, headers: { ...responseHeaders } };
        if (reconnect) reconnect.response = { status: upstream.statusCode, headers: responseHeaders };
        const cut = call && isSSE(upstream);
        if (cut) delete responseHeaders['content-length'];
        outgoing.writeHead(upstream.statusCode, responseHeaders);
        upstream.on('error', (error) => {
          if (!call?.cut && !outgoing.destroyed) outgoing.destroy(error);
        });
        if (cut) {
          relayPost(upstream, outgoing, call);
          return;
        }
        upstream.pipe(outgoing);
        const original = trace.posts[0];
        if (reconnect && trace.reconnects.length === 1 && original?.cut && isSSE(upstream) &&
            context.cursor === original.cut.cursor && context.session &&
            context.session === original.context.session &&
            context.revision === revision && context.revision === original.context.revision) {
          reconnect.released = true;
          fixture.child.stdin.write('finish-reconnection\n');
        }
      });
      outgoing.once('close', () => forward.destroy());
      forward.on('error', (error) => {
        if (outgoing.destroyed || call?.cut) return;
        trace.errors.push(error.message);
        outgoing.destroy(error);
      });
      forward.end(bytes);
    } catch (error) {
      trace.errors.push(error.message);
      outgoing.destroy(error);
    }
  });
}

async function readChecks(directory) {
  const reports = (await readdir(directory)).filter((name) => name.startsWith(`server-${scenario}-`));
  assert.equal(reports.length, 1, 'Expected one raw stock runner report');
  return JSON.parse(await readFile(join(directory, reports[0], 'checks.json'), 'utf8'));
}

function validate(checks, trace) {
  const required = requiredChecks.map((id) => {
    const matches = checks.filter((check) => check.id === id);
    return matches.length === 1 ? matches[0] : { id, status: `count=${matches.length}` };
  });
  const failures = required.filter(({ status }) => status !== 'SUCCESS').map(({ id, status }) => `${id}=${status}`);
  assert.ok(!failures.length, `Stock scenario checks did not succeed: ${failures.join(', ')}`);
  assert.ok(!checks.some(({ status }) => ['FAILURE', 'WARNING'].includes(status)),
    'Stock runner reported a warning or failure');
  assert.deepEqual(trace.errors, []);
  const [post] = trace.posts;
  assert.equal(trace.posts.length, 1, 'Expected exactly one tool POST');
  assert.equal(post.request.id, 1);
  assert.equal(post.context.revision, revision);
  assert.ok(post.cut, 'No genuine empty data/ID/retry event was forwarded before cutting the POST');
  assert.equal(trace.reconnects.length, 1, 'Expected exactly one cursor-bearing GET');
  const [reconnect] = trace.reconnects;
  assert.ok(reconnect?.released, 'No GET with the exact cursor, session and revision was accepted as SSE');
  const closed = checks.find((check) => check.id === 'stream-closed')?.details;
  assert.equal(closed?.eventCount, 1);
  assert.equal(closed?.lastEventId, post.cut.cursor);
  assert.equal(closed?.receivedToolResponse, false);
  const priming = required[0].details;
  assert.equal(priming.primingEventIsFirst, true);
  assert.equal(priming.lastEventId, post.cut.cursor);
  const retry = required[1].details;
  assert.equal(retry.retryValue, post.cut.retry);
  const resumed = required[2].details;
  assert.equal(resumed.lastEventIdUsed, post.cut.cursor);
  assert.equal(resumed.receivedToolResponse, true);
  const terminalEvent = checks.filter((check) => check.description?.startsWith('Received SSE event on GET reconnection stream'))
    .map(({ details }) => {
      try {
        return { cursor: details.eventId, message: JSON.parse(details.data) };
      } catch {
        return undefined;
      }
    }).find((event) => event?.message?.id === 1);
  const terminal = terminalEvent?.message;
  assert.equal(terminal?.jsonrpc, '2.0', 'Expected a JSON-RPC 2.0 terminal response with ID 1 on GET');
  assert.equal(terminal.error, undefined);
  assert.ok(terminal.result?.isError === undefined || terminal.result.isError === false);
  assert.deepEqual(terminal.result?.content, [{ type: 'text', text: successText }]);
  assert.ok(terminalEvent.cursor && terminalEvent.cursor !== post.cut.cursor,
    'Expected a new SSE event ID for the terminal result');
}

async function runCell(runnerPath, fixturePath, directory) {
  await mkdir(directory);
  const trace = { posts: [], reconnects: [], errors: [] };
  const fixture = launch(fixturePath, [revision], { ...process.env, LIMB_CONFORMANCE_SSE_POLLING: '1' });
  let server;
  let runner;
  try {
    const backend = await endpoint(fixture);
    trace.backend = backend.href;
    server = relay(backend, fixture, trace);
    await new Promise((done, reject) => {
      server.once('error', reject);
      server.listen(0, loopback, done);
    });
    trace.relay = `http://${loopback}:${server.address().port}/mcp`;
    runner = launch(process.execPath, [
      runnerPath, 'server', '--url', trace.relay, '--scenario', scenario,
      '--spec-version', revision, '--output-dir', directory,
    ]);
    runner.child.stdin.end();
    const result = await within(runner.closed, 30000, 'stock runner');
    assert.equal(result.code, 0, result.spawnError ?? result.stderr);
    validate(await readChecks(directory), trace);
    await stop(fixture);
    assert.equal(fixture.result.code, 0, `Fixture failed to exit cleanly on stdin EOF: ${fixture.result.stderr}`);
  } catch (error) {
    trace.failure = error.message;
    throw error;
  } finally {
    if (server) {
      server.close();
      server.closeAllConnections();
    }
    await Promise.all([stop(runner), stop(fixture)]);
    await writeFile(join(directory, 'relay.json'), JSON.stringify(trace, null, 2) + '\n');
    await writeFile(join(directory, 'processes.json'), JSON.stringify({
      runner: runner?.result, fixture: fixture.result,
    }, null, 2) + '\n');
  }
}

const args = process.argv.slice(2);
assert.equal(args.length, 4, 'Usage: node http-sse-polling.mjs RUNNER DEFAULT_FIXTURE FOUNDATION_FIXTURE NEW_REPORT_DIR');
const [runner, defaultFixture, foundationFixture, report] = args.map((arg) => resolve(arg));
await mkdir(report);
const version = launch(process.execPath, [runner, '--version']);
try {
  version.child.stdin.end();
  await within(version.closed, 5000, 'stock runner version');
  assert.equal(version.result.code, 0, version.result.stderr);
  assert.equal(version.result.stdout.trim(), runnerVersion, 'Unexpected stock conformance runner version');
} finally {
  await stop(version);
  await writeFile(join(report, 'runner-version.json'), JSON.stringify(version.result, null, 2) + '\n');
}
for (const [codec, fixture] of [['default', defaultFixture], ['FoundationJSON', foundationFixture]]) {
  try {
    await runCell(runner, fixture, join(report, codec));
    console.log(`${codec}: ${scenario} SUCCESS`);
  } catch (error) {
    console.error(`${codec}: ${error.message}`);
    process.exitCode = 1;
  }
}
