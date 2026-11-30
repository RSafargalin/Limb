// Observe only header presence. Leave the stock runner's dispatch and responses untouched.
import { channel } from 'node:diagnostics_channel';
import { appendFileSync } from 'node:fs';

export function observeAuthHeaders(paths) {
  channel('http.server.request.start').subscribe(({ request }) => {
    const path = request.url.split('?')[0];
    if (!paths.includes(path)) return;
    appendFileSync('auth-header-presence.jsonl', JSON.stringify({
      method: request.method, path, authorization: Object.hasOwn(request.headers, 'authorization'),
    }) + '\n', { mode: 0o600 });
  });
}
