# Current-source cPanel EA Podman Valkey lifecycle — 2026-11-30

## Scope and source

- Result: PASS for one disposable cPanel account on one owner-designated test system.
- Platform: AlmaLinux 10.3; cPanel & WHM 138.0 build 29 RELEASE.
- Installed ORM package: `0.1.0-rc.19`.
- Tested source: repository commit `398f724808acf31bfe00cb87d0a20478d4f24e7c`.
- The installed cPanel entry point, Podman discovery class, Podman lifecycle manager, and shared session guard matched this checkout by SHA-256 before the test. This is a targeted source match, not a full installed-package manifest comparison.

| Checked file | SHA-256 |
|---|---|
| cPanel entry point | `618a73f17f4524afcac622f13dcb0ad9c78d7e171172b1daa91497762d31a3ad` |
| Podman cache discovery | `b78d1ed0c3130e02848c68fd7a05502da06987ea48c14827a6241141e9883992` |
| Podman lifecycle manager | `f3f36f8681c52f021a499ebf8c470279568866e1920811cbec172786f225b531` |
| Session request guard | `93633f51fcf66f0585b973f6ee3d598781f70f48bd5cd6b994c6dc5f3e20885f` |

## Scenario and results

1. A fresh account with normal shell access and verified empty ORM/EA Podman inventories rendered the first-run choice and both native and EA Podman setup views. The wizard requests were GET-only.
2. The cPanel-provided `ea-valkey72` package was installed from the account shell. The account-scoped cPanel page discovered one reachable Valkey container.
3. The current-source SSO harness submitted the fixed stop, start, and restart actions. After each POST, a fresh authenticated page confirmed the expected socket state and account identity. The initial reachable state was restored.
4. The disposable account was removed. Its home directory, DNS zone, EA Podman registration, and staged harness files were verified absent. The pre-existing host `ea-valkey72` package was preserved; no other account or service was selected.

The test followed cPanel's documented [Valkey container setup](https://docs.cpanel.net/ea4/containers/valkey-via-containers/) and [EA Podman script](https://docs.cpanel.net/ea4/containers/the-ea-podman-script/) flows.

## Limits and sanitization

This validates the first-run GET views and authenticated Valkey EA Podman lifecycle on one AlmaLinux 10.3 / cPanel & WHM 138.0 build 29 host. It does not establish production support, another host/version, cross-account Valkey denial, a fresh browser visual review, or full installed-package parity.

No hostname, IP address, domain, account name, credential, session URL, cookie, container name, socket path, Redis/Valkey key/value, or raw command output is included.
