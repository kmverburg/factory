// Cloudflare Access login check. Validates the token Access adds to every request (header
// Cf-Access-Jwt-Assertion): RS256 signature against the team's public keys, issuer, audience and expiry.
// Checking only that the header exists would let anyone who can reach the Worker fake a login.

const b64 = (s) => Uint8Array.from(atob(s.replace(/-/g, '+').replace(/_/g, '/')), (c) => c.charCodeAt(0));
const part = (s) => JSON.parse(new TextDecoder().decode(b64(s)));

let cache = { keys: null, at: 0 };

// ACCESS_JWKS (a JSON string) replaces the download. It is for tests and local runs, never set it in wrangler.toml.
async function keys(env, force) {
  if (env.ACCESS_JWKS) return JSON.parse(env.ACCESS_JWKS).keys;
  const age = Date.now() - cache.at;
  if (cache.keys && age < 600000 && !(force && age > 60000)) return cache.keys;
  const r = await fetch(`https://${env.ACCESS_TEAM_DOMAIN}/cdn-cgi/access/certs`);
  if (!r.ok) throw new Error('Access certs status ' + r.status);
  cache = { keys: (await r.json()).keys, at: Date.now() };
  return cache.keys;
}

// Returns { ok: true, email } or { ok: false, status, reason }. Throws only if the keys can't be fetched.
export async function checkAccess(req, env) {
  if (!env.ACCESS_JWKS && !env.ACCESS_TEAM_DOMAIN) return { ok: false, status: 503, reason: 'access not configured' };
  if (!env.ACCESS_AUD) return { ok: false, status: 503, reason: 'access not configured' };
  const token = req.headers.get('Cf-Access-Jwt-Assertion');
  if (!token) return { ok: false, status: 403, reason: 'missing login header' };
  const bad = (reason) => ({ ok: false, status: 403, reason });
  const p = token.split('.');
  if (p.length !== 3) return bad('malformed token');
  let head, claims;
  try { head = part(p[0]); claims = part(p[1]); } catch { return bad('malformed token'); }
  if (head.alg !== 'RS256') return bad('unsupported algorithm');
  let jwk = (await keys(env, false)).find((k) => k.kid === head.kid);
  if (!jwk && !env.ACCESS_JWKS) jwk = (await keys(env, true)).find((k) => k.kid === head.kid);
  if (!jwk) return bad('unknown signing key');
  let valid;
  try {
    const key = await crypto.subtle.importKey('jwk', jwk, { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }, false, ['verify']);
    valid = await crypto.subtle.verify('RSASSA-PKCS1-v1_5', key, b64(p[2]), new TextEncoder().encode(p[0] + '.' + p[1]));
  } catch { return bad('malformed token'); }
  if (!valid) return bad('bad signature');
  const now = Date.now() / 1000;
  if (typeof claims.exp !== 'number' || claims.exp <= now) return bad('token expired');
  if (typeof claims.nbf === 'number' && claims.nbf > now + 60) return bad('token not valid yet');
  if (claims.iss !== `https://${env.ACCESS_TEAM_DOMAIN}`) return bad('wrong issuer');
  const aud = Array.isArray(claims.aud) ? claims.aud : [claims.aud];
  if (!aud.includes(env.ACCESS_AUD)) return bad('wrong audience');
  return { ok: true, email: typeof claims.email === 'string' ? claims.email : '' };
}
