# WHM signed update preview

The WHM page exposes a root-only **Verify staged release** action. It checks a manually staged signed release and displays its installed and candidate versions, signature key ID, signed source commit, artifact digest, migration declaration, and managed-file actions. A conflict-free preview also exposes an explicit confirmation form that queues the signed update asynchronously; the browser request never runs the apply transaction itself.

![ORM WHM signed update preview interface](../../screenshots/whm-update-preview.png)

## Fixed paths

Build the signed bundle with the [offline release signing guide](release-signing.md); keep the private key outside the repository and target server.

The preview uses only these root-owned paths:

| Purpose | Path |
|---|---|
| Release metadata | `/var/cpanel/orm/updates/staged/release.metadata` |
| Detached signature | `/var/cpanel/orm/updates/staged/release.sig` |
| Release archive | `/var/cpanel/orm/updates/staged/release.tar.gz` |
| Pinned public keys | `/etc/orm/release-keys/` |
| Installed file manifest | `/usr/local/cpanel/3rdparty/orm/install-manifest` |

Create the staging and key directories with mode `0700`, owned by root. Store a public key as `<key_id>.pem` where `<key_id>` matches the signed metadata. Never put a private signing key on the cPanel server or in this repository. The verifier rejects unsafe ownership, permissions, symlinks, malformed metadata, expired or incompatible releases, invalid signatures, and archives that do not match the signed install map.

The root operator stages the bundle files using the fixed names above, then submits the preview form through the authenticated `/cpsess` WHM session. Preview uses `/usr/bin/bash` with a fixed argument list under a 30-second timeout; stderr is discarded and untrusted file paths cannot be supplied by the browser. Applying requires a fresh server-side preview plus an explicit checkbox confirmation. ORM stores a random job ID and the candidate version and SHA-256 digest in root-owned mode-0600 state under `/var/cpanel/orm/updates/jobs/`, then launches the installed worker using fixed `/usr/bin/systemd-run` and `/usr/bin/perl` arguments. The worker rechecks that identity inside the apply transaction's lifecycle lock before changing files. Raw process output is not returned to WHM.

If the fleet backup timer is enabled or active, even a display-only signed plan requires the coordinated maintenance window. WHM checks the timer's enablement and activity through bounded read-only systemd queries and blocks queueing when the state cannot be verified. The worker independently checks again before mutation.

If the signed plan changes broker code or ORM service units, WHM requires the five maintenance-coordinator files to match the installed v3 manifest before it will queue the job. An installation missing that verified toolchain must use the reviewed root-only bootstrap procedure while the broker is inactive. With the coordinator installed, an active broker can be updated through the asynchronous worker: it closes new broker and WHM admissions, stops active ORM timers, waits for current work to drain and the broker's 60-second in-memory rate window to expire, then stops the broker if it was active. It re-verifies the signed preview and exact confirmed plan before applying, and restores the original broker and timer states afterward. Redis/Valkey instance services and data are not stopped or changed. Unknown service state, an unsafe lock, a changed plan, or an incomplete apply leaves the maintenance marker in place and requires explicit recovery. No service is stopped by the WHM page request itself.

The **Check update status** form reads the sanitized job record. Terminal states include succeeded, failed, recovery required, and interrupted. A recovery-required job is reconciled only after ORM independently verifies its matching completed maintenance journal, release identity, installed manifest and managed-file inventory, absence of transaction workspaces and active or pending ORM apply units, and restoration of the recorded broker and timer states. A verified candidate outcome becomes succeeded; a verified rollback to the original release becomes failed. The job record and journal are retained, and status checking never retries or deletes an update.

Queued or running jobs are not reconciled because a transient systemd unit is absent or inactive. Unit collection and the gap between persisting a queue record and starting its unit mean that inactivity alone does not prove the update finished. Ambiguous, mismatched, or unavailable evidence leaves recovery-required in place and blocks later updates. Review the [recovery guide](update-recovery.md) before retrying an interrupted or incomplete operation. The maintenance recovery command only restores a fully verified old or candidate installation and original service state; it never reapplies a release.

The update page also reminds root operators that a successful file update does not verify or register cPanel account-create and account-removal hooks. Follow the [hook registration instructions](update-lifecycle.md#reviewed-no-migration-release-contract) after updating. If a registration attempt fails, inspect the registry before retrying because one hook may already have been registered. Older installed update pages do not show this notice before their first update.

If a candidate file is absent from the installed v3 manifest but already exists at its fixed managed path, the preview labels it **Adopt exact file** only when it is a regular non-symlink file owned by root with the candidate mode and exact signed SHA-256. Adoption is marked for operator review. Apply rechecks all of those conditions under the update lock, adds the record to the new manifest, and leaves the existing file untouched. Any mismatch remains a conflict and blocks apply. WHM AppConfig cannot be adopted by this workflow.

An unmanifested file with the expected root ownership and mode is labeled **Normalize line endings** only when converting CRLF pairs to LF produces the exact signed candidate digest. NUL bytes, bare carriage returns, other content differences, unsafe file types, ownership, and mode mismatches remain conflicts. This action requires explicit review, snapshots the original bytes, and atomically installs the signed candidate; recovery restores the original bytes if the update is interrupted.

## Current boundaries

- No remote update feed or automatic downloader is configured; staging remains a root-operated task.
- The worker uses transient systemd services, so `systemd-run` must be available. The apply transaction has no hard wall-clock timeout that could kill it while files are changing.
- Builds that have only the earlier preview-only WHM page cannot launch this worker. Bootstrap those installations with the reviewed root-only CLI update path once; subsequent releases can use the asynchronous WHM workflow.
- Each installed archive verifier uses the fixed file and target allowlists shipped with that installed release. It cannot preview a signed candidate that adds a directory, file, or install target unknown to those lists. In particular, the RC17 verifier rejects the RC18 package layout that adds cPanel icon assets. Use the reviewed root-only CLI preview/apply procedure in the [update lifecycle guide](update-lifecycle.md) once for this transition; that procedure verifies the signature and manifest comparison independently. Do not edit or bypass the installed allowlists. Continue only after the CLI preview verifies the signature and reports zero conflicts.
- Live disposable-host validation of queue races, service startup, rollback, reboot recovery, and package transitions is still required before production use.
- The preview is supported only for an installed schema v3 manifest. Adopt older manifests only through the exact-current-package adoption procedure in the [update lifecycle guide](update-lifecycle.md).
- This preview does not establish compatibility with every cPanel/WHM release or replace a complete install, rollback, recovery, and post-update validation gate.
