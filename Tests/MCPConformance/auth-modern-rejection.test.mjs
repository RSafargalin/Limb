import assert from 'node:assert/strict';
import test from 'node:test';
import { verifyRejection } from './auth-modern-rejection.mjs';

const scenario = 'auth/iss-normalized';
const revision = '2026-07-28';
const issuer = 'http://localhost:8501';
const resource = 'http://localhost:8502/mcp';
const prmPath = '/.well-known/oauth-protected-resource/mcp';
const asPath = '/.well-known/oauth-authorization-server';
const redirect = 'http://127.0.0.1:8765/callback';
const clientID = 'test-client-id';
const mismatchScenario = 'auth/metadata-issuer-mismatch';
const mismatchVerdictID = 'sep-2468-client-validate-metadata-issuer';
const verdictID = 'sep-2468-client-no-normalization';
const marker = { scenario, requestedProtocolVersion: revision, error: 'invalidCallback' };
const mismatchMarker = { ...marker, scenario: mismatchScenario, error: 'invalidMetadata' };
const markerLine = (value) => `limb-client-expected-oauth-rejection ${JSON.stringify(value)}\n`;

function fixture() {
  const traffic = (id, method, path, details = {}) => ({
    id, status: 'INFO', details: { method, path, ...details },
  });
  const meta = { 'io.modelcontextprotocol/protocolVersion': revision };
  return [
    traffic('incoming-request', 'POST', '/mcp', {
      mcpMethod: 'server/discover',
      body: { jsonrpc: '2.0', id: 1, method: 'server/discover', params: { _meta: meta } },
    }),
    traffic('outgoing-response', 'POST', '/mcp', {
      mcpMethod: 'server/discover',
      statusCode: 401,
      headers: { 'www-authenticate': `Bearer resource_metadata="http://localhost:8502${prmPath}"` },
    }),
    traffic('incoming-request', 'GET', prmPath),
    traffic('outgoing-response', 'GET', prmPath, {
      statusCode: 200, body: { resource, authorization_servers: [issuer] },
    }),
    traffic('incoming-auth-request', 'GET', asPath),
    traffic('outgoing-auth-response', 'GET', asPath, {
      statusCode: 200,
      body: {
        issuer,
        authorization_endpoint: `${issuer}/authorize`,
        token_endpoint: `${issuer}/token`,
        registration_endpoint: `${issuer}/register`,
        code_challenge_methods_supported: ['S256'],
        response_types_supported: ['code'],
        grant_types_supported: ['authorization_code', 'refresh_token'],
        token_endpoint_auth_methods_supported: ['none'],
        authorization_response_iss_parameter_supported: true,
      },
    }),
    traffic('incoming-auth-request', 'POST', '/register', {
      body: { redirect_uris: [redirect], token_endpoint_auth_method: 'none', application_type: 'native' },
    }),
    traffic('outgoing-auth-response', 'POST', '/register', {
      statusCode: 201, body: { client_id: clientID, redirect_uris: [redirect] },
    }),
    traffic('incoming-auth-request', 'GET', '/authorize', {
      query: {
        response_type: 'code',
        client_id: clientID,
        resource,
        state: 'matching-state',
        redirect_uri: redirect,
        code_challenge_method: 'S256',
        code_challenge: 'oPR1Yvym6iI3mwYoq7Eyx2WCs4BJNMHPYhrlvcAnMB8',
      },
    }),
    traffic('outgoing-auth-response', 'GET', '/authorize', {
      statusCode: 302,
      headers: { location: `${redirect}?state=matching-state&code=test-code&iss=${encodeURIComponent(issuer + '/')}` },
    }),
    { id: verdictID, status: 'SUCCESS', details: {
      recordedIssuer: issuer, issSentInRedirect: issuer + '/', propertyReached: true,
      metadataRequested: true, authReached: true, tokenRequestMade: false,
      stopReason: 'declined-before-token-request',
    } },
  ];
}

