// Node.js 24. Both client binaries must be built with -DLIMB_OAUTH_CONFORMANCE.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { accessSync, constants, mkdirSync, mkdtempSync, readFileSync, readdirSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

export const authMethods = ['client_secret_basic', 'client_secret_post', 'none'];
export const revisions = ['2025-11-25', '2026-07-28'];
export const scenarioFor = (method) => 'auth/token-endpoint-auth-' + method.replace('client_secret_', '');
const protocolKey = 'io.modelcontextprotocol/protocolVersion';
const runnerSHA = 'b56fb575e61edaac83c2008af40a6a78b47815c4038a02a9b04cd336d38832a0';

function responseMessages(body) {
  if (typeof body !== 'string') return [body];
  return body.split(/\r?\n\r?\n/).flatMap((event) => {
    const data = event.split(/\r?\n/).filter((line) => line.startsWith('data:'))
      .map((line) => line.slice(5).replace(/^ /, '')).join('\n');
    return data ? [JSON.parse(data)] : [];
  });
}

function checkRegistration(body) {
  assert.ok(['native', 'web'].includes(body.application_type), 'missing application type');
  assert.equal(body.redirect_uris?.length, 1, 'expected one redirect URI');
  const uri = new URL(body.redirect_uris[0]);
  assert.equal(uri.protocol, 'http:');
  assert.ok(['127.0.0.1', 'localhost', '[::1]'].includes(uri.hostname), 'callback must use loopback');
  return uri;
}

export function stockTrace(checks) {
  let cursor = -1;
  function next(description, predicate) {
    cursor = checks.findIndex((check, index) => index > cursor && predicate(check));
    assert.notEqual(cursor, -1, `missing or out of order: ${description}`);
    return checks[cursor].details;
  }
  const at = (id, verb, path) => (check) =>
    check.id === id && check.details?.method === verb && check.details.path === path;
  const authRequest = (verb, path) => next(`${verb} ${path}`, at('incoming-auth-request', verb, path));
  const authResponse = (verb, path, status) => next(`${verb} ${path} response ${status}`, (check) =>
    at('outgoing-auth-response', verb, path)(check) && check.details.statusCode === status);

  return {
    next, at, authRequest, authResponse,
    get cursor() { return cursor; },
    set cursor(value) { cursor = value; },
  };
}

