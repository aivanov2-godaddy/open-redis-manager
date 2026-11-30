# Installed cPanel identity and query-spoof smoke

**Date:** 2026-11-30

**Platform:** cPanel & WHM 138.0 on one owner-designated test system

**Installed ORM package:** `0.1.0-rc.18`

**Harness source:** repository commit `b670bcefec4eaa7139562cb53aa049c5d8738966`

**Result:** Passed. This is a narrow check of the installed cPanel entry point, not a source-parity or release-support claim.

## Checks performed

The read-only `tests/cpanel-live-smoke.py` harness opened a temporary cPanel SSO session, loaded the account's ORM page, and checked that the rendered account identity matched the SSO identity. It then sent GET requests with each of `user`, `username`, and `account` set to a different account value; the page kept the authenticated identity in every case. All checks passed.

No ORM files, account settings, service state, or Redis/Valkey data were changed. The harness did not submit a supported ORM action, inspect Redis/Valkey keyspace, test the first-run wizard, or verify installed-file hashes against this checkout. The temporary SSO session was created for the check; session revocation is not implemented by this harness.

No hostname, IP address, domain, account name, credential, session URL, cookie, or response body is recorded here.
