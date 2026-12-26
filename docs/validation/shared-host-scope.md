# Shared cPanel host validation scope

A new cPanel account is an account-scoped fixture, not a disposable server. An
existing cPanel/WHM installation still shares its plugin registration, root
broker, systemd templates, backend packages and policy, update journal, and
WHM fleet. Use this plan only for narrow checks against an **already installed**
ORM build when the host also contains unrelated accounts.

## Before any request

1. Record two newly created, explicitly disposable fixture accounts in private
   operator notes. Verify each account's current cPanel identity, UID, GID,
   home, domain, and ownership. Verify that neither account owns unexpected ORM
   paths or EA Podman containers and that automatic provisioning has not created
   an instance. A name or test-looking domain is not proof of disposability.
2. Compare the installed ORM entry points and relevant classes with the exact
   reviewed source commit by hash. Establish which code the running broker has
   loaded; matching files on disk alone do not prove a running process was
   restarted. Stop if source identity is unknown or differs.
3. Read each script's preflight and supported mode. These harnesses validate
   account identity or state, but they do **not** attest that a named account is
   disposable. The operator must supply that evidence before execution.
4. Check that the selected request is restricted to the fixtures. A query-spoof
   target must also be a verified fixture, never an unrelated account.

Use private fixture names in these example commands; do not commit them to the
repository or issue comments. These are candidate checks, not a claim that the
current host or installed build passed them.

## Narrow read-only candidates

With both fixtures verified and the first fixture still unconfigured:

```sh
python3 tests/cpanel-live-smoke.py --user FIXTURE_A \
  --require-first-run-setup --spoof-account FIXTURE_B
```

This GETs the authenticated choice page, native and Podman setup views, and
three separate identity-query probes. It does not submit the displayed install
command. Supplying `--spoof-account` explicitly is essential on a shared host:
the ordinary smoke mode otherwise uses `root` as its default query value.

Only after the first fixture already owns a verified, reachable EA Podman
cache, these GET-only checks may be considered:

```sh
python3 tests/cpanel-live-smoke.py --user FIXTURE_A \
  --require-podman-cache --spoof-account FIXTURE_B
python3 tests/cpanel-live-podman-repeat-get-smoke.py --user FIXTURE_A \
  --confirm-read-only
```

If the two fixtures have distinct verified UIDs and **exactly one** owns an
already configured ORM-managed direct instance, the broker isolation probe
reads identity, status, and backup metadata without reading keys or values:

```sh
python3 tests/cpanel-live-isolation-smoke.py \
  --account-a FIXTURE_A --account-b FIXTURE_B --fixture-owner a
```

Provisioning an instance or installing a Podman package to reach these states
is a separate mutation. Review its exact account, package, service, and data
scope before doing it on a shared host. Do not infer permission from a smoke
command's read-only behavior.

## Excluded from a shared production-bearing host

Do not run the global installer, upgrade, uninstaller, signed update or
rollback, native package wizard, systemd/package lifecycle fixture, or
`scripts/check-isolated-linux.py` here. Disposable accounts cannot isolate
those operations from unrelated accounts and services. Keep WHM all-fleet,
maintenance, security-report, and global policy tests on a separate disposable
host or a process-private synthetic inventory. The combined
`tests/cpanel-live-session-token-smoke.py` also loads the root WHM fleet page
and is outside this narrow account-only scope. The WHM ACL smoke creates and
deletes a reseller and changes a global ACL file; it is likewise excluded.

Account-scoped AUTH, configuration, backup/restore, and Podman lifecycle smokes
can mutate or temporarily interrupt a fixture. Their command-line preflights
alone are not proof that the fixture is disposable. Each needs a separate
fresh ownership/source review and an explicit, bounded action plan; backup
restore replaces the fixture dataset. A failed or interrupted run is not
permission to delete or restore a different account.

After an allowed check, verify the exact fixture state and confirm unrelated
account and service inventory is unchanged. Clean up only the individually
verified fixture resources. Keep source hashes, outcomes, and limitations in a
sanitized validation record; keep host identifiers, account names, paths,
credentials, and raw response bodies out of the public record.
