# WHM update lifecycle

## Reference product behavior

The public reference [update page](https://cpanelredismanager.com/upgrade.php) describes an in-WHM update flow that checks the current product version, applies the current release, and asks the administrator to verify that WHM and cPanel still load, accounts remain visible, provider settings remain available, and the displayed version matches the release. It also states that supported updates preserve existing Redis instances and account configuration. These are vendor claims, not guarantees for ORM.

The reference site also describes a special cleanup path for its own pre-v2.0.3 plugin and an uninstall command that can remove Redis instances and configuration. Those procedures are specific to that commercial product. Do not run them against ORM or another installation.

## ORM status

The repository now includes an offline bundle builder for clean, version-matched source commits. It signs metadata with an external private key and validates the bundle; it does not publish releases or manage signing keys. See the [release signing guide](release-signing.md).

ORM's signed-release workflow requires a root-staged bundle and locally pinned public key. WHM previews the signed candidate against the installed v3 manifest, then requires a separate explicit confirmation before it queues a root-owned asynchronous job. The confirmation binds the candidate version, artifact digest, release metadata, summary, exact displayed file plan, and maintenance-plan digest; the worker re-verifies those values before execution. Broker and ORM service-unit changes run through the installed maintenance coordinator, which closes broker and WHM admissions, quiesces ORM timers and in-flight work, waits out the broker's 60-second rate window, applies the re-verified release, then restores the recorded broker and timer states. A durable maintenance journal retains a fail-closed marker when the operation cannot prove a safe completion. ORM does not fetch releases automatically or include a production signing service. The coordinator and recovery fixtures have not yet passed live disposable cPanel validation. A first installation without the coordinator toolchain must use the reviewed root-only bootstrap procedure while the broker is inactive; the older installed worker is not retroactively protected. `packaging/upgrade.sh` provides a narrowly scoped compatibility bridge for either the exact identity-only v1 baseline captured by [`packaging/legacy/identity-v1/install.manifest`](../../packaging/legacy/identity-v1/install.manifest) or the exact managed-v1 baseline in [`packaging/legacy/managed-v1/install.manifest`](../../packaging/legacy/managed-v1/install.manifest). It validates the installed files, modes, inventory, and registered WHM AppConfig before mutation. The identity-only baseline requires absent instance roots; the managed-v1 baseline validates and preserves its existing ORM data and cPanel-managed containers. Changed files, unknown ORM files, symlinks, or registration mismatches are refused.

For the identity-only baseline, preflight is followed by creation of only the empty root-owned, mode-0711 metadata and data directories required by the broker's systemd write allowlist. For managed-v1, the transaction validates and reuses existing instance roots, creating only missing safe runtime directories. Neither path creates an account instance or changes Redis/Valkey data. If rollback is needed, it removes transaction-created roots only when they still match the recorded identity and remain empty; otherwise recovery stops and preserves them.

The bridge serializes install lifecycle operations, snapshots package files, prevents new broker connections while existing requests drain, reapplies the same cPanel feature IDs through cPanel's `install_plugin` utility, atomically replaces managed files, writes a root-owned file hash manifest, and restores the prior broker enabled/active state. It leaves the already-registered WHM AppConfig file in place and includes its validated hash in the manifest. It rolls back file and cPanel registration changes when a step fails, retaining recovery files if rollback itself is incomplete. It never creates an account instance or changes Redis/Valkey data. If the bridge already completed and every installed file, manifest, registration, and managed root matches the current package, rerunning it exits successfully without changing installation state. The no-op check also requires an exact inventory of ORM-owned files and directories and root-owned parent directories without group/other write access, except where a sticky bit protects a shared directory. Drifted or unknown installs still fail closed. Later signed releases use the separate WHM workflow above; these identity-only and managed-v1 bridges remain one-time compatibility paths. See the [package guide](../../packaging/README.md).

Fresh installs and successful identity-v1 bridge upgrades write install manifest schema v3, including the package's strict semantic version and each managed file's mode, SHA-256, and fixed target path. The validator can read v1 and v2 manifests, but live release preview requires v3 target records. `packaging/adopt-install-manifest.sh` can convert a v1 or v2 manifest to v3 only when every installed file, owner, and mode exactly matches this checkout; a v2 manifest must also report the checkout's exact package version. It holds the lifecycle lock, verifies WHM registration and AppConfig, and atomically replaces only the manifest. It refuses mismatched files, versions, or unsupported manifest schemas without changing package files or service state. This metadata adoption does not migrate an older package or establish release authenticity.

The repository has a signed release-bundle verifier and read-only installed-file preview. Release metadata v2 includes a signed `state_migrations|none` declaration. The verifier rejects missing, reordered, unknown, or non-`none` migration declarations, so a release that needs to change account, provider, or other persistent ORM state cannot pass through this updater. The release builder emits only this declaration. A future state migration requires a separately reviewed updater design with versioned schema transforms, backups, rollback, and interrupted-transaction recovery; it must not be added as an unreviewed code side effect in a file-only release. Redis-to-Valkey migration is a separate, explicit operator workflow and is never part of a package update.

The verifier also checks detached RSA/SHA-256 signatures against a root-owned pinned key, strict metadata fields, expiry, installed-version compatibility, downgrade rejection, artifact size and digest. It inspects the archive without extracting it and rejects unsafe paths, links, special files, duplicates, unexpected entries, invalid modes, missing package files, size-limit violations, and a mismatched `VERSION`. The signed install map must match the updater's allowlist. The preview reports add, adopt, normalize, replace, unchanged, move, conflict, and retire actions for v3 manifests. A signed apply may add an allowlisted target only when the existing v3 manifest is a valid subset of the current package map and the new target path is absent. If an unmanifested target already matches the exact signed file, root ownership, and mode, the preview marks it for explicit review and apply records it in the new manifest without rewriting it. If the file differs only by CRLF line endings, it may be explicitly reviewed and atomically replaced by the signed candidate; recovery restores its original bytes. Other mismatches remain conflicts. WHM AppConfig cannot be adopted or normalized by this workflow. Normal install, uninstall, and final post-apply validation still require the complete manifest. The raw comparator is explicitly unverified; the preview wrapper marks verification only after signature, digest, compatibility, migration declaration, and archive checks succeed. V1/v2 manifests fail closed for live comparisons until they pass the exact-current-package adoption step above.

The WHM preview invokes only the installed verifier with a fixed argument vector and a 30-second process limit. It reads `release.metadata`, `release.sig`, and `release.tar.gz` from `/var/cpanel/orm/updates/staged/`, and trusts only root-owned public keys in `/etc/orm/release-keys/`. No request parameter can select a path or executable. Create both directories as `root:root` with mode `0700`, place only reviewed public keys there using the verifier's documented `key_id.pem` naming convention, and stage the three files under the fixed names. Private signing keys must remain outside the server and repository. The installer packages the verifier, transaction engine, worker, and runtime support under `/usr/local/cpanel/3rdparty/orm/`. The apply form repeats preview verification and accepts confirmation only when the release metadata and displayed file plan still match; the worker receives a fixed job ID and rechecks the candidate version and artifact digest under the lifecycle lock. See [WHM update preview operations](update-preview.md).

## First installation of the maintenance coordinator

An existing installation without the five verified maintenance files cannot safely queue broker or service-unit changes through its older WHM worker. For this one transition, use the exact reviewed source checkout named by the signed release's `source_commit` and its candidate-source CLI after reviewing the signed preview. Record the broker's enabled and active state first, stop it if active, and verify that it is inactive. The candidate-source apply refuses broker or service-unit changes while the broker is active; it does not stop or restart services on your behalf in this bootstrap path.

```sh
sudo bash packaging/preview-release.sh \
  /var/cpanel/orm/updates/staged/release.metadata \
  /var/cpanel/orm/updates/staged/release.sig \
  /var/cpanel/orm/updates/staged/release.tar.gz \
  /etc/orm/release-keys \
  INSTALLED_VERSION \
  /usr/local/cpanel/3rdparty/orm/install-manifest

sudo bash packaging/apply-release.sh \
  /var/cpanel/orm/updates/staged/release.metadata \
  /var/cpanel/orm/updates/staged/release.sig \
  /var/cpanel/orm/updates/staged/release.tar.gz \
  /etc/orm/release-keys \
  INSTALLED_VERSION \
  /usr/local/cpanel/3rdparty/orm/install-manifest \
  '' CANDIDATE_VERSION ARTIFACT_SHA256
```

Replace the uppercase values with the values from the verified metadata and preview. The apply command repeats signature and installed-file checks, binds the candidate version and artifact digest, and refuses conflicts. Afterward verify the v3 manifest, managed-file inventory, WHM registration, and broker/timer states. If the broker was originally active, start it and verify its readiness only after the installed manifest and every coordinator file are verified. Later broker and service-unit updates can use the installed coordinator through the asynchronous WHM workflow. This bootstrap is not retroactive protection for the old worker and must not be used with an unknown or modified installation.

`packaging/apply-release.sh` is the file transaction engine for an existing, clean v3 installation. It repeats signed verification and target comparison while holding the lifecycle lock, rejects conflicts, moves, retirements, and migrations, stages only the verified archive, atomically replaces fixed ORM-managed files, updates the v3 manifest, and verifies that the installed `VERSION` file agrees with the manifest version before recording success, rejection, rollback, or recovery-required outcomes in the protected updater audit log. For broker or ORM service-unit changes, the maintenance coordinator separately records original service/timer state, prevents new broker and WHM operations, waits for active operations and one-shot services to finish, waits the full rate-limit window, and stops the broker only if it was active. It re-verifies the signed preview and confirmed plan immediately before apply. It does not stop Redis/Valkey instance services or change their data, backend choice, credentials, provider policy, cPanel plugin registration, or WHM AppConfig. Unknown state or incomplete rollback retains the maintenance marker and requires explicit recovery. A persistent file-transaction journal and outer maintenance journal cover different recovery layers; see [update recovery](update-recovery.md). This implementation has fixture evidence only and still needs live disposable cPanel validation.

To exercise the command on a real supported host, run it from a trusted extracted ORM release checkout after placing the signed bundle files and the pinned public key in root-owned, non-writable paths:

```sh
sudo bash packaging/apply-release.sh \
  /root/orm-update/release.metadata \
  /root/orm-update/release.sig \
  /root/orm-update/orm-0.2.0.tar.gz \
  /etc/orm/release-keys \
  0.1.0
```

The command line above is an example format, not a supported-host claim. Review `packaging/preview-release.sh` output first and validate both success and recovery on a disposable cPanel host. The optional final `TEST_TARGET_ROOT` argument exists only for isolated root-owned Linux fixtures. The archive limits are 128 MiB compressed, 640 MiB expanded, 64 MiB per member, and 512 MiB declared file content. Runtime dependencies include Perl `Archive::Tar`, `IO::Uncompress::Gunzip`, `JSON::PP`, and `Digest::SHA`, OpenSSL, GNU `date`, and GNU `timeout` for the WHM preview process bound.

For broker changes, the [maintenance protocol and validation record](../validation/broker-maintenance-design.md) documents the coordinator, fail-closed recovery behavior, fixture evidence, and remaining live-host gates.

For a signed update that replaces broker or ORM service-unit files, the coordinator checks pending ORM jobs and unit load/runtime states before changing service state. It holds the lifecycle lock and uses the persistent admission lock and journal to block new broker and authorized WHM operations while it stops timers, drains work, waits the limiter window, and applies the release. Account hooks are not paused or automatically replayed by this operation; their existing durable recovery tickets remain subject to the account-hook recovery guide. The broker and WHM admission barrier protects only processes using the matching installed code and lock inode.

WHM queues maintenance-required changes only when all coordinator, journal, recovery, and wrapper files match the installed v3 manifest. A first transition from a package without that exact toolchain must use the reviewed root-only bootstrap procedure while the broker is inactive. An older worker cannot gain the coordinator retroactively from a candidate preview. Verify the executing installed source and manifest for the specific transition; a preview alone is not evidence that the old updater performs these checks.

cPanel documents `install_plugin` as the supported way to register a plugin and `uninstall_plugin` as the supported way to remove that registration; the ORM bridge uses both for a reversible replacement ([cPanel plugin installation guide](https://api.docs.cpanel.net/guides/guide-to-cpanel-plugins), [`install_plugin` reference](https://docs.cpanel.net/whm/scripts/the-install_plugin-script/), [cPanel plugin uninstall guide](https://api.docs.cpanel.net/guides/guide-to-cpanel-plugins/guide-to-cpanel-plugins-uninstall-plugins)).

## Reviewed no-migration release contract

Release metadata v2 also signs the exact source commit ID from the clean release checkout. WHM displays that commit with the artifact digest and trusted key ID. The signature binds these values together; operators still need to confirm the commit is the intended reviewed release source.

Signed package updates are file-only. Each signed release declares `state_migrations|none`; the verifier, comparator, WHM preview contract, and apply path require that exact value. The transaction may replace or add only allowlisted package files and update the root-owned install manifest. It does not rewrite provider policy, per-account manifests or configuration, Redis/Valkey data, credentials, backend selection, or cPanel/WHM registration. File additions and replacements do not imply a persistent-state migration.

The account-create and account-removal hook registrations are cPanel registry state, so the signed file updater does not change them. An updated installation can therefore contain the removal-hook files while its callback is not registered. After updating to the first package that includes either hook, use the exact complete reviewed release source or extracted signed release on the host. First verify the already-installed path explicitly from that release root:

```sh
sudo bash -c 'source packaging/lib.sh; orm_require_root_and_platform; orm_installation_matches_current_package'
```

Only if that succeeds, run `sudo bash packaging/install.sh` from the same release root. This verifies the managed manifest, package bytes, ownership and modes, directory inventory, parent paths, WHM registration, and instance roots, then checks and, if absent, registers both hooks. The signed release archive contains this installer; the installer itself is not a managed installed target. If verification fails, investigate the drift instead of relying on the installer to repair it. The installer checks the two registrations in sequence; if either check fails, inspect the registry before retrying because the first registration may already have succeeded. Do not claim removal cleanup is active until the registry and a suitable live callback have been verified. New installations register both hooks during install, and uninstall removes them transactionally. This separate registry change is outside the updater's `state_migrations|none` file transaction. The RC19-to-RC20 signed update and subsequent hook registration have not yet been validated on a live host; see the [transition assessment](../validation/rc20-transition-assessment.md) and [account-removal cleanup guide](account-removal-cleanup.md).

The account-hook recovery queue adds two managed file targets. An older installed updater with a fixed target allowlist cannot necessarily preview the first release containing them. Use the reviewed candidate-source root-only CLI bootstrap described above; signature verification, exact manifest comparison and a conflict-free preview remain required. The root-private queue directory is created lazily on the first valid callback and preserved by uninstall. The signed updater does not transform existing account state, register hooks, or automatically replay queued events.

Every release PR must explicitly review changes to persistent formats, including the install manifest, provider policy, account instance manifests, and update job/recovery records. If behavior requires a persistent-state transform, the release is not eligible for the current updater contract: implement and review a separate versioned migration transaction first, or keep the format backward-compatible. Do not change `state_migrations` to another value until the updater implements that migration type and its backup, rollback, interruption, and recovery gates. The signed declaration is an operator-visible assertion, not an automatic proof that source code has no state-changing side effects; PR review and tests must check the assertion against the diff.

## Required ORM update design

- Authenticate and authorize the WHM operator before checking or applying an update.
- Display the installed version, selected release, package digest/signature, compatibility result, and affected files before mutation.
- Preserve existing Redis/Valkey selection, account identity, ports, credentials, configuration, and data unless the administrator starts a separate explicit migration.
- Require the signed `state_migrations|none` contract; reject packages that require persistent-state transforms.
- Keep service restarts and account downtime visible; do not silently restart or migrate an instance as part of a UI refresh.
- Record the actor, release, result, and recovery details without credentials in the audit log.
- Verify registration, account visibility, service health, and version after updating.

The current status is tracked in [issue #7](../../project/issues/07-validation.md) and the [ORM project plan](../../project/README.md).
