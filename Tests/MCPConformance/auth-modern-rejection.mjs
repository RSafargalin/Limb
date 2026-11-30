import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';
import { runStockChecks } from './auth-initial-scopes.mjs';

const modern = '2026-07-28';
const prmPath = '/.well-known/oauth-protected-resource/mcp';
const asPath = '/.well-known/oauth-authorization-server';
const callbackTarget = 'http://127.0.0.1:8765/callback';
const supportKey = 'authorization_response_iss_parameter_supported';
const markerPrefix = 'limb-client-expected-oauth-rejection';
const scenarios = new Map([
  ['resource-mismatch', ['resource-mismatch-rejected', 'invalidMetadata', 'declined-after-reading-prm']],
  ['metadata-issuer-mismatch', ['sep-2468-client-validate-metadata-issuer', 'invalidMetadata', 'declined-poisoned-metadata']],
  ['iss-supported-missing', ['sep-2468-client-reject-missing-iss', 'invalidCallback', 'declined-before-token-request']],
  ['iss-wrong-issuer', ['sep-2468-client-compare-iss-supported', 'invalidCallback', 'declined-before-token-request']],
  ['iss-unexpected', ['sep-2468-client-compare-iss-unadvertised', 'invalidCallback', 'declined-before-token-request']],
  ['iss-normalized', ['sep-2468-client-no-normalization', 'invalidCallback', 'declined-before-token-request']],
]);

function loopback(value, pathname) {
  const url = new URL(value);
  assert.equal(url.protocol, 'http:');
  assert.ok(['localhost', '127.0.0.1', '[::1]'].includes(url.hostname));
  assert.ok(url.port, 'missing loopback port');
  assert.equal(url.pathname, pathname);
  assert.equal(url.username + url.password + url.search + url.hash, '');
  return url;
}

function validateScopes(scopes) {
  assert.ok(Array.isArray(scopes) && scopes.length > 0 && new Set(scopes).size <= 128,
    'invalid OAuth scopes');
  for (const scope of scopes) {
    assert.ok(typeof scope === 'string' && /^[\x21\x23-\x5B\x5D-\x7E]{1,1024}$/.test(scope),
      'invalid OAuth scope token');
  }
}

function assertMetadataValues(metadata, field, requiredValue) {
  const values = metadata[field];
  assert.ok(Array.isArray(values) && values.every((value) => typeof value === 'string')
    && values.includes(requiredValue), `invalid ${field}`);
}

