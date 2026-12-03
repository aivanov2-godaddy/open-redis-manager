# Redis and Valkey backend behavior

## Compatibility model

Treat Redis and Valkey as distinct backend implementations behind a common management interface. Discover server binaries, client CLI, service units and versions independently; report what the host actually provides.

## New installs and upgrades

Root WHM currently requires an explicit Redis or Valkey selection for new ORM-managed instances. The cPanel first-run wizard reports whether the selected backend's fixed-path server and client binaries are available and guides the administrator when prerequisites are missing. Automatic backend selection based on OS and package availability is planned but is not implemented. Existing installations retain their current backend during upgrade unless the administrator deliberately migrates them; the supported matrix must come from ORM validation.

## Explicit migration

Migration operates on one chosen account: check the target service and configuration, take and verify a snapshot, stop/switch/start as necessary, check health and connectivity, then roll back to the old backend if a required check fails. Show expected interruption and rollback limits before confirmation. A readiness diagnostic alone must never mutate an account.

Root WHM can run a read-only eligibility check for a managed Redis account. It verifies the managed Redis manifest, active service state, a Redis version in the supported 6.2–7.2 range, an installed Valkey binary at version 7.2 or newer, and a parseable Redis keyspace summary. The result is an advisory for the time of the check and is recorded in the metadata-only audit log. A blocked result names the failed check; an unknown result means the broker could not verify required evidence. The check does not pause application writers, create or validate an RDB snapshot, check free space, or prove that rollback will succeed. Migration repeats its checks and still requires application writers to be stopped or paused by the operator.

## Service isolation

Each account instance must have a private identity, bounded resource configuration and private endpoint. Backend commands use fixed paths and server-derived metadata. No customer-supplied shell fragments are allowed.
