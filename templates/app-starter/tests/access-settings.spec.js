const { test, expect } = require('@playwright/test');
const { settings, isTemplate } = require('../scripts/access-settings');

// With empty values every /api route answers 503 in production (it fails closed). The factory's new app workflow
// fills them in (and repairs them in a PR); this test fails when they are empty in an app, so it's noticed before a deploy.
// It is skipped only in the starter template itself.
test('wrangler.toml has the Cloudflare Access team domain and audience tag', () => {
  test.skip(isTemplate(), 'the starter template keeps these empty');
  const s = settings();
  expect(s.ACCESS_TEAM_DOMAIN, 'ACCESS_TEAM_DOMAIN in [vars] of wrangler.toml').toBeTruthy();
  expect(s.ACCESS_AUD, 'ACCESS_AUD in [vars] of wrangler.toml').toBeTruthy();
});
