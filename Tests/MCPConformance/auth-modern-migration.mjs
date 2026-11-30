import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { runStockChecks } from './auth-initial-scopes.mjs';

const revision = '2026-07-28';
const scenario = 'authorization-server-migration';
const prmPath = '/.well-known/oauth-protected-resource/mcp';
const metadataPath = '/.well-known/oauth-authorization-server';

function localURL(value, path) {
  const url = new URL(value);
  assert.equal(url.protocol, 'http:');
  assert.ok(['localhost', '127.0.0.1', '[::1]'].includes(url.hostname) && url.port);
  assert.equal(url.username + url.password + url.search + url.hash, '');
  if (path) assert.equal(url.pathname, path);
  return url;
}

export function verifyModernMigrationHeaders(text) {
  const issuerRequests = [
    ['GET', metadataPath], ['POST', '/register'], ['GET', '/authorize'], ['POST', '/token'],
  ];
  const expected = [...issuerRequests, ...issuerRequests];
  const lines = text.replace(/\r?\n$/, '').split('\n');
  assert.equal(lines.length, expected.length, 'Expected four header observations for each migration issuer');
  for (const [index, [method, path]] of expected.entries()) {
    const label = `Migration issuer ${index < issuerRequests.length ? 'A' : 'B'} ${method} ${path}`;
    let observation;
    try {
      observation = JSON.parse(lines[index]);
    } catch {
      assert.fail(`${label}: malformed header observation`);
    }
    assert.ok(observation && typeof observation === 'object' && Object.keys(observation).length === 3 &&
      observation.method === method && observation.path === path && observation.authorization === false,
    `${label}: expected an ordered request without Authorization`);
  }
}

