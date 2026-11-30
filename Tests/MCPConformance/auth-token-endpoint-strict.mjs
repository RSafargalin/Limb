// A local peer verifies credentials that cannot be recovered from stock reports.
// Usage: node auth-token-endpoint-strict.mjs <default client> <FoundationJSON client>
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { createServer } from 'node:http';
import { resolve } from 'node:path';
import { promisify } from 'node:util';
import { authMethods, revisions, scenarioFor } from './auth-token-endpoint.mjs';

const execute = promisify(execFile);
const prm = '/.well-known/oauth-protected-resource/mcp';
const metadata = '/.well-known/oauth-authorization-server';
const registration = '/oauth/client-registration';
const registrationRedirect = '/oauth/forwarded-registration';
const authorize = '/authorize';
const token = '/token';
const formEncode = (value) => new URLSearchParams([['v', value]]).toString().slice(2);
const protocolKey = 'io.modelcontextprotocol/protocolVersion';
const info = { name: 'strict-auth-peer', version: '1' };

function json(response, status, body) {
  response.writeHead(status, { 'content-type': 'application/json' }).end(JSON.stringify(body));
}

async function readBody(request) {
  const chunks = [];
  for await (const chunk of request) chunks.push(chunk);
  return Buffer.concat(chunks).toString('utf8');
}

function single(form, key, value) {
  const values = form.getAll(key);
  assert.ok(values.length === 1 && values[0] === value, `wrong or repeated ${key}`);
}

function checkCredentials(request, form, method, clientID, clientSecret) {
  const auth = request.headersDistinct.authorization ?? [];
  if (method === 'client_secret_basic') {
    const encoded = Buffer.from(formEncode(clientID) + ':' + formEncode(clientSecret)).toString('base64');
    assert.ok(auth.length === 1 && /^Basic /i.test(auth[0]) && auth[0].slice(6) === encoded,
      'Basic header did not contain the exact form-encoded credentials');
    assert.ok(!form.has('client_id') && !form.has('client_secret'), 'Basic duplicated credentials in the form');
  } else {
    assert.equal(auth.length, 0, 'unexpected Authorization header on token request');
    single(form, 'client_id', clientID);
    if (method === 'client_secret_post') {
      single(form, 'client_secret', clientSecret);
    } else {
      assert.ok(!form.has('client_secret'), 'public client sent a secret');
    }
  }
  assert.ok(!form.has('client_assertion') && !form.has('client_assertion_type'), 'unexpected client assertion');
}

async function listen(server) {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  return `http://127.0.0.1:${server.address().port}`;
}

async function close(server) {
  if (!server?.listening) return;
  await new Promise((done) => {
    server.close(done);
    server.closeAllConnections();
  });
}

