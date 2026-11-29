const { test: base, expect } = require('@playwright/test');
const { token } = require('../scripts/keys');

// Login header with a valid token. Pass claims to change it, e.g. { aud: ['other'] }.
const login = (claims, header) => ({ 'Cf-Access-Jwt-Assertion': token(claims, header) });
const H = login();

// JSON log lines the Worker has written so far (wrangler dev output).
const logs = () => require('fs').readFileSync(process.env.APP_TEST_LOG, 'utf8').split('\n')
  .map((l) => { const i = l.indexOf('{'); try { return JSON.parse(l.slice(i, l.lastIndexOf('}') + 1)); } catch { return null; } }).filter((o) => o && o.level);
const waitLog = async (pred, ms = 5000) => {
  for (const t = Date.now(); Date.now() - t < ms;) { const m = logs().filter(pred); if (m.length) return m; await new Promise((r) => setTimeout(r, 100)); }
  return [];
};

// Every test starts with an empty list.
const test = base.extend({
  api: async ({ request }, use) => {
    const { items } = await (await request.get('/api/items', { headers: H })).json();
    for (const i of items) await request.delete('/api/items/' + i.id, { headers: H });
    await use({
      add: async (text) => (await request.post('/api/items', { headers: H, data: { text } })).json(),
      list: async () => (await (await request.get('/api/items', { headers: H })).json()).items,
    });
  },
  page: async ({ page }, use) => {
    await page.route(/fonts\.(googleapis|gstatic)\.com/, (r) => r.abort());
    await use(page);
  },
});
module.exports = { test, expect, logs, waitLog, login, H };
