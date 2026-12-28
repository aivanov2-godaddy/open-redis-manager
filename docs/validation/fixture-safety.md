# Validation fixture safety

This project has a strict boundary between repository tests and live cPanel
control-plane validation. The boundary exists because a cPanel host can contain
both disposable fixtures and unrelated production accounts.

For a host that also contains unrelated accounts, follow the narrower
[shared-host account-only scope](shared-host-scope.md). Creating test accounts
does not isolate global cPanel, WHM, package, broker, or updater operations.

## Required preflight

Before a validation action that can mutate state, the operator must be able to
answer all of these from current evidence:

1. Which exact account, domain, service, and data paths are the disposable
   fixture?
2. Who owns the fixture, and is that ownership separate from customer or
   production data?
3. Which exact command or request will be sent, and what is its bounded scope?
4. How will the result be read back without relying on a successful exit status?
5. How will cleanup target only the fixture, with a final inventory check that
   unrelated accounts and services are unchanged?

If any answer is unknown, the live gate is **unverified**. Use repository mocks,
an isolated container, or a disposable host instead.

## Prohibited fixtures

Never use a customer account, production domain, shared database, shared
Redis/Valkey service, or an account whose isolation has not been independently
verified. Do not infer safety from a hostname, a user-supplied label, or a
previous test run. Do not delete or restore an account to recover from an
ambiguous test state.

## Evidence handling

Commit only redacted validation records. Omit credentials, private hostnames,
account names, socket paths, IP addresses, raw logs, and customer data. A record
should identify the tested feature, fixture class (for example, disposable
container), source commit, command category, result, and remaining limitations.
