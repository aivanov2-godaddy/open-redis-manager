# Current-source cPanel two-account broker isolation — 2026-11-30

## Scope

Verify current-source native setup and broker account isolation on one disposable cPanel system. The check used two distinct cPanel Unix identities, with one ORM-managed Valkey instance and one unconfigured account.

## Test identity

- ORM commit: `87fa77fef384a078186111ac9332aa236c64324c`
- Test date (UTC): 2026-11-30
- Host purpose: disposable test system
- cPanel version and release tier: cPanel & WHM 138.0 build 29
- OS name and major version: AlmaLinux 10.3
- Architecture: x86_64
- Valkey version: 8.1.10
- Installed source parity: PASS; all five files below matched the checkout by SHA-256 before live requests.

| File | SHA-256 |
|---|---|
| `packaging/cpanel/files/orm/index.live.php` | `618a73f17f4524afcac622f13dcb0ad9c78d7e171172b1daa91497762d31a3ad` |
| `src/Orm/Broker/InstanceManager.pm` | `1f6c8358727e127826815c5c18db31d4be2dfc71632063d8d06d64ba8c8310be` |
| `src/Orm/Cpanel/BrokerClient.php` | `29a07fd48d9febc279c5ca9b419ac3216edeccda5f43590466a801b69dc7ad3c` |
| `src/Orm/Security/SessionRequestGuard.php` | `93633f51fcf66f0585b973f6ee3d598781f70f48bd5cd6b994c6dc5f3e20885f` |
| `src/Orm/Backend/BackendPolicyStore.php` | `3aae831570eefe67342ba82a05e6b74a3edab00982b6279e1111c7cedef449f8` |

## Procedure and results

- Fresh-account preflight: **PASS**. The authenticated native setup page was available and no ORM instance or EA Podman cache existed for the fixture owner.
- Authenticated native Valkey flow: **PASS**. The test provisioned one empty instance, verified the empty keyspace, rotated AUTH once, confirmed the one-time secret was not repeated on a later page response, disabled AUTH, restored the original configuration hash, and stopped the service.
- Two-account broker identity and resource-boundary check: **PASS**. Probes ran as each account's real Unix UID. The test verified each peer's identity, configured versus `not_configured` status, status and backup-list response shapes, rejection of caller-supplied target usernames, and denial of the root-only reseller summary to both non-root peers.
- Cleanup: **PASS**. Both disposable cPanel accounts, the stopped instance and account-scoped ORM data, temporary backend selector, and private staging files were removed. Per-account instance and metrics units were verified inactive. No existing test account was changed.

The AUTH and broker-isolation harnesses were `tests/cpanel-live-auth-smoke.py` and `tests/cpanel-live-isolation-smoke.py`. The broker isolation probe reads backup metadata only; it does not read Redis keys or backup contents.

## Limits

This is one disposable-host result. It does not validate cross-account authorization through the cPanel EA Podman web form, all plugin mutation routes, WHM reseller behavior for a live reseller, supported version/theme combinations, or production readiness. No hostname, IP address, domain, account name, credential, session URL, generated AUTH secret, or raw server transcript is included.