test('qualifies an observed early rejection and returns its typed provenance', () => {
  assert.deepEqual(verifyRejection(fixture(), markerLine(marker), scenario, revision), {
    ...marker, verdictID, stopReason: 'declined-before-token-request',
  });
});

test('rejects missing, duplicate, malformed, and wrong typed outcomes', () => {
  for (const stdout of [
    '',
    markerLine(marker).repeat(2),
    'limb-client-expected-oauth-rejection {',
    markerLine({ ...marker, error: 'invalidMetadata' }),
    markerLine({ ...marker, scenario: 'auth/iss-unexpected' }),
    markerLine({ ...marker, requestedProtocolVersion: '2025-11-25' }),
    markerLine(marker) + '{"kind":"limb-client-negotiation"}\n',
  ]) {
    assert.throws(() => verifyRejection(fixture(), stdout, scenario, revision));
  }
});

test('rejects rows outside the modern early-rejection set', () => {
  assert.throws(() => verifyRejection(fixture(), markerLine(marker), scenario, '2025-11-25'));
  assert.throws(() => verifyRejection(fixture(), markerLine(marker), 'auth/iss-supported', revision));
});

test('a marker and apparent stock success cannot replace ordered wire evidence', () => {
  for (const change of [
    (checks) => { checks[0].details.body.params._meta = {}; },
    (checks) => { checks[1].details.statusCode = 200; },
    (checks) => { checks.unshift(...checks.splice(2, 2)); },
    (checks) => { checks.at(-2).details.headers.location = checks.at(-2).details.headers.location.replace('matching-state', 'wrong-state'); },
    (checks) => { checks.at(-2).details.headers.location = checks.at(-2).details.headers.location.replace(/%2F$/, ''); },
    (checks) => { checks.at(-1).details.propertyReached = false; },
    (checks) => { checks.push({ id: 'incoming-auth-request', status: 'INFO', details: { method: 'POST', path: '/token' } }); },
    (checks) => { checks.push({ ...checks.at(-1) }); },
  ]) {
    const checks = fixture();
    change(checks);
    assert.throws(() => verifyRejection(checks, markerLine(marker), scenario, revision));
  }
});

test('rejects callback evidence with another cause of invalidCallback', () => {
  const verifyLocation = (replace) => {
    const checks = fixture();
    const headers = checks.at(-2).details.headers;
    headers.location = replace(headers.location);
    return verifyRejection(checks, markerLine(marker), scenario, revision);
  };
  for (const code of ['%00x', 'x%0A', '%7F', '%C3%A9', '%20', 'x'.repeat(1025)]) {
    assert.throws(() => verifyLocation((url) => url.replace('code=test-code', 'code=' + code)), code.slice(0, 20));
  }
  assert.throws(() => verifyLocation((url) => url.replace('/callback?', '/a/../callback?')));
  assert.doesNotThrow(() => verifyLocation((url) => url.replace('code=test-code', 'code=x%20y')));
});

test('requires an otherwise valid raw callback query', async (t) => {
  function verifyLocation(replace) {
    const checks = fixture();
    const headers = checks.at(-2).details.headers;
    headers.location = replace(headers.location);
    return verifyRejection(checks, markerLine(marker), scenario, revision);
  }
  for (const [name, suffix] of [
    ['empty query element', '&'],
    ['malformed percent encoding', '&x=%GG'],
    ['duplicate error descriptions', '&error_description=x&error_description=y'],
    ['overlong callback URI', '&x=' + 'x'.repeat(8192)],
    ['invalid query UTF-8', '&x=%C0%AF'],
    ['unescaped spaces', '&x=a b'],
    ['duplicate decoded keys', '&%73tate=matching-state'],
    ['unexpected parameter', '&x=valid'],
    ['unescaped fragment', '#'],
  ]) {
    await t.test(name, () => assert.throws(() => verifyLocation((url) => url + suffix)));
  }
  assert.throws(() => verifyLocation((url) => url.replace('code=test-code', 'code=x%GG')), URIError);
  assert.doesNotThrow(() => verifyLocation((url) => url.replace('code=test-code', 'code=x+y%2Bz')));
});

