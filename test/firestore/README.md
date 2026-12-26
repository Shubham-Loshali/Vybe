# Vybe feedback inbox

The Android builds use Firebase project `vybe-36c4f`. Before rollout, compare the
live Firestore rules with the root `firestore.rules`. Merge the `appFeedback`
match into the active rules and check for broader wildcard grants. A matching
allow elsewhere can grant access even when this block denies reads. Preserve
existing production rules for other collections. Test on the emulator first.

## Local checks

Run the Flutter checks from the project root.

```sh
flutter pub get
flutter analyze
flutter test test/services/feedback_test.dart test/ui/feedback_corner_test.dart
```

Run the rule checks in this directory with Node 22+ and Java 21. The test
environment loads the repository rules into a local demo database.

```sh
npm install --no-save --package-lock=false firebase @firebase/rules-unit-testing firebase-tools
npx firebase emulators:exec --config firebase.json --project demo-vybe-feedback --only firestore 'node --test feedback.test.mjs'
```

## Reviewing reports

In Firebase Console, open Firestore Database → Data → `appFeedback` after the
first successful submission. Sort by `createdAt` descending and filter by
`version`, `kind` or `area` to spot new regressions. For headphone dropouts,
look for `kind = problem` and `area = bluetooth`. Only authorized project staff
should have console access. Treat message text as private, user-provided data.
No notification or email is sent automatically.

The form sends the five fields above including `message`. Feedback is optional
and independent of installation statistics. No account ID is stored in the
report. Firebase authenticates the request. Describe feedback collection in the
release privacy notice and choose a retention period before enabling it. The
30-day interval only controls reminders. It does not limit manual submissions
or prevent abuse by verified accounts.
