# Opt-in installation statistics

The separate `vybe-install-stats` Worker stores only a hash of a locally random
installation token, `first_seen`, and `last_seen` in D1. It does not modify the
existing update Worker or Firebase/Firestore configuration.

The app endpoint is `https://vybe.top/api/installations`. The website forwards
requests to the Worker selected by its server-side `INSTALL_STATS_BACKEND_URL`
environment variable. Set this to the deployed HTTPS workers.dev origin, with
no path, query, or credentials. The public website only reads aggregate counts.

## Deployment

1. Authenticate Wrangler with the intended Cloudflare account. Use only the
   Worker/account/user/D1 scopes needed; do not grant billing or unrelated access.
2. From this directory, run `npx wrangler d1 create vybe-install-stats` and put the
   returned database ID in `wrangler.toml`. The all-zero ID is a non-production
   placeholder and must be replaced.
3. Run `npx wrangler d1 migrations apply vybe-install-stats --remote`.
4. Run `npx wrangler deploy` and note its workers.dev origin.
5. Add `INSTALL_STATS_BACKEND_URL` to the Vercel website project and redeploy.
6. Verify `/api/app-stats` returns zero counts on the empty database. Use only
   a local/staging database for synthetic events; never populate production
   counts with test installations.
7. Deploy the website privacy page before distributing the tracking-enabled APK.
8. Build/release a new signed app version using the repository's existing
   release pipeline. Existing APKs do not contain tracking and cannot report.

No secret token belongs in the APK or website source. The 256-bit random token
is a per-installation deletion credential, sent in Authorization, never in URLs.
The app stores it and consent in `userNoBackup`, excluded by the existing Android
backup rules and all app library/cloud/local-sync exports. No advertising or
hardware identifier is used. Android OEM backup behavior is outside our control.

## Count definitions and limitations

`trackedInstallations` is the number of currently retained, opted-in tokens.
`activeInstallations` counts those with a successful activity report in a rolling
30-day window. The backend supplies timestamps; clients cannot submit their own.
One successful heartbeat is sent per 24 hours on launch/resume. Offline mode
prevents requests. Failed heartbeats retry after 15 minutes when the app next
starts/resumes; no background service or exact-alarm permission is added.

Opt-out immediately stops reporting and queues deletion until it succeeds.
Do not discard an offline user's deletion credential before a 200 acknowledgement.
A pending deletion is shown in Settings with a retry control. Deleting the app
before a pending request succeeds loses the credential; uninstall does not send
an event and inactive records leave the active count after 30 days.

These are pseudonymous installations, not unique humans or verified currently
installed devices. Reinstalls and different app variants may count separately;
opt-outs and offline devices are missing. The public ingestion API validates
payloads and applies Cloudflare's approximate per-location rate limiting, but
cannot prove an unmodified app or prevent all fabricated clients. Proxy traffic
shares outgoing IPs, so the limiter can also delay legitimate events during a
burst; app startup/playback must remain unaffected.

The statistics database has no IP column. Cloudflare and Vercel still process
network data operationally. Worker observability is disabled; neither proxy nor
Worker logs authorization headers, request bodies, or identifiers. Records remain
until successful opt-out deletion. Website caches may take about two minutes to
reflect deletion. See the public `privacy.html` for the end-user explanation.

## Tests

- `node --test worker.test.mjs` uses real local SQLite, never production storage.
- `flutter test test/services/installation_stats_service_test.dart` from app root.
- Website: `node --test tests/*.test.js` from the website root.

Keep production empty until real users explicitly opt in. Never label download
counts or a guessed figure as installation or unique-user counts.

For a signed build without publishing, run gh workflow run release.yml -f publish=false (or use the Actions UI). After backend verification, run it with publish=true to publish 10.6.9. Pushes whose commit message contains Update: v keep the existing automatic release behavior.
