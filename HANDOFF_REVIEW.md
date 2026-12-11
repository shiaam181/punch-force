# Handoff review — mobile-attendance-api-handoff.md

Checked 2026-11-13 against the workspace. The handoff itself is
internally consistent and detailed enough to build from. The important
finding is not an error in the document — it is that it describes a
**different, already-live system** from the attendance app built here
in October.

## What the handoff describes

- Live website portal: https://lerify.shop (Lovable Cloud).
- Mobile app connects to the existing Lovable Cloud Auth + Data API.
  No second attendance database. The website `/scan` page is not an API.
- Screens: staff sign-in, camera scanner, attendance result,
  permission recovery, sign-out. Nothing else.
- Auth: password sign-in (`POST /auth/v1/token?grant_type=password`),
  SDK refresh, SDK logout. Staff accounts created by website admins,
  email confirmed, passwords 8–72 chars at creation.
- Access: `project_memberships` — operator (scan), admin (website
  only, no scanner UI), viewer (CEO read-only), private owner
  (developer, not a scanner account). Legacy `user_roles` is not
  authoritative. Login alone is not enough to scan.
- QR: opaque credential, exact match, new cards `EMP1:` + 64 hex.
  Older cards without the prefix must not be rejected on format alone.
- Lookup: `POST /rest/v1/rpc/lookup_qr` `{"_token": ...}` →
  employee minimal fields + `state` + `site_name` + `gps_policy`.
  Business failures: `invalid_qr`, `inactive_employee`. Lookup writes
  nothing and does not guarantee the punch.
- Toggle (`punchTypeFor`, `src/lib/punch.ts`): `clocked_in` →
  `clock_out`; `not_clocked_in` / `clocked_out` /
  `missing_clock_out` → `clock_in`. Backend state: newest non-voided
  event; open clock-in strictly older than 20 h → `missing_clock_out`;
  latest clock-out on the current DB date (UTC) → `clocked_out`.
  A scan after a stale open clock-in starts a new clock-in; it does
  not manufacture a clock-out.
- GPS: foreground only, high accuracy, 15 s timeout, 30 s max cached
  age. `_lat/_lng/_acc` both-or-null, finite, in range. Server:
  Haversine, radius 6,371,000 m Earth radius, accept ≤ site
  `radius_m`; outside → `outside_geofence` (+ rounded `distance_m`);
  accuracy > 100 m inside → `flagged:true` (exactly 100 m not
  flagged; null accuracy not flagged). **Both `flag` and `reject`
  reject missing-GPS / outside scans when site coordinates are
  configured.** `_override` exists but is unused — omit it. Default
  radius 150 m exists in schema but sites can differ; do not hardcode.
- Punch: `POST /rest/v1/rpc/record_punch`
  `{"_token","_type","_lat","_lng","_acc","_idem"}` — fresh random
  UUID per logical punch, retained for retries. No client timestamp,
  employee/project/site/source in the payload; server `now()` is the
  time. Success needs `ok:true` + event id + server timestamp;
  duplicate retry returns original event with `duplicate:true` and
  fewer fields. Business errors: `invalid_qr`,
  `inactive_employee`, `already_clocked_in`, `no_open_session`,
  `gps_required`, `outside_geofence`; invalid `_type` → "bad type".
- Idempotency/recovery: pause detection on accept, one in-flight
  punch, freeze payload, uncertain delivery → retry same key, never
  a fresh toggle; new scan → new key; stop recovery on sign-out /
  account change; pending storage protected, excluded from logs.
  The website scanner does NOT retain an uncertain key across a
  manual rescan — the mobile client must not copy that limitation.
- Boundaries: all writes via `record_punch`; never write
  `attendance_events` / `qr_credentials` directly; never issue cards;
  no offline/backdated attendance; operators cannot read attendance
  history via ordinary SELECT — do not require a post-write SELECT
  to confirm success; no employee directory in the scanner UI.
- Not verified in the handoff: hosted signup, password policy beyond
  creation validation, MFA, OAuth, email delivery, native redirect
  allowlists, store release config. No new attendance records were
  created for the documentation task.

## Mismatches vs the October Supabase repo (`attendance-app/`)

These are real incompatibilities, not wording differences. A client
built for one will not work against the other without adaptation:

1. **QR format:** `EMP1:<64 hex>` (lerify) vs
   `ATT1.<credential_id>.<token>` (repo, migration 07). Exact-match
   lookup means cross-system cards fail with `invalid_qr`.
2. **RPC names:** `lookup_qr` / `record_punch` (lerify) vs planned
   `record_attendance` + a token-validation RPC that was never built
   in the repo (Phase 4 was next, unstarted).
3. **Access model:** per-project `project_memberships`
   (operator/admin/viewer/owner) vs per-company `profiles`
   (super_admin/hr_admin/operator/employee + dept/site scope).
4. **GPS policy semantics:** lerify `flag` rejects outside scans;
   repo Phase 1 `warn` records + flags. Same for missing GPS when
   site coordinates are configured.
5. **State machine:** lerify exposes `missing_clock_out` as a lookup
   state with a 20-hour stale rule and `clocked_out` as a state; the
   repo design treats `missing_clock_out` as a flag and rejects a
   duplicate clock-in outright.
6. **Admin surface:** lerify keeps all management on the website;
   the repo planned a Flutter Web admin in the same codebase (D1).

## Deliberate deviation I made from the website (per the handoff)

The website helper defaults an unknown/missing lookup state to
clock-in. The handoff §4 says a new client should **stop and retry
rather than guess** for malformed responses. This scanner does that:
`punchTypeForState` returns null for unknown states and the punch
aborts. This is the handoff's own instruction for new clients, not
a contradiction of it.

## What I could not verify without the owner

- `API_BASE` and the publishable key (deliberately omitted from the
  handoff). No live call was made; no attendance record was created.
- Whether `lerify.shop` is now the live system of record, or whether
  the October Supabase repo is still intended to go live. That one
  decision determines which backend the scanner should target — see
  README "Two different systems".
- Real-device behaviour (camera, GPS, session refresh, scheduled
  vs live posting is not applicable here) and store permission text.

## What was built from it

Separate Flutter scanner app in `workspace/projects/lerify-scanner/`
(targeting the lerify.shop API exactly as specified). Pure-Dart
punch logic: 19/19 tests passed with Dart 3.14.0; `dart analyze`
clean on the core files. Flutter UI code is written but uncompiled
here (no Flutter SDK in this workspace) — `flutter create` /
`flutter analyze` / `flutter test` on a Flutter machine, then live
testing with the real API URL + publishable key + a dedicated
operator test account.
