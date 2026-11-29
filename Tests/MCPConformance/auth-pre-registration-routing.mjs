// Use the two opt-in fixture builds described in auth-pre-registration.mjs.
// Usage: node Tests/MCPConformance/auth-pre-registration-routing.mjs <default client> <FoundationJSON client>
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { resolve } from 'node:path';

const scenario = 'auth/pre-registration';
const versions = ['2025-11-25', '2026-07-28'];
const protectedResourcePath = '/.well-known/oauth-protected-resource/mcp';
const authorizationMetadataPath = '/.well-known/oauth-authorization-server';
const cases = [
  ['challenge names a foreign metadata port', 'challenge', 'resource:POST /mcp'],
  ['resource metadata redirects to a foreign port', 'redirect', `resource:GET ${protectedResourcePath}`],
  ['resource metadata names a foreign authorization server', 'issuer', `resource:GET ${protectedResourcePath}`],
  ['authorization metadata names a foreign authorization endpoint', 'authorize', `authorization:GET ${authorizationMetadataPath}`],
  ['authorization metadata names a foreign token endpoint', 'token', `authorization:GET ${authorizationMetadataPath}`],
];

async function listen(servers, handler) {
  const server = createServer(handler);
  await new Promise((ready, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', ready);
  });
  servers.push(server);
  return `http://localhost:${server.address().port}`;
}

function json(response, status, body, headers = {}) {
  response.writeHead(status, { 'Content-Type': 'application/json', ...headers });
  response.end(JSON.stringify(body));
}

function runClient(client, resource, issuer, version) {
  return new Promise((finished, reject) => {
    const processResult = spawn(client, [resource], {
      env: {
        ...process.env,
        MCP_CONFORMANCE_SCENARIO: scenario,
        MCP_CONFORMANCE_PROTOCOL_VERSION: version,
        MCP_CONFORMANCE_CONTEXT: JSON.stringify({
          name: scenario,
          issuer,
          client_id: 'routing-fixture-client',
          client_secret: 'routing-fixture-secret',
        }),
      },
      stdio: ['ignore', 'ignore', 'pipe'],
    });
    let stderr = '';
    processResult.stderr.setEncoding('utf8').on('data', (chunk) => { stderr += chunk; });
    processResult.on('error', reject);
    const timeout = setTimeout(() => processResult.kill('SIGKILL'), 10_000);
    processResult.on('close', (code, signal) => {
      clearTimeout(timeout);
      finished({ code, signal, stderr });
    });
  });
}

async function verifyRouteRejection(client, version, injection, expectedStage) {
  const servers = [];
  const allowedRequests = [];
  const foreignRequests = [];
  try {
    const foreignOrigin = await listen(servers, (request, response) => {
      const { pathname } = new URL(request.url, 'http://localhost');
      foreignRequests.push(`${request.method} ${pathname}`);
      json(response, 404, { error: 'foreign listener must never receive a request' });
    });
    const issuer = await listen(servers, (request, response) => {
      const url = new URL(request.url, 'http://localhost');
      allowedRequests.push(`authorization:${request.method} ${url.pathname}`);
      if (url.pathname === authorizationMetadataPath) {
        return json(response, 200, {
          issuer,
          authorization_endpoint: `${injection === 'authorize' ? foreignOrigin : issuer}/authorize`,
          token_endpoint: `${injection === 'token' ? foreignOrigin : issuer}/token`,
          response_types_supported: ['code'],
          grant_types_supported: ['authorization_code', 'refresh_token'],
          code_challenge_methods_supported: ['S256'],
          authorization_response_iss_parameter_supported: true,
          token_endpoint_auth_methods_supported: ['client_secret_basic'],
        });
      }
      if (url.pathname === '/authorize' && url.searchParams.has('redirect_uri')) {
        const callback = new URL(url.searchParams.get('redirect_uri'));
        callback.searchParams.set('code', 'routing-fixture-authorization-code');
        callback.searchParams.set('state', url.searchParams.get('state') ?? '');
        callback.searchParams.set('iss', issuer);
        response.writeHead(302, { Location: callback.href }).end();
        return;
      }
      json(response, 404, { error: 'unexpected authorization-server request' });
    });
    const resourceOrigin = await listen(servers, (request, response) => {
      const url = new URL(request.url, 'http://localhost');
      allowedRequests.push(`resource:${request.method} ${url.pathname}`);
      if (url.pathname === '/mcp') {
        const locator = `${injection === 'challenge' ? foreignOrigin : resourceOrigin}${protectedResourcePath}`;
        return json(response, 401, { error: 'invalid_token' }, {
          'WWW-Authenticate': `Bearer error="invalid_token", resource_metadata="${locator}"`,
        });
      }
      if (url.pathname === protectedResourcePath || url.pathname === '/.well-known/oauth-protected-resource') {
        if (injection === 'redirect') {
          response.writeHead(302, { Location: `${foreignOrigin}${protectedResourcePath}` }).end();
          return;
        }
        return json(response, 200, {
          resource: `${resourceOrigin}/mcp`,
          authorization_servers: [injection === 'issuer' ? foreignOrigin : issuer],
        });
      }
      json(response, 404, { error: 'unexpected protected-resource request' });
    });
    const result = await runClient(client, `${resourceOrigin}/mcp`, issuer, version);
    assert.deepEqual(foreignRequests, [], 'an unauthorized origin received HTTP requests');
    assert.ok(allowedRequests.includes(expectedStage),
      `client did not reach ${expectedStage}; observed: ${allowedRequests.join(', ')}\n${result.stderr}`);
    assert.equal(result.signal, null, `client was terminated by ${result.signal}\n${result.stderr}`);
    assert.ok(Number.isInteger(result.code) && result.code > 0, 'client accepted unauthorized OAuth routing');
  } finally {
    await Promise.all(servers.map((server) => new Promise((closed) => {
      server.close(closed);
      server.closeAllConnections();
    })));
  }
}

const [defaultClient, foundationClient, ...extraArgs] = process.argv.slice(2);
assert.ok(defaultClient && foundationClient && extraArgs.length === 0,
  'usage: auth-pre-registration-routing.mjs <default client> <FoundationJSON client>');
const clients = [['default', resolve(defaultClient)], ['FoundationJSON', resolve(foundationClient)]];
for (const [codec, client] of clients) {
  for (const version of versions) {
    for (const [description, injection, expectedStage] of cases) {
      const label = `${codec} / ${version} / ${description}`;
      try {
        await verifyRouteRejection(client, version, injection, expectedStage);
        console.log(`PASS ${label}`);
      } catch (error) {
        console.error(`FAIL ${label}: ${error.message}`);
        process.exitCode = 1;
      }
    }
  }
}
