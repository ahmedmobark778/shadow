# The backend that is actually deployed on Vercel

This folder is a copy of the source of the live production deployment, recovered from Vercel on
2026-12-28. It is the deployable unit: deploy this folder as the project root.

- Vercel project: `shadow-backend` (`prj_4LVKfa72KNVKzvdhdAnKx9n5kP8D`)
- Deployment: `dpl_DpuHQ4xSoWLyyBD4wyg6GKjY9BT1`, created 2026-12-27 21:42 UTC, source `cli`
- Aliases: `shadow-backend-ten.vercel.app`, `shadow.us.kg`, `www.shadow.us.kg`
- `api/index.js` is the serverless entry (`module.exports = require('../src/index.js')`);
  `vercel.json` routes everything to it.
- `src/index.js` still carries `BACKEND_VERSION = '2026-12-16.2'`. That constant was not bumped
  when the code changed, so `/api/health` has been reporting a version older than the code.

`backend/` next to this folder is a different line of the backend (a long-running server for
Pterodactyl/Docker/Render, with a polling Telegram bot). It cannot run on Vercel as it is, and it
is missing the Vercel-specific work: the username/password login, the Telegram webhook, the public
APK mirror, `landing.js`, and the AI-review routes.
