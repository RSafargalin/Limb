import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';
import { runStockChecks, verifyChecks } from './auth-initial-scopes.mjs';

const revision = '2026-07-28';
const offline = 'offline-access-scope';
const unsupported = 'offline-access-not-supported';
const withIssuer = 'iss-supported';
const withoutIssuer = 'iss-not-advertised';
const scenarios = [offline, unsupported, withIssuer, withoutIssuer];
const verdicts = {
  [offline]: ['sep-2207-client-metadata-grant-types', 'sep-2207-offline-access-requested'],
  [unsupported]: ['sep-2207-offline-access-not-requested'],
  [withIssuer]: ['sep-2468-client-compare-iss-supported'],
  [withoutIssuer]: ['sep-2468-client-proceed-no-iss'],
};

function loopback(value, pathname) {
  const url = new URL(value);
  assert.equal(url.protocol, 'http:');
  assert.ok(['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname), `non-loopback URL: ${url.origin}`);
  assert.ok(url.port);
  assert.equal(url.username + url.password + url.search + url.hash, '');
  if (pathname !== undefined) assert.equal(url.pathname, pathname);
  return url;
}

function exactScopes(value, expected) {
  assert.equal(typeof value, 'string');
  assert.deepEqual(value.split(' ').sort(), expected);
}

export function verifyModernPositive(checks, scenario, version) {
  assert.equal(version, revision);
  assert.ok(scenarios.includes(scenario));
  const scopes = scenario === offline ? ['mcp:basic', 'offline_access'] : ['mcp:basic', 'mcp:read'];
  let registration, clientID;
  verifyChecks(checks, scenario, version, {
    metadata({ prmURL, serverMetadata, next, success }) {
      loopback(prmURL, '/.well-known/oauth-protected-resource/mcp');
      const issuer = loopback(serverMetadata.issuer, '/').origin;
      for (const [field, path] of [
        ['authorization_endpoint', '/authorize'],
        ['token_endpoint', '/token'],
        ['registration_endpoint', '/register'],
      ]) {
        assert.equal(loopback(serverMetadata[field], path).origin, issuer);
      }
      if (scenario === withIssuer) assert.equal(serverMetadata.authorization_response_iss_parameter_supported, true);
      if (scenario === withoutIssuer) assert.ok(!Object.hasOwn(serverMetadata, 'authorization_response_iss_parameter_supported'));
      if (scenario === offline || scenario === unsupported) {
        assert.deepEqual([...serverMetadata.scopes_supported].sort(), scopes);
      }
      if (scenario !== offline) return;
      registration = next('actual DCR POST', (check) => check.id === 'incoming-auth-request'
        && check.details.method === 'POST' && check.details.path === '/register').body;
      assert.deepEqual([...registration.grant_types].sort(), ['authorization_code', 'refresh_token']);
      assert.equal(registration.token_endpoint_auth_method, 'none');
      assert.equal(success(verdicts[offline][0]).registrationMethod, 'DCR');
      const response = next('DCR response', (check) => check.id === 'outgoing-auth-response'
        && check.details.method === 'POST' && check.details.path === '/register' && check.details.statusCode === 201);
      clientID = response.body.client_id;
      assert.match(clientID, /\S/);
    },
    authorization(query) {
      if (scenario === offline || scenario === unsupported) exactScopes(query.scope, scopes);
      if (scenario === offline) {
        assert.equal(query.client_id, clientID);
        assert.deepEqual(registration.redirect_uris, [query.redirect_uri]);
      }
    },
    callback(callback, redirectURI, metadata) {
      loopback(redirectURI.href);
      assert.equal(callback.searchParams.getAll('state').length, 1);
      assert.equal(callback.searchParams.getAll('code').length, 1);
      if (scenario === withIssuer) assert.deepEqual(callback.searchParams.getAll('iss'), [metadata.issuer]);
      if (scenario === withoutIssuer) assert.ok(!callback.searchParams.has('iss'));
    },
    token(body, authorization) {
      assert.equal(body.client_id, authorization.client_id);
      if (scenario === offline) exactScopes(body.scope, scopes);
      if (scenario === unsupported && Object.hasOwn(body, 'scope')) {
        assert.equal(typeof body.scope, 'string');
        assert.ok(!body.scope.split(' ').includes('offline_access'));
      }
    },
    complete(records, token) {
      for (const id of verdicts[scenario]) {
        assert.deepEqual(records.filter((check) => check.id === id).map((check) => check.status),
          ['SUCCESS'], `expected one dedicated SUCCESS for ${id}`);
      }
      if (scenario === offline) assert.ok(!Object.hasOwn(token, 'refresh_token'));
    },
    bearerScopes: scenario === offline || scenario === unsupported ? scopes : [],
  });
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  runStockChecks({
    label: 'auth-modern-positive', versions: [revision], scenarios, verify: verifyModernPositive,
    runnerDigest: 'b56fb575e61edaac83c2008af40a6a78b47815c4038a02a9b04cd336d38832a0',
  });
}
