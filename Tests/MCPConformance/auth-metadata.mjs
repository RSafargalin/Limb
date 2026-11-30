// Both client binaries must be built with -DLIMB_OAUTH_CONFORMANCE.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { runStockMatrix, stockTrace, verifyProtectedMCP } from './auth-token-endpoint.mjs';

const prmRoot = '/.well-known/oauth-protected-resource';
const prmMCP = prmRoot + '/mcp';
const rfc8414 = '/.well-known/oauth-authorization-server';
const oidc = '/.well-known/openid-configuration';
const tenant = '/tenant1';
const callback = 'http://127.0.0.1:8765/callback';
const scenarios = {
  default: { prm: [[prmMCP, 200]], auth: [[rfc8414, 200]], challenge: prmMCP },
  var1: { prm: [[prmMCP, 200]], auth: [[rfc8414, 404], [oidc, 200]], challenge: null },
  var2: { prm: [[prmMCP, 404], [prmRoot, 200]], auth: [[rfc8414 + tenant, 200]], challenge: null, issuerPath: tenant },
  var3: {
    prm: [['/custom/metadata/location.json', 200]],
    auth: [[rfc8414 + tenant, 404], [oidc + tenant, 404], [tenant + oidc, 200]],
    challenge: '/custom/metadata/location.json',
    issuerPath: tenant,
  },
};
const scenarioFor = (variant) => 'auth/metadata-' + variant;

function loopbackURL(value) {
  const url = new URL(value);
  assert.equal(url.protocol, 'http:');
  assert.ok(['localhost', '127.0.0.1', '[::1]'].includes(url.hostname));
  assert.ok(url.port && !url.username && !url.password && !url.search && !url.hash);
  return url;
}

