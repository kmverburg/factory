# {{APP_NAME}}

{{APP_DESCRIPTION}} Live at https://{{APP_DOMAIN}}. Built from the factory's app starter (`docs/app-starter.md` in the factory repo).

## Stack
- `public/index.html`: the whole front end in one file. Vanilla JS, no framework, no build step.
- `src/worker.js`: Cloudflare Worker. Serves `public/` and a JSON API under `/api/` (`/api/items`, `/api/me`, `/api/log`). Items are one JSON list in KV (binding `DATA`).
- `src/access.js`: the Cloudflare Access login check, used for every `/api/` route.
- Cloudflare Access sits in front of the site in production. The Worker validates the token in `Cf-Access-Jwt-Assertion` (RS256 signature, issuer, audience, expiry) using `ACCESS_TEAM_DOMAIN` and `ACCESS_AUD` from `wrangler.toml`; with those empty every `/api/` route answers 503.

## Commands
- Install (once): `npm ci` (use `npm ci`, not `npm install`, so `package-lock.json` doesn't change), then `npx playwright install chromium`.
- Test: `npm test`. Starts `wrangler dev` itself on port 8788 with a throwaway local KV store and a test stand-in for Cloudflare Access (no Cloudflare login), then runs the API and Chromium tests in `tests/`. Each test starts with an empty list.
- Syntax check: `npm run check`
- Build: none. Deploy happens automatically on push to `main` (`.github/workflows/deploy.yml`, job `deploy` after the `check` job).
- Run locally: `npm run dev`, then open http://localhost:8787. It uses a local KV store (in `.wrangler/`, gitignored), needs no Cloudflare login and prints a login token (also saved in `.wrangler/dev-token`).

## Checking UI changes in a browser
Locally there is no Cloudflare Access, so every request must send the login token that `npm run dev` printed, or the page shows "Cannot reach the server":

```python
from playwright.sync_api import sync_playwright
token = open(".wrangler/dev-token").read().strip()
with sync_playwright() as p:
    browser = p.chromium.launch()
    page = browser.new_context(extra_http_headers={"Cf-Access-Jwt-Assertion": token}).new_page()
    page.goto("http://localhost:8787")
```
The token is valid for 12 hours; restart `npm run dev` for a new one.

## Conventions
- Keep the page in `public/index.html`; match its compact style. No new libraries or build tools unless a ticket asks.
- Put user text in the page with `textContent`, never `innerHTML`.
- Every new `/api/` route goes through the Access check in `handle()` in `src/worker.js` (it already does for everything below it); add API tests for it, including the response without login.
- A public route (outside the Cloudflare login, listed in the factory's `agents/access/public-paths.json`) reserves its whole prefix: Cloudflare applies the Access exception to everything below the path too, so making `/api/usage` public also makes `/api/usage/summary` public. Keep other routes out of that prefix. The Worker answers 404 to everything below a public route before doing anything else (`PUBLIC_ROUTES` in `src/worker.js`); add a new public route to that list, with a test.
- Keep the stored data backwards compatible: handle fields that are missing in older saved data.

## Logging
- Workers Logs is on (`[observability]` in `wrangler.toml`). Log with the `log(level, message, route, status, extra)` helper in `src/worker.js`: one JSON line via `console.error`/`warn`/`info`.
- Unexpected errors and 5xx responses are `error` (with `stack`). Expected outcomes are not errors: a missing login is `info`, a rejected save would be `warn`.
- Log events (JSON lines, filter on `event`; none contain user text or emails):
  - `request` (info): every `/api/*` request, with `method`, `path`, `status`, `ms`.
  - Client errors: `level: error` with `source: "client"`. The page reports browser errors (`onerror`, unhandled rejections) with `report()` to `POST /api/log` (same login check, max 4 KB). Send only message, stack, page path and app version, never user data. Max 5 per page load. Bump `APP_VERSION` in the page when releasing notable changes.
- Lines from previews carry `env: "preview"` (from `APP_ENV`), so the log scout ignores them.
- In tests, `wrangler dev` output goes to a file (`APP_TEST_LOG`); use `waitLog()` / `logs()` from `tests/helpers.js` to assert on log lines.

## Previews
- Every same-repo PR gets a preview from the `preview` job in `.github/workflows/deploy.yml` (`wrangler preview --name pr-<number>`), using the `previews` block in `wrangler.toml`: its own KV namespace (never production data) and `APP_ENV=preview`. The workflow posts the URL as a PR comment starting with "**Preview:**" and deletes the preview when the PR closes.
- A preview needs its own Access application and its `ACCESS_TEAM_DOMAIN`/`ACCESS_AUD` in the `previews.vars` block, otherwise its API answers 503. The preview starts empty.

## Off-limits
- `wrangler.toml` (routes, `workers_dev`, KV bindings, `[vars]`, the `previews` block) and the Access check in `src/access.js` and `handle()` in `src/worker.js`. `ACCESS_JWKS` must never be set in `wrangler.toml` or CI: it replaces the real Access keys and is only for tests and local runs.
- `.github/`: change workflow files only when the ticket asks for it. If a ticket can't work without a small workflow change it didn't mention (for example passing an existing secret to a job), the builder makes it in the same PR and lists it under "Workflow changes" in the PR description; bigger changes (new workflows, new triggers, new permissions or secrets) are asked about on the ticket first, never filed as manual work. The reviewer always escalates such a PR and it never auto-merges, so a human approves every workflow change.
- Secrets: never read, create or change `.dev.vars`/`.env` with real values or any GitHub/Worker secret, and never deploy or run wrangler against the real account (only local `wrangler dev` and `--dry-run`).

## Factory review rules
- Escalate any change to `src/access.js` or to the Access check in `src/worker.js` (including a new `/api/` route that skips it).
- Escalate any change to `wrangler.toml` routes, bindings, `[vars]` or the `previews` block, or one that makes the `previews` block differ from the top level in anything but storage and `APP_ENV`.
- Escalate any change to the shape of stored data (the `items` value in KV): it needs a path for existing data.
- Escalate tests that were weakened or deleted so they pass, instead of fixing the code.
