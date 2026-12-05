// {{APP_NAME}}: serves the page (static assets) and a small JSON API backed by KV.
import { checkAccess } from './access.js';

const json = (o, status = 200) => new Response(JSON.stringify(o), { status, headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } });

// Structured log line for Workers Logs. console[level] sets the severity. APP_ENV (set in the previews
// block) tags preview lines with `env`, so the log scout ignores them.
let envTag;
const log = (level, message, route, status, extra = {}) =>
  console[level](JSON.stringify({ level, message, route, status, ...(envTag ? { env: envTag } : {}), ...extra }));

// Public routes (outside the Cloudflare login, listed in the factory's agents/access/public-paths.json).
// Cloudflare applies that exception to everything below the path too, so the whole prefix is reserved:
// anything below a public route answers 404 before any other work. Keep other routes out of these prefixes.
// PUBLIC_ROUTES (env, comma separated) adds routes; the tests use it.
const PUBLIC_ROUTES = [];
const belowPublicRoute = (route, env) =>
  [...PUBLIC_ROUTES, ...(env.PUBLIC_ROUTES ? env.PUBLIC_ROUTES.split(',') : [])]
    .some((p) => p && route.startsWith(p.replace(/\/+$/, '') + '/'));

const MAX_REPORT = 4096;
const MAX_ITEMS = 200;
const cut = (v, n) => (typeof v === 'string' ? v.slice(0, n) : undefined);

// POST /api/log: a browser error ({message, stack, path, version}), logged as an error with source "client".
// Only these fields are kept, so no user text can reach the logs.
async function clientLog(req, route) {
  if (req.method !== 'POST') return new Response('Method not allowed', { status: 405 });
  if (Number(req.headers.get('Content-Length')) > MAX_REPORT) return json({ error: 'too large' }, 413);
  const text = await req.text();
  if (new TextEncoder().encode(text).length > MAX_REPORT) return json({ error: 'too large' }, 413);
  let b;
  try { b = JSON.parse(text); } catch { return json({ error: 'bad json' }, 400); }
  if (!b || typeof b !== 'object') return json({ error: 'bad body' }, 400);
  log('error', cut(b.message, 500) || 'unknown client error', route, 200,
    { source: 'client', stack: cut(b.stack, 2048), path: cut(b.path, 200), version: cut(b.version, 50) });
  return json({ ok: true });
}

// GET /api/items, POST /api/items {text}, DELETE /api/items/<id>. One KV value holds the list.
async function items(req, env, route) {
  const list = JSON.parse((await env.DATA.get('items')) || '[]');
  if (req.method === 'GET' && route === '/api/items') return json({ items: list });
  if (req.method === 'POST' && route === '/api/items') {
    let body;
    try { body = await req.json(); } catch { return json({ error: 'bad json' }, 400); }
    const text = body && typeof body.text === 'string' ? body.text.trim().slice(0, 200) : '';
    if (!text) return json({ error: 'text is required' }, 400);
    if (list.length >= MAX_ITEMS) return json({ error: 'too many items' }, 409);
    const item = { id: crypto.randomUUID(), text, created: new Date().toISOString() };
    await env.DATA.put('items', JSON.stringify([...list, item]));
    return json(item, 201);
  }
  const m = route.match(/^\/api\/items\/([\w-]+)$/);
  if (m && req.method === 'DELETE') {
    await env.DATA.put('items', JSON.stringify(list.filter((i) => i.id !== m[1])));
    return json({ ok: true });
  }
  if (m || route === '/api/items') return new Response('Method not allowed', { status: 405 });
  return json({ error: 'not found' }, 404);
}

async function handle(req, env, route) {
  // Every /api route needs a valid Cloudflare Access login (see src/access.js).
  const access = await checkAccess(req, env);
  if (!access.ok) {
    // A missing login is expected (info); a Worker that isn't set up for Access is a real problem (error).
    log(access.status === 503 ? 'error' : 'info', access.reason, route, access.status);
    return new Response(access.status === 503 ? 'Service unavailable' : 'Forbidden', { status: access.status });
  }
  if (route === '/api/me') return json({ email: access.email });
  if (route === '/api/log') return clientLog(req, route);
  return items(req, env, route);
}

export default {
  async fetch(req, env) {
    envTag = env.APP_ENV;
    const route = new URL(req.url).pathname;
    if (belowPublicRoute(route, env)) return new Response('Not found', { status: 404 });
    if (!route.startsWith('/api/')) return env.ASSETS.fetch(req);
    const t0 = Date.now();
    let res;
    try {
      res = await handle(req, env, route);
      if (res.status >= 500 && res.status !== 503) log('error', 'server error response', route, res.status);
    } catch (e) {
      log('error', String((e && e.message) || e), route, 500, { stack: e && e.stack });
      res = json({ error: 'server error' }, 500);
    }
    // No user text and no email in request logs.
    log('info', 'request', route, res.status, { event: 'request', method: req.method, path: route, ms: Date.now() - t0 });
    return res;
  },
};
