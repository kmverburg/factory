const { test, expect, login, waitLog } = require('./helpers');

test('every API route refuses a request without login', async ({ playwright, baseURL }) => {
  const anon = await playwright.request.newContext({ baseURL, extraHTTPHeaders: { 'Cf-Access-Jwt-Assertion': '' } });
  for (const [m, p] of [['get', '/api/items'], ['post', '/api/items'], ['delete', '/api/items/x'], ['get', '/api/me'], ['post', '/api/log'], ['get', '/api/nothing']]) {
    expect((await anon[m](p)).status(), `${m} ${p}`).toBe(403);
  }
});

test('refuses tokens that are not a valid Access login', async ({ playwright, baseURL, request }) => {
  const now = Math.floor(Date.now() / 1000);
  const bad = {
    'a fake token': { 'Cf-Access-Jwt-Assertion': 'local-test' },
    'an expired token': login({ exp: now - 10 }),
    'the wrong audience': login({ aud: ['someone-else'] }),
    'the wrong issuer': login({ iss: 'https://evil.cloudflareaccess.com' }),
    'an unsigned token (alg none)': login({}, { alg: 'none' }),
    'an unknown key': login({}, { kid: 'other' }),
  };
  for (const [what, headers] of Object.entries(bad)) {
    const r = await request.get('/api/items', { headers });
    expect(r.status(), what).toBe(403);
  }
  // A good payload with a tampered signature.
  const [h, p, s] = login()['Cf-Access-Jwt-Assertion'].split('.');
  const forged = [h, Buffer.from(JSON.stringify({ ...JSON.parse(Buffer.from(p, 'base64url')), email: 'evil@example.com' })).toString('base64url'), s].join('.');
  expect((await request.get('/api/me', { headers: { 'Cf-Access-Jwt-Assertion': forged } })).status()).toBe(403);
  expect((await request.get('/api/me', { headers: login({ email: 'me@example.com' }) })).status()).toBe(200);
});

test('items: add, list, validate, delete', async ({ request, api }) => {
  const H = login();
  expect(await api.list()).toEqual([]);
  const r = await request.post('/api/items', { headers: H, data: { text: '  Milk  ' } });
  expect(r.status()).toBe(201);
  const item = await r.json();
  expect(item.text).toBe('Milk');
  expect(await api.list()).toHaveLength(1);
  expect((await request.post('/api/items', { headers: H, data: { text: '   ' } })).status()).toBe(400);
  expect((await request.post('/api/items', { headers: H, data: 'nope', })).status()).toBe(400);
  expect((await request.put('/api/items', { headers: H, data: {} })).status()).toBe(405);
  expect((await request.delete('/api/items/' + item.id, { headers: H })).ok()).toBeTruthy();
  expect(await api.list()).toEqual([]);
});

test('logs every request as structured JSON, a missing login as info, no user text', async ({ request }) => {
  await request.post('/api/items', { headers: login(), data: { text: 'secret grocery list' } });
  const req = await waitLog((l) => l.event === 'request' && l.method === 'POST' && l.path === '/api/items' && l.status === 201);
  expect(req[0]).toMatchObject({ level: 'info', message: 'request', status: 201 });
  expect(typeof req[0].ms).toBe('number');
  await request.get('/api/items', { headers: { 'Cf-Access-Jwt-Assertion': '' } });
  expect((await waitLog((l) => l.level === 'info' && l.message === 'missing login header' && l.status === 403)).length).toBeGreaterThan(0);
  const all = JSON.stringify(require('fs').readFileSync(process.env.APP_TEST_LOG, 'utf8'));
  expect(all).not.toContain('secret grocery list');
  expect(all).not.toContain('tester@example.com');
});

test('client error reports are capped and validated', async ({ request }) => {
  const H = login();
  expect((await request.post('/api/log', { headers: H, data: { message: 'x'.repeat(5000) } })).status()).toBe(413);
  expect((await request.post('/api/log', { headers: H, data: 'not json' })).status()).toBe(400);
  expect((await request.get('/api/log', { headers: H })).status()).toBe(405);
});

test('everything below a public route answers 404, with or without login', async ({ playwright, baseURL, request }) => {
  const anon = await playwright.request.newContext({ baseURL, extraHTTPHeaders: { 'Cf-Access-Jwt-Assertion': '' } });
  for (const p of ['/api/public-test/summary', '/api/public-test/a/b']) {
    expect((await anon.get(p)).status(), p).toBe(404);
    expect((await request.get(p)).status(), p + ' (logged in)').toBe(404);
  }
  // The route itself and look-alike prefixes are not reserved.
  expect((await anon.get('/api/public-test')).status()).toBe(403);
  expect((await anon.get('/api/public-testing/x')).status()).toBe(403);
});
