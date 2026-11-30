// From the repository root, build each codec in its own scratch directory:
//   swift build --scratch-path "$build_dir/default" -Xswiftc -DLIMB_OAUTH_CONFORMANCE \
//     -c release --product LimbHTTPClientConformance
//   swift build --scratch-path "$build_dir/foundation" -Xswiftc -DLIMB_OAUTH_CONFORMANCE \
//     -c release --product LimbHTTPClientConformance --traits FoundationJSON
// Use each build's release/LimbHTTPClientConformance executable. Use distinct
// scratch directories for builds without LIMB_OAUTH_CONFORMANCE as well.
// Run with Node.js 24 and the unmodified runner version pinned below.
// Usage: node Tests/MCPConformance/auth-pre-registration.mjs \
//   /path/to/conformance/dist/index.js /path/to/default/client /path/to/FoundationJSON/client
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { constants, accessSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const scenario = 'auth/pre-registration';
const versions = ['2025-11-25', '2026-07-28'];
const runnerVersion = '0.2.0-alpha.12';
const protocolVersionKey = 'io.modelcontextprotocol/protocolVersion';

function isRequest(check, id, method, path) {
  return check.id === id && check.details?.method === method && check.details.path === path;
}

function responseMessages(check) {
  const { body } = check.details;
  // The stock runner parses JSON bodies and records SSE bodies as raw text.
  if (typeof body !== 'string') return [body];
  const messages = [];
  for (const event of body.split(/\r?\n\r?\n/)) {
    const data = event.split(/\r?\n/)
      .filter((line) => line.startsWith('data:'))
      .map((line) => line.slice(5).replace(/^ /, ''))
      .join('\n');
    if (data) messages.push(JSON.parse(data));
  }
  return messages;
}

function verifyChecks(checks, version) {
  assert.ok(Array.isArray(checks) && checks.length > 0, 'missing conformance checks');
  for (const check of checks) {
    assert.ok(
      ['SUCCESS', 'INFO'].includes(check.status),
      `${check.status} ${check.id}: ${check.description}`,
    );
  }

  let cursor = -1;
  function next(description, matches) {
    cursor = checks.findIndex((check, index) => index > cursor && matches(check));
    assert.notEqual(cursor, -1, `missing or out of order: ${description}`);
    return checks[cursor].details;
  }

  function mcpResponse(method, request, hasResult) {
    next(`successful ${method} response`, (check) =>
      isRequest(check, 'outgoing-response', 'POST', '/mcp') &&
      check.details.mcpMethod === method &&
      check.details.statusCode === 200 &&
      responseMessages(check).some((response) =>
        response?.jsonrpc === '2.0' && response.id === request.id && hasResult(response.result)));
  }

  const challenge = next('MCP 401 Bearer challenge', (check) =>
    isRequest(check, 'outgoing-response', 'POST', '/mcp') &&
    check.details.statusCode === 401 &&
    /^Bearer\b/i.test(check.details.headers?.['www-authenticate']) &&
    check.details.headers['www-authenticate'].includes('resource_metadata='));
  const resourceMetadataURL = challenge.headers['www-authenticate'].match(/resource_metadata="([^"]+)"/)?.[1];
  assert.ok(resourceMetadataURL, 'missing resource metadata URL in Bearer challenge');
  const resource = next('protected resource metadata from the challenge', (check) =>
    check.id === 'prm-pathbased-requested' && check.status === 'SUCCESS' &&
    check.details.path === new URL(resourceMetadataURL).pathname);
  assert.equal(resource.path, '/.well-known/oauth-protected-resource/mcp');

  next('authorization server metadata', (check) =>
    check.id === 'authorization-server-metadata' && check.status === 'SUCCESS');
  const authorization = next('authorization request with preregistered client and PKCE', (check) =>
    check.id === 'authorization-request' && check.status === 'SUCCESS').query;
  assert.equal(authorization.client_id, 'pre-registered-client');
  assert.equal(authorization.response_type, 'code');
  assert.ok(authorization.state, 'authorization request omitted state');
  assert.equal(authorization.code_challenge_method, 'S256');
  assert.equal(authorization.resource, new URL('/mcp', resourceMetadataURL).href);

  const redirect = next('authorization server redirects to the client callback', (check) =>
    isRequest(check, 'outgoing-auth-response', 'GET', '/authorize') &&
    check.details.statusCode === 302);
  const callback = new URL(redirect.headers.location);
  assert.ok(callback.searchParams.get('code'), 'authorization response omitted callback code');
  assert.equal(callback.searchParams.get('state'), authorization.state);
  const redirectURI = new URL(authorization.redirect_uri);
  assert.equal(callback.origin, redirectURI.origin);
  assert.equal(callback.pathname, redirectURI.pathname);

  const token = next('authorization code exchange for that callback', (check) =>
    isRequest(check, 'incoming-auth-request', 'POST', '/token')).body;
  assert.equal(token.grant_type, 'authorization_code');
  assert.equal(token.code, callback.searchParams.get('code'));
  assert.equal(token.redirect_uri, authorization.redirect_uri);
  assert.equal(token.resource, authorization.resource);
  next('PKCE verifier matches authorization challenge', (check) =>
    check.id === 'pkce-verifier-matches-challenge' && check.status === 'SUCCESS');
  next('token endpoint accepted pre-registered credentials', (check) =>
    check.id === 'pre-registration-auth' && check.status === 'SUCCESS' &&
    check.details?.clientId === 'pre-registered-client');
  next('token endpoint issued an access token', (check) =>
    isRequest(check, 'outgoing-auth-response', 'POST', '/token') &&
    check.details.statusCode === 200 && check.details.body?.token_type === 'Bearer' &&
    typeof check.details.body.access_token === 'string' && check.details.body.access_token.length > 0);

  assert.ok(!checks.some((check) => isRequest(check, 'incoming-auth-request', 'POST', '/register')),
    'the client attempted dynamic registration in the pre-registration scenario');

  if (version === '2025-11-25') {
    const initialize = next('stateful initialize request', (check) =>
      isRequest(check, 'incoming-request', 'POST', '/mcp') &&
      check.details.mcpMethod === 'initialize').body;
    assert.equal(initialize.params?.protocolVersion, version);
    mcpResponse('initialize', initialize, (result) => result?.protocolVersion === version);
  } else {
    assert.ok(!checks.some((check) => check.id === 'incoming-request' &&
      ['initialize', 'notifications/initialized'].includes(check.details?.mcpMethod)),
    'the draft client attempted the stateful handshake');
  }

  const call = next('test-tool call', (check) =>
    isRequest(check, 'incoming-request', 'POST', '/mcp') &&
    check.details.mcpMethod === 'tools/call').body;
  assert.equal(call.params?.name, 'test-tool');
  if (version === '2026-07-28') {
    // The stock server returns 400 unless the HTTP header matches this value.
    assert.equal(call.params?._meta?.[protocolVersionKey], version);
  }
  next('MCP server accepted the Bearer token on the tool call', (check) =>
    check.id === 'valid-bearer-token' && check.status === 'SUCCESS');
  mcpResponse('tools/call', call, (result) =>
    result?.isError !== true && result?.content?.some((item) =>
      item.type === 'text' && item.text === 'test'));
}

