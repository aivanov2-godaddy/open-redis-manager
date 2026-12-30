# Redis and Valkey backend behavior

## Compatibility model

Treat Redis and Valkey as distinct backend implementations behind a common management interface. Discover server binaries, client CLI, service units and versions independently; report what the host actually provides.

## New installs and upgrades

Root WHM currently requires an explicit Redis or Valkey selection for new ORM-managed instances. The cPanel first-run wizard reports whether the selected backend's fixed-path server and client binaries are available and guides the administrator when prerequisites are missing. Existing installations retain their current backend during upgrade unless the administrator deliberately migrates them.

### What happens when you initialize an instance

WHM discovery and the cPanel wizard check for both the selected server and its command-line client. ORM searches the approved directories under `/usr` and `/usr/local` independently. For example, a server in `/usr/sbin` can use its matching client in `/usr/bin`. A Redis server requires `redis-cli` and a Valkey server requires `valkey-cli`. Both files must be executable, regular, root-owned files. ORM skips symbolic links and paths where a directory or executable is owned by another user or writable by group or others.

If either program becomes unavailable during setup, the broker refuses new provisioning before it creates account directories or starts a service. Restore both programs using the operating system package manager, verify permissions and select **Check again** in cPanel. The broker rechecks both files under the quota lock after evaluating provider policy. Losing the CLI alone leaves existing instance manifests readable.

The service launcher rechecks the server independently at startup. The broker repeats the same file and directory checks before running a CLI for commands, metrics or snapshot transfers. It skips unsafe candidates and tries the next approved path for the same engine and role. A missing CLI can interrupt those operations without changing the saved backend or stopping an existing service.

### Automatic selection

The root-owned policy reader accepts legacy version-1 explicit policies and version-2 modes. WHM writes version-1 policies for explicit selections so an older broker can read them during staged update or rollback. Auto-detect remains unavailable for provisioning until a host/package row is validated. The broker has a read-only RPM evidence collector, but the reviewed production matrix is empty. A manually supplied Auto-detect policy therefore blocks new native instances before account files are created. Existing instance manifests keep their recorded backend.

The collector reads protected OS release identity, kernel architecture, fixed executable paths, matching server/CLI versions, and RPM ownership of both binaries. Commands have bounded output and a two-second timeout. Missing, linked, writable, ambiguous, or non-RPM evidence fails closed. It does not install packages or establish host support. A future host row must include reviewed OS ID/major/architecture, exact package state and version, and matching fixed server/CLI paths and versions. Resolution runs again inside the broker's provisioning lock; a WHM discovery response is never sufficient authorization. Issue #430 tracks disposable-host matrix validation, WHM selection, cPanel effective-choice display, and installed validation before Auto-detect can be offered.

Root WHM offers an on-demand **Inspect Auto-detect prerequisites** action. It runs the bounded read-only RPM collector and shows only backend presence and matching version, plus the resolver status. A failed or unsupported probe remains unavailable. This display does not change policy or authorize provisioning, and it is not cached for the broker.

The cPanel native setup wizard requests the authenticated account's provider-selected mode and server/CLI availability from the broker. It offers initialization only when the broker confirms the selected binaries. Account-side discovery can be incomplete inside CageFS, so it is not used to decide host readiness. Missing or older broker responses require the hosting administrator to check the installation. Binary availability does not establish package policy permission or a working service. The broker rechecks policy during provisioning.

If WHM changes the selected engine while the form is open, cPanel asks you to review the current selection. Confirm the engine and preset before submitting again. The form sends the displayed Redis or Valkey value as a condition, and the broker reads WHM policy under the quota lock and again after quota evaluation. A mismatch stops the request before directory creation. Older v1 requests and provider hooks without a preview continue to use host policy. Update the broker and cPanel files together. An older broker rejects the new frame and the client never retries without the condition.

The [synthetic native setup preview](../../screenshots/cpanel-native-backend-policy.png) shows a ready Valkey service and a host awaiting a provider selection. It is not an authenticated cPanel capture.

## Explicit migration

Migration operates on one chosen account: check the target service and configuration, take and verify a snapshot, stop/switch/start as necessary, check health and connectivity, then roll back to the old backend if a required check fails. Show expected interruption and rollback limits before confirmation. A readiness diagnostic alone must never mutate an account.

Root WHM can run a read-only eligibility check for a managed Redis account. It verifies the managed Redis manifest, active service state, a Redis version in the supported 6.2–7.2 range, an installed Valkey binary at version 7.2 or newer, and a parseable Redis keyspace summary. The result is an advisory for the time of the check and is recorded in the metadata-only audit log. A blocked result names the failed check; an unknown result means the broker could not verify required evidence. The check does not pause application writers, create or validate an RDB snapshot, check free space, or prove that rollback will succeed. Migration repeats its checks and still requires application writers to be stopped or paused by the operator.

## Service isolation

Each account instance must have a private identity, bounded resource configuration and private endpoint. Backend commands use fixed paths and server-derived metadata. No customer-supplied shell fragments are allowed.
WHM rejects automatic-discovery responses whose resolution contradicts the
reported backend states. A ready result requires exactly one present backend
and one absent backend. Unsupported or unknown results remain inconclusive.
