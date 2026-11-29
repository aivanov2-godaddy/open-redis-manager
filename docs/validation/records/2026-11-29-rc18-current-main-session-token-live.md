# RC18 current-main cPanel and WHM live validation

**Date:** 2026-11-29

**Platform:** AlmaLinux 10.3 with cPanel & WHM 138.0 RELEASE, build 29

**Result:** Passed on one owner-designated test system. This is a narrow live validation, not a supported-platform claim.

## Signed package and updater

- Candidate: `0.1.0-rc.18`, preview channel; source commit `06c205da013270d584c35cafb3c13463efca16ff`; `state_migrations|none`.
- Artifact SHA-256: `3aaec4ea5d3f5d9497364c909bdda6f93295784e59577d0a911ab24007faa8d1`.
- Installed baseline: `0.1.0-rc.17`, install-manifest schema v3.
- The installed RC17 archive inspector rejected the newer archive before preview. The signed RC18 payload was verified, then its root-only CLI preview/apply path was used for this one-time bootstrap. This does not verify that the RC17 WHM preview page can apply the candidate.
- The first source-matched preview found one managed file whose live digest did not match the RC17 manifest. The manifest digest matched the exact RC17 source file; a root-only temporary backup was kept, the RC17 file was restored, and a fresh preview was run.
- Fresh preview: signature and source commit verified; zero conflicts, zero additions, zero moves, zero normalizations, zero retirements; 12 replacements, 3 exact icon-file adoptions for operator review, and 54 unchanged files. No migration was proposed and no preview mutation occurred.
- The preview required a maintenance window because the broker instance manager changed. Only the ORM broker was stopped. The signed transaction applied RC18 and verified managed-file integrity, package version, WHM registration, and broker state. The broker was then restored to enabled/active, and its root-owned runtime socket was present with mode `0666`.
- No Redis/Valkey service operations were issued; the updater reported instance data and backend selection unchanged. The pre-existing staged RC6 files were restored byte-for-byte after the test. The ephemeral public test key and server-side transfer/extraction files were removed.

## Current-main session-token probe

Before the harness ran, the three installed entry-point files matched current main by SHA-256:

| File | SHA-256 |
|---|---|
| cPanel entry point | `618a73f17f4524afcac622f13dcb0ad9c78d7e171172b1daa91497762d31a3ad` |
| WHM CGI | `357b58768a881f679d7a160ea4241d03269dcbee458dcb9fbcbaad1f6803f364` |
| Shared session guard | `93633f51fcf66f0585b973f6ee3d598781f70f48bd5cd6b994c6dc5f3e20885f` |

The harness created fresh cPanel and root-WHM SSO sessions, loaded each plugin page on its valid `cpsess` route, and sent an unsupported no-op action using the same session cookies without a token and with a mismatched ten-digit token.

| Check | Result |
|---|---|
| Valid cPanel SSO route | HTTP 200 |
| cPanel POST without `cpsess` | HTTP 401 |
| cPanel POST with mismatched token | HTTP 401 |
| Valid root-WHM SSO route | HTTP 200 |
| WHM POST without `cpsess` | HTTP 401 |
| WHM POST with mismatched token | HTTP 401 |
| Supported ORM action or Redis/Valkey operation submitted | No |

The harness retained session URLs, cookies, account identity, and response bodies only in memory. No cPanel account settings were changed. No hostname, address, domain, account name, credential, session URL, cookie, or response body is included in this record.

## Limits

This verifies current-main cPanel and WHM route handling on one cPanel/OS combination and a root-only signed CLI update from RC17. It does not test supported state-changing actions, browser rendering, the RC17 web preview path, other cPanel releases or operating systems, PHP handler variants, full installer rollback/recovery, or a production support matrix. Those release gates remain open.
