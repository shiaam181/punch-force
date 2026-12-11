#!/usr/bin/env python3
"""Lerify scanner — live API smoke test (read-only, creates NOTHING).

Checks, in order:
  1. Auth service is reachable   (GET <API_BASE>/auth/v1/health)
  2. Operator sign-in works      (POST /auth/v1/token?grant_type=password)
  3. Operator membership exists  (GET /rest/v1/project_memberships?user_id=eq.<id>)
  4. lookup_qr is reachable and authorized, using a dummy token that can
     never match a real card -> expects {"ok": false, "error": "invalid_qr"}

It NEVER calls record_punch, never writes attendance, never issues a QR,
and never prints tokens, passwords or raw QR values. Any failure stops
with a clear message; a dummy-token lookup returning invalid_qr is a PASS
(it proves auth + RPC + authorization all work end to end).

Usage (values from the project owner — never commit them):
  LERIFY_API_URL=https://<ref>.supabase.co \
  LERIFY_PUBLISHABLE_KEY=<publishable key> \
  TEST_OPERATOR_EMAIL=<operator email> \
  TEST_OPERATOR_PASSWORD=<operator password> \
  python3 tools/smoke_test.py

The operator password is read from the environment only, used once for
this sign-in, and never stored or printed.
"""

import json
import os
import sys
import urllib.error
import urllib.request

REQUIRED = [
    "LERIFY_API_URL",
    "LERIFY_PUBLISHABLE_KEY",
    "TEST_OPERATOR_EMAIL",
    "TEST_OPERATOR_PASSWORD",
]

# A token that matches the EMP1: format but can never be a real card
# (all-zero hex). The server must answer invalid_qr, not a match.
DUMMY_TOKEN = "EMP1:" + "0" * 64


def fail(msg):
    print(f"FAIL: {msg}")
    sys.exit(1)


def request(method, url, headers=None, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            return resp.status, json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"{}")
        except Exception:
            return e.code, {"_unparsed": True}
    except Exception as e:
        fail(f"network error calling {url.split('/')[2]}: {e}")


def main():
    missing = [k for k in REQUIRED if not os.environ.get(k)]
    if missing:
        fail(f"missing environment variables: {', '.join(missing)} "
             "(see the header of this script)")

    base = os.environ["LERIFY_API_URL"].rstrip("/")
    key = os.environ["LERIFY_PUBLISHABLE_KEY"]
    email = os.environ["TEST_OPERATOR_EMAIL"]
    password = os.environ["TEST_OPERATOR_PASSWORD"]

    # 1. Auth health — no credentials needed.
    status, _ = request("GET", f"{base}/auth/v1/health",
                        {"apikey": key})
    if status != 200:
        fail(f"auth health check returned HTTP {status}")
    print("1/4 auth service reachable: ok")

    # 2. Operator sign-in.
    status, body = request(
        "POST", f"{base}/auth/v1/token?grant_type=password",
        {"apikey": key},
        {"email": email, "password": password},
    )
    if status != 200 or not body.get("access_token"):
        fail(f"operator sign-in failed (HTTP {status}): "
             f"{body.get('error_description') or body.get('msg') or 'check email/password'}")
    user_id = (body.get("user") or {}).get("id")
    token = body["access_token"]
    if not user_id:
        fail("sign-in succeeded but returned no user id")
    print(f"2/4 operator sign-in: ok (user {user_id[:8]}…)")

    auth_headers = {"apikey": key, "Authorization": f"Bearer {token}"}

    # 3. Operator membership — a failed read is an error, never "no access".
    status, rows = request(
        "GET",
        f"{base}/rest/v1/project_memberships"
        f"?select=project_id,access&user_id=eq.{user_id}",
        auth_headers,
    )
    if status != 200 or not isinstance(rows, list):
        fail(f"membership read failed (HTTP {status})")
    operator_projects = [r for r in rows if r.get("access") == "operator"]
    if not operator_projects:
        fail("signed in, but this account has no 'operator' membership — "
             "it cannot scan (admin/viewer accounts are denied by design)")
    print(f"3/4 operator membership: ok "
          f"({len(operator_projects)} operator project(s))")

    # 4. lookup_qr with a dummy token — must be invalid_qr, nothing written.
    status, body = request(
        "POST", f"{base}/rest/v1/rpc/lookup_qr",
        auth_headers, {"_token": DUMMY_TOKEN},
    )
    if status == 200 and body.get("ok") is False \
            and body.get("error") == "invalid_qr":
        print("4/4 lookup_qr reachable + authorized (dummy token -> "
              "invalid_qr as expected): ok")
    elif status == 200 and body.get("ok") is True:
        fail("dummy token unexpectedly matched a real employee — "
             "stop, do not proceed")
    else:
        fail(f"lookup_qr unexpected response (HTTP {status}): "
             f"{str(body)[:200]}")

    print("\nSMOKE TEST PASSED — auth, membership and lookup_qr all work.")
    print("No attendance record was created. Next: real-device scan test "
          "with a real card (see docs/LIVE_TEST_RUNBOOK.md).")


if __name__ == "__main__":
    main()
