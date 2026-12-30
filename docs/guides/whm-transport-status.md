# WHM direct-instance transport and AUTH status

Root WHM can inspect one ORM-managed direct Redis or Valkey instance from **Direct-instance transport and AUTH status**. Enter its cPanel account name and select **Inspect transport**. The result is a short-lived observation, not a continuous monitor. It never changes Redis/Valkey, systemd, CSF, or host firewall rules.

## Reading the result

The saved column describes ORM’s verified configuration. ORM requests a private Unix socket with mode `0700`, sets `port 0` for plaintext TCP, omits `tls-port`, and reports whether `requirepass` is present. The observation column shows what the endpoint reported at the displayed UTC time. WHM rejects samples older than a minute when loading the result. Inspect again before acting on a tab left open.

| Observation | Interpretation | What to check |
| --- | --- | --- |
| Both ports report zero | The socket endpoint reported zero for both TCP settings. | Check other listeners and firewall policy separately before changing rules. |
| Either port is nonzero | ORM found an unexpected setting, even if the other port is zero. | Verify the service identity, listeners, and access policy. A nonzero setting alone does not establish external reachability. |
| Unknown | The service may be stopped, restarting, missing a socket, or unable to report a setting. Older brokers lack TLS observations. | Verify the running service and inspect again. Treat each missing value independently. |
| Unexpected socket or AUTH | The socket metadata, runtime path, or response to the unauthenticated probe conflicts with the expected settings. | Compare the affected service and account settings before a restart. ORM performs no repair here. |

## How ORM checks the instance

The broker checks the account, manifest and root-owned configuration before and after the probes. If their identity or saved configuration changes, the inspection fails. The broker withholds live results if the service stops, its systemd invocation changes or cannot be verified, or the verified socket disappears or changes identity during the check.

For a running service, ORM verifies the account socket’s type, owner, group, and mode before connecting. It requests `port`, `tls-port`, and `unixsocket` separately with bounded, read-only `CONFIG GET` calls. It uses the saved secret internally when configured. An absent, unsupported, denied, or malformed setting is **unknown**. A separate unauthenticated `PING` distinguishes an accepted request (`PONG`) from one that requires AUTH (`NOAUTH`). WHM displays *Responding* only when the runtime path matches and the probe has a recognized reply.

The broker returns fixed status values and a timestamp. It withholds paths, nonzero port numbers, secrets, raw replies and host identifiers. The endpoint can report its own configuration. These observations cannot establish the peer process identity or inventory every listener on the host.

## Coverage

This status covers only ORM-managed direct instances. EA Podman Redis/Valkey containers and unmanaged caches have different lifecycle and transport ownership; the panel explicitly marks their transport and AUTH as **not assessed**. The fleet summary can show separate EA Podman discovery and metrics coverage when a fresh verified snapshot exists, which is not an exposure assessment.

The administrator owns CSF and host firewall policy. ORM runs this check over the account socket without opening ports or adding firewall rules.

The root-only broker request resolves trusted cPanel account metadata, validates the instance manifest, uses a fixed operation, and is limited to one inspection per account every five seconds. Source-level broker, protocol, PHP response-contract, authorization, age, redaction, and render tests cover expected and unknown cases. The [synthetic WHM preview](../../screenshots/whm-transport-status.png) uses `ormfixture` and is not an authenticated host capture. Installed-package behavior and sanitized disposable-host evidence remain release validation work.
