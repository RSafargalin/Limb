import assert from 'node:assert/strict';
import test from 'node:test';
import { verifyChecks, verifyScope } from './auth-initial-scopes.mjs';

test('uses exactly the challenge scope', () => {
  const scenario = 'scope-from-www-authenticate';
  verifyScope({ scope: 'mcp:basic' }, scenario);
  assert.throws(() => verifyScope({ scope: 'mcp:basic mcp:read' }, scenario), /incorrect initial scope/);
  assert.throws(() => verifyScope({ scope: ['mcp:basic', 'mcp:basic'] }, scenario), /single query parameter/);
});

test('requires the exact metadata scope set without repeated tokens', () => {
  const scenario = 'scope-from-scopes-supported';
  verifyScope({ scope: 'mcp:write mcp:basic mcp:read' }, scenario);
  assert.throws(() => verifyScope({ scope: 'mcp:basic mcp:read' }, scenario), /incorrect initial scope/);
  assert.throws(() => verifyScope({ scope: 'mcp:basic mcp:read mcp:write mcp:read' }, scenario), /incorrect initial scope/);
});

test('distinguishes an absent scope parameter from an empty or malformed parameter', () => {
  const scenario = 'scope-omitted-when-undefined';
  verifyScope({ response_type: 'code' }, scenario);
  for (const scope of ['', ' ', undefined, [], { value: '' }]) {
    assert.throws(() => verifyScope({ scope }, scenario), /scope parameter to be absent/);
  }
  assert.throws(() => verifyScope(undefined, scenario), /missing authorization query/);
});

test('a setup PRM lookup before the resource challenge cannot prove SDK discovery', () => {
  const prmPath = '/.well-known/oauth-protected-resource/mcp';
  const version = '2025-11-25';
  const checks = [
    { id: 'incoming-request', status: 'INFO', details: { method: 'GET', path: prmPath } },
    { id: 'prm-pathbased-requested', status: 'SUCCESS', details: { path: prmPath } },
    {
      id: 'incoming-request', status: 'INFO',
      details: {
        method: 'POST', path: '/mcp', mcpMethod: 'initialize',
        body: { jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: version } },
      },
    },
    {
      id: 'outgoing-response', status: 'INFO',
      details: {
        method: 'POST', path: '/mcp', mcpMethod: 'initialize', statusCode: 401,
        headers: { 'www-authenticate': `Bearer resource_metadata="http://localhost:1234${prmPath}"` },
      },
    },
  ];
  assert.throws(() => verifyChecks(checks, 'scope-omitted-when-undefined', version), /PRM GET after the challenge/);
});
