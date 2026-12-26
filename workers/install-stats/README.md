# Opt-in installation statistics

Deploy from the repository root with the existing update Worker. The root
Wrangler migration provisions one SQLite Durable Object. Keep that migration and
the object name stable across releases. Test locally with
`node --test workers/*/*.test.mjs` and verify production with GET /v1/stats.
Use local storage for synthetic events.

The website proxies /api/installations to /v1/installations and reads /v1/stats
for /api/app-stats. POST and DELETE require the random per-installation bearer
token. Only its hash reaches storage. DELETE removes activity and all arrivals.
No account, device identifiers, IP addresses or listening history are stored.
Do not log requests or put tokens in URLs.

Consent v1 accepts only consentVersion and shows up as unreported. Version 2
also requires the app version and installType (fresh, update or unknown).
Only the latest version contributes to rolling 30-day activity. Each opted-in
token counts at most once per release in arrival totals. Earlier arrivals remain
when a device upgrades. Reinstalls or clearing app data can generate new tokens.
These are voluntary, client-reported installation counts, not verified people.
Uninstalls cannot request deletion and eventually leave the active window.
