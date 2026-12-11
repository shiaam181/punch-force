# Lerify Scanner — mobile attendance scanner for lerify.shop

Separate Android/iOS scanner app. Employee management, payroll,
attendance corrections, CEO oversight and developer controls stay in
the website portal at https://lerify.shop.

Built 2026-11-13 from `mobile-attendance-api-handoff.md` (verified
2026-11-13 against the website source and live Lovable Cloud function
definitions). See `HANDOFF_REVIEW.md` for the check findings — most
importantly, this is a **different backend** from the earlier
Flutter/Supabase attendance app in `workspace/projects/attendance-app/`
(see § "Two different systems" below).

## What it does

- Staff sign-in (email + password, accounts created by website admins)
- Scanner-access gate: only `operator` membership in an active project
  may scan. `admin` / `viewer` (CEO) accounts sign in but get
  "This account does not have scanner access".
- Rear-camera QR scan → `lookup_qr` → GPS when the site policy
  requires it → `record_punch` with a frozen idempotency UUID.
- Clock-in / clock-out auto-toggles from the lookup state.
- Uncertain writes (timeout / connection loss / malformed response)
  are retried with the SAME uuid/token/type/payload; a duplicate
  retry returns the original event (`duplicate:true`).
- No employee signup, no employee login, no admin editing, no CEO
  workspace, no employee directory, no offline queue, no QR issuance.

## Two different systems — read this first

| | This scanner (lerify.shop / Lovable) | Earlier repo (`attendance-app/`) |
|---|---|---|
| QR payload | `EMP1:` + 64 hex chars | `ATT1.<credential_id>.<token>` |
| Lookup | `lookup_qr` RPC | not built yet (Phase 4 planned `record_attendance`) |
| Punch | `record_punch` RPC, args `_token/_type/_lat/_lng/_acc/_idem` | planned `record_attendance(...)` |
| Access | `project_memberships`: operator / admin / viewer / owner | `profiles`: super_admin / hr_admin / operator / employee |
| GPS policy | `flag` **and** `reject` both reject outside-site scans | Phase 1: `enforce` rejects, `warn` records + flags |
| Stale session | open clock-in > 20 h → `missing_clock_out` state | `missing_clock_out` is a flag, no 20 h rule |

Cards issued by one system do **not** work on the other — lookup is an
exact token match. Do not mix them. If lerify.shop is the live system,
this scanner is the right client and the `attendance-app/` repo is a
separate, undeployed design. If the Supabase repo is meant to be live,
this scanner needs its RPC names/payloads re-pointed — say so and I
will adapt it instead of assuming.

## Configuration (needed to run / test live)

Obtain from the project owner through the approved project
configuration channel. Deliberately absent from this repo and from
the handoff. Never commit real values.

```
flutter run --dart-define=LERIFY_API_URL=https://<ref>.supabase.co \
            --dart-define=LERIFY_PUBLISHABLE_KEY=<publishable key>
```

The publishable key identifies the client; it does not authorize
attendance by itself. Never put a private/admin key, password, access
token or refresh token in source control or logs.

## Live testing

Confirmed live system: **lerify.shop** (2026-11-13, site returns
HTTP 200). See `docs/LIVE_TEST_RUNBOOK.md` for the full plan and
`tools/smoke_test.py` for the read-only API smoke test (auth →
membership → dummy-token `lookup_qr`; it never calls `record_punch`
and creates no attendance record). To run it I need the API base URL
+ publishable key and a dedicated operator test account.

## Build on a machine with Flutter

This workspace has Dart 3.14.0 (`~/workspace/.tools/dart-sdk`) but no
Flutter SDK, so the platform folders and the Flutter UI are not
compiled here. On a machine with Flutter:

```
cd app
flutter create --project-name lerify_scanner --org com.lerify.scanner .
# (answer the prompts; this generates android/ + ios/ only — lib/ is already here)
flutter pub get
flutter analyze
flutter test
flutter run --dart-define=LERIFY_API_URL=... --dart-define=LERIFY_PUBLISHABLE_KEY=...
```

