# Signed release discovery

ORM previews and applies manually staged, separately signed release bundles. Root WHM can check an operator-provisioned local index. An optional root CLI can retrieve an index from a configured HTTPS origin. No public release origin or production signing-key custodian is supplied. See [issue #431](https://github.com/aivanov2-godaddy/open-redis-manager/issues/431) for the remaining work.

## Optional root-only HTTPS retrieval

The worker is disabled until an administrator provisions
`/etc/orm/release-feed.json` as a root-owned regular file with mode 0600
under root-owned, non-group/world-writable directories. Its exact JSON fields
are `schema` (`orm-release-feed-v1`), `host` (lowercase DNS hostname) and
`ipv4` (the independently verified public IPv4 address for that host).

Provision pinned keys, the private discovery directory, lock and state
as described below. Run the installed CLI as root using a PHP CLI with cURL,
OpenSSL and POSIX support.

    /usr/local/cpanel/3rdparty/bin/php /usr/local/cpanel/3rdparty/orm/bin/orm-release-discover.php

By default the worker retrieves only `/orm/release-index` and
`/orm/release-index.sig` on port 443. It pins the connection to the configured
public IPv4 address, verifies TLS certificates and the hostname, disables
proxies and redirects, and limits each request to 15 seconds and the respective
signed-file size limits. Update the pinned address through a reviewed root
change when the origin moves. IPv6-only origins are unsupported. No URL is
accepted from a WHM request. The worker takes the discovery lock, verifies the
index against pinned RSA keys and the saved generation, then records the
generation before replacing the local pair. An interrupted pair fails signature
verification until a successful retry. WHM can then use its existing local check.
The default discovery mode never downloads an archive, changes a service, or
applies an update.

To retrieve and verify the selected stable candidate's metadata as well, run
the same root-only command with `--candidate-metadata`. This opt-in mode
requests the fixed `/orm/release.metadata` and `/orm/release.sig` endpoints
after accepting and recording the signed index. Publish these exact bytes for
the index's selected compatible candidate. A mismatched or rotated origin
fails verification. The worker verifies both digests, the release signature,
the metadata fields and validity window before replacing the protected
discovery files. A failed metadata request may leave the newer verified index
recorded. An interrupted metadata pair cannot pass the WHM verification unless
both files match the accepted index. Retry the command after correcting the
origin or storage problem. Use the existing WHM **Verify advertised release
metadata** action to check the local pair. No archive is downloaded or applied.
Each file replacement is atomic, but the pair uses two renames. An interruption
between them can leave metadata unavailable until a successful retry. The
reader checks both signed digests under the discovery lock and rejects a
mixed pair. Do not reset the generation state to recover. Restore access to the
configured origin and protected storage, rerun the command, and verify locally.

## Optional immutable candidate staging

After retrieving and verifying the index and matching metadata, an
administrator can explicitly run the root CLI with `--stage-candidate`.
Provision `/var/cpanel/orm/updates/candidates` as a root:root mode-0700 directory
under protected root-owned parents before using this command. The existing
discovery state, release keys, pinned feed configuration and lifecycle lock
must already be provisioned. The installed v3 manifest and preview toolchain
must match their recorded digests and modes.

The command downloads only `/orm/release.tar.gz` from the configured pinned
HTTPS origin. It checks the signed size and SHA-256 while streaming, with a
128 MiB hard limit, a 300-second timeout, no redirects and no proxy. Before
download it reserves the signed number of bytes using
`/usr/bin/fallocate --keep-size`. Allocation failure, unsupported filesystems,
or missing `fallocate` or `timeout` stop the operation. The worker checks for
at least 1 GiB of free space after reservation and the signed size plus 1 GiB
before reservation. Other filesystem users can still consume free space.
It then
revalidates the signed index and metadata under the discovery lock, acquires
the existing lifecycle lock, checks the installed version and toolchain, and
runs the installed signed preview verifier with a 180-second limit. A complete
directory containing the exact signed index pair, metadata pair and archive
is published by rename and its parent is synced. The result includes
the candidate ID. Repeating the command verifies an existing matching candidate
in place. Neither the manual `staged` directory nor the update queue is changed.

The candidate directory is immutable by convention. ORM does not overwrite
or activate it, and root can still modify files. The command keeps at most eight
candidate directories and refuses an unexpected entry, including an interrupted
`.incoming-*` directory. A crash or failed cleanup can require root inspection
of the private directory before retrying. Do not remove a directory by name
alone or reset the index generation. A sync failure after rename can leave a
complete candidate. Retrying verifies it and syncs the parent again.

For an interrupted incoming directory, first stop staging invocations and
verify that no worker holds the protected discovery lock. Under exclusive
ownership of that same verified lock, inspect the directory's owner, mode,
identity and bounded contents. Only after establishing that it is the abandoned
incoming directory, an administrator may move it into separately protected
quarantine for review. Keep it away from published candidate IDs. Never extract
or execute its contents. Retry staging after the lock is released. ORM does not
automatically delete or reconcile abandoned directories.

After private staging, use the [root CLI promotion procedure](#explicit-candidate-promotion)
to verify and hand off a conflict-free candidate for WHM review. Public-origin and disposable cPanel validation remain open.

Source-level tests cover configuration, address validation, simulated cURL
responses, bounded streaming, lock contention and interrupted publication.
Run `php tests/remote-release-tls.php` with PHP CLI cURL, OpenSSL and
`proc_open` enabled to exercise real cURL and TLS against a temporary loopback
server. The fixture generates a temporary certificate and substitutes only the
socket destination and CA trust store in the test process. Production address
validation and TLS policy remain active. The test covers success, redirect
rejection, oversized responses, hostname mismatch and untrusted certificates.
Public-origin HTTPS and source-matched disposable cPanel validation remain
unverified. Hosting, key revocation,
publication and scheduled execution remain operator decisions.

## Root WHM local check

The root-only **Check local signed index** action verifies a manually supplied index against pinned public keys and records the highest accepted generation and digest. Provision on an isolated test host first. Use root-owned directories with no group or world write access, and regular files without links. The discovery directory should be mode 0700. The state, lock and installed v3 manifest must be mode 0600.

* /etc/orm/release-keys/KEY_ID.pem contains independently verified RSA public keys of at least 3072 bits.
* /var/cpanel/orm/updates/discovery/release-index and release-index.sig contain the signed index and binary detached signature.
* The existing discovery lock file is empty. The installed lifecycle lock at `/run/lock/orm-lifecycle.lock` must be a root:root single-link regular file with mode 0600. Both locks are taken without waiting, discovery first. The existing state file initially contains exactly {"schema":"orm-index-state-v1","generation":0,"sha256":null} followed by LF.

Initialize state only on a fresh installation. Preserve it across publications and upgrades. Resetting it removes rollback protection. The check fails closed if provisioning, permissions, the installed manifest, signatures, freshness or state cannot be verified. A successful check may atomically replace the state file while holding the discovery lock. Do not edit the index and signature during a check. A verified advertisement does not establish that its bundle is available or safe to apply.

The separate **Verify advertised release metadata** action also reads release.metadata and release.sig from the same discovery directory. It verifies the selected stable row against the exact metadata and detached signature. The index generation is recorded even if the metadata check fails. No archive is read, staged or applied.

WHM shows the installed version, compatible version range, release key ID,
source commit, size and digest from the accepted index. An index with no
compatible stable row ends the check before metadata lookup. A failed
metadata check keeps the signed index visible and records a failed audit event.

When the metadata matches, WHM checks the protected private directory inventory
for the exact candidate ID. An absent directory, an unsafe inventory and a
matching directory have distinct messages. **Preview matching candidate** opens
the read-only verifier for that ID. A directory match alone proves nothing about
the archive contents. Every preview repeats verification before displaying a file plan.

## Index format and trust boundary

The exact signed bytes are printable ASCII lines with LF endings and a final LF. Fields have fixed order; duplicate, missing, reordered, extra, or CRLF lines fail validation. The maximum index is 16 KiB with 1–32 releases. The format is:

```text
orm-release-index-v1
product|orm
key_id|INDEX_SIGNING_KEY_ID
generation|POSITIVE_INTEGER
created_at|YYYY-MM-DDTHH:MM:SSZ
expires_at|YYYY-MM-DDTHH:MM:SSZ
release_count|POSITIVE_INTEGER
release|VERSION|CHANNEL|RELEASE_KEY_ID|SOURCE_COMMIT|none|METADATA_SHA256|SIGNATURE_SHA256|ARTIFACT_SHA256|ARTIFACT_SIZE|MIN_FROM_VERSION|MAX_FROM_VERSION
```

Rows are strictly increasing by SemVer precedence. A version with only different build metadata does not create another row. The release key IDs must already be in the trusted-key set and use RSA keys of at least 3072 bits. Each candidate version must be newer than its maximum compatible installed version; a stable row cannot contain a prerelease version. Artifact size is capped by the existing 128 MiB release limit. Index validity lasts no more than seven days, and future creation time is allowed at most five minutes of clock skew.

`SignedReleaseIndex::verify()` accepts the index bytes, detached RSA/SHA-256 signature, pinned public PEMs by key ID, installed version and **verified v3 install-manifest schema**, the previously accepted generation and SHA-256 digest, and the trusted current time. It requires an RSA public key of at least 3072 bits and verifies the exact index bytes. Older generations and a different digest at the same generation are rejected; an unchanged generation and digest may be read repeatedly. The caller must load the public keys and previous state from protected root-owned storage. The pure verifier does not validate filesystem ownership or persist the new generation itself. The WHM local check provides those operations.

The result names its selected row `latestAdvertisedCompatible`. Stable releases are selected by default; preview releases require an explicit selector opt-in. It explicitly reports `bundleVerified: false`. A signed index is an advertisement, **not** proof that a release bundle exists. `SignedReleaseIndex::verifyCandidateMetadata()` reruns the index signature, expiry, generation and compatibility checks, then binds the exact metadata and detached signature digests to the selected row. It verifies the metadata RSA signature with the pinned release key, all signed row fields, and the metadata validity window. Its result explicitly reports `metadataSignatureVerified: true`, `archiveVerified: false`, and `bundleVerified: false`. The caller must still load keys and prior generation/digest from protected storage. The separate opt-in staging command verifies archive size, SHA-256 and structure. It leaves activation and approval of the installed-file plan to the existing update workflow. Missing, stale, untrusted, or incompatible data must be shown as unavailable or unverified rather than “up to date.”

## Offline index publication

The source checkout includes a Linux-only offline publisher. It consumes reviewed release bundles produced by `packaging/build-release.sh`, verifies each metadata signature against the supplied public-key directory, hashes each archive, and signs the canonical index. The index is verified again before the private output directory is created. This does not publish files to a network, validate archive contents independently, or enable updates in WHM.

```sh
php scripts/build-release-index.php GENERATION HOURS KEY_ID \
  /offline/private-index-key.pem /offline/trusted-public-keys \
  /offline/new-index-output /offline/older-bundle /offline/newer-bundle
```

Supply absolute canonical paths. The signing key must be an unencrypted RSA private key of at least 3072 bits outside the checkout, accessible only to its owner. The trusted directory contains independently reviewed `KEY_ID.pem` public keys for the index signer and every release signer. Do not trust a key merely because it arrived with a bundle. Bundle directories must be listed in strictly increasing SemVer precedence. The output directory must be new and outside the checkout. The command creates `release-index` and `release-index.sig` with private permissions. It refuses to overwrite an existing output.

Use a new, strictly increasing generation for each publication. The validity window is 1–168 hours and is shortened to the earliest release metadata expiry. Keep the signing key offline, maintain a protected record of issued generations, and review the signed output before any publication. A successful build verifies the supplied archive's size and digest against signed metadata; use the release archive inspector and normal release review to establish its contents. Key custody, revocation and public origin approval remain separate operator decisions.

## Explicit candidate promotion

After reviewing a private candidate, a root operator may promote it into the
existing updater's fixed staging location. Supply only the 64-character ID
returned by staging or listed in WHM.

```sh
sudo /usr/local/cpanel/3rdparty/orm/bin/orm-release-discover.php --promote-candidate CANDIDATE_ID
```

Promotion requires the current signed index and metadata, current trusted keys,
the matching installed version and verifier, a conflict-free file preview, and
an idle update queue. It copies and hashes the signed archive into a private
temporary directory, reserves disk space with `fallocate`, verifies the copy,
and publishes the complete directory with Linux `renameat2` using
`RENAME_NOREPLACE`. The system Perl must provide `syscall.ph` with
`SYS_renameat2`. Unsupported systems fail closed. The command refuses any
existing `staged` path, including an empty directory or symlink. It never
overwrites a manually staged release. It does not retrieve network data,
submit a job, apply files, or change services or account data.

The discovery and lifecycle locks are held during verification, which has a
180-second verifier limit. The queue lock is acquired without waiting for final
publication. After success, request a fresh **Verify** preview in WHM and use
the separate confirmation workflow if appropriate. WHM's own preview has a
shorter timeout, so promotion does not guarantee WHM can preview a large bundle.

An interruption before publication can leave a private `.promotion-*`
directory under the updates root. Further promotion refuses to proceed while
one exists. Stop promotion attempts, verify the protected discovery and lifecycle
locks and inspect the directory's identity, ownership and bounded contents
before moving an abandoned directory to protected quarantine. Do not remove
anything by name alone. An interruption after rename or a parent-directory sync
failure can leave a complete `staged` bundle. Inspect it using the normal signed
preview before any further action. Promotion never automatically removes or
replaces an existing staged bundle. The immutable source candidate is retained.

## Read-only WHM candidate preview

The root-only WHM page can list private candidate IDs and preview one explicitly selected candidate. Requests use the existing authenticated WHM session and POST guard, with no-store responses. Listing alone does not verify a candidate. Preview rechecks the signed index and metadata against current trusted keys, the recorded index generation, installed version and immutable candidate contents. It runs the installed archive verifier and shows the verified file comparison, including conflicts. Candidates bound to an older index must be staged again from the current index before they can be previewed.

Preview holds the discovery and lifecycle locks in that order, without waiting for either lock. The fixed verifier has a ten-second timeout and a bounded output size. Large or slow archives can therefore be unavailable in WHM. Preview rechecks trust after verification. It performs no network retrieval, queues no job, and offers no activation or apply action. The existing manually staged update workflow remains separate.

## Publication and staging gates

Choose and review one immutable public origin and the key-custody process before enabling network discovery. [GitHub immutable releases](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases) can prevent replacing published assets when that repository setting is enabled, but the [GitHub release-asset API](https://docs.github.com/en/rest/releases/assets) documents redirect-following downloads. Its asset URLs cannot be assumed to satisfy this issue's no-redirect fetch rule. Neither repository setting nor an artifact origin is established here.

The optional root CLI implements fixed-origin, pinned-address HTTPS index and candidate metadata retrieval with bounded requests, protected generation state and a discovery lock. It can stage an immutable verified archive privately. The separate root promotion command repeats verification under the lifecycle lock before handing off to the existing update workflow. Any future network-triggering WHM controls need root ACL, valid session/POST/CSRF checks, bounded no-store status, and explicit distinction among installed, advertised, staged-and-verified, and unavailable states. Discovery must never apply a package automatically. The existing update transaction and `state_migrations|none` contract remain unchanged.

The generation/expiry checks address part of the rollback and freeze threat described by [The Update Framework](https://theupdateframework.io/specification/latest/). This small format is **not a TUF implementation** and does not provide TUF's delegated roles or threshold signatures. Key distribution, revocation, release publication, candidate activation, and source-matched disposable-host validation are still required before operational support.