async function runCell(client, method, revision, control) {
  const clientID = `test id:+%/&=${randomUUID()}`;
  const clientSecret = method === 'none' ? undefined : `test secret:/?+%&=${randomUUID()}`;
  const code = randomUUID();
  const accessToken = randomUUID();
  const draft = revision === '2026-07-28';
  const handshake = draft ? 'server/discover' : 'initialize';
  let stage = 'waiting for registration';
  let origin;
  let redirectURI;
  let codeChallenge;
  let challenged = false;
  let resourceMetadataRead = false;
  let authorityMetadataRead = false;
  let firstError;
  let trapOrigin;
  let trapRequests = 0;
  let registrationRequests = 0;
  const trap = control === 'different port' ? createServer((_, response) => {
    trapRequests++;
    response.writeHead(400).end();
  }) : undefined;

  async function serve(request, response) {
    const url = new URL(request.url, origin);
    const pathname = url.pathname;
    if (control) {
      assert.ok(pathname !== authorize && pathname !== token, 'client continued OAuth after invalid registration');
      assert.ok(pathname !== registrationRedirect, 'client followed the registration redirect');
    }
    if (request.method === 'GET' && pathname === prm) {
      if (challenged) resourceMetadataRead = true;
      return json(response, 200, { resource: origin + '/mcp', authorization_servers: [origin] });
    }
    if (request.method === 'GET' && pathname === metadata) {
      if (resourceMetadataRead) authorityMetadataRead = true;
      return json(response, 200, {
        issuer: origin,
        authorization_endpoint: origin + authorize,
        token_endpoint: origin + token,
        registration_endpoint: (trapOrigin ?? origin) + registration,
        response_types_supported: ['code'],
        grant_types_supported: ['authorization_code'],
        code_challenge_methods_supported: ['S256'],
        token_endpoint_auth_methods_supported: [method],
      });
    }
    if (request.method === 'POST' && pathname === registration) {
      registrationRequests++;
      assert.ok(authorityMetadataRead, 'registration preceded SDK metadata discovery');
      assert.equal(stage, 'waiting for registration', 'unexpected registration request');
      const record = JSON.parse(await readBody(request));
      assert.ok(record.token_endpoint_auth_method === method,
        'registration requested a different token endpoint authentication method');
      assert.ok(['native', 'web'].includes(record.application_type), 'incorrect application type');
      assert.equal(record.redirect_uris?.length, 1);
      redirectURI = new URL(record.redirect_uris[0]);
      assert.equal(redirectURI.protocol, 'http:');
      assert.ok(['localhost', '127.0.0.1', '[::1]'].includes(redirectURI.hostname), 'callback was not local');
      stage = 'waiting for authorization';
      if (control === 'registration redirect') {
        return response.writeHead(307, { location: origin + registrationRedirect }).end();
      }
      const issuedSecret = control === 'public client secret' ? randomUUID() : clientSecret;
      return json(response, 201, {
        client_id: clientID,
        ...(issuedSecret === undefined ? {} : { client_secret: issuedSecret }),
        token_endpoint_auth_method: control === 'wrong returned method' ? 'client_secret_post' : method,
        redirect_uris: record.redirect_uris,
      });
    }
    if (request.method === 'GET' && pathname === authorize) {
      assert.equal(stage, 'waiting for authorization', 'unexpected authorization request');
      single(url.searchParams, 'client_id', clientID);
      single(url.searchParams, 'redirect_uri', redirectURI.href);
      single(url.searchParams, 'response_type', 'code');
      single(url.searchParams, 'code_challenge_method', 'S256');
      single(url.searchParams, 'resource', origin + '/mcp');
      codeChallenge = url.searchParams.get('code_challenge');
      assert.match(codeChallenge ?? '', /^[\w-]{43}$/);
      const state = url.searchParams.get('state');
      assert.ok(state, 'missing authorization state');
      const callback = new URL(redirectURI);
      callback.searchParams.set('code', code);
      callback.searchParams.set('state', state);
      stage = 'waiting for token exchange';
      return response.writeHead(302, { location: callback.href }).end();
    }
    if (request.method === 'POST' && pathname === token) {
      assert.equal(stage, 'waiting for token exchange', 'unexpected token request');
      assert.match(request.headers['content-type'] ?? '', /^application\/x-www-form-urlencoded(?:;|$)/i);
      const form = new URLSearchParams(await readBody(request));
      checkCredentials(request, form, method, clientID, clientSecret);
      single(form, 'grant_type', 'authorization_code');
      single(form, 'code', code);
      single(form, 'redirect_uri', redirectURI.href);
      single(form, 'resource', origin + '/mcp');
      const verifier = form.get('code_verifier');
      assert.match(verifier ?? '', /^[A-Za-z0-9._~-]{43,128}$/);
      single(form, 'code_verifier', verifier);
      assert.equal(createHash('sha256').update(verifier).digest('base64url'), codeChallenge);
      stage = 'waiting for protected handshake';
      return json(response, 200, { access_token: accessToken, token_type: 'Bearer', expires_in: 3600 });
    }
    if (pathname !== '/mcp' || request.method !== 'POST') {
      return response.writeHead(404).end();
    }
    const mcp = JSON.parse(await readBody(request));
    assert.equal(mcp.jsonrpc, '2.0');
    if (draft) {
      assert.equal(request.headers['mcp-protocol-version'], revision);
      assert.equal(mcp.params?._meta?.[protocolKey], revision);
    } else if (mcp.method === 'initialize') {
      assert.equal(mcp.params?.protocolVersion, revision);
    }
    if (!request.headers.authorization) {
      assert.equal(mcp.method, handshake);
      challenged = true;
      return response.writeHead(401, {
        'www-authenticate': `Bearer resource_metadata="${origin + prm}"`,
      }).end();
    }
    assert.ok(request.headers.authorization === `Bearer ${accessToken}`, 'missing token issued by this peer');
    if (!draft && mcp.method === 'notifications/initialized') {
      assert.ok(['waiting for tools/list', 'waiting for tools/call'].includes(stage),
        'initialize notification arrived outside the initialized phase');
      return response.writeHead(202).end();
    }
    let result;
    if (mcp.method === handshake) {
      assert.equal(stage, 'waiting for protected handshake', 'unexpected protected handshake');
      stage = 'waiting for tools/list';
      result = draft ? {
        supportedVersions: [revision], capabilities: { tools: {} },
        _meta: { 'io.modelcontextprotocol/serverInfo': info },
      } : { protocolVersion: revision, capabilities: { tools: {} }, serverInfo: info };
    } else if (mcp.method === 'tools/list') {
      assert.ok(['waiting for tools/list', 'waiting for tools/call'].includes(stage),
        'tool list arrived outside the protected MCP phase');
      stage = 'waiting for tools/call';
      result = { tools: [{ name: 'test-tool', inputSchema: { type: 'object' } }] };
    } else {
      assert.ok(mcp.method === 'tools/call', 'unexpected protected MCP method');
      assert.equal(stage, 'waiting for tools/call', 'tool call arrived before the protected tool list');
      assert.equal(mcp.params?.name, 'test-tool');
      stage = 'completed tools/call';
      result = { content: [{ type: 'text', text: 'test' }] };
    }
    if (draft) {
      result.resultType = 'complete';
      if (mcp.method !== 'tools/call') Object.assign(result, { cacheScope: 'private', ttlMs: 0 });
    }
    return json(response, 200, { jsonrpc: '2.0', id: mcp.id, result });
  }

  const server = createServer((request, response) => {
    serve(request, response).catch((error) => {
      firstError ??= error;
      json(response, 400, { error: request.url === token ? 'invalid_client' : 'invalid_request' });
    });
  });
  let executionError;
  try {
    origin = await listen(server);
    if (trap) trapOrigin = await listen(trap);
    await execute(client, [origin + '/mcp'], {
      env: { ...process.env, MCP_CONFORMANCE_SCENARIO: scenarioFor(method), MCP_CONFORMANCE_PROTOCOL_VERSION: revision },
      timeout: 20_000,
    }).catch((error) => { executionError = error; });
    if (firstError instanceof SyntaxError) throw new Error('strict peer received invalid request JSON');
    if (firstError) throw firstError;
    if (control) {
      assert.ok(authorityMetadataRead, 'client exited before the authority supplied registration metadata');
      assert.equal(registrationRequests, trap ? 0 : 1, 'unexpected number of registration requests');
      assert.equal(trapRequests, 0, 'client contacted the other port');
      assert.ok(Number.isInteger(executionError?.code) && executionError.code > 0 && !executionError.signal,
        'client did not reject the registration');
      return;
    }
    const clientExit = executionError?.signal ?? executionError?.code;
    const lastStage = stage === 'waiting for registration' && !authorityMetadataRead
      ? resourceMetadataRead ? 'waiting for authorization server metadata'
        : challenged ? 'waiting for protected resource metadata' : 'waiting for the initial MCP request'
      : stage;
    assert.ok(stage === 'completed tools/call',
      `strict peer stopped while ${lastStage}${clientExit === undefined ? '' : ` (client exit ${clientExit})`}`);
    assert.ok(!executionError, `client exited after tools/call with ${clientExit}`);
  } finally {
    await Promise.all([close(server), close(trap)]);
  }
}

const [defaultClient, foundationClient, ...extra] = process.argv.slice(2);
assert.ok(defaultClient && foundationClient && extra.length === 0,
  'usage: auth-token-endpoint-strict.mjs <default client> <FoundationJSON client>');
const clients = [['default', resolve(defaultClient)], ['FoundationJSON', resolve(foundationClient)]];
const negativeControls = [
  ['client_secret_basic', 'different port'],
  ['client_secret_basic', 'registration redirect'],
  ['client_secret_basic', 'wrong returned method'],
  ['none', 'public client secret'],
];
for (const [codec, client] of clients) {
  for (const revision of revisions) {
    const cases = [...authMethods.map((method) => [method]), ...negativeControls];
    for (const [method, control] of cases) {
      const label = [codec, revision, scenarioFor(method), control].filter(Boolean).join(' / ');
      try {
        await runCell(client, method, revision, control);
        console.log(`PASS ${label}`);
      } catch (error) {
        console.error(`FAIL ${label}: ${error.message}`);
        process.exitCode = 1;
      }
    }
  }
}
