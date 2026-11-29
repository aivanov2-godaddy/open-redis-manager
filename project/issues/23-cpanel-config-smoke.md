# Harden the live cPanel configuration smoke preflight

GitHub issue: [#297](https://github.com/aivanov2-godaddy/open-redis-manager/issues/297)

## Problem

The live configuration smoke can provision an ORM instance before discovering that the configuration form is hidden by the provider's Simple cPanel exposure. Its fresh-account check must inspect EA Podman inventory as the selected account owner and reject any nonempty inventory.

## Scope

- Read `provider.exposure` through the local broker as the explicitly selected cPanel account.
- Require Developer or Advanced exposure before creating an SSO session or submitting an action.
- Run EA Podman inventory in the selected account context and reject nonempty inventory.
- Keep diagnostics sanitized and cover these conditions in offline assertions, CI, and pre-commit.

## Acceptance criteria

- Simple exposure fails before SSO or provisioning.
- Unknown or malformed exposure fails closed.
- A fresh account with an existing account-owned EA Podman container is rejected.
- Offline assertions and the repository quality workflow cover the checks.
- Documentation states the live validation prerequisites and limits.

The positive Developer/Advanced live configuration round-trip remains a separate disposable-host validation gate. This issue does not claim that scenario passed.