export function verifyMetadata(checks, stdout, variant, revision, cell) {
  const plan = scenarios[variant];
  const trace = stockTrace(checks);
  const { next, at, authRequest, authResponse } = trace;
  const handshake = revision === '2026-07-28' ? 'server/discover' : 'initialize';
  const challenge = next('first protected MCP 401', (check) =>
    at('outgoing-response', 'POST', '/mcp')(check) && check.details.statusCode === 401);
  const first401 = trace.cursor;
  assert.equal(challenge.mcpMethod, handshake);
  assert.match(challenge.headers['www-authenticate'], /^Bearer\b/i);
  const challengedURL = challenge.headers['www-authenticate'].match(/resource_metadata="([^"]+)"/)?.[1];
  if (plan.challenge === null) assert.equal(challengedURL, undefined);

  let prm;
  for (const [path, status] of plan.prm) {
    next(`GET ${path}`, at('incoming-request', 'GET', path));
    prm = next(`GET ${path} response ${status}`, (check) =>
      at('outgoing-response', 'GET', path)(check) && check.details.statusCode === status).body;
  }
  const resourceOrigin = loopbackURL(prm.resource).origin;
  const resource = resourceOrigin + (variant === 'var2' ? '' : '/mcp');
  assert.equal(prm.resource, resource, 'incorrect canonical resource in stock metadata');
  if (plan.challenge) assert.equal(challengedURL, resourceOrigin + plan.challenge);

  let metadata;
  for (const [path, status] of plan.auth) {
    authRequest('GET', path);
    metadata = authResponse('GET', path, status).body;
  }
  const issuerOrigin = loopbackURL(metadata.issuer).origin;
  const issuerPath = plan.issuerPath ?? '';
  assert.notEqual(issuerOrigin, resourceOrigin);
  assert.equal(metadata.issuer, issuerOrigin + issuerPath);
  assert.deepEqual(prm.authorization_servers, [metadata.issuer]);
  assert.ok(metadata.token_endpoint_auth_methods_supported.includes('none'));
  const endpoint = (name, path) => {
    assert.equal(metadata[name], issuerOrigin + issuerPath + path);
    return issuerPath + path;
  };
  const registrationPath = endpoint('registration_endpoint', '/register');
  const authorizePath = endpoint('authorization_endpoint', '/authorize');
  const tokenPath = endpoint('token_endpoint', '/token');
  const registration = authRequest('POST', registrationPath).body;
  assert.deepEqual(registration.redirect_uris, [callback]);
  assert.equal(registration.application_type, 'native');
  assert.equal(registration.token_endpoint_auth_method, 'none');
  next('stock registration verdict', (check) => check.id === 'client-registration' && check.status === 'SUCCESS');
  const issued = authResponse('POST', registrationPath, 201).body;
  assert.ok(typeof issued.client_id === 'string' && issued.client_id.length > 0);
  if (Object.hasOwn(issued, 'token_endpoint_auth_method')) assert.equal(issued.token_endpoint_auth_method, 'none');

  const auth = authRequest('GET', authorizePath).query;
  assert.equal(auth.client_id, issued.client_id);
  assert.ok(!Object.hasOwn(auth, 'client_secret'));
  assert.equal(auth.resource, resource);
  assert.equal(auth.redirect_uri, callback);
  assert.equal(auth.response_type, 'code');
  assert.equal(auth.code_challenge_method, 'S256');
  assert.match(auth.code_challenge, /^[\w-]{43}$/);
  assert.ok(auth.state);
  const redirect = new URL(authResponse('GET', authorizePath, 302).headers.location);
  assert.equal(redirect.origin + redirect.pathname, callback);
  assert.equal(redirect.searchParams.get('state'), auth.state);
  assert.equal(redirect.searchParams.get('iss'), metadata.issuer);
  const code = redirect.searchParams.get('code');
  assert.ok(code);

  const token = authRequest('POST', tokenPath).body;
  assert.equal(token.client_id, issued.client_id);
  assert.ok(!Object.hasOwn(token, 'client_secret'));
  assert.equal(token.resource, resource);
  assert.equal(token.grant_type, 'authorization_code');
  assert.equal(token.code, code);
  assert.equal(token.redirect_uri, callback);
  assert.match(token.code_verifier, /^[A-Za-z0-9._~-]{43,128}$/);
  assert.equal(createHash('sha256').update(token.code_verifier).digest('base64url'), auth.code_challenge);
  const bearer = authResponse('POST', tokenPath, 200).body;
  assert.equal(bearer.token_type, 'Bearer');
  assert.ok(bearer.access_token);

  const wire = readFileSync(join(cell, 'auth-header-presence.jsonl'), 'utf8').trim().split('\n').map(JSON.parse);
  assert.deepEqual(wire, [
    { method: 'GET', path: authorizePath, authorization: false },
    { method: 'POST', path: tokenPath, authorization: false },
  ]);

  // The setup GET pins the local issuer origin. It cannot satisfy the discovery after the 401.
  const setup = checks.slice(0, first401);
  const after401 = checks.slice(first401 + 1);
  const getPaths = (entries, id) => entries.filter((entry) => entry.id === id && entry.details.method === 'GET')
    .map((entry) => entry.details.path);
  const setupPath = plan.prm.at(-1)[0];
  assert.deepEqual(getPaths(setup, 'incoming-request'), [setupPath]);
  assert.deepEqual(setup.find(at('outgoing-response', 'GET', setupPath))?.details?.body, prm);
  assert.ok(!setup.some((entry) => entry.id === 'incoming-auth-request'));
  assert.deepEqual(getPaths(after401, 'incoming-request'), plan.prm.map(([path]) => path));
  assert.deepEqual(after401.filter((entry) => entry.id === 'incoming-auth-request')
    .map(({ details }) => [details.method, details.path]), [
      ...plan.auth.map(([path]) => ['GET', path]),
      ['POST', registrationPath], ['GET', authorizePath], ['POST', tokenPath],
    ]);
  verifyProtectedMCP(checks, trace, stdout, scenarioFor(variant), revision, bearer);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const observer = fileURLToPath(new URL('./auth-metadata-headers.mjs', import.meta.url));
  runStockMatrix({
    name: 'auth-metadata', cases: Object.keys(scenarios), scenarioFor, verify: verifyMetadata,
    nodeArguments: ['--import', observer],
  });
}