Android: add camera + fine/coarse location permission descriptions.
iOS: add `NSCameraUsageDescription` and
`NSLocationWhenInUseUsageDescription` in `ios/Runner/Info.plist`
(attendance-scanning wording), plus the privacy disclosures for
foreground location.

## Layout

```
app/
  pubspec.yaml            # versions verified on pub.dev 2026-11-13
  lib/main.dart           # Supabase init (publishableKey + secure session storage), access gate
  lib/core/config.dart    # dart-define config, no hardcoded keys
  lib/core/secure_storage.dart  # Keychain/Keystore session + pending-punch store
  lib/core/punch_logic.dart     # pure Dart: toggle, GPS rules, response parsing, wire payload
  lib/features/auth/      # sign-in, session refresh, sign-out, login screen
  lib/features/scanner/   # lookup_qr/record_punch API, GPS, punch lifecycle, scanner UI
  test/punch_logic_test.dart    # flutter_test version (run with `flutter test`)
logic_test/               # standalone pure-Dart harness (runs here with Dart SDK alone)
  test/punch_logic_test.dart    # same cases, package:test; imports the real app file
```

Package versions verified against the pub.dev API on 2026-11-13:
supabase_flutter 2.18.3, mobile_scanner 7.5.0, geolocator 14.1.2,
permission_handler 13.0.2, flutter_secure_storage 11.2.0, uuid 4.6.0.
`Supabase.initialize` in 2.18.3 takes `publishableKey` (anonKey is
deprecated) and a `localStorage` override — both used here, verified
against the published 2.18.3 source, not guessed.

## Tests actually run (2026-11-13, this workspace)

- Pure-Dart logic suite: **19/19 passed** with Dart SDK 3.14.0
  (`dart test` in `logic_test/`, importing the real
  `app/lib/core/punch_logic.dart`):
  toggle table (all 4 states + unknown → no guess), GPS policy,
  coordinate validation, accuracy flag (>100 m only, exactly 100 m
  not flagged), 30 s cached-fix staleness, lookup/punch response
  parsing incl. duplicate-success with fewer fields, malformed
  success → not a success, wire payload exact keys (no client
  timestamp / employee / project / `_override`).
- `dart analyze` on the pure core files: **no issues**.
- `dart format` applied to all Dart files.

Not run here (no Flutter SDK): `flutter analyze`, `flutter test`
(the flutter_test copy of the same suite), and any live test against
lerify.shop — those need Flutter + the real API URL / publishable
key + a dedicated operator test account. No attendance records were
created for this build.

## Acceptance checklist (handoff §9) — status

| Item | Status |
|---|---|
| Operator signs in, session survives restart securely, refresh works, sign-out clears state | Implemented (secure storage + SDK refresh); live check pending |
| Invalid password / login without scanner membership → clear recovery | Implemented |
| Active card: clock-in, next scan clocks out; server times match website | Implemented per toggle table; live check pending |
| Concurrent same-key requests → one event; uncertain retry uses original key | Implemented (frozen PendingPunch + secure pending store); live check pending |
| State changed by another scanner → no silent reversal | Implemented (failure is surfaced, no auto re-toggle) |
| Revoked / inactive / foreign-project / CEO / admin / archived scans denied | Implemented (business errors surfaced; membership gate); live check pending |
| GPS off works; GPS required + configured site needs valid location | Implemented; live check pending |
| Inside / on-radius accept, outside reject; accuracy 100 vs >100; flag+reject both reject | Logic implemented + unit-tested; live check pending |
| Camera / location denial, timeout, connectivity loss, expired session recovery | Implemented (Retry / settings / same-key retry / refresh-once) |
| >20 h open session follows stale rule; no old event rewritten | Server-side rule; client toggles `missing_clock_out` → clock-in per table |
| Duplicate success with fewer fields parses; unknown errors don't crash | Implemented + unit-tested |
| No QR/session/GPS in analytics/crash logs; no camera-frame uploads | Implemented (no logging of tokens; grep-checked) |
| Runs on real Android + iPhone, releases camera/location on background | Implemented (lifecycle pause); device check pending |
| Privacy disclosures + permission descriptions accurate | Wording in README/login/scanner; Info.plist + manifest entries are a build-time step on the Flutter machine |
