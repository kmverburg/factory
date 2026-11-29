// `npm run dev`: runs the app locally on http://localhost:8787 with a throwaway local KV store and a local
// stand-in for Cloudflare Access (no Cloudflare login needed). Prints a login token and also saves it in
// .wrangler/dev-token; send it as the header Cf-Access-Jwt-Assertion (see CLAUDE.md).
const { spawn } = require('child_process');
const fs = require('fs');
const { token, wranglerVars } = require('./keys');

const t = token({ exp: Math.floor(Date.now() / 1000) + 12 * 3600 });
fs.mkdirSync('.wrangler', { recursive: true });
fs.writeFileSync('.wrangler/dev-token', t);
console.log('Login token (header Cf-Access-Jwt-Assertion), also in .wrangler/dev-token:\n' + t + '\n');
const port = process.env.PORT || '8787';
const child = spawn('npx', ['wrangler', 'dev', '--port', port, ...wranglerVars()], { stdio: 'inherit' });
child.on('exit', (code) => process.exit(code ?? 0));
