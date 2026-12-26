# Android 10.6.10 rollout

Build 220 preserves both Android package identities.

| Asset | Package | Signing certificate SHA-256 |
| --- | --- | --- |
| Vybe.apk | com.vybe.music | 2c55f7dbcacfc3f77d3b1a7d4a401db7e28db5636eba2f0170dfc667d17acf29 |
| Vybe-companion.apk | com.vybe.music.updated | 7e4d85cf51de24f54478078f60cf032d10d181598706ca00798f80b4e57b0581 |

Both APKs are universal. Preserve the installed package and signing identity.
The original package uses url and arm64url. Companion builds use companion_url.
The Worker streams Vybe-companion.apk as Vybe.apk through
/download/v10.6.10/companion/Vybe.apk.

## Publishing

Update pubspec.yaml and lib/constants/version.dart together. Increase the
Android build number beyond 220. The release workflow runs manually or on
main commits containing `Update: v`. It verifies package names and signing
certificates before publishing both assets together under a v-prefixed tag.
Keep signing keys, settings and passwords out of source control. The workflow
uses encrypted Actions secrets VYBE_ORIGINAL_KEYSTORE and VYBE_COMPANION_KEYSTORE
(base64), and VYBE_STORE_PASSWORD. Both keys use alias androiddebugkey.

Verify both downloaded APKs against release digests, package names, versions
and certificates before advancing check.json and workers/update-policy/check.json.
Keep both copies identical. Keep force_shutdown false so the current version
stays usable. Older builds require an update when their online version check
succeeds. Clients with disabled checks cannot be remotely blocked.

The root Wrangler configuration deploys the update and statistics routes via
the Cloudflare Git integration on main. Verify origin/update is an ancestor,
then run `git push --atomic origin main main:update`. Verify /check, the raw
GitHub fallback, and /v1/stats after deployment. This does not deploy Firebase
rules or the desktop backend.
