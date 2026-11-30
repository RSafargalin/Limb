// Use Node.js 24, the stock conformance runner, and two release client builds
// with -Xswiftc -DLIMB_OAUTH_CONFORMANCE (default and --traits FoundationJSON).
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { constants, accessSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const challengeScenario = 'scope-from-www-authenticate';
const metadataScenario = 'scope-from-scopes-supported';
const omittedScenario = 'scope-omitted-when-undefined';
const scenarios = [challengeScenario, metadataScenario, omittedScenario];
const allScopes = ['mcp:basic', 'mcp:read', 'mcp:write'];
const versions = ['2025-11-25', '2026-07-28'];
const runnerVersion = '0.2.0-alpha.12';
const protocolVersionKey = 'io.modelcontextprotocol/protocolVersion';
const prmPath = '/.well-known/oauth-protected-resource/mcp';
const asPath = '/.well-known/oauth-authorization-server';

function expectedScopes(scenario) {
  if (scenario === challengeScenario) return ['mcp:basic'];
  if (scenario === metadataScenario) return allScopes;
  return [];
}

export function verifyScope(query, scenario) {
  assert.ok(query && typeof query === 'object' && !Array.isArray(query), 'missing authorization query');
  assert.ok(scenarios.includes(scenario), 'unknown initial scope scenario');
  if (scenario === omittedScenario) {
    assert.ok(!Object.hasOwn(query, 'scope'), 'expected the scope parameter to be absent');
    return;
  }
  assert.equal(typeof query.scope, 'string', 'scope must be a single query parameter');
  assert.deepEqual(query.scope.split(' ').sort(), expectedScopes(scenario), 'incorrect initial scope');
}

function isRequest(check, id, method, path) {
  return check.id === id && check.details?.method === method && check.details.path === path;
}

function responseMessages(body) {
  if (typeof body !== 'string') return [body];
  return body.split(/\r?\n\r?\n/).flatMap((event) => {
    const data = event.split(/\r?\n/)
      .filter((line) => line.startsWith('data:'))
      .map((line) => line.slice(5).replace(/^ /, ''))
      .join('\n');
    return data ? [JSON.parse(data)] : [];
  });
}

export function verifyChecks(checks, scenario, version, profile) {
  assert.ok(Array.isArray(checks) && checks.length > 0, 'missing conformance checks');
  let cursor = -1;
  function next(description, matches) {
    cursor = checks.findIndex((check, index) => index > cursor && matches(check));
    assert.notEqual(cursor, -1, `missing or out of order: ${description}`);
    return checks[cursor].details;
  }

  function success(id) {
    return next(id, (check) => check.id === id && check.status === 'SUCCESS');
  }

  const draft = version === '2026-07-28';
  const handshake = draft ? 'server/discover' : 'initialize';
  function incomingMCP(method) {
    const { body } = next(`MCP ${method} request`, (check) =>
      isRequest(check, 'incoming-request', 'POST', '/mcp') &&
      check.details.mcpMethod === method);
    assert.equal(body?.jsonrpc, '2.0');
    assert.equal(body.method, method);
    assert.ok(typeof body.id === 'string' || Number.isInteger(body.id), `missing ${method} request ID`);
    if (draft) {
      // The stock mock also rejects successful draft traffic without this HTTP header.
      assert.equal(body.params?._meta?.[protocolVersionKey], version);
    } else if (method === 'initialize') {
      assert.equal(body.params?.protocolVersion, version);
    }
    return body;
  }

  incomingMCP(handshake);
  const challenge = next('MCP 401 Bearer challenge', (check) =>
    isRequest(check, 'outgoing-response', 'POST', '/mcp') &&
    check.details.mcpMethod === handshake && check.details.statusCode === 401 &&
    /^Bearer\b/i.test(check.details.headers?.['www-authenticate']));
  const wwwAuthenticate = challenge.headers['www-authenticate'];
  const prmURL = wwwAuthenticate.match(/(?: |,)resource_metadata="([^"]+)"/i)?.[1];
  assert.ok(prmURL, 'missing resource metadata URL in Bearer challenge');
  assert.equal(new URL(prmURL).pathname, prmPath);
  const challengeScope = wwwAuthenticate.match(/(?: |,)scope=(?:"([^"]*)"|([^\s,]+))/i);
  if (scenario === challengeScenario) {
    assert.equal(challengeScope?.[1] ?? challengeScope?.[2], 'mcp:basic');
  } else {
    assert.equal(challengeScope, null, 'unexpected challenge scope');
  }

  // A setup lookup may precede the 401. It cannot satisfy this ordered lookup.
  next('PRM GET after the challenge', (check) =>
    isRequest(check, 'incoming-request', 'GET', prmPath));
  assert.equal(success('prm-pathbased-requested').path, prmPath);
  const resourceMetadata = next('successful PRM response', (check) =>
    isRequest(check, 'outgoing-response', 'GET', prmPath) &&
    check.details.statusCode === 200).body;
  assert.equal(resourceMetadata?.resource, new URL('/mcp', prmURL).href);
  if (scenario === metadataScenario) {
    assert.deepEqual([...resourceMetadata.scopes_supported].sort(), allScopes);
  } else if (scenario === omittedScenario) {
    assert.ok(!Object.hasOwn(resourceMetadata, 'scopes_supported'));
  }

  next('authorization server metadata request', (check) =>
    isRequest(check, 'incoming-auth-request', 'GET', asPath));
  assert.equal(success('authorization-server-metadata').path, asPath);
  const serverMetadata = next('successful authorization server metadata response', (check) =>
    isRequest(check, 'outgoing-auth-response', 'GET', asPath) &&
    check.details.statusCode === 200).body;
  assert.deepEqual(resourceMetadata.authorization_servers, [serverMetadata?.issuer]);
  profile?.metadata({ prmURL, serverMetadata, next, success });
  const authorize = new URL(serverMetadata.authorization_endpoint);
  const tokenEndpoint = new URL(serverMetadata.token_endpoint);
  assert.equal(authorize.origin, serverMetadata.issuer);
  assert.equal(tokenEndpoint.origin, serverMetadata.issuer);

  const isAuthorization = (check) =>
    isRequest(check, 'incoming-auth-request', 'GET', authorize.pathname);
  const authorization = next('initial authorization request', isAuthorization).query;
  assert.equal(checks.findIndex(isAuthorization), cursor, 'authorization request preceded discovery');
  if (profile) profile.authorization(authorization);
  else verifyScope(authorization, scenario);
  assert.deepEqual(success('authorization-request').query, authorization);
  if (!profile) success(scenario);
  assert.equal(authorization.response_type, 'code');
  assert.match(authorization.client_id, /\S/);
  assert.match(authorization.state, /\S/);
  assert.equal(authorization.code_challenge_method, 'S256');
  assert.match(authorization.code_challenge, /^[\w-]{43}$/);
  assert.equal(authorization.resource, resourceMetadata.resource);

  const redirect = next('authorization redirect to the callback', (check) =>
    isRequest(check, 'outgoing-auth-response', 'GET', authorize.pathname) &&
    check.details.statusCode === 302);
  const callback = new URL(redirect.headers.location);
  const redirectURI = new URL(authorization.redirect_uri);
  assert.equal(callback.origin, redirectURI.origin);
  assert.equal(callback.pathname, redirectURI.pathname);
  assert.equal(callback.searchParams.get('state'), authorization.state);
  profile?.callback(callback, redirectURI, serverMetadata);
  const code = callback.searchParams.get('code');
  assert.ok(code, 'authorization callback omitted code');

  const token = next('authorization code exchange', (check) =>
    isRequest(check, 'incoming-auth-request', 'POST', tokenEndpoint.pathname)).body;
  assert.equal(token?.grant_type, 'authorization_code');
  profile?.token(token, authorization);
  assert.equal(token.code, code);
  assert.equal(token.redirect_uri, authorization.redirect_uri);
  assert.equal(token.resource, authorization.resource);
  assert.match(token.code_verifier, /^[A-Za-z0-9._~-]{43,128}$/);
  assert.equal(createHash('sha256').update(token.code_verifier).digest('base64url'), authorization.code_challenge);
  assert.equal(success('token-request').grantType, 'authorization_code');
  assert.equal(success('pkce-verifier-matches-challenge').matches, true);
  const tokenResponse = next('token endpoint issued a Bearer token', (check) =>
    isRequest(check, 'outgoing-auth-response', 'POST', tokenEndpoint.pathname) &&
    check.details.statusCode === 200 && check.details.body?.token_type === 'Bearer').body;
  assert.match(tokenResponse.access_token, /\S/);
  profile?.complete(checks, tokenResponse);

  function authenticatedMCP(method, verifyRequest, hasResult) {
    const request = incomingMCP(method);
    verifyRequest?.(request);
    // The mock records this verdict in between the request and its response.
    // Require it on this exact request, even when the client makes other reads.
    const verdict = checks[cursor + 1];
    assert.equal(verdict?.id, 'valid-bearer-token', `missing Bearer verdict for ${method}`);
    assert.equal(verdict.status, 'SUCCESS');
    assert.equal(verdict.details?.token, `${tokenResponse.access_token.slice(0, 15)}...`);
    assert.ok(Array.isArray(verdict.details.scopes), `missing Bearer scopes for ${method}`);
    assert.deepEqual([...verdict.details.scopes].sort(), profile?.bearerScopes ?? expectedScopes(scenario));
    const response = checks[cursor + 2];
    assert.ok(response && isRequest(response, 'outgoing-response', 'POST', '/mcp') &&
      response.details.mcpMethod === method && response.details.statusCode === 200 &&
      responseMessages(response.details.body).some((message) =>
        message?.jsonrpc === '2.0' && message.id === request.id && hasResult(message.result)),
    `missing matching successful ${method} response`);
    cursor += 2;
  }

  authenticatedMCP(handshake, null, (result) => draft
    ? result?.supportedVersions?.includes(version)
    : result?.protocolVersion === version);
  if (draft) {
    assert.ok(!checks.some((check) => check.id === 'incoming-request' &&
      ['initialize', 'notifications/initialized'].includes(check.details?.mcpMethod)),
    'unexpected stateful handshake for the draft revision');
  }
  authenticatedMCP('tools/list', null, (result) =>
    result?.tools?.some((tool) => tool.name === 'test-tool'));
  authenticatedMCP('tools/call', (request) => assert.equal(request.params?.name, 'test-tool'),
    (result) => result?.isError !== true &&
      result?.content?.some((item) => item.type === 'text' && item.text === 'test'));
  for (const check of checks) {
    assert.ok(['SUCCESS', 'INFO'].includes(check.status), `${check.status} ${check.id}: ${check.description}`);
  }
}

