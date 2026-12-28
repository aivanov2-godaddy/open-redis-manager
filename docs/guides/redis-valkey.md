# Redis and Valkey backend behavior

## Compatibility model

Treat Redis and Valkey as distinct backend implementations behind a common management interface. Discover server binaries, client CLI, service units and versions independently; report what the host actually provides.

## New installs and upgrades

Root WHM currently requires an explicit Redis or Valkey selection for new ORM-managed instances. The cPanel first-run wizard reports whether the selected backend's fixed-path server and client binaries are available and guides the administrator when prerequisites are missing. Existing installations retain their current backend during upgrade unless the administrator deliberately migrates them.

The root-owned policy reader accepts legacy version-1 explicit policies and version-2 modes (`redis`, `valkey`, `auto`). WHM still writes version-1 policies for explicit selections so an older broker can read them during staged update or rollback. The version-2 Auto-detect mode is a guarded foundation, **not an available provisioning choice**: no host/package row is declared ORM-supported and no installed trusted package-evidence probe is enabled. If a root administrator supplies an Auto-detect policy manually, the broker refuses every new native instance before creating its account files. WHM shows that blocked state and offers explicit installed backends instead. Existing instance manifests keep their recorded backend.

The resolver's synthetic contract tests distinguish unsupported host/package pairs, missing installation, partial server/CLI installation, unknown or stale evidence, and multiple present backends. A future host row must include reviewed OS ID/major/architecture, exact package state and version, and matching fixed server/CLI paths and versions. Resolution must run again inside the broker's provisioning lock; a WHM discovery page is never sufficient authorization. [Issue #430](https://github.com/aivanov2-godaddy/open-redis-manager/issues/430) tracks a trusted package probe, disposable-host matrix, WHM selection, cPanel effective-choice display, and installed validation before Auto-detect can be offered.

## Explicit migration

Migration operates on one chosen account: check the target service and configuration, take and verify a snapshot, stop/switch/start as necessary, check health and connectivity, then roll back to the old backend if a required check fails. Show expected interruption and rollback limits before confirmation. A readiness diagnostic alone must never mutate an account.

Root WHM can run a read-only eligibility check for a managed Redis account. It verifies the managed Redis manifest, active service state, a Redis version in the supported 6.2–7.2 range, an installed Valkey binary at version 7.2 or newer, and a parseable Redis keyspace summary. The result is an advisory for the time of the check and is recorded in the metadata-only audit log. A blocked result names the failed check; an unknown result means the broker could not verify required evidence. The check does not pause application writers, create or validate an RDB snapshot, check free space, or prove that rollback will succeed. Migration repeats its checks and still requires application writers to be stopped or paused by the operator.

## Service isolation

Each account instance must have a private identity, bounded resource configuration and private endpoint. Backend commands use fixed paths and server-derived metadata. No customer-supplied shell fragments are allowed.
