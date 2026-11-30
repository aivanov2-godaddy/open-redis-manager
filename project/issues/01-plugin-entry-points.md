# Establish cPanel and WHM plugin entry points

## Goal
Register account and administrator surfaces through supported cPanel/WHM interfaces while enforcing their separate permission boundaries.

## Acceptance criteria
- Supported cPanel/WHM versions and themes are declared.
- cPanel users can access only their own account's plugin route.
- WHM routes are protected by explicit WHM ACLs.
- All state-changing routes validate CSRF tokens.
- Install, upgrade, and uninstall are idempotent; uninstall preserves instance data by default.
- No privileged action is invoked directly by template code.

## Progress

- Added a cPanel `install.json` group/feature definition and `.live.php` page using the documented LiveAPI session wrapper.
- Added a WHM AppConfig registration with `acls=all`, a WHM PHP entrypoint, and a fail-closed check of the authenticated user against the fixed reseller ACL file.
- The cPanel entrypoint uses LiveAPI and the peer-credential broker for the signed-in account. The WHM entrypoint verifies the root-level ACL, renders read-only backend discovery, and delegates the fixed root-only account lifecycle controls to the broker. The issue's later progress history documents the expanded surfaces.
- The initial identity-only page was later expanded to read the authenticated account's broker status and expose account-scoped lifecycle controls. Identity and resource authorization still require verification across supported cPanel versions and themes.
- Added a Jupiter-targeted development installer/uninstaller using cPanel `install_plugin`/`uninstall_plugin` and WHM `register_appconfig`/`unregister_appconfig`, with collision checks and exact-file comparison before removal.
- On 2026-11-22, current commit `48c111d` passed source-matched fresh install, repeated install, uninstall, repeated uninstall, and reinstall on one AlmaLinux 10.3 / cPanel & WHM 138.0 build 27 RELEASE test host. Manifest, cPanel/WHM registrations, hook, broker state, and timer restoration were verified; see the [sanitized lifecycle record](../../docs/validation/records/2026-11-22-current-source-install-lifecycle.md).
- The source-matched live CSRF probe loaded both cPanel and root WHM pages through valid SSO routes, then confirmed unsupported POSTs without the `cpsess` path token were rejected with HTTP 401; it did not submit a supported ORM action. The [live session-token record](../../docs/validation/records/2026-11-21-cpanel-whm-session-token-csrf.md) covers one cPanel & WHM 138.0 build 27 host. Current offline checks pass for the shared session guard and mutation action/guard contract (44 assertions), WHM ACLs (19), and fleet UI (28). The action/guard contract verifies source wiring only; it is not valid-token live mutation evidence.
- Separate live evidence in merged [PR #247](https://github.com/aivanov2-godaddy/open-redis-manager/pull/247) covers a valid-token cPanel provision/stop and authenticated WHM scan/ownership-repair flow on the same one-host test system. See the [ownership-recovery record](../../docs/validation/records/2026-11-22-whm-ownership-recovery-installed-live.md). This does not validate every cPanel/WHM mutation route or establish broader host support.
- On 2026-11-22, the current-source install was confirmed idempotent and uninstall refused with a synthetic sentinel in the single registered, stopped ORM test instance. Snapshots verified that the metadata/data trees, registration/hook state, and ORM service/timer states were unchanged; the sentinel was removed and the original filesystem snapshot restored. This proves the refusal guard preserves filesystem state, not actual Redis keyspace contents. See the [sanitized live guard record](../../docs/validation/records/2026-11-22-populated-data-uninstall-guard-live.md).
- On 2026-11-30, the merged PR #317 harness verified valid cPanel and root-WHM SSO routes and valid-token unsupported no-op POSTs returned the ORM page (HTTP 200), while missing and mismatched-token POSTs returned HTTP 401. The installed manifest reported `0.1.0-rc.18`; the three checked entry-point/guard files matched merged commit `694addc77a4d7b63c1f877847dced24208e03f3f`. This is limited to those route files and does not validate a supported action or the full installed package against current main. See the [sanitized positive-control record](../../docs/validation/records/2026-11-30-cpanel-whm-valid-token-route-live.md).
- On 2026-11-30, uninstall preflight was hardened to reject active per-account instance or metrics units even when their metadata roots are empty. Installed-file checks now validate root ownership, expected mode, and every parent path before removal, including installs without a manifest. If uninstall stops partway through, rollback restores the previous enabled/running state of provider and Podman timers and collectors. Added packaging lifecycle cases cover these refusals and rollback states. Linux root packaging tests still need the repository CI run; this does not change the separate rule that populated instance data blocks uninstall.
- Supported cPanel/WHM versions and themes, upgrade paths, valid-token operation-specific mutation coverage across supported releases, browser review, and broader account-isolation validation remain open. The single-host lifecycle and CSRF probes do not establish product support or production readiness.
