# Current-source native Valkey cPanel lifecycle

**Result:** PASS for one authenticated native Valkey configuration and lifecycle smoke on one disposable cPanel account.

## Environment and source match

- OS: AlmaLinux 10.3.
- cPanel & WHM: 138.0, build 29.
- Native server: Valkey 8.1.10.
- The live source gate matched all five required installed files before SSO or provisioning. This is a targeted lifecycle/security source match, not a full package-manifest verification.
- The test used the current-source smoke harness from this repository branch, based on merged revision `7e7000a` (PR #312).

| Installed source file | SHA-256 |
| --- | --- |
| cPanel entry point | `618a73f17f4524afcac622f13dcb0ad9c78d7e171172b1daa91497762d31a3ad` |
| Broker instance manager | `3978344d248a9c00d193b5f091cfc6c1024201a0472a0ee99131b1793fd5b4b1` |
| cPanel broker client | `c0feeecc05a35dd73d2e7a9f83b895e8ff4a4665d0d5ba8e23574a091cab7bf0` |
| Session request guard | `93633f51fcf66f0585b973f6ee3d598781f70f48bd5cd6b994c6dc5f3e20885f` |
| Backend policy store | `3aae831570eefe67342ba82a05e6b74a3edab00982b6279e1111c7cedef449f8` |

## Scenario and results

The preflight confirmed the root-owned selector explicitly chose `valkey`, the fresh disposable account had no existing ORM instance or EA Podman cache, and the authenticated native setup route was available. No instance was created during preflight.

The execution provisioned one native Valkey instance, verified its backend and account-owned socket, and confirmed the keyspace was empty. Through authenticated cPanel forms it changed one allowlisted eviction-policy setting, verified the readback, restored the complete initial settings, and confirmed the original configuration hash. It then completed authenticated stop/start/stop. After restart, the backend, socket, settings, configuration hash, and empty keyspace were unchanged. The final service state was stopped.

## Cleanup and limits

After validation, the disposable cPanel account and domain were removed. The instance configuration and data directories, temporary backend/provider policy files (both were absent before this run), staged scripts and Python cache were removed. The test-specific systemd instance unit was disabled and inactive; its metrics timer and collector service were inactive. No Redis or Valkey package, existing account container, or unrelated account was changed.

This verifies one native Valkey lifecycle on one AlmaLinux 10.3 / cPanel & WHM 138.0 build 29 host. It does not establish Valkey EA Podman form behavior, full installed-package integrity, compatibility with other versions, or a production support matrix.

No hostname, IP address, cPanel username, domain, socket path, session value, credential, key, or Redis value is included in this record.
