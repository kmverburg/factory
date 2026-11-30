# App starter

`templates/app-starter/` is a complete small app that already has everything the factory learned with Backpack and Feast, so a new app can build version 1 straight away and works with the factory from day one. The conventions are taken from those two repos' `CLAUDE.md`, workflows and Worker code.

## What is in it
| Part | Where | What it does |
|---|---|---|
| Worker + page + API | `src/worker.js`, `public/index.html` | A Cloudflare Worker serving a static page and a JSON API (`/api/items`, `/api/me`, `/api/log`) with data in KV (binding `DATA`). A tiny list app to be replaced by the real one. |
| Login | `src/access.js` | A Cloudflare Access check on every `/api/*` route. It validates the token (RS256 signature against the team's keys, issuer, audience, expiry), not just that the header exists. Without `ACCESS_TEAM_DOMAIN` and `ACCESS_AUD` it answers 503 (fails closed). |
| Logging | `log()` in `src/worker.js`, `report()` in the page | Workers Logs is on. One JSON line per request (`event: request`), errors with stack, browser errors to `/api/log` (`source: "client"`); no user text. Same conventions as Backpack and Feast. |
| Tests | `tests/`, `playwright.config.js` | `npm test` starts `wrangler dev` with a throwaway KV store and a test stand-in for Access, then runs API tests (login refused without a valid token, validation, logs) and Chromium tests of the start page (Playwright), like Backpack. |
| CI and deploy | `.github/workflows/deploy.yml` | Job `check` (syntax, tests, deploy dry run) on every PR and on `main`; job `deploy` to Cloudflare on `main`; a `preview` job per PR. |
| Previews | `[previews]` in `wrangler.toml`, `preview` job | `wrangler preview --name pr-<n>`, with its own KV namespace and `APP_ENV=preview` (log lines get `env: "preview"`, which the log scout ignores). Same idea as the relay's `previews` block. |
| The factory | `.github/workflows/factory.yml`, `CLAUDE.md` | The caller from `templates/app-repo/` and a `CLAUDE.md` filled in for the starter: commands, running locally, browser testing with a login token, logging, previews, off-limits and review rules. |

The workflow files sit under `templates/app-starter/.github/`, so GitHub doesn't run them in the factory repo.

## Placeholders and `fill.sh`
Only three things differ between apps:

| Placeholder | Example | Used in |
|---|---|---|
| `{{APP_NAME}}` | `notes` (lowercase letters, digits, hyphens) | Worker and package name, workflow name, page title, `CLAUDE.md` |
| `{{APP_DOMAIN}}` | `notes.example.com` | the Worker's custom-domain route, `CLAUDE.md` |
| `{{APP_DESCRIPTION}}` | `Shared notes for two` (one line of plain text, no `"` `\` `<` `>` `&`) | `package.json`, the page, `CLAUDE.md` |

```
APP_NAME=notes APP_DOMAIN=notes.example.com APP_DESCRIPTION="Shared notes for two" \
  bash agents/app-starter/fill.sh ../notes
```

The script checks the three values, copies the starter into a new (or empty) directory, replaces the placeholders, and also copies the *current* `templates/app-repo/.github/workflows/factory.yml`. It fails if a placeholder is left. The new-app workflow (KV-90) uses this script; creating the repo, the Linear project and the Cloudflare resources is its job, not the starter's.

## What still has to be set up for a new app
- A Cloudflare Access application on the domain, then `ACCESS_TEAM_DOMAIN` (like `myteam.cloudflareaccess.com`) and `ACCESS_AUD` (the application's audience tag) in `wrangler.toml`, in `[vars]` and in `[previews.vars]` (an Access app for the preview hostname too).
- Repository secrets `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID`, and the factory app installed on the repo.
- KV: `wrangler.toml` has no namespace `id`; wrangler creates the namespaces (production and preview) on the first deploy and preview.

## Tests
`bash agents/app-starter/test.sh` (part of the **Agent scripts** check): fills the placeholders for a sample app, checks the result, refuses bad input, then runs `npm ci`, `npm run check`, the starter's own `npm test` (Playwright, Chromium) and `wrangler deploy --dry-run`, so the starter can't silently break. It needs network access for npm and Chromium. The starter's `package-lock.json` has the placeholder as its name; regenerate it with `npm install --package-lock-only` in a filled copy and put `{{APP_NAME}}` back as the two names.

## Changing the starter
Change `templates/app-starter/`, keep `CLAUDE.md` accurate, and run the test above. If the caller template in `templates/app-repo/` changes, copy it to `templates/app-starter/.github/workflows/factory.yml` as well (the test fails if they differ).

- **Guard test:** `tests/access-settings.spec.js` fails when `ACCESS_TEAM_DOMAIN` or `ACCESS_AUD` in the top-level `[vars]` of `wrangler.toml` is empty, except in the starter template itself (its package name is still a placeholder). `scripts/access-settings.js` holds the parser.
