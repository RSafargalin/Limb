import assert from "node:assert/strict";
import test from "node:test";
import { verifyScopeRetryLimit } from "./auth-scope-retry-limit.mjs";

import {
  attemptID, discovery, outcome, revision, revisionKey, scenario, scope, stdout, trace,
} from "./auth-scope-retry-limit.test-fixture.mjs";

const requests = (checks) => checks.filter(({ id, details }) => id === "incoming-request" && details?.path === "/mcp");
const responses = (checks) => checks.filter(({ id, details }) => id === "outgoing-response" && details?.path === "/mcp");

test("qualifies three observed scope retries and four denied discoveries with the exact client outcome", () => {
  const proof = verifyScopeRetryLimit(trace(), stdout, scenario, revision);
  assert.ok(proof && typeof proof === "object");
});

test("rejects fewer or more retries even when stock reports success", () => {
  for (const attempts of [1, 2, 4]) {
    assert.throws(() => verifyScopeRetryLimit(trace(attempts), stdout, scenario, revision), `attempts=${attempts}`);
  }
});

test("requires alternating discovery requests and responses with the complete status sequence", () => {
  const cases = new Map([
    ["successful discovery", (checks) => { responses(checks)[2].details.statusCode = 200; }],
    ["403 before initial 401", (checks) => {
      const [initial, retry] = responses(checks);
      [initial.details, retry.details] = [retry.details, initial.details];
    }],
    ["response before its request", (checks) => {
      const index = checks.indexOf(requests(checks)[2]);
      [checks[index], checks[index + 1]] = [checks[index + 1], checks[index]];
    }],
    ["unmatched request", (checks) => { checks.push(discovery(403)[0]); }],
    ["unmatched response", (checks) => { checks.push(discovery(403)[1]); }],
    ["wrong scope challenge", (checks) => {
      const headers = responses(checks)[2].details.headers;
      headers["www-authenticate"] = headers["www-authenticate"].replace(scope, "mcp:read");
    }],
  ]);
  for (const [label, mutate] of cases) {
    const checks = trace();
    mutate(checks);
    assert.throws(() => verifyScopeRetryLimit(checks, stdout, scenario, revision), label);
  }
});

test("binds the attempted scope and attempt sequence to the observed denials and final verdict", () => {
  const cases = new Map([
    ["wrong requested scope", (checks) => {
      checks.find(({ id }) => id === attemptID).details.requestedScope = "mcp:read";
    }],
    ["attempt outside its denial interval", (checks) => {
      const index = checks.findIndex(({ id }) => id === attemptID);
      checks.push(...checks.splice(index, 1));
    }],
    ["repeated attempt number", (checks) => {
      checks.filter(({ id }) => id === attemptID)[1].details.attemptNumber = 1;
    }],
    ["incorrect stock attempt count", (checks) => { checks.at(-1).details.authorizationAttempts = 2; }],
    ["incorrect stock maximum", (checks) => { checks.at(-1).details.maxAllowed = 4; }],
    ["failed stock verdict", (checks) => { checks.at(-1).status = "FAILURE"; }],
    ["duplicate stock verdict", (checks) => { checks.push(structuredClone(checks.at(-1))); }],
  ]);
  for (const [label, mutate] of cases) {
    const checks = trace();
    mutate(checks);
    assert.throws(() => verifyScopeRetryLimit(checks, stdout, scenario, revision), label);
  }
});

test("requires modern protocol provenance on every discovery and the intended scenario", () => {
  assert.throws(() => verifyScopeRetryLimit(trace(), stdout, scenario, "2025-11-25"));
  assert.throws(() => verifyScopeRetryLimit(trace(), stdout, "auth/insufficient-scope", revision));
  for (const invalidRevision of [undefined, "2025-11-25"]) {
    const checks = trace();
    requests(checks)[2].details.body.params._meta[revisionKey] = invalidRevision;
    assert.throws(() => verifyScopeRetryLimit(checks, stdout, scenario, revision));
  }
  const checks = trace();
  requests(checks)[1].details.body.jsonrpc = "1.0";
  assert.throws(() => verifyScopeRetryLimit(checks, stdout, scenario, revision));
});

test("requires a single exact client outcome and absence of a negotiation receipt", () => {
  const fakeOutcome = JSON.stringify({ scenario, statusCode: 403, authorizationAttempts: 3 });
  const negotiation = JSON.stringify({
    kind: "limb-client-negotiation", scenario, requestedProtocolVersion: revision, negotiatedProtocolVersion: revision,
  });
  for (const output of [
    `Completed ${scenario}\n`,
    `${fakeOutcome}\n`,
    `Mock result: ${outcome}\n`,
    `${outcome.replace("HTTP 403", "HTTP 401")}\n`,
    `${outcome}\n${stdout}`,
    `${stdout}${negotiation}\n`,
  ]) {
    assert.throws(() => verifyScopeRetryLimit(trace(), output, scenario, revision), output.trim());
  }
});
