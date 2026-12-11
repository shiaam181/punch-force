# Live test runbook — Lerify scanner (lerify.shop is the live system)

Confirmed 2026-11-13: lerify.shop is the live system of record. The
October Supabase repo (`attendance-app/`) is NOT live — nothing here
is tested against it.

Site check 2026-11-13: https://lerify.shop returns HTTP 200,
"Employee Attendance — Punchline".

## 0. What you need to send me

1. **API base URL** — e.g. `https://<ref>.supabase.co`
   (Lovable Cloud / Supabase project URL)
2. **Publishable key** — the client-safe publishable (anon) key.
   It starts with `sb_publishable_` — if the key you paste starts
   with `b_publishable_`, the leading `s` got dropped in copying;
   the full key is what works. Both of these are public / client-safe
   by design — fine to send in chat. Never send a private /
   service-role key.
3. **A dedicated operator test account** — create it in the website
   (one project, operator access), then send the email here. I will
   send a secure form for its password — do not put passwords in chat.
   Never use an owner/admin account for testing.

## 1. API smoke test (I run this first — creates nothing)

```
LERIFY_API_URL=... LERIFY_PUBLISHABLE_KEY=... \
TEST_OPERATOR_EMAIL=... TEST_OPERATOR_PASSWORD=... \
python3 tools/smoke_test.py
```

Checks: auth reachable → operator sign-in → operator membership
exists → `lookup_qr` with a dummy `EMP1:000…` token returns
`invalid_qr`. It never calls `record_punch`. A pass proves auth,
membership and the lookup RPC work end to end.

## 2. Real-device scan test (on a phone, with Flutter)

```
cd app
flutter create --project-name lerify_scanner --org com.lerify.scanner .
flutter pub get && flutter analyze && flutter test
flutter run --dart-define=LERIFY_API_URL=... \
            --dart-define=LERIFY_PUBLISHABLE_KEY=...
```

Use a real employee card and a real operator account. Check, in order:

1. Wrong password → clear error. Operator signs in, session survives
   an app restart. Sign-out clears it.
2. An admin or CEO account signs in → "This account does not have
   scanner access" + sign-out offered.
3. Scan a card for an employee who is not clocked in → clock-in
   succeeds; server time shown matches the website record.
4. Scan the same card again → clock-out succeeds.
5. Scan a revoked/replaced card → invalid card, no event created.
6. GPS: at the site → succeeds; away from the site → outside
   geofence with distance shown; GPS off → clear "location required"
   message when the site requires it.
7. Kill the connection mid-punch (airplane mode right after scan) →
   "uncertain" screen → "Retry same punch" → one event only, the
   retry shows the original event (`duplicate:true`).
8. Two phones scanning the same card at the same moment → exactly
   one event.

## 3. What I cannot test from here

- The Flutter UI on a real phone (no Flutter SDK / device in this
  workspace — Dart logic only, 19/19 passed).
- Real GPS behaviour, camera permission flows, store permission text.
- Anything that needs a real card or a real punch — those need you
  on site with a phone.

## 4. Safety rules for live testing

- Test with one employee and one operator first; check the website
  record after each punch before doing the next.
- Never test with an owner/admin account, never share the private /
  service-role key, never paste a real QR token or a session token
  into chat, logs or screenshots.
- A test punch is a real attendance record — use a test employee or
  correct it afterwards from the website (corrections belong there).