export function verifyModernMigration(checks, stdout, name, version) {
  assert.equal(name, scenario);
  assert.equal(version, revision);
  // Keep all operational requests and responses in order. Skipping a wire
  // entry here could hide a duplicate POST or a request sent to the old issuer.
  const wire = checks.filter(({ id }) => [
    'incoming-request', 'outgoing-response',
    'incoming-auth-request', 'outgoing-auth-response', 'valid-bearer-token',
  ].includes(id));
  let cursor = 0;
  function take(id, method, path, status) {
    const check = wire[cursor++];
    const label = `wire step ${cursor} ${id} ${method} ${path}`;
    assert.equal(check?.id, id, label);
    assert.equal(check.details.method, method, label);
    assert.equal(check.details.path, path, label);
    if (status !== undefined) assert.equal(check.details.statusCode, status, label);
    return check.details;
  }
  function readPRM() {
    take('incoming-request', 'GET', prmPath);
    return take('outgoing-response', 'GET', prmPath, 200).body;
  }
  const authRequest = (method, path) => take('incoming-auth-request', method, path);
  const authResponse = (method, path, status) => take('outgoing-auth-response', method, path, status);

  function mcpRequest(method) {
    const { body, mcpMethod } = take('incoming-request', 'POST', '/mcp');
    assert.equal(mcpMethod, method);
    assert.equal(body.method, method);
    assert.equal(body.jsonrpc, '2.0');
    assert.ok(typeof body.id === 'string' || Number.isInteger(body.id));
    assert.equal(body.params?._meta?.['io.modelcontextprotocol/protocolVersion'], revision);
    if (method === 'tools/call') assert.equal(body.params.name, 'test-tool');
    return body.id;
  }

  function mcpResponse(method, status) {
    const response = take('outgoing-response', 'POST', '/mcp', status);
    assert.equal(response.mcpMethod, method);
    return response;
  }

  function bearer(token) {
    const verdict = wire[cursor++];
    assert.equal(verdict?.id, 'valid-bearer-token');
    assert.equal(verdict.status, 'SUCCESS');
    assert.equal(verdict.details.token, `${token.slice(0, 15)}...`);
    assert.ok(verdict.details.scopes.includes('mcp:basic'));
  }

  function protectedResult(method, token, verify) {
    const id = mcpRequest(method);
    bearer(token);
    const { body } = mcpResponse(method, 200);
    assert.equal(body.jsonrpc, '2.0');
    assert.equal(body.id, id);
    assert.ok(!body.error);
    verify(body.result);
  }

  function challenge(method, token) {
    mcpRequest(method);
    if (token) bearer(token);
    const { headers, body } = mcpResponse(method, 401);
    assert.equal(body.error, 'invalid_token');
    assert.equal(body.error_description, token ? 'authorization server has changed' : undefined);
    const value = headers['www-authenticate'].match(/^Bearer scope="mcp:basic", resource_metadata="([^"]+)"$/)?.[1];
    assert.ok(value, 'missing exact scope and resource metadata challenge');
    return localURL(value, prmPath);
  }

  function discover(prmURL, setup, priorIssuer) {
    // A read that pins the loopback origin is followed by a separate SDK
    // read after the challenge and before issuer metadata discovery.
    const discovered = readPRM();
    assert.deepEqual(discovered, setup);
    const resource = new URL('/mcp', prmURL).href;
    assert.equal(discovered.resource, resource);
    assert.equal(discovered.authorization_servers?.length, 1);
    const [issuer] = discovered.authorization_servers;
    assert.equal(localURL(issuer, '/').origin, issuer);
    assert.notEqual(issuer, prmURL.origin);
    assert.notEqual(issuer, priorIssuer);
    authRequest('GET', metadataPath);
    const metadata = authResponse('GET', metadataPath, 200).body;
    assert.equal(metadata.issuer, issuer);
    for (const [field, path] of [
      ['registration_endpoint', '/register'],
      ['authorization_endpoint', '/authorize'],
      ['token_endpoint', '/token'],
    ]) {
      assert.equal(localURL(metadata[field], path).origin, issuer);
    }
    assert.equal(metadata.authorization_response_iss_parameter_supported, true);
    return { issuer, resource };
  }

  function exchange({ issuer, resource }, prior) {
    const registration = authRequest('POST', '/register').body;
    assert.equal(registration.token_endpoint_auth_method, 'none');
    assert.equal(registration.client_id, undefined);
    assert.equal(registration.client_secret, undefined);
    const { body: registered } = authResponse('POST', '/register', 201);
    assert.match(registered.client_id, /\S/);
    assert.notEqual(registered.client_id, prior?.clientID);
    const { query } = authRequest('GET', '/authorize');
    assert.equal(query.client_id, registered.client_id);
    assert.equal(query.response_type, 'code');
    assert.equal(query.resource, resource);
    assert.equal(query.scope, 'mcp:basic');
    assert.match(query.state, /\S/);
    assert.notEqual(query.state, prior?.state);
    assert.equal(query.code_challenge_method, 'S256');
    assert.match(query.code_challenge, /^[A-Za-z0-9_-]{43}$/);
    assert.notEqual(query.code_challenge, prior?.codeChallenge);
    const redirect = localURL(query.redirect_uri);
    assert.deepEqual(registration.redirect_uris, [redirect.href]);
    assert.deepEqual(registered.redirect_uris, [redirect.href]);
    const callback = new URL(authResponse('GET', '/authorize', 302).headers.location);
    assert.equal(callback.origin + callback.pathname, redirect.href);
    assert.deepEqual(callback.searchParams.getAll('iss'), [issuer]);
    assert.deepEqual(callback.searchParams.getAll('state'), [query.state]);
    const codes = callback.searchParams.getAll('code');
    assert.equal(codes.length, 1);
    assert.match(codes[0], /\S/);
    const { body } = authRequest('POST', '/token');
    assert.equal(body.client_id, registered.client_id);
    assert.equal(body.client_secret, undefined);
    assert.equal(body.grant_type, 'authorization_code');
    assert.equal(body.code, codes[0]);
    assert.equal(body.redirect_uri, redirect.href);
    assert.equal(body.resource, resource);
    assert.match(body.code_verifier, /^[A-Za-z0-9._~-]{43,128}$/);
    assert.equal(createHash('sha256').update(body.code_verifier).digest('base64url'), query.code_challenge);
    if (prior) {
      const outbound = JSON.stringify([registration, query, body]);
      for (const credential of [prior.clientID, prior.clientSecret, prior.token].filter(Boolean)) {
        assert.ok(!outbound.includes(credential), 'issuer B received an issuer A credential');
      }
    }
    const { body: issued } = authResponse('POST', '/token', 200);
    assert.equal(issued.token_type, 'Bearer');
    assert.match(issued.access_token, /^test-token-/);
    return {
      token: issued.access_token, state: query.state, codeChallenge: query.code_challenge,
      clientID: registered.client_id, clientSecret: registered.client_secret,
    };
  }

  const handshake = 'server/discover';
  const verifyRevision = (result) => assert.deepEqual(result?.supportedVersions, [revision]);
  const preflight = wire[0]?.details.path === prmPath ? readPRM() : undefined;
  const prm = challenge(handshake);
  const first = discover(prm, preflight ?? readPRM());
  const a = exchange(first);
  protectedResult(handshake, a.token, verifyRevision);
  assert.equal(challenge('tools/list', a.token).href, prm.href);
  const b = exchange(discover(prm, readPRM(), first.issuer), a);
  // The stock mock records the first 15 characters of each actual Bearer.
  assert.notEqual(b.token.slice(0, 15), a.token.slice(0, 15));
  const verifyTools = (result) => assert.ok(result?.tools?.some(({ name }) => name === 'test-tool'));
  protectedResult('tools/list', b.token, verifyTools);
  // A call may perform a catalog lookup before it sends its one operation.
  if (wire[cursor]?.details.mcpMethod === 'tools/list') {
    protectedResult('tools/list', b.token, verifyTools);
  }
  protectedResult('tools/call', b.token, (result) => {
    assert.notEqual(result?.isError, true);
    assert.ok(result?.content?.some(({ type, text }) => type === 'text' && text === 'test'));
  });
  assert.equal(cursor, wire.length, 'unexpected trailing wire activity');

  const markers = stdout.split('\n').flatMap((line) => {
    try { return [JSON.parse(line)]; } catch { return []; }
  }).filter((entry) => entry?.kind === 'limb-client-negotiation');
  assert.deepEqual(markers.map(({ scenario, requestedProtocolVersion, actualProtocolVersion }) =>
    ({ scenario, requestedProtocolVersion, actualProtocolVersion })),
  [{ scenario: `auth/${name}`, requestedProtocolVersion: revision, actualProtocolVersion: revision }]);

  for (const id of ['sep-2352-reregister-on-as-change', 'sep-2352-no-reuse-on-as-change',
    'sep-2352-no-cross-as-credential-reuse']) {
    assert.deepEqual(checks.filter((check) => check.id === id).map(({ status }) => status), ['SUCCESS'], id);
  }
  for (const check of checks) {
    assert.ok(['SUCCESS', 'INFO'].includes(check.status), `${check.status} ${check.id}: ${check.description}`);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const observer = fileURLToPath(new URL('./auth-modern-migration-headers.mjs', import.meta.url));
  runStockChecks({
    label: 'auth-modern-migration', versions: [revision], scenarios: [scenario],
    nodeArguments: ['--import', observer],
    verifyWithClientOutput(checks, stdout, name, version, _stderr, cell) {
      verifyModernMigration(checks, stdout, name, version);
      verifyModernMigrationHeaders(readFileSync(join(cell, 'auth-header-presence.jsonl'), 'utf8'));
    },
    runnerDigest: 'b56fb575e61edaac83c2008af40a6a78b47815c4038a02a9b04cd336d38832a0',
  });
}