function mismatchFixture() {
  const checks = fixture().slice(0, 6);
  const metadataIssuer = 'https://attacker.example.com';
  Object.assign(checks.at(-1).details.body, {
    issuer: metadataIssuer,
    authorization_endpoint: `${issuer}/mismatched-as/authorize`,
    token_endpoint: `${issuer}/mismatched-as/token`,
    registration_endpoint: `${issuer}/mismatched-as/register`,
  });
  checks.push({
    id: mismatchVerdictID,
    status: 'SUCCESS',
    details: {
      expectedIssuer: issuer, metadataIssuer, metadataRequested: true,
      metadataEndpointsUsed: false, propertyReached: true, stopReason: 'declined-poisoned-metadata',
    },
  });
  return checks;
}

test('qualifies an issuer mismatch with otherwise valid authorization-server metadata', () => {
  assert.deepEqual(verifyRejection(mismatchFixture(), markerLine(mismatchMarker), mismatchScenario, revision), {
    ...mismatchMarker, verdictID: mismatchVerdictID, stopReason: 'declined-poisoned-metadata',
  });
  const checks = mismatchFixture();
  checks.at(-2).details.body.scopes_supported = ['read', 'write'];
  assert.doesNotThrow(() => verifyRejection(checks, markerLine(mismatchMarker), mismatchScenario, revision));
});

test('rejects issuer-mismatch evidence with a separate metadata failure', async (t) => {
  for (const [name, change] of [
    ['invalid authorization endpoint', (body) => { body.authorization_endpoint = 'invalid-url'; }],
    ['missing token endpoint', (body) => { delete body.token_endpoint; }],
    ['invalid registration endpoint', (body) => { body.registration_endpoint = 'invalid-url'; }],
    ['missing S256 support', (body) => { body.code_challenge_methods_supported = ['plain']; }],
    ['invalid advertised scope', (body) => { body.scopes_supported = ['read write']; }],
  ]) {
    await t.test(name, () => {
      const checks = mismatchFixture();
      change(checks.at(-2).details.body);
      assert.throws(() => verifyRejection(checks, markerLine(mismatchMarker), mismatchScenario, revision));
    });
  }
});

test('requires a valid OAuth exchange before attributing refusal to the callback issuer', async (t) => {
  for (const [name, change] of [
    ['incorrect token endpoint', (checks) => { checks[5].details.body.token_endpoint = `${issuer}/other-token`; }],
    ['missing S256 advertisement', (checks) => { delete checks[5].details.body.code_challenge_methods_supported; }],
    ['missing client registration', (checks) => { checks.splice(6, 2); }],
    ['failed client registration', (checks) => { checks[7].details.statusCode = 400; }],
    ['authorization client differs from registered client', (checks) => {
      checks.at(-3).details.query.client_id = 'different-client';
    }],
    ['unregistered callback', (checks) => {
      const otherRedirect = redirect.replace(':8765', ':8766');
      checks.at(-3).details.query.redirect_uri = otherRedirect;
      const headers = checks.at(-2).details.headers;
      headers.location = headers.location.replace(redirect, otherRedirect);
    }],
    ['non-stock callback registered and used throughout', (checks) => {
      const otherRedirect = redirect.replace(':8765', ':8766');
      checks[6].details.body.redirect_uris = [otherRedirect];
      checks[7].details.body.redirect_uris = [otherRedirect];
      checks.at(-3).details.query.redirect_uri = otherRedirect;
      const headers = checks.at(-2).details.headers;
      headers.location = headers.location.replace(redirect, otherRedirect);
    }],
    ['invalid S256 challenge', (checks) => { checks.at(-3).details.query.code_challenge = 'invalid challenge'; }],
    ['wrong challenge method', (checks) => { checks.at(-3).details.query.code_challenge_method = 'plain'; }],
  ]) {
    await t.test(name, () => {
      const checks = fixture();
      change(checks);
      assert.throws(() => verifyRejection(checks, markerLine(marker), scenario, revision));
    });
  }
});
