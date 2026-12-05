const { defineConfig, devices } = require('@playwright/test');
const os = require('os'), path = require('path'), fs = require('fs');
const { token, wranglerVars } = require('./scripts/keys');
// Fresh local KV store per run, so tests never touch real or earlier data. The Worker runs with a test key pair
// standing in for Cloudflare Access; tests send tokens signed with it (tests/helpers.js).
const persist = fs.mkdtempSync(path.join(os.tmpdir(), 'app-test-'));
const PORT = 8788;
// Worker log lines (console output of wrangler dev) go to a file the tests can read.
process.env.APP_TEST_LOG = path.join(os.tmpdir(), 'app-worker-test.log');
const vars = [...wranglerVars(), '--var', 'PUBLIC_ROUTES:/api/public-test'].map((v) => `'${v}'`).join(' ');
module.exports = defineConfig({
  testDir: 'tests',
  workers: 1, // all tests share one local KV store
  fullyParallel: false,
  use: {
    baseURL: `http://localhost:${PORT}`,
    extraHTTPHeaders: { 'Cf-Access-Jwt-Assertion': token() },
  },
  projects: [{ name: 'chromium', use: { ...devices['Desktop Chrome'] } }],
  webServer: {
    command: `npx wrangler dev --port ${PORT} --persist-to "${persist}" ${vars} > "${process.env.APP_TEST_LOG}" 2>&1`,
    url: `http://localhost:${PORT}`,
    reuseExistingServer: false,
    timeout: 120000,
  },
});
