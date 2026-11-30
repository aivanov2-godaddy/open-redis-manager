# Signed RC19 update validation — 2026-11-30

## Scope and artifact identity

- Candidate: `0.1.0-rc.19`, preview channel; installed baseline: `0.1.0-rc.18`.
- Source commit: `42752473f5b48341908352ed5223df08c8a13049` (merged PR #339).
- Artifact SHA-256: `35582c06c39847b6d7fc66c76027c5512c9cffe40494b4005165b596c5803f01`.
- The signed metadata and archive verified with a temporary validation key. Its private key stayed local and was not copied to the test system or repository; the temporary public key and staged bundle were removed from the test system after validation.

## Results

| Scenario | Result | Evidence |
|---|---|---|
| CI and pre-commit | PASS | All 11 PR checks passed, including both quality runs, PHP 8.1/8.4 compatibility, CodeQL, Gitleaks, and action/Python analysis. |
| Signed release preview | PASS | The v3 install manifest and signature verified; the preview reported zero conflicts, 14 replacements, and 55 unchanged files. No adoption or line-ending normalization was required. |
| Guarded updater apply | PASS | The transaction updated the installed package and manifest from RC18 to RC19 and verified managed files and WHM registration. |
| Service and instance preservation | PASS | The prior broker and timer active states were restored, the existing ORM instance stayed active, and the updater reported that Redis/Valkey data and backend selection were unchanged. |
| Installed runtime checks | PASS | The installed manifest validated; the cPanel and WHM PHP entry points linted on PHP 8.5; the broker passed Perl syntax validation; an account-scoped read-only broker status request succeeded; and an EA Podman Redis socket returned `PING`. |
| Browser workflows and support matrix | NOT RUN | This validation did not establish authenticated browser rendering, every setup-wizard path, rollback interruption recovery, or compatibility across supported cPanel/OS/PHP combinations. |

## Limits and sanitization

This is one signed RC18-to-RC19 update on one owner-designated disposable test system. It does not close the release gate or establish production readiness.

The record omits hostnames, addresses, domains, account names, credentials, session URLs, private keys, install-specific paths, and raw command output. No test-system account or customer data is included.
