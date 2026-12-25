# Provider policy and reseller quotas

ORM keeps provider policy in `/etc/orm-provider-policy.json`, a root-owned mode `0600` file. The WHM controls are root-only. Invalid or unsafe policy files fail closed; WHM does not replace them with defaults. Changes are written atomically and recorded as fixed `orm-whm` authpriv audit events without account names, package names, logo data, support URLs, or quota values.

## Policy modes

- **Report-only** is the default for new policy files. Violations are logged and operations continue without a cPanel warning.
- **Warn** allows the operation and returns fixed warning codes that cPanel turns into generic user-facing notices. No reseller name, quota value, package name or provider setting is returned.
- **Enforce** blocks new provisions that violate package or reseller rules and blocks memory/client configuration increases above package ceilings.

Version-one through version-five policy files are migrated in memory to version six. The migration adds compatibility ceilings of 100 clients and 16 databases where needed, preserving prior behavior, and adds `auto_provision: false` to every existing package rule. A version-one report-only setting maps to **Warn** so existing installations keep their previous user-facing warning behavior; enforcement, exposure, package, reseller, branding, and instance defaults are preserved. Saving in WHM writes the normalized version-six form. Invalid policy files fail closed in both PHP and the root-owned broker reader.

## Defaults for new instances

Root WHM can set a global memory default (8–64 MiB), an allowlisted eviction policy, a database count (1–16), and hourly metrics-history retention (7–90 days). The default package rule sets eligibility, memory and snapshot-retention ceilings, a maximum client count (10–100), and a maximum database count (1–16); package-specific rules can replace those limits. New instances cap their generated client setting and database count at the effective package ceilings. Each new ORM-managed instance records its effective snapshot retention, database count, and history-retention value in its root-owned manifest and renders them into its generated Redis/Valkey configuration or metrics collector. Memory defaults are limited by the chosen workload preset and the effective package memory ceiling.

Changing these defaults affects future provisioning only. It does not rewrite existing Redis configuration, manifests, snapshots, or metrics history. Existing instances keep their recorded snapshot retention, database count, and history retention. Package eligibility and memory/client ceilings govern provisioning and later applicable configuration changes. When an administrator lowers a package's client ceiling below an existing instance value, an unchanged or reduced value remains allowed; increasing it is subject to the selected policy mode. Legacy manifests keep their 16-database, three-snapshot maximum, and 30-day history behavior.

## Package rules

Package identity comes from the trusted cPanel account record. Accounts without a package-specific rule use the default rule. Each package rule controls whether new ORM instances may be created, whether a new cPanel account in that package receives a Generic ORM-managed cache automatically, the maximum memory setting (8–64 MiB), snapshot retention (two or three snapshots), client count (10–100), and database count (1–16). Automatic provisioning is unchecked by default and applies only to new accounts whose exact package rule is opted in. The non-blocking account-create hook passes only the validated account name; the root broker resolves the package from trusted cPanel account metadata and rechecks backend selection, package policy, and reseller quotas. Existing instances are left alone. Hook failure never blocks account creation, and the hook does not provision EA Podman containers. The two-snapshot minimum lets a selected restore point and its safety snapshot coexist during recovery. Package memory enforcement applies during provisioning and later configuration requests; client caps bound new instances and govern later increases. Database caps bound the database count generated for new instances. Package enablement gates new provisioning.

The installer verifies that the account-create hook is the expected `Whostmgr::Accounts::Create` post script with privilege escalation disabled, the fixed `--run` action, no check descriptor, and no blocking flag other than an explicit `0`. A missing or ambiguous descriptor, duplicate registration, or unexpected value stops registration changes for administrator review. The descriptor was checked against one cPanel 138.0 test host; different cPanel versions need validation before they can be assumed to report the same fields.

