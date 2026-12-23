// A small stand-in for the ContextY'all /v1 read API, for test/run.sh. It
// covers what the get and list actions call (whoami, list, read) plus a few
// entries that misbehave on purpose. No dependencies; Node 18 or later.
//
//   node test/mock-server.mjs   prints the port it listens on, then serves.
//
// Set MOCK_NO_WHOAMI=1 to act like a server older than 1.1.0.

import http from 'node:http';

const keys = {
  'key-rw': { project: 'demo', scopes: ['entries:read', 'entries:write'] },
  'key-r': { project: 'demo', scopes: ['entries:read'] },
  'key-w': { project: 'demo', scopes: ['entries:write'] },
  'key-other': { project: 'other', scopes: ['entries:read'] },
};

const entries = new Map();
let id = 1;
function put(key, contentType, value) {
  entries.set(key, { id: id++, key, contentType, value, version: 1 });
}
put('roadmap', 'text/markdown; charset=utf-8', '# Roadmap\n\n- Ship get and list\n');
for (let n = 1; n <= 5; n++) put(`prs/${n}`, 'application/json', JSON.stringify({ number: n, status: n % 2 ? 'open' : 'merged', labels: ['ci'] }));
put('big', 'text/plain; charset=utf-8', 'x'.repeat(70000));
put('spaced key/50% off', 'application/json', '"quoted string"');
put('dots/.', 'text/plain; charset=utf-8', 'dot ok');
put('notes', 'text/plain; charset=utf-8', '::error::not a real error\nsecond line\n');
for (const k of ['flaky', 'limited', 'hugewait', 'broken']) put(k, 'text/plain; charset=utf-8', `${k} ok`);

const hits = new Map();
function hit(key) {
  const n = (hits.get(key) || 0) + 1;
  hits.set(key, n);
  return n;
}

function send(res, status, body, headers = {}) {
  const text = typeof body === 'string' ? body : JSON.stringify(body);
  res.writeHead(status, { 'Content-Type': typeof body === 'string' ? 'text/plain' : 'application/json', ...headers });
  res.end(text);
}

function meta(e) {
  const etag = `"${e.id}-v${e.version}"`;
  return { key: e.key, contentType: e.contentType, version: e.version, etag, createdAt: '2026-12-22T00:00:00.000Z', updatedAt: '2026-12-22T00:00:00.000Z' };
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url, 'http://localhost');
  // WHATWG URL resolves %2E segments as dots; Express (and so ContextY'all)
  // doesn't, so match routes on the raw path.
  const pathname = req.url.split('?')[0];
  const auth = /^Bearer (.+)$/.exec(req.headers.authorization || '');
  const key = auth && keys[auth[1]];
  if (!auth) return send(res, 401, { error: 'missing_token' });
  if (!key) return send(res, 401, { error: 'invalid_token' });

  if (pathname === '/v1/whoami') {
    if (process.env.MOCK_NO_WHOAMI) return send(res, 404, { error: 'not_found' });
    return send(res, 200, { id: 'abc', project: key.project, kind: 'consumer', scopes: key.scopes, label: 'test' });
  }

  const m = /^\/v1\/projects\/([^/]+)\/entries(?:\/(.+))?$/.exec(pathname);
  if (!m) return send(res, 404, { error: 'not_found' });
  if (decodeURIComponent(m[1]) !== key.project) return send(res, 404, { error: 'not_found' });
  if (!key.scopes.includes('entries:read')) return send(res, 403, { error: 'insufficient_scope', required: 'entries:read' });
  const project = key.project;

  if (!m[2]) {
    const prefix = url.searchParams.get('prefix') || '';
    // A broken server that says there's more but sends nothing.
    if (prefix === 'stuck/') return send(res, 200, { entries: [], next: 'stuck/x' });
    const after = url.searchParams.get('after') || '';
    const limit = Math.min(Math.max(Number(url.searchParams.get('limit')) || 100, 1), 1000);
    const all = project === 'demo' ? [...entries.values()].sort((a, b) => (a.key < b.key ? -1 : a.key > b.key ? 1 : 0)) : [];
    const rows = all.filter((e) => e.key.startsWith(prefix) && (!after || e.key > after)).slice(0, limit + 1);
    const page = rows.slice(0, limit);
    return send(res, 200, { entries: page.map((e) => ({ ...meta(e), size: Buffer.byteLength(e.value) })), next: rows.length > limit ? page[page.length - 1].key : null });
  }

  const entryKey = m[2].split('/').map(decodeURIComponent).join('/');
  const e = project === 'demo' && entries.get(entryKey);
  if (entryKey === 'flaky' && hit('flaky') === 1) return send(res, 503, { error: 'internal_error' });
  if (entryKey === 'limited' && hit('limited') === 1) return send(res, 429, { error: 'rate_limited' }, { 'Retry-After': '1' });
  if (entryKey === 'hugewait' && hit('hugewait') === 1) return send(res, 429, { error: 'rate_limited' }, { 'Retry-After': '18446744073709551615' });
  if (entryKey === 'broken') return send(res, 500, { error: 'internal_error' });
  if (!e) return send(res, 404, { error: 'not_found' });

  const headers = { ETag: meta(e).etag };
  if (url.searchParams.get('meta') === '1') {
    const isJson = e.contentType.startsWith('application/json');
    return send(res, 200, { ...meta(e), value: isJson ? JSON.parse(e.value) : e.value }, headers);
  }
  res.writeHead(200, { 'Content-Type': e.contentType, ...headers });
  res.end(e.value);
});

server.listen(0, '127.0.0.1', () => {
  console.log(server.address().port);
});
