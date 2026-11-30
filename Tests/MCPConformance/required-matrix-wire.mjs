import { createServer, request } from 'node:http';
import { StringDecoder } from 'node:string_decoder';
import { Transform } from 'node:stream';

const protocolVersionKey = 'io.modelcontextprotocol/protocolVersion';
const observationLimit = 1024 * 1024;
const hopHeaders = [
  'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization',
  'te', 'trailer', 'transfer-encoding', 'upgrade',
];

export function isRevision(value) {
  if (typeof value !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(value) || value.startsWith('0000-')) return false;
  const date = new Date(`${value}T00:00:00Z`);
  return Number.isFinite(date.getTime()) && date.toISOString().slice(0, 10) === value;
}

function json(text) {
  try {
    return JSON.parse(text);
  } catch {
    return null;
  }
}

function headersForRelay(headers) {
  const result = { ...headers };
  const connectionHeaders = headers.connection?.toLowerCase().split(',').map((value) => value.trim()) ?? [];
  for (const header of [...hopHeaders, ...connectionHeaders]) delete result[header];
  return result;
}

// Observe a bounded prefix while streaming the bytes unchanged.
function observedBody(inspect, eventStream = false) {
  const decoder = new StringDecoder('utf8');
  let pending = '';
  let bytes = 0;
  let eventData = [];
  let streamStart = true;
  let skipLeadingLF = false;
  function readEvents(text) {
    if (streamStart && text.length) {
      streamStart = false;
      if (text.charCodeAt(0) === 0xfeff) text = text.slice(1);
    }
    if (skipLeadingLF && text.length) {
      skipLeadingLF = false;
      if (text.startsWith('\n')) text = text.slice(1);
    }
    pending += text;
    for (;;) {
      const boundary = /\r\n|[\r\n]/.exec(pending);
      if (!boundary) return;
      const line = pending.slice(0, boundary.index);
      pending = pending.slice(boundary.index + boundary[0].length);
      // A CR terminates this line now. A later LF may finish the same CRLF.
      if (boundary[0] === '\r' && pending === '') skipLeadingLF = true;
      if (line.startsWith('data:')) eventData.push(line.slice(5).replace(/^ /, ''));
      if (line === '' && eventData.length) {
        inspect(json(eventData.join('\n')));
        eventData = [];
      }
    }
  }
  return new Transform({
    transform(chunk, _encoding, callback) {
      bytes += chunk.length;
      if (bytes <= observationLimit) {
        const text = decoder.write(chunk);
        if (eventStream) readEvents(text);
        else pending += text;
      }
      callback(null, chunk);
    },
    flush(callback) {
      if (bytes <= observationLimit) {
        if (eventStream) readEvents(decoder.end());
        else inspect(json(pending + decoder.end()));
      }
      callback();
    },
  });
}

export async function serverObserver(backend, receipts) {
  const sockets = new Set();
  const upstreamRequests = new Set();
  const relay = createServer((incoming, outgoing) => {
    const headers = headersForRelay(incoming.headers);
    headers.host = backend.host;
    let message;
    const upstream = request({
      hostname: backend.hostname.replace(/^\[|\]$/g, ''),
      port: backend.port, method: incoming.method, path: incoming.url, headers, agent: false,
    }, (response) => {
      const contentType = response.headers['content-type'] ?? '';
      const successful = response.statusCode >= 200 && response.statusCode < 300;
      const protocolHeader = incoming.headers['mcp-protocol-version'];
      const protocolMetadata = message?.params?._meta?.[protocolVersionKey];
      if (successful && incoming.method === 'POST' && typeof message?.method === 'string'
          && message.jsonrpc === '2.0' && message.method !== 'initialize' && isRevision(protocolHeader) && protocolMetadata === protocolHeader) {
        receipts.push({
          revision: protocolHeader,
          source: 'accepted POST MCP-Protocol-Version and request metadata',
          method: message.method, id: message.id, status: response.statusCode,
        });
      }

      outgoing.writeHead(response.statusCode, headersForRelay(response.headers));
      const body = observedBody((value) => {
        const revision = value?.result?.protocolVersion;
        if (successful && message?.method === 'initialize' && message.id !== undefined
            && value?.jsonrpc === '2.0' && value.id === message.id && !Object.hasOwn(value, 'error') && isRevision(revision)) {
          receipts.push({ revision, source: 'initialize response result.protocolVersion', id: value.id });
        }
      }, /^text\/event-stream(?:;|$)/i.test(contentType));
      response.on('error', () => outgoing.destroy());
      outgoing.on('close', () => response.destroy());
      body.on('error', () => outgoing.destroy());
      response.pipe(body).pipe(outgoing);
    });
    upstreamRequests.add(upstream);
    upstream.once('close', () => upstreamRequests.delete(upstream));
    upstream.on('error', () => {
      if (!outgoing.headersSent) outgoing.writeHead(502).end();
      else outgoing.destroy();
    });
    incoming.on('error', () => upstream.destroy());
    outgoing.on('close', () => upstream.destroy());
    const body = observedBody((value) => { message = value; });
    body.on('error', () => upstream.destroy());
    incoming.pipe(body).pipe(upstream);
  });
  relay.on('connection', (socket) => {
    sockets.add(socket);
    socket.once('close', () => sockets.delete(socket));
  });
  await new Promise((ready, reject) => {
    relay.once('error', reject);
    relay.listen(0, '127.0.0.1', ready);
  });
  return {
    url: `http://127.0.0.1:${relay.address().port}${backend.pathname}${backend.search}`,
    async close() {
      const closed = new Promise((done) => relay.close(done));
      for (const upstream of upstreamRequests) upstream.destroy();
      for (const socket of sockets) socket.destroy();
      await closed;
    },
  };
}

export function clientReceipts(stdout, cell, receipts, source) {
  for (const line of stdout.split(/\r?\n/)) {
    const message = json(line);
    if (message?.kind !== 'limb-client-negotiation') continue;
    if (message.scenario === cell.scenario && message.requestedProtocolVersion === cell.revision
        && isRevision(message.actualProtocolVersion)) {
      receipts.push({ revision: message.actualProtocolVersion, source });
    }
  }
}

export function summarizeWire(receipts) {
  const revisions = new Set(receipts.map((receipt) => receipt.revision));
  if (revisions.size === 1) {
    return {
      wireRevision: receipts[0].revision,
      wireSource: [...new Set(receipts.map((receipt) => receipt.source))].join('; '),
    };
  }
  return {
    wireRevision: null, wireSource: null,
    issue: revisions.size ? 'Conflicting wire observations' : 'No wire revision was observed',
  };
}