If the create hook cannot confirm delivery to the broker, it attempts to record an `auto_provision` event in the WHM audit log with result `unknown` and state `delivery_unconfirmed`. The event contains no account name, domain, event payload or raw error. The broker may have processed the request before the response was lost. The hook also attempts to retain a root-private pending record before dispatch. Follow [pending hook recovery](account-removal-cleanup.md#pending-hook-recovery) to review it; do not blindly replay a queued creation request because an account name or UID may have been reused. Storage and journal writes can fail, so neither mechanism guarantees delivery or provisioning.

A recognizable broker response that lacks a confirmed broker audit produces `audit_unconfirmed`; an ambiguous response produces `outcome_unconfirmed`. A fixed rate-limit or authorization rejection produces `broker_rejected` with result `failure`. These account-free events are advisory and cannot identify the account or guarantee a journal record. A missing or malformed audit writer produces a fixed stderr warning while the post hook still exits successfully.

## Reseller quotas

Reseller identity comes from the trusted cPanel account `OWNER` value. Root WHM can set a maximum configured instance count and aggregate configured memory in MiB for each OWNER. A value of `0` means unlimited. Quotas gate new provisioning only; already configured accounts remain grandfathered. Configured instances count whether their service is running or stopped. The broker serializes quota check and provisioning with a private root-owned lock so concurrent requests cannot both consume the same remaining capacity.

The WHM summary contains only the OWNER name, configured instance count, active instance count, total configured memory, and quota ceilings. It reads instance details from root-owned managed-instance manifests and resolves ownership from the trusted cPanel account records. If any relevant inventory entry cannot be verified, the summary fails closed and shows unavailable rather than partial usage. cPanel receives only a fixed warning or denial, never reseller inventory or quota values.

## cPanel exposure

The root administrator can select one global exposure level. Exposure changes which page sections are rendered and does not change authorization or broker operations. A failed or invalid exposure response falls back to Simple.

| Tier | Visible cPanel features |
|---|---|
| Simple | Basic status and setup, start/stop lifecycle, endpoint details, and the PhpRedis connection helper |
| Developer | Simple plus workload presets, live and historical metrics, bounded configuration, all application helpers, and diagnostics |
| Advanced | Developer plus snapshot creation, download, and restore |

## CLI and raw socket access

ORM does not expose an account terminal or provide a user CLI entitlement. Direct Redis/Valkey client access is governed by the account's operating-system identity and its private Unix socket. The ORM service runs as the cPanel account, and the generated server configuration gives the socket owner-only access (`unixsocketperm 700`). An application process and a client tool running as that same account can use the same socket, so ORM cannot disable client access without also breaking application connectivity. cPanel exposure only hides ORM page controls; package and reseller policy does not grant or revoke raw socket access for existing accounts.

The Redis/Valkey command console in WHM is a separate root-only broker operation. It runs Redis protocol commands against ORM-managed instances, not operating-system commands, and can expose, change, or delete cache data. It does not target cPanel EA Podman containers. Those sockets remain under cPanel ownership; ORM offers fixed lifecycle controls and does not change their client-access policy. ORM deliberately provides no global or package-level user CLI switch because it cannot distinguish an account's application process from a client tool at this boundary.

## Provider branding

Root WHM can set the cPanel product name, upload a logo, add an HTTPS support URL, choose a one-click color preset, edit four honestly labelled colors, and show or hide the product/support footer. Presets are color palettes only; a provider's product name, logo, and support URL remain their own. The WHM editor includes a live cPanel-style preview. The settings are mirrored through the account-scoped broker operation; cPanel receives display data only and no package limits, reseller usage, or provider policy values.

The four roles are primary action, link, panel background, and text. ORM, UnderHost-inspired, Redis-inspired, and Valkey-inspired palettes change those color values without replacing provider identity or logo artwork; choosing a color manually switches the selection to Custom. These are original suggested palettes, not official third-party branding assets. Foreground colors must provide at least 4.5:1 contrast against the selected panel background, and the primary action color must also contrast against white button text. Logos must be valid PNG files no larger than 32 KiB, between 16×16 and 512×256 pixels. SVG, JPEG, and other active or unsupported image formats are rejected. Product names use a bounded plain-text character set and are HTML-escaped. Support links must use HTTPS and cannot contain credentials, queries, or fragments. Invalid inputs leave the existing branding unchanged. The root-owned policy file stores the bounded base64 PNG; the broker validates it again before sending it to cPanel.

The mapping is ORM's product choice; the reference site names these tiers but does not specify exact section boundaries. Existing session, account, CSRF, and broker checks continue to apply. Hiding a section is not a new access-control boundary.

## Configure in WHM

Open **WHM → Open Redis Manager → Provider policy and new instance defaults**. Root can edit global defaults for newly created instances, the default package rule, package-specific rules, policy mode, cPanel exposure, reseller quotas, and provider branding. Quota fields accept zero as unlimited. Names must match the trusted cPanel `OWNER` value exactly.

See the [WHM policy and reseller preview](../../screenshots/whm-package-policy.png) and the [cPanel exposure tiers preview](../../screenshots/cpanel-exposure-tiers.png). Both use synthetic names and values; they are not connected to a live WHM server.

## Validation status

Schema migration, atomic root-owned storage, global-default bounds, fail-closed Perl/PHP policy validation, per-instance default snapshots, history pruning, branding input validation, contrast checks, PNG bounds, package enforcement, reseller quota checks, stopped-instance accounting, quota serialization, root-only reseller summaries, and exposure allowlisting are covered by automated tests and repository CI. Live validation on supported disposable cPanel/WHM hosts remains a release gate; see [the validation guide](../validation/cpanel-smoke.md).