export function verifyStock(checks, stdout, method, revision) {
  const trace = stockTrace(checks);
  const { next, at, authRequest, authResponse } = trace;
  const draft = revision === '2026-07-28';
  const handshake = draft ? 'server/discover' : 'initialize';
  const challenge = next('401 Bearer challenge during MCP handshake', (check) =>
    at('outgoing-response', 'POST', '/mcp')(check) && check.details.mcpMethod === handshake &&
    check.details.statusCode === 401 && /^Bearer\b/i.test(check.details.headers?.['www-authenticate']));
  const prm = new URL(challenge.headers['www-authenticate'].match(/resource_metadata="([^"]+)"/)?.[1]);
  next('protected resource lookup after 401', at('incoming-request', 'GET', prm.pathname));
  const prmResponse = next('protected resource metadata response', (check) =>
    at('outgoing-response', 'GET', prm.pathname)(check) && check.details.statusCode === 200).body;

  const metadataPath = '/.well-known/oauth-authorization-server';
  authRequest('GET', metadataPath);
  const metadata = authResponse('GET', metadataPath, 200).body;
  assert.deepEqual(metadata.token_endpoint_auth_methods_supported, [method]);
  assert.deepEqual(prmResponse.authorization_servers, [metadata.issuer]);
  const registrationPath = new URL(metadata.registration_endpoint).pathname;
  const registrationRequest = authRequest('POST', registrationPath).body;
  assert.ok(registrationRequest.token_endpoint_auth_method === method,
    'registration requested a different token endpoint authentication method');
  const callbackURI = checkRegistration(registrationRequest);
  const issued = authResponse('POST', registrationPath, 201).body;
  assert.equal(issued.token_endpoint_auth_method, method);
  assert.ok(typeof issued.client_id === 'string' && issued.client_id.length > 0, 'server omitted client ID');
  assert.ok(method === 'none' ? !Object.hasOwn(issued, 'client_secret') :
    typeof issued.client_secret === 'string' && issued.client_secret.length > 0, 'unexpected issued secret');

  const authorizePath = new URL(metadata.authorization_endpoint).pathname;
  const auth = authRequest('GET', authorizePath).query;
  assert.ok(auth.client_id === issued.client_id, 'authorization used a different client ID');
  assert.equal(auth.response_type, 'code');
  assert.equal(auth.resource, prmResponse.resource);
  assert.equal(auth.redirect_uri, callbackURI.href);
  assert.equal(auth.code_challenge_method, 'S256');
  assert.match(auth.code_challenge, /^[\w-]{43}$/);
  assert.ok(auth.state, 'missing authorization state');
  const callback = new URL(authResponse('GET', authorizePath, 302).headers.location);
  assert.equal(callback.origin, callbackURI.origin);
  assert.equal(callback.pathname, callbackURI.pathname);
  assert.equal(callback.searchParams.get('state'), auth.state);
  assert.ok(callback.searchParams.get('code'), 'missing authorization code');

  const tokenPath = new URL(metadata.token_endpoint).pathname;
  const token = authRequest('POST', tokenPath).body;
  assert.equal(token.grant_type, 'authorization_code');
  assert.equal(token.code, callback.searchParams.get('code'));
  assert.equal(token.redirect_uri, auth.redirect_uri);
  assert.equal(token.resource, auth.resource);
  assert.match(token.code_verifier, /^[A-Za-z0-9._~-]{43,128}$/);
  assert.equal(createHash('sha256').update(token.code_verifier).digest('base64url'), auth.code_challenge);
  const basic = method === 'client_secret_basic';
  const post = method === 'client_secret_post';
  if (basic) {
    assert.ok(!Object.hasOwn(token, 'client_id'), 'Basic duplicated the client ID in the form');
  } else {
    assert.ok(token.client_id === issued.client_id, 'token form used a different client ID');
  }
  assert.ok(post ? token.client_secret === issued.client_secret : !Object.hasOwn(token, 'client_secret'),
    'incorrect presence or value of the token form secret');
  const verdict = next('stock authentication method verdict', (check) =>
    check.id === 'token-endpoint-auth-method' && check.status === 'SUCCESS');
  assert.equal(verdict.actualAuthMethod, method);
  assert.equal(verdict.expectedAuthMethod, method);
  assert.equal(verdict.hasAuthorizationHeader, basic);
  assert.equal(verdict.hasBodyClientSecret, post);
  const bearer = authResponse('POST', tokenPath, 200).body;
  assert.equal(bearer.token_type, 'Bearer');
  assert.ok(bearer.access_token, 'missing Bearer token');

  verifyProtectedMCP(checks, trace, stdout, scenarioFor(method), revision, bearer);
}

export function verifyProtectedMCP(checks, trace, stdout, scenario, revision, bearer) {
  const { next, at } = trace;
  const draft = revision === '2026-07-28';
  const handshake = draft ? 'server/discover' : 'initialize';
  for (const mcpMethod of [handshake, 'tools/list', 'tools/call']) {
    const request = next(`protected ${mcpMethod} request`, (check) =>
      at('incoming-request', 'POST', '/mcp')(check) && check.details.mcpMethod === mcpMethod).body;
    assert.equal(request.jsonrpc, '2.0');
    assert.ok(draft ? request.params?._meta?.[protocolKey] === revision :
      mcpMethod !== 'initialize' || request.params?.protocolVersion === revision, 'wrong MCP request revision');
    const accepted = checks[trace.cursor + 1];
    assert.ok(accepted?.id === 'valid-bearer-token' && accepted.status === 'SUCCESS' &&
      accepted.details?.token === `${bearer.access_token.slice(0, 15)}...`, `missing Bearer verdict on ${mcpMethod}`);
    const response = checks[trace.cursor + 2];
    assert.ok(response && at('outgoing-response', 'POST', '/mcp')(response) &&
      response.details.mcpMethod === mcpMethod && response.details.statusCode === 200,
    `missing successful ${mcpMethod} response`);
    const result = responseMessages(response.details.body).find((message) =>
      message?.jsonrpc === '2.0' && message.id === request.id)?.result;
    switch (mcpMethod) {
      case 'server/discover':
        assert.ok(result?.supportedVersions?.includes(revision), 'wrong discovery revision');
        break;
      case 'initialize':
        assert.equal(result?.protocolVersion, revision);
        break;
      case 'tools/list':
        assert.ok(result?.tools?.some((tool) => tool.name === 'test-tool'), 'tool absent from list');
        break;
      case 'tools/call':
        assert.equal(request.params?.name, 'test-tool');
        assert.ok(result?.isError !== true && result?.content?.some(({ type, text }) => type === 'text' && text === 'test'),
          'tool did not return expected content');
        break;
    }
    trace.cursor += 2;
  }
  if (draft) {
    assert.ok(!checks.some((check) => check.id === 'incoming-request' &&
      ['initialize', 'notifications/initialized'].includes(check.details?.mcpMethod)), 'draft used stateful handshake');
  }
  assert.ok(checks.every((check) => ['SUCCESS', 'INFO'].includes(check.status)), 'stock report contains warnings or failures');
  const negotiated = stdout.split('\n').flatMap((line) => {
    try {
      const message = JSON.parse(line);
      return message?.kind === 'limb-client-negotiation' ? [message] : [];
    } catch {
      return [];
    }
  });
  assert.ok(negotiated.length > 0 && negotiated.every((receipt) =>
    receipt.scenario === scenario && receipt.requestedProtocolVersion === revision &&
    receipt.actualProtocolVersion === revision), 'missing or mismatched client negotiation receipt');
}