function callbackQuery(location) {
  assert.equal(typeof location, 'string');
  assert.ok(location.length <= 8192, 'authorization redirect exceeds 8192 bytes');
  assert.doesNotMatch(location, /[^!-~]/, 'authorization redirect must use visible ASCII');
  assert.ok(!location.includes('#'), 'authorization redirect contains a fragment');
  const queryStart = location.indexOf('?');
  assert.ok(queryStart >= 0, 'authorization redirect omitted its query');
  assert.equal(location.slice(0, queryStart), callbackTarget, 'redirect changed the callback target');

  const query = location.slice(queryStart + 1);
  assert.doesNotMatch(query, /[^A-Za-z0-9._~!$&'()*+,;=:@/?%-]/, 'invalid raw query character');
  const parameters = new Map();
  for (const element of query.split('&')) {
    const separator = element.indexOf('=');
    assert.ok(separator > 0, 'authorization redirect contains a malformed query element');
    const key = decodeURIComponent(element.slice(0, separator).replaceAll('+', ' '));
    const value = decodeURIComponent(element.slice(separator + 1).replaceAll('+', ' '));
    assert.ok(!parameters.has(key), 'authorization redirect contains a duplicate parameter');
    parameters.set(key, value);
  }
  return parameters;
}

export function verifyRejection(checks, stdout, scenario, revision) {
  assert.equal(revision, modern);
  const name = scenario.replace(/^auth\//, '');
  const profile = scenarios.get(name);
  assert.ok(profile, 'unexpected rejection scenario');
  const [verdictID, error, stopReason] = profile;
  assert.ok(Array.isArray(checks) && checks.length, 'missing stock checks');
  for (const check of checks) {
    assert.ok(['INFO', 'SUCCESS'].includes(check.status), `${check.id} has stock status ${check.status}`);
  }

  const traffic = checks.filter(({ id }) =>
    ['incoming-request', 'outgoing-response', 'incoming-auth-request', 'outgoing-auth-response'].includes(id));
  let offset = 0;
  function take(id, method, path, statusCode) {
    const check = traffic[offset++];
    assert.deepEqual(
      [check?.id, check?.details?.method, check?.details?.path, check?.details?.statusCode],
      [id, method, path, statusCode],
      `missing or out of order: ${id} ${method} ${path}`
    );
    return check.details;
  }

  function takePRM() {
    take('incoming-request', 'GET', prmPath);
    return take('outgoing-response', 'GET', prmPath, 200).body;
  }

  // An issuer-routing lookup done during setup never satisfies the post-401 read.
  const setupPRM = traffic[0]?.details?.path === prmPath ? takePRM() : undefined;
  const request = take('incoming-request', 'POST', '/mcp');
  assert.equal(request.mcpMethod, 'server/discover');
  assert.equal(request.body?.method, 'server/discover');
  assert.equal(request.body?.jsonrpc, '2.0');
  assert.ok(typeof request.body.id === 'string' || Number.isInteger(request.body.id));
  assert.equal(request.body.params?._meta?.['io.modelcontextprotocol/protocolVersion'], modern);

  const challenge = take('outgoing-response', 'POST', '/mcp', 401);
  assert.equal(challenge.mcpMethod, 'server/discover');
  const authenticate = challenge.headers?.['www-authenticate'];
  assert.match(authenticate, /^Bearer\b/i);
  const prmURL = loopback(authenticate.match(/(?: |,)resource_metadata="([^"]+)"/i)?.[1], prmPath);
  const serverResource = new URL('/mcp', prmURL).href;
  const prm = takePRM();
  assert.ok(Array.isArray(prm?.authorization_servers) && prm.authorization_servers.length === 1);
  const [issuer] = prm.authorization_servers;
  assert.equal(loopback(issuer, '/').origin, issuer);
  if (Object.hasOwn(prm, 'scopes_supported')) validateScopes(prm.scopes_supported);
  if (setupPRM !== undefined) assert.deepEqual(setupPRM, prm);

  const verdicts = checks.filter(({ id }) => id === verdictID);
  assert.equal(verdicts.length, 1, `expected exactly one ${verdictID} verdict`);
  assert.equal(verdicts[0].status, 'SUCCESS');
  const verdict = verdicts[0].details;
  assert.equal(verdict?.propertyReached, true);
  assert.equal(verdict?.stopReason, stopReason);

  if (name === 'resource-mismatch') {
    assert.equal(prm.resource, 'https://evil.example.com/mcp');
    assert.notEqual(prm.resource, serverResource);
    assert.equal(verdict.prmResource, prm.resource);
    assert.equal(verdict.prmRequested, true);
    assert.equal(verdict.authorizationRequestMade, false);
  } else {
    assert.equal(prm.resource, serverResource);
    take('incoming-auth-request', 'GET', asPath);
    const metadata = take('outgoing-auth-response', 'GET', asPath, 200).body;
    assert.equal(verdict.metadataRequested, true);
    const mismatch = name === 'metadata-issuer-mismatch';
    // The poisoned document advertises different paths on the observed stock server.
    const prefix = mismatch ? '/mismatched-as' : '';
    assert.equal(metadata?.authorization_endpoint, issuer + prefix + '/authorize');
    assert.equal(metadata.token_endpoint, issuer + prefix + '/token');
    assert.equal(metadata.registration_endpoint, issuer + prefix + '/register');
    assertMetadataValues(metadata, 'response_types_supported', 'code');
    assertMetadataValues(metadata, 'grant_types_supported', 'authorization_code');
    assertMetadataValues(metadata, 'token_endpoint_auth_methods_supported', 'none');
    assertMetadataValues(metadata, 'code_challenge_methods_supported', 'S256');
    if (Object.hasOwn(metadata, 'scopes_supported')) validateScopes(metadata.scopes_supported);

    const advertised = name !== 'iss-unexpected';
    if (advertised) assert.equal(metadata[supportKey], true);
    else assert.ok(!Object.hasOwn(metadata, supportKey));
    if (mismatch) {
      assert.equal(metadata?.issuer, 'https://attacker.example.com');
      assert.notEqual(metadata.issuer, issuer);
      assert.equal(verdict.expectedIssuer, issuer);
      assert.equal(verdict.metadataIssuer, metadata.issuer);
      assert.equal(verdict.metadataEndpointsUsed, false);
    } else {
      assert.equal(metadata?.issuer, issuer);
      const { body: registration } = take('incoming-auth-request', 'POST', '/register');
      assert.equal(registration?.application_type, 'native');
      assert.equal(registration.token_endpoint_auth_method, 'none');
      assert.deepEqual(registration.redirect_uris, [callbackTarget]);
      const { body: issued } = take('outgoing-auth-response', 'POST', '/register', 201);
      assert.ok(typeof issued?.client_id === 'string' && /\S/.test(issued.client_id)
        && Buffer.byteLength(issued.client_id) <= 1024 && !/[\x00-\x1f\x7f]/.test(issued.client_id),
      'invalid client ID in stock registration response');
      assert.deepEqual(issued.redirect_uris, registration.redirect_uris);
      if (Object.hasOwn(issued, 'token_endpoint_auth_method')) {
        assert.equal(issued.token_endpoint_auth_method, 'none');
        assert.ok(issued.client_secret == null);
      }

      const { query } = take('incoming-auth-request', 'GET', '/authorize');
      assert.equal(query?.response_type, 'code');
      assert.equal(query.resource, serverResource);
      assert.equal(query.client_id, issued.client_id);
      assert.equal(query.redirect_uri, issued.redirect_uris[0]);
      assert.equal(query.code_challenge_method, 'S256');
      assert.match(query.code_challenge, /^[A-Za-z0-9_-]{43}$/);
      assert.match(query.state, /\S/);
      if (Object.hasOwn(query, 'scope')) {
        assert.equal(typeof query.scope, 'string');
        validateScopes(query.scope.split(' '));
      }
      const redirect = take('outgoing-auth-response', 'GET', '/authorize', 302);
      const callback = callbackQuery(redirect.headers?.location);
      const sentIssuer = name === 'iss-supported-missing' ? false :
        name === 'iss-normalized' ? `${issuer}/` : 'https://evil.example.com';
      assert.deepEqual([...callback.keys()].sort(), sentIssuer ? ['code', 'iss', 'state'] : ['code', 'state']);
      assert.equal(callback.get('state'), query.state);
      const code = callback.get('code');
      assert.ok(code.length >= 1 && code.length <= 1024, 'authorization code must be 1 to 1024 characters');
      assert.doesNotMatch(code, /[^ -~]/, 'authorization code must be printable ASCII');
      assert.match(code, /[^ ]/, 'authorization code is blank');

      assert.equal(callback.get('iss'), sentIssuer || undefined);
      if (name === 'iss-normalized') assert.equal(verdict.recordedIssuer, issuer);
      else assert.equal(verdict.serverAdvertisedSupport, advertised);
      assert.equal(verdict.issSentInRedirect, sentIssuer);
      assert.equal(verdict.authReached, true);
      assert.equal(verdict.tokenRequestMade, false);
    }
  }
  assert.equal(offset, traffic.length, 'unexpected request or response after the required evidence');
  assert.ok(!checks.some(({ id }) => id === 'token-request' || id === 'valid-bearer-token'),
    'stock reported a token exchange or authenticated request');

  const lines = stdout.split(/\r?\n/);
  const markers = lines.filter((line) => line.trimStart().startsWith(markerPrefix));
  assert.equal(markers.length, 1, 'expected one typed rejection marker');
  assert.ok(markers[0].startsWith(`${markerPrefix} `), 'malformed rejection marker');
  assert.ok(!lines.some((line) => line.includes('limb-client-negotiation')), 'unexpected negotiation receipt');
  const marker = JSON.parse(markers[0].slice(markerPrefix.length + 1));
  assert.deepEqual(marker, { scenario: `auth/${name}`, requestedProtocolVersion: modern, error });
  return { ...marker, verdictID, stopReason };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  runStockChecks({
    label: 'auth-modern-rejection',
    versions: [modern],
    scenarios: [...scenarios.keys()],
    runnerDigest: 'b56fb575e61edaac83c2008af40a6a78b47815c4038a02a9b04cd336d38832a0',
    verifyWithClientOutput: verifyRejection,
  });
}
