# Signed RC17 updater validation — 2026-11-29

## Scope and artifact identity

- Host purpose: owner-designated cPanel test system. Hostname, address, domain, account names, credentials, and session paths are omitted.
- Source commit: `03fdde11835123cc2bce87a33735f136f90bc1e7` (merged PR #286).
- Candidate: `0.1.0-rc.17`, preview channel; state migration declaration: `none`.
- Artifact: `orm-0.1.0-rc.17.tar.gz`, SHA-256 `0209f373854b715c0df5b31d77b7c8b1cbc5ec691f0be337612908bb023d0077`.
- The artifact signature verified against the test host's existing trusted public key. The private signing key remained local and was not transferred to the host.
- Installed baseline: `0.1.0-rc.16`; the signed candidate declared compatibility from RC16 through RC16.

## Scenario results

| Scenario | Result | Sanitized evidence |
|---|---|---|
| Signed artifact integrity and trust | PASS | Local and host SHA-256 values matched; OpenSSL signature verification succeeded using the already trusted public key. |
| Signed preview | PASS | Preview identity and digest matched the artifact; 63 files unchanged, 3 replaced, and zero conflicts, moves, additions, or retirements. The preview declared no state migration. |
| Guarded apply | PASS | The installed RC16 updater applied the signed RC17 artifact. It verified managed files, package version, WHM registration, broker state, and socket readiness after the update. |
| Service and user data preservation | PASS | The broker remained active and enabled; Redis/Valkey data and backend selection were unchanged. |
| Post-update registration and readiness | PASS | Installed version reported RC17, WHM AppConfig registration was present, the broker was active/enabled, and its socket was ready. |
| Browser rendering and full host support | NOT RUN | This update check did not establish authenticated browser appearance or a supported cPanel/OS/PHP matrix. |

## Updater audit log note

Before the update, the existing audit file contained valid JSON objects concatenated without line separators. Their fields and outcomes were checked before the file was normalized to one JSON object per line under the lifecycle lock; an exact root-only backup was kept outside the repository. The RC16 updater appended the update event without a final newline, so the resulting records were validated and normalized again under the same lock, with another exact root-only backup kept outside the repository. RC17's JSONL append behavior is covered separately by the merged regression test in PR #286, which verified that a prior event and a newly appended event each decode independently. The RC17 updater was not used to apply another update to itself.

## Limits and sanitization

This is one signed RC16→RC17 update on one owner-designated test system. It does not validate a fresh installation, rollback interruption, cPanel browser rendering, account lifecycle, Redis/Valkey provisioning, restore workflows, or the broader host compatibility matrix. Those release gates remain open.

This record omits all host and account identifiers, credentials, session URLs, signing private keys, and raw command output. No private signing material was copied to the test host or repository.
