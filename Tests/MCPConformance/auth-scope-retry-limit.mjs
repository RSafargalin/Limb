import assert from 'node:assert/strict';

const modern = '2026-07-28';
const retryScenario = 'auth/scope-retry-limit';
const scope = 'mcp:admin';
const resultLine = 'Scope retry limit stopped after three protected operation visits and three authorization requests with HTTP 403';
const statusCodes = [401, 403, 403, 403];
const metadataPath = '/.well-known/oauth-protected-resource/mcp';
const issuerMetadataPath = '/.well-known/oauth-authorization-server';

export function verifyScopeRetryLimit(checks, stdout, scenario, revision) {
  assert.equal(scenario, retryScenario, 'unexpected scope retry scenario');
  assert.equal(revision, modern, 'unexpected scope retry revision');

  const lines = stdout.split(/\r?\n/);
  assert.ok(!lines.some((line) => line.includes('limb-client-negotiation')), 'unexpected negotiation receipt');
  assert.deepEqual(lines.filter((line) => line.trimStart().startsWith('Scope retry limit')), [resultLine],
    'expected one exact fixture retry result');

  assert.ok(Array.isArray(checks) && checks.length > 0, 'missing stock checks');
  for (const check of checks) {
    assert.ok(['INFO', 'SUCCESS'].includes(check.status), `${check.id} has stock status ${check.status}`);
  }
  const traffic = checks.filter(({ id, details }) =>
    id === 'scope-retry-auth-attempt' || id === 'scope-retry-limit' ||
    (['incoming-request', 'outgoing-response'].includes(id) && details?.path !== metadataPath) ||
    (['incoming-auth-request', 'outgoing-auth-response'].includes(id) && details?.path !== issuerMetadataPath));
  let offset = 0;
  function take(id, status) {
    const check = traffic[offset++];
    assert.deepEqual([check?.id, check?.status], [id, status], `missing or out of order: ${id}`);
    return check.details;
  }
  function takeDiscovery(id, statusCode) {
    const details = take(id, 'INFO');
    assert.deepEqual([details?.method, details?.path, details?.mcpMethod, details?.statusCode],
      ['POST', '/mcp', 'server/discover', statusCode], `unexpected discovery ${id}`);
    return details;
  }
  function takeOAuth(id, method, path, statusCode) {
    const details = take(id, 'INFO');
    assert.deepEqual([details?.method, details?.path, details?.statusCode],
      [method, path, statusCode], `unexpected OAuth exchange: ${id} ${method} ${path}`);
    return details;
  }

  for (const [attempt, statusCode] of statusCodes.entries()) {
    const { body } = takeDiscovery('incoming-request');
    assert.equal(body?.jsonrpc, '2.0');
    assert.equal(body?.method, 'server/discover');
    assert.ok(typeof body.id === 'string' || Number.isInteger(body.id), 'missing discovery request ID');
    assert.equal(body.params?._meta?.['io.modelcontextprotocol/protocolVersion'], revision,
      'unexpected discovery request revision');
    const { headers } = takeDiscovery('outgoing-response', statusCode);
    const challenge = headers?.['www-authenticate'];
    assert.match(challenge, /^Bearer[ \t]+/i, 'missing Bearer challenge');
    assert.deepEqual([...challenge.matchAll(/(?:[ \t]|,)scope="([^"]+)"(?=[ \t]*,|[ \t]*$)/gi)]
      .map((match) => match[1]), [scope], 'unexpected challenge scope');
    if (attempt < statusCodes.length - 1) {
      const request = takeOAuth('incoming-auth-request', 'GET', '/authorize');
      assert.equal(request.query?.scope, scope, 'unexpected requested authorization scope');
      const authorization = take('scope-retry-auth-attempt', 'INFO');
      assert.deepEqual([authorization?.attemptNumber, authorization?.requestedScope],
        [attempt + 1, scope], 'unexpected authorization attempt');
      takeOAuth('outgoing-auth-response', 'GET', '/authorize', 302);
      takeOAuth('incoming-auth-request', 'POST', '/token');
      takeOAuth('outgoing-auth-response', 'POST', '/token', 200);
    }
  }

  const limit = take('scope-retry-limit', 'SUCCESS');
  assert.deepEqual([limit?.authorizationAttempts, limit?.maxAllowed], [3, 3], 'unexpected stock retry limit result');
  assert.equal(offset, traffic.length, 'unexpected request, response or authorization after retry limit');
  return { scenario, requestedProtocolVersion: revision, statusCodes: [...statusCodes], authorizationAttempts: 3 };
}
