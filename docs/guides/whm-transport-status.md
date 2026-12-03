# WHM direct-instance transport and AUTH status

Root WHM can inspect one ORM-managed direct Redis or Valkey instance from **Direct-instance transport and AUTH status**. Enter its cPanel account name and select **Inspect transport**. The result is a short-lived observation, not a continuous monitor. It never changes Redis/Valkey, systemd, CSF, or host firewall rules.

## What the status proves

The saved-configuration column comes from a verified ORM manifest and canonical, root-owned configuration, rechecked before a result is returned. It records that ORM requested an account-private Unix socket with mode `0700`, disabled the **plaintext** Redis/Valkey TCP port with `port 0`, and whether the validated `requirepass` directive is present. This column does not prove that the running process or socket inode still matches those settings. A removed instance, invalid replacement, or changed manifest/configuration during inspection yields an error rather than an old saved-configuration claim.

For a running service, the broker first checks the socket inode type, account UID/GID, and `0700` mode. Only a matching socket is queried. It makes two bounded, authenticated, read-only `CONFIG GET` calls for `port` and `unixsocket`, then sends one unauthenticated `PING`. A `PONG` means that probe did not require AUTH; `NOAUTH` means it did. The broker reads the saved secret internally for its existing authenticated CLI call, but the result contains only fixed status enums. It returns no credential, socket path, TCP port number, raw reply, command output, or host identifier. The WHM page names the selected account for root's context, sends a private no-store response, and discards results older than 60 seconds.

The live plaintext-port result means the **endpoint reached through the verified account socket reports `port 0`** or a nonzero port. `tls-port` is not probed, so TLS exposure is always unknown here. The result is not a kernel listener inventory, network reachability test, proof of the peer process identity, or scan of other processes. The live socket result is called *responding* only when the reported socket path matches the verified manifest, the inode is a socket owned by the account with mode `0700`, and the unauthenticated PING has a recognized reply. Files can change after sampling; use the timestamp and recheck before taking action.

## Unknown, unexpected, and other backends

Stopped, failed, or transitioning services have unknown live plaintext-port state and AUTH. Missing or malformed `CONFIG GET` output, failed CLI/PING probes, a missing socket, and older broker responses also remain unknown. A different runtime socket path, unsafe socket type/owner/mode, or nonzero runtime plaintext TCP port is **unexpected** and calls for administrator investigation; ORM does not repair it from this panel. A mismatch between saved and live AUTH is flagged, without displaying the secret. An unknown result never counts as a pass.

This status covers only ORM-managed direct instances. EA Podman Redis/Valkey containers and unmanaged caches have different lifecycle and transport ownership; the panel explicitly marks their transport and AUTH as **not assessed**. The fleet summary can show separate EA Podman discovery and metrics coverage when a fresh verified snapshot exists, which is not an exposure assessment.

The panel cannot recommend a CSF or host firewall change from the plaintext `port 0` result because TLS and other listeners are unassessed. Host firewall policy remains the server administrator's responsibility. The panel neither opens ports nor proposes a generic firewall rule.

The root-only broker request resolves trusted cPanel account metadata, validates the instance manifest, uses a fixed operation, and is limited to one inspection per account every five seconds. Source-level broker, protocol, PHP response-contract, authorization, age, redaction, and render tests cover expected and unknown cases. The [synthetic WHM preview](../../screenshots/whm-transport-status.png) uses `ormfixture` and is not an authenticated host capture. Installed-package behavior and sanitized disposable-host evidence remain release validation work.
