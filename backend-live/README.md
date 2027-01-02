# shadow backend — deployable source

Version: **2027-01-01.1** (`/api/health` reports it).

Entry point: `src/index.js` (Express, listens on `PORT`). `api/index.js` re-exports it
for hosts that need a function file.

Environment it expects (same as the previous host):
- `UPSTASH_REDIS_REST_URL`, `UPSTASH_REDIS_REST_TOKEN` — the shared database
- `JWT_SECRET`
- optional: `TELEGRAM_BOT_TOKEN`, `OWNER_TELEGRAM_ID`, `ADMIN_TELEGRAM_IDS`, `PUBLIC_URL`, `TRUST_PROXY=1`

What is in this version that the 2026-12-16.2 copy does not have:
- `reloadForWrite()` + `flushNow()` before every admin write, so a replace answers only
  after the row is actually stored (the «تم» without saving bug).
- `refreshForRead()` on read routes.
- the auth middleware refreshes from Upstash once when a valid token's user is not in
  the in-memory snapshot (this is the fix for a new account being bounced to login).
- `GET/POST /api/admin/prune` and `POST /api/admin/prune/auto`: idle-account cleanup,
  10 days, owner and admins always excluded, automatic sweep off until an admin turns it on.
