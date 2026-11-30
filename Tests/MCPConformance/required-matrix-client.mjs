// Invoked in a cell directory by the stock runner's shell command.
import { spawn } from 'node:child_process';
import { createWriteStream, writeFileSync } from 'node:fs';
import { isIP } from 'node:net';
import { finished } from 'node:stream/promises';

const [revision, address] = process.argv.slice(2);
const stdout = createWriteStream('fixture.stdout', { flags: 'wx' });
const stderr = createWriteStream('fixture.stderr', { flags: 'wx' });
let issue;
let code = null;
let signal = null;
try {
  const endpoint = new URL(address);
  const host = endpoint.hostname;
  if (endpoint.protocol !== 'http:' || endpoint.username || endpoint.password ||
      !(host === 'localhost' || host === '[::1]' || (isIP(host) === 4 && host.startsWith('127.')))) {
    throw new Error('Client scenario did not provide an HTTP loopback endpoint');
  }
  const child = spawn('./fixture', [address], {
    env: { ...process.env, MCP_CONFORMANCE_PROTOCOL_VERSION: revision },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  child.stdout.pipe(stdout, { end: false });
  child.stdout.pipe(process.stdout, { end: false });
  child.stderr.pipe(stderr, { end: false });
  child.stderr.pipe(process.stderr, { end: false });
  child.on('error', (error) => { issue = error.message; });
  [code, signal] = await new Promise((done) => child.once('close', (...result) => done(result)));
} catch (error) {
  issue = error.message;
} finally {
  stdout.end();
  stderr.end();
  await Promise.all([finished(stdout), finished(stderr)]);
  writeFileSync('fixture-process.json', JSON.stringify({ code, signal, issue }, null, 2) + '\n', { flag: 'wx' });
}
process.exitCode = code ?? 1;
