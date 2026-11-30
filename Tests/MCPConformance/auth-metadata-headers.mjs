// Observe only the stock server's HTTP header presence. Leave dispatch and responses untouched.
import { channel } from 'node:diagnostics_channel';
import { appendFileSync } from 'node:fs';

channel('http.server.request.start').subscribe(({ request }) => {
  const path = request.url.split('?')[0];
  if (![
    '/authorize', '/token', '/tenant1/authorize', '/tenant1/token',
  ].includes(path)) return;
  appendFileSync('auth-header-presence.jsonl', JSON.stringify({
    method: request.method, path, authorization: Object.hasOwn(request.headers, 'authorization'),
  }) + '\n', { mode: 0o600 });
});
