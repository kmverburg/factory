// Test and local-dev login: a throwaway RSA key pair plays the part of Cloudflare Access. The Worker gets the
// public key (ACCESS_JWKS) and the same validation code runs as in production; tokens are signed here.
const crypto = require('crypto');

const TEAM = 'test.cloudflareaccess.com';
const AUD = 'test-aud';

// The key pair is made once per process tree and handed down through the environment.
function keys() {
  if (!process.env.APP_DEV_PRIVATE_JWK) {
    const { publicKey, privateKey } = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 });
    process.env.APP_DEV_PRIVATE_JWK = JSON.stringify({ ...privateKey.export({ format: 'jwk' }), kid: 'dev', alg: 'RS256' });
    process.env.APP_DEV_JWKS = JSON.stringify({ keys: [{ ...publicKey.export({ format: 'jwk' }), kid: 'dev', alg: 'RS256', use: 'sig' }] });
  }
  return { private: JSON.parse(process.env.APP_DEV_PRIVATE_JWK), jwks: process.env.APP_DEV_JWKS };
}

const enc = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');

// A signed token. `claims` overrides the defaults (email, aud, iss, exp ...).
function token(claims = {}, header = {}) {
  const k = crypto.createPrivateKey({ key: keys().private, format: 'jwk' });
  const now = Math.floor(Date.now() / 1000);
  const body = `${enc({ alg: 'RS256', kid: 'dev', typ: 'JWT', ...header })}.${enc({ email: 'tester@example.com', aud: [AUD], iss: `https://${TEAM}`, iat: now, exp: now + 3600, ...claims })}`;
  return `${body}.${crypto.sign('sha256', Buffer.from(body), k).toString('base64url')}`;
}

// `wrangler dev` arguments that turn on the test login.
const wranglerVars = () => ['--var', `ACCESS_TEAM_DOMAIN:${TEAM}`, '--var', `ACCESS_AUD:${AUD}`, '--var', `ACCESS_JWKS:${keys().jwks}`];

module.exports = { TEAM, AUD, keys, token, wranglerVars };
