# Project plan

This folder keeps local copies of the GitHub planning artifacts. The milestone and issues are now live in the repository; the issue files preserve their initial acceptance criteria. The PR draft prepares the initial code review.

## Proposed milestone

**0.1.0 — Safe cPanel integration foundation** ([milestone #1](https://github.com/aivanov2-godaddy/open-redis-manager/milestone/1))

Goal: turn the UI prototype into an installable, least-privilege cPanel/WHM plugin on a supported test server. Acceptance includes account isolation, documented supported OS/cPanel matrix, Redis/Valkey discovery, safe lifecycle operations, CSRF/ACL checks, uninstall preservation, and a disposable-host validation record.

## Follow-on milestone

**0.2.0 — Operations and lifecycle completeness** ([milestone #2](https://github.com/aivanov2-godaddy/open-redis-manager/milestone/2))

Goal: implement the remaining documented administration workflows after the safe cPanel foundation. This milestone covers actionable health guidance, security/abuse reports, an audit viewer, a signed versioned updater, verified fleet aggregates with bounded batch snapshots, and configurable global defaults for new Redis/Valkey instances. Each implementation still needs its own security review and tests; it does not establish production host support.

## Issue drafts

- [#1 — Establish cPanel and WHM plugin entry points](https://github.com/aivanov2-godaddy/open-redis-manager/issues/1) ([draft](issues/01-plugin-entry-points.md))
- [#2 — Add account-isolated Redis and Valkey service adapter](https://github.com/aivanov2-godaddy/open-redis-manager/issues/2) ([draft](issues/02-backend-adapter.md))
- [#3 — Implement cPanel lifecycle, configuration and connection helper](https://github.com/aivanov2-godaddy/open-redis-manager/issues/3) ([draft](issues/03-cpanel-workflow.md))
- [#4 — Implement WHM fleet operations and recovery](https://github.com/aivanov2-godaddy/open-redis-manager/issues/4) ([draft](issues/04-whm-workflow.md))
- [#5 — Add backup, restore and bounded monitoring](https://github.com/aivanov2-godaddy/open-redis-manager/issues/5) ([draft](issues/05-operations.md))
- [#6 — Add package, reseller, policy and branding controls](https://github.com/aivanov2-godaddy/open-redis-manager/issues/6) ([draft](issues/06-provider-controls.md))
- [#7 — Build disposable cPanel integration environment and release gates](https://github.com/aivanov2-godaddy/open-redis-manager/issues/7) ([draft](issues/07-validation.md))
- [#52 — Complete WHM fleet recovery and aggregate visibility](https://github.com/aivanov2-godaddy/open-redis-manager/issues/52) — closed after the guarded recovery and page-scoped fleet-count implementation ([historical draft](issues/08-whm-recovery-aggregates.md))
- [#67 — Build actionable cPanel health guidance](https://github.com/aivanov2-godaddy/open-redis-manager/issues/67) — completed by [PR #73](https://github.com/aivanov2-godaddy/open-redis-manager/pull/73) ([draft](issues/09-health-guidance.md))
- [#69 — Add a WHM audit viewer and export](https://github.com/aivanov2-godaddy/open-redis-manager/issues/69) ([draft](issues/10-audit-viewer.md))
- [#70 — Implement a signed, versioned WHM updater](https://github.com/aivanov2-godaddy/open-redis-manager/issues/70) ([draft](issues/11-signed-updater.md))
- [#68 — Add fleet aggregates and batched snapshot operations](https://github.com/aivanov2-godaddy/open-redis-manager/issues/68) ([draft](issues/12-fleet-aggregates.md))
- [#71 — Add WHM security and abuse reporting](https://github.com/aivanov2-godaddy/open-redis-manager/issues/71) ([draft](issues/13-security-abuse-reports.md))
- [#95 — Add configurable WHM defaults for new Redis and Valkey instances](https://github.com/aivanov2-godaddy/open-redis-manager/issues/95) ([draft](issues/14-whm-global-defaults.md))
- [#143 — Add optional signed provider automation events](https://github.com/aivanov2-godaddy/open-redis-manager/issues/143) ([draft](issues/15-provider-events.md))
- [#159 — Add selectable safe WHM Redis diagnostic command classes](https://github.com/aivanov2-godaddy/open-redis-manager/issues/159) ([draft](issues/16-whm-diagnostic-console.md))

Issue #2 now has read-only backend discovery, a WHM root-only backend choice for new instances, and a closed peer-credential broker for per-account lifecycle, live metrics, fixed setup presets and bounded configuration. PR #16 merged the initial lifecycle slice; live disposable cPanel validation is still required before production use.

## Pull request plan

Open a feature branch and pull request for each coherent implementation increment after the corresponding issue is created. The first PR should deliver the prototype, docs, and UX screenshots; later PRs should ship one privileged boundary at a time. PRs require actual validation on the stated runtime and must disclose any screen that remains mock data.

## Current status (2026-11-30)

- The public repository's default branch is `main`; merged changes are tracked in the pull request history.
- Milestones #1 (0.1.0 safe cPanel integration), #2 (0.2.0 operations and lifecycle), and #3 (0.3.0 safe legacy upgrades) are open. The only currently open repository issues are [#1, the cPanel/WHM entry-point and release gate](https://github.com/aivanov2-godaddy/open-redis-manager/issues/1) and [#71, WHM security and abuse reporting](https://github.com/aivanov2-godaddy/open-redis-manager/issues/71). The older #7, #70, and #95 issues are closed; check GitHub for current state before editing this summary.
- The implementation now includes installable cPanel and WHM entry points, an account-bound broker, Redis/Valkey native and cPanel EA Podman discovery, the first-run backend chooser, lifecycle/configuration, metrics, backups and restore, migration, package/reseller policy, provider branding, application discovery, health guidance, recovery, diagnostics, a report-only security review, audit views, and signed asynchronous updates. The feature catalog distinguishes code coverage from live validation; the standalone prototype UI still uses sample data.
- PR #312 is merged as `7e7000a` after all required checks passed. It verifies the authenticated current-source cPanel native Redis stop/start/stop path on one disposable test host. PR #311 remains the jailed-account EA Podman inventory preflight fix.
- Earlier PR #309 merged as `39ae2f2`; its current-source live record verifies one valid-token WHM `security.policy.update` action plus missing- and mismatched-token rejection, audit behavior, and exact policy-file restoration on one cPanel & WHM 138.0 build 29 host. It is one reversible route, not proof for every mutation. See the [validation record](../docs/validation/records/2026-11-29-whm-policy-token-current-source-live.md) and the [compatibility matrix](../docs/validation/compatibility-matrix.md).
- Current-source cPanel smoke runs verify native Redis and native Valkey configuration round-trip and authenticated stop/start/stop, with an empty keyspace and unchanged settings/config hash after restart. Both passed on one AlmaLinux 10.3 / cPanel & WHM 138.0 build 29 host; each disposable account and its test state were removed. The Valkey run matched the five required installed source files, not the full package manifest. See the [Redis record](../docs/validation/records/2026-11-30-cpanel-native-lifecycle-current-source.md) and [Valkey record](../docs/validation/records/2026-11-30-cpanel-native-valkey-lifecycle-current-source.md). The wider support matrix remains open.
- Issue #1 remains open. Existing offline route tests enumerate the cPanel and WHM mutation forms and session gates; live evidence covers selected routes only. A broader production support matrix, operation-specific authorization for the remaining mutations, full current-source install/upgrade/uninstall idempotency and populated-data preservation, and additional host/theme/runtime scenarios are not established. Tested hosts and scenarios are listed in the [compatibility matrix](../docs/validation/compatibility-matrix.md); a tested combination is not automatically a supported production combination.
- Issue #71 remains open. Report-only behavior has been exercised for selected ORM-managed Redis/Valkey and account-owned EA Podman counter scenarios on one host. Broader host/version coverage and additional partial/unavailable report cases remain open; findings do not trigger remediation.
- The public reference site's home, documentation, screenshot gallery, and update pages were rechecked on 2026-11-29 and still displayed v2.6.11. Their paraphrased page maps and capture limits are in [`docs/reference-site`](../docs/reference-site/README.md); reference claims do not establish ORM behavior or compatibility.
- ORM has a signed WHM update flow for manually staged releases, but no automatic release feed or production signing service. No ORM-supported production cPanel/WHM host matrix is declared, and the repository has no stable product release. See the [update lifecycle guide](../docs/guides/update-lifecycle.md), [unreleased release notes](../docs/release-notes.md), and [sanitized record template](../docs/validation/record-template.md).

- [#161 — Validate selectable WHM diagnostics on disposable cPanel](https://github.com/aivanov2-godaddy/open-redis-manager/issues/161) ([draft](issues/17-whm-diagnostics-live-validation.md))
- [#197 — Add a cPanel first-run native vs EA Podman setup wizard](https://github.com/aivanov2-godaddy/open-redis-manager/issues/197) ([draft](issues/18-cpanel-backend-onboarding.md))
- [#201 — Add live account-scoped usage metrics for cPanel EA Podman caches](https://github.com/aivanov2-godaddy/open-redis-manager/issues/201) ([draft](issues/19-cpanel-podman-live-metrics.md))
- [#203 — Show PhpRedis readiness for the cPanel runtime](https://github.com/aivanov2-godaddy/open-redis-manager/issues/203) ([draft](issues/20-cpanel-phpredis-runtime-readiness.md))
- [#205 — Audit cPanel account lifecycle operations](https://github.com/aivanov2-godaddy/open-redis-manager/issues/205) ([draft](issues/21-cpanel-lifecycle-audit.md))
- [#242 — Add safe WHM ownership recovery](https://github.com/aivanov2-godaddy/open-redis-manager/issues/242) ([draft](issues/22-whm-ownership-recovery.md))
- [#297 — Harden the live cPanel configuration smoke preflight](https://github.com/aivanov2-godaddy/open-redis-manager/issues/297) ([draft](issues/23-cpanel-config-smoke.md))
- [#333 — Add bounded WHM session-storage scan and repair](https://github.com/aivanov2-godaddy/open-redis-manager/issues/333) ([draft](issues/24-whm-session-storage-recovery.md))