export function runStockChecks({ label: suite, versions, scenarios, verify, verifyWithClientOutput, runnerDigest, nodeArguments = [] }) {
  const [runner, defaultClient, foundationClient, ...extraArgs] = process.argv.slice(2);
  assert.ok(runner && defaultClient && foundationClient && extraArgs.length === 0,
    `usage: ${suite}.mjs <stock runner entrypoint> <default client> <FoundationJSON client>`);
  const runnerPath = resolve(runner);
  if (runnerDigest) assert.equal(createHash('sha256').update(readFileSync(runnerPath)).digest('hex'), runnerDigest);
  const clients = [['default', resolve(defaultClient)], ['FoundationJSON', resolve(foundationClient)]];
  for (const [, client] of clients) accessSync(client, constants.X_OK);
  const output = process.env.LIMB_CONFORMANCE_TEST_OUTPUT ?? mkdtempSync(join(tmpdir(), `limb-${suite}-`));
  mkdirSync(output, { recursive: true });
  console.log(`Stock runner reports: ${output}`);
  const versionResult = spawnSync(process.execPath, [runnerPath, '--version'], { encoding: 'utf8', timeout: 15_000 });
  writeFileSync(join(output, 'version.stdout'), versionResult.stdout ?? '');
  writeFileSync(join(output, 'version.stderr'), versionResult.stderr ?? '');
  assert.ifError(versionResult.error);
  assert.equal(versionResult.status, 0, versionResult.stderr);
  assert.equal(versionResult.stdout.trim(), runnerVersion, 'unexpected stock conformance runner version');

  for (const [codec, client] of clients) {
    for (const version of versions) {
      for (const scenario of scenarios) {
        const label = `${codec} / ${version} / ${scenario}`;
        const cell = join(output, `${codec}-${version}-${scenario}`);
        mkdirSync(cell);
        // The stock runner parses the command as shell words.
        let command = './client';
        if (verifyWithClientOutput) {
          symlinkSync(client, join(cell, 'fixture'));
          symlinkSync(process.execPath, join(cell, 'node'));
          const monitor = fileURLToPath(new URL('./required-matrix-client.mjs', import.meta.url));
          symlinkSync(monitor, join(cell, 'client.mjs'));
          command = `./node ./client.mjs ${version}`;
        } else {
          symlinkSync(client, join(cell, 'client'));
        }
        const result = spawnSync(process.execPath, [
          ...nodeArguments, runnerPath, 'client', '--command', command, '--scenario', `auth/${scenario}`,
          '--spec-version', version, '--output-dir', 'reports',
        ], { cwd: cell, encoding: 'utf8', timeout: 45_000, maxBuffer: 4 * 1024 * 1024 });
        writeFileSync(join(cell, 'runner.stdout'), result.stdout ?? '');
        writeFileSync(join(cell, 'runner.stderr'), result.stderr ?? '');
        writeFileSync(join(cell, 'runner.exit.json'),
          JSON.stringify({ status: result.status, signal: result.signal, error: result.error?.message }) + '\n');
        try {
          assert.ifError(result.error);
          assert.ok(!/^SKIPPED:/m.test(result.stdout + result.stderr), 'stock runner skipped the scenario');
          const reportDirectory = join(cell, 'reports', 'auth');
          const reports = readdirSync(reportDirectory).filter((name) => name.startsWith(`${scenario}-`));
          assert.equal(reports.length, 1, 'expected one fresh stock runner report');
          const report = join(reportDirectory, reports[0]);
          const checks = JSON.parse(readFileSync(join(report, 'checks.json'), 'utf8'));
          if (verifyWithClientOutput) {
            const receipt = JSON.parse(readFileSync(join(cell, 'fixture-process.json'), 'utf8'));
            assert.deepEqual(receipt, { code: 0, signal: null },
              `fixture did not exit cleanly: ${JSON.stringify(receipt)}`);
            const stdout = readFileSync(join(report, 'stdout.txt'), 'utf8');
            assert.equal(stdout, readFileSync(join(cell, 'fixture.stdout'), 'utf8'), 'stock stdout differs from fixture stdout');
            verifyWithClientOutput(checks, stdout, scenario, version, result.stderr, cell);
          } else {
            verify(checks, scenario, version);
          }
          assert.equal(result.status, 0, `stock runner exited with status ${result.status}`);
          assert.match(result.stderr, /OVERALL: PASSED/, 'stock runner did not report a pass');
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
  runStockChecks({ label: 'auth-initial-scopes', versions, scenarios, verify: verifyChecks });
}