export function runStockMatrix({ name, cases, scenarioFor, verify, nodeArguments = [] }) {
  const [runner, defaultClient, foundationClient, outputDirectory, ...extra] = process.argv.slice(2);
  assert.ok(runner && defaultClient && foundationClient && extra.length === 0,
    `usage: ${name}.mjs <runner> <default client> <FoundationJSON client> [new output directory]`);
  const runnerPath = resolve(runner);
  const clients = [['default', resolve(defaultClient)], ['FoundationJSON', resolve(foundationClient)]];
  for (const [, client] of clients) accessSync(client, constants.X_OK);
  assert.equal(createHash('sha256').update(readFileSync(runnerPath)).digest('hex'), runnerSHA);
  const output = outputDirectory ? resolve(outputDirectory) : mkdtempSync(join(tmpdir(), `limb-${name}-`));
  if (outputDirectory) mkdirSync(output, { mode: 0o700 });
  console.log(`Private stock runner reports: ${output}`);

  for (const [codec, client] of clients) {
    for (const revision of revisions) {
      for (const testCase of cases) {
        const scenario = scenarioFor(testCase);
        const scenarioName = scenario.split('/')[1];
        const label = `${codec} / ${revision} / ${scenario}`;
        const cell = join(output, `${codec}-${revision}-${scenarioName}`);
        mkdirSync(cell);
        symlinkSync(client, join(cell, 'client'));
        const result = spawnSync(process.execPath, [
          ...nodeArguments, runnerPath, 'client', '--command', './client', '--scenario', scenario,
          '--spec-version', revision, '--output-dir', 'reports',
        ], { cwd: cell, encoding: 'utf8', timeout: 45_000, maxBuffer: 4 * 1024 * 1024 });
        writeFileSync(join(cell, 'runner.stdout'), result.stdout ?? '');
        writeFileSync(join(cell, 'runner.stderr'), result.stderr ?? '');
        writeFileSync(join(cell, 'runner.exit.json'),
          JSON.stringify({ status: result.status, signal: result.signal, error: result.error?.message }) + '\n');
        try {
          assert.ifError(result.error);
          assert.ok(!/^SKIPPED:/m.test(result.stdout + result.stderr), 'stock runner skipped the scenario');
          const reportDirectory = join(cell, 'reports', 'auth');
          const reports = readdirSync(reportDirectory).filter((name) => name.startsWith(`${scenarioName}-`));
          assert.equal(reports.length, 1, 'expected a fresh stock report');
          const report = join(reportDirectory, reports[0]);
          verify(JSON.parse(readFileSync(join(report, 'checks.json'), 'utf8')),
            readFileSync(join(report, 'stdout.txt'), 'utf8'), testCase, revision, cell);
          assert.equal(result.status, 0, 'stock runner failed');
          assert.ok(/OVERALL: PASSED/.test(result.stderr), 'stock runner did not report a pass');
          console.log(`PASS ${label}`);
        } catch (error) {
          console.error(`FAIL ${label}: ${error.message}`);
          process.exitCode = 1;
        }
      }
    }
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  runStockMatrix({ name: 'auth-token-endpoint', cases: authMethods, scenarioFor, verify: verifyStock });
}
