// The Access settings in the top-level [vars] of wrangler.toml (`node scripts/access-settings.js` exits 1 when empty).
const fs = require('fs');
const path = require('path');

// { ACCESS_TEAM_DOMAIN, ACCESS_AUD } from the top-level [vars] table; a missing setting is undefined.
const settings = (file = path.join(__dirname, '..', 'wrangler.toml')) => {
  const out = {};
  let inVars = false;
  for (const line of fs.readFileSync(file, 'utf8').split('\n')) {
    const head = line.match(/^\s*\[([^\]]*)\]/);
    if (head) { inVars = head[1].trim() === 'vars'; continue; }
    const m = inVars && line.match(/^(ACCESS_TEAM_DOMAIN|ACCESS_AUD)\s*=\s*"([^"]*)"/);
    if (m) out[m[1]] = m[2];
  }
  return out;
};

// This is the starter template itself (its name is still a placeholder), where the values stay empty.
const isTemplate = () => /\{\{/.test(require('../package.json').name);

module.exports = { settings, isTemplate };

if (require.main === module) {
  const s = settings();
  const empty = ['ACCESS_TEAM_DOMAIN', 'ACCESS_AUD'].filter((k) => !s[k]);
  if (empty.length && !isTemplate()) { console.error('Empty in [vars] of wrangler.toml: ' + empty.join(', ')); process.exit(1); }
}