const [runner, defaultClient, foundationClient, ...extraArgs] = process.argv.slice(2);
assert.ok(runner && defaultClient && foundationClient && extraArgs.length === 0,
  'usage: auth-pre-registration.mjs <stock runner entrypoint> <default client> <FoundationJSON client>');
const runnerPath = resolve(runner);
const clients = [['default', resolve(defaultClient)], ['FoundationJSON', resolve(foundationClient)]];
for (const [, client] of clients) accessSync(client, constants.X_OK);
const versionResult = spawnSync(process.execPath, [runnerPath, '--version'], { encoding: 'utf8' });
assert.ifError(versionResult.error);
assert.equal(versionResult.status, 0, versionResult.stderr);
assert.equal(versionResult.stdout.trim(), runnerVersion, 'unexpected stock conformance runner version');

const output = mkdtempSync(join(tmpdir(), 'limb-auth-pre-registration-'));
console.log(`Stock runner reports: ${output}`);
for (const [codec, client] of clients) {
  for (const version of versions) {
    const label = `${codec} / ${version}`;
    const cell = join(output, `${codec}-${version}`);
    mkdirSync(cell);
    // The stock runner interprets the command as shell words. A relative alias
    // lets it execute client binaries whose actual path contains shell characters.
    symlinkSync(client, join(cell, 'client'));
    const result = spawnSync(process.execPath, [
      runnerPath, 'client', '--command', './client', '--scenario', scenario,
      '--spec-version', version, '--output-dir', 'reports',
    ], { cwd: cell, encoding: 'utf8', timeout: 45_000, maxBuffer: 4 * 1024 * 1024 });
    writeFileSync(join(cell, 'runner.stdout'), result.stdout ?? '');
    writeFileSync(join(cell, 'runner.stderr'), result.stderr ?? '');
    try {
      assert.ifError(result.error);
      assert.ok(!/^SKIPPED:/m.test(result.stdout + result.stderr), 'stock runner skipped the scenario');
      const reportDirectory = join(cell, 'reports', 'auth');
      const reports = readdirSync(reportDirectory).filter((name) => name.startsWith('pre-registration-'));
      assert.equal(reports.length, 1, 'expected one fresh stock runner report');
      verifyChecks(JSON.parse(readFileSync(join(reportDirectory, reports[0], 'checks.json'), 'utf8')), version);
      assert.equal(result.status, 0, `stock runner exited with status ${result.status}`);
      assert.match(result.stderr, /OVERALL: PASSED/, 'stock runner did not report a pass');
      console.log(`PASS ${label}`);
    } catch (error) {
      console.error(`FAIL ${label}: ${error.message}`);
      process.exitCode = 1;
    }
  }
}
