# Live cPanel smoke test

`tests/cpanel-live-smoke.py` checks the installed cPanel entry point on a disposable cPanel & WHM host. It uses WHM's temporary single-sign-on session, requires the page's displayed LiveAPI account to exactly match the selected SSO account, and repeats read-only requests with each identity query parameter (`user`, `username`, and `account`) set independently. By default, the spoof target is `root`; the authenticated identity must remain bound to the SSO account. It performs no Redis/Valkey operation.

On a host containing unrelated accounts, use the
[shared-host account-only plan](shared-host-scope.md) and select only verified
disposable fixtures. This script checks the displayed account identity; it
does not independently verify fixture ownership or installed-source hashes.

Run as root on a test host with exactly one cPanel account:

```sh
python3 tests/cpanel-live-smoke.py
```

On a multi-account test host, pass an explicit cPanel username:

```sh
python3 tests/cpanel-live-smoke.py --user example
```

To check one or more known, distinct cPanel accounts as query-spoof targets, repeat `--spoof-account`:

```sh
python3 tests/cpanel-live-smoke.py --user example --spoof-account another --spoof-account third
```

Each target is tested separately in each of the three identity parameters. Targets must be valid cPanel usernames and must differ from the authenticated account. This tests that query values cannot switch the authenticated identity; it does not by itself establish authorization or denial for another account's resources.

To also require that the authenticated page finds a cPanel-managed Redis or Valkey socket and reports its read-only health probe as reachable, add `--require-podman-cache`. This assertion also verifies that the first-run setup card is no longer shown once a reachable account-owned cache exists. It checks only the sanitized rendered status; it does not print account names, container identifiers, socket paths, or page content.

```sh
python3 tests/cpanel-live-smoke.py --user example --require-podman-cache
```

The check requires an installed ORM cPanel entry point, an active `orm-broker.service`, valid HTTPS for the temporary session URL, and WHM API access to `create_user_session`. It reads the session URL and account name only in memory and prints only a pass/fail result. The query-spoof probe is a read-only GET. The optional Podman assertion exercises the account page's existing read-only socket probe. cPanel expires unused temporary sessions; the smoke test does not save credentials, tokens, hostnames, account names, page content, or session URLs.

For a newly created, unconfigured disposable cPanel account with verified empty Podman inventory, run `python3 tests/cpanel-live-smoke.py --user USER --require-first-run-setup`. This mode GETs the backend-choice page and both fixed `orm_setup=native` and `orm_setup=podman` views. It requires the exact authenticated account identity on all three pages before reporting success. It prints only pass/fail status, does not retain response bodies or account details, and does not submit a mutation or run the displayed installation command. When an explicit `--spoof-account` is supplied, first-run mode also sends three read-only identity-query GETs to that verified fixture target; without the flag, first-run mode does not run query-spoof checks.

After installing one of the fixed packages using the account-scoped command displayed by the wizard, run the `--require-podman-cache` mode. It confirms that the account's new socket is reachable and that the first-run choice is suppressed, without submitting a lifecycle mutation.

The [2026-11-30 installed-package identity and query-spoof record](records/2026-11-30-cpanel-installed-identity-live.md) documents a passing read-only check against the installed RC18 cPanel entry point. It does not verify installed-file parity or cover wizard routes or supported ORM actions.

## cPanel and WHM session-token enforcement

`tests/cpanel-live-session-token-smoke.py` checks valid, missing, and mismatched cPanel session tokens on cPanel and WHM. It opens fresh SSO sessions and loads the source-matched plugin pages through their valid routes. It then submits only an unsupported no-op action with the same session cookies: the valid `cpsess` route must return the ORM page as a positive control, while a request without the path token and one with a different, syntactically valid ten-digit token must be rejected. The latter distinguishes platform validation of the actual session token from the plugin's format-only guard. This control shows that valid-token POSTs are accepted at the plugin route; it does not exercise a supported ORM action, service, policy, or Redis/Valkey data.

Run as root on a disposable cPanel & WHM host. Pass SHA-256 values for the installed entry points and guard, obtained from the exact source checkout being validated:

```sh
sha256sum packaging/cpanel/files/orm/index.live.php \
  packaging/whm/cgi/addon_open_redis_manager.php \
  src/Orm/Security/SessionRequestGuard.php

python3 tests/cpanel-live-session-token-smoke.py --cpanel-user TEST_ACCOUNT \
  --cpanel-page-sha256 CPANEL_PAGE_SHA256 \
  --whm-page-sha256 WHM_PAGE_SHA256 \
  --guard-sha256 GUARD_SHA256
```

The harness refuses to run when any installed file differs from the supplied source hashes. SSO URLs, cookies, account identity, and response bodies remain in memory; output is limited to sanitized route-acceptance and rejection statuses. A passing check is evidence for that host and installed source only; it does not establish valid-token behavior for any supported ORM action or a broader host matrix.

The [2026-11-30 live positive-control record](records/2026-11-30-cpanel-whm-valid-token-route-live.md) confirms valid-token acceptance and missing/mismatched-token rejection on one cPanel & WHM 138.0 build 29 host. It binds the three installed entry-point/guard files to source commit `694addc77a4d7b63c1f877847dced24208e03f3f`; it does not claim the entire installed package matches current main.

## Authenticated EA Podman lifecycle form

The opt-in lifecycle smoke exercises the cPanel page's actual SSO POST path for an existing account-owned EA Podman Redis/Valkey container. Run it as root on a disposable host, naming the account that owns the disposable cache:

```sh
python3 tests/cpanel-live-podman-lifecycle-smoke.py --user example --confirm-lifecycle
```

The check reads one container ID and its initial state from that account's authenticated page, runs only the fixed start/stop/restart actions, verifies the resulting page state after each request, and returns the container to its initial running/stopped state. It refuses ambiguous, unknown, or unhealthy selections. If the account has both Redis and Valkey, select one explicitly with `--backend redis` or `--backend valkey`; without a selector, a multi-container page is rejected. `--confirm-lifecycle` is required because the test stops the cache briefly. Output omits the account name, container ID, socket path, session URL, cookies, and page content. This check validates the cPanel HTTP/session path, not ORM-managed direct-service lifecycle or cross-account authorization.

For example, to target an account-owned EA Podman Valkey container:

```sh
python3 tests/cpanel-live-podman-lifecycle-smoke.py --user example --backend valkey --confirm-lifecycle
```

The source-matched Valkey page lifecycle passed on the owner-designated test system; see the [sanitized live record](records/2026-11-21-cpanel-ea-valkey-web-lifecycle.md).

## Live two-account Podman web authorization

`tests/cpanel-live-podman-web-isolation-smoke.py` checks that one account cannot stop another account's actual EA Podman Redis/Valkey container through the cPanel form. Each disposable account must own exactly one reachable container. The root-run harness reads each account's EA Podman inventory as that account, validates the socket owner and path, and confirms owner-context Redis PINGs. It then creates one authenticated SSO session at a time and submits the foreign-container `stop` as the first ORM-page request in that session. A pass requires HTTP 200, the source account identity and its own cache form in the response, the Podman section's explicit generic denial, no success message or foreign-container echo, and repeated owner-context PINGs for both containers. Redirects and ambiguous responses fail closed.

```sh
python3 tests/cpanel-live-podman-web-isolation-smoke.py \
  --account-a example-one --account-b example-two \
  --confirm-cross-account-probe
```

The probe does not provision accounts or containers. Use disposable accounts because an authorization regression could briefly stop the foreign container. If a submitted probe leaves either owner-context PING unreachable, recovery invokes only that account owner's fixed `ea-podman start` command for its previously verified container, then checks PING again. A failure before either POST sends no lifecycle request. Output suppresses account names, container IDs, socket paths, session URLs, cookies, command output, and page content. The two-direction Redis probe passed on one source-matched host; see the [sanitized live record](records/2026-11-21-cpanel-podman-web-isolation.md). Repeated same-session GET behavior remains anomalous and is not covered by this first-request authorization check. Offline assertions do not substitute for broader host and Valkey coverage.

## Live two-account broker isolation

`tests/cpanel-live-isolation-smoke.py` probes the installed broker directly as two distinct cPanel Unix users using `runuser`. Supply two accounts and identify which one already owns the disposable ORM-managed instance:

```sh
python3 tests/cpanel-live-isolation-smoke.py \
  --account-a example-one --account-b example-two --fixture-owner a
```

The check requires root, a running broker, safe cPanel account metadata, distinct non-root UIDs, and exactly one configured ORM instance across the two accounts. It compares each peer-credential identity with its own account, checks the instance status and backup-list response shapes, verifies the configured account sees its instance while the other reports `not_configured`, sends username-target fields that must be rejected by the fixed account-operation protocol, and confirms both non-root peers are denied the root-only reseller summary. It reads backup metadata only; it does not read Redis keys or backup contents, and it does not create accounts, instances, backups, services, or files. Rate-limited read probes wait briefly and retry up to two times. Output contains only a combined pass/fail result.

The selection of the fixture owner must be based on prior disposable-host inventory. If no ORM-managed instance is already available for one account while the second account is unconfigured, this test cannot prove resource separation and must not be reported as a passing isolation run. The unit checks in `tests/cpanel-live-isolation-smoke-checks.py` exercise the harness assertions without a cPanel host.

## Current evidence

On 2026-11-30, the current-source native Valkey AUTH/lifecycle smoke passed, followed by the two-account broker isolation check on one disposable AlmaLinux 10.3 / cPanel & WHM 138.0 build 29 system. The installed cPanel page, broker manager/client, session guard, and backend-policy store matched the checked-out source by SHA-256. The test accounts, stopped instance, account-scoped ORM data, temporary backend selector, and staging files were removed. See [`records/2026-11-30-cpanel-two-account-current-source.md`](records/2026-11-30-cpanel-two-account-current-source.md). This verifies the current broker boundary on one host; it does not cover cPanel web authorization against another account's EA Podman container or establish broader support.

## Live AUTH lifecycle

`tests/cpanel-live-auth-smoke.py` is a root-only live test for an explicitly named, fresh cPanel account. It verifies the installed page, broker manager/client, and session guard against supplied SHA-256 values, then checks that the account has no ORM instance or EA Podman cache. Run `--preflight-only` before any service changes. The WHM-selected native backend must be installed and selected before `--execute` can provision the test instance.

The execute mode provisions one empty native cache, rotates AUTH, PINGs with the generated password through the environment, verifies later page responses do not repeat it, waits for the broker's shared 60-second AUTH change throttle, disables AUTH, verifies the original config hash and empty keyspace, and waits for both the UI and systemd to confirm the service is stopped. It leaves the test account and its stopped ORM instance in place; it does not delete cPanel accounts or Redis data. See the [live AUTH record](records/2026-11-29-cpanel-auth-live.md).

Use `--help` for required options. The four hash arguments must describe the exact installed source files for the build being validated; do not copy the hashes from another host or release.

## Authenticated cPanel configuration round-trip

`tests/cpanel-live-config-smoke.py` verifies one valid-token configuration update and native lifecycle sequence on a fresh, explicitly selected cPanel account. Run its `--preflight-only` mode first; it verifies source hashes (including the installed backend-policy store), account state, the root-owned Redis/Valkey selector, and account exposure before opening a cPanel session. It rejects existing per-account ORM config/data paths and active or enabled instance/metrics systemd units; unknown systemd state fails closed. Pass `--expected-backend redis` or `--expected-backend valkey`; a selector mismatch is rejected before SSO or provisioning, and the provisioned instance is checked against the same expected backend. Simple exposure is rejected before provisioning because it hides the configuration form; Developer or Advanced exposure is required. The authenticated native setup route and selected native server/client binaries must be available.

The `--execute` mode provisions one empty native instance, changes only the allowlisted eviction policy, confirms the saved value and running service, verifies the keyspace is still empty, restores the complete original settings, and checks the original config-file hash. It then submits authenticated `stop`, `start`, and `stop` actions through the same cPanel route. After start, it polls the cPanel page and systemd, then verifies the backend, socket, configuration hash, settings, and empty keyspace remain unchanged. It leaves the test instance stopped. The harness never prints or stores cPanel identity, session material, response bodies, host details, or Redis data. It does not delete the disposable account or instance; remove and verify those after the run.

Current-source native Redis and native Valkey lifecycle runs passed on one AlmaLinux 10.3 / cPanel & WHM 138.0 build 29 host. The Valkey run matched the five installed page, broker, session-guard, and backend-selector files by SHA-256 before opening SSO. It explicitly selected native Valkey and verified the configuration round-trip, empty keyspace, authenticated stop/start/stop, unchanged backend/socket/configuration after restart, and final stopped service. Both runs used disposable accounts; the Valkey account, instance data, temporary selector policies, and staged harness were removed afterward. See the sanitized [Redis record](records/2026-11-30-cpanel-native-lifecycle-current-source.md) and [Valkey record](records/2026-11-30-cpanel-native-valkey-lifecycle-current-source.md). These are one-host checks, not a support matrix or full package-integrity result.

Configuration readback uses fresh authenticated GET requests after provisioning and after each configuration POST. The page obtains instance status separately from the mutation result, so the harness accepts an initial `starting` response and polls while the page reports `starting` or `stopping`, the settings form is still loading, or systemd has not reached `active`. Each GET receives only the remaining time in the 30-second poll deadline; failures use sanitized codes.

```sh
sha256sum packaging/cpanel/files/orm/index.live.php \
  src/Orm/Broker/InstanceManager.pm src/Orm/Cpanel/BrokerClient.php \
  src/Orm/Security/SessionRequestGuard.php src/Orm/Backend/BackendPolicyStore.php

python3 tests/cpanel-live-config-smoke.py --user TEST_ACCOUNT --expected-backend valkey \
  --cpanel-page-sha256 PAGE_SHA256 --broker-manager-sha256 MANAGER_SHA256 \
  --broker-client-sha256 CLIENT_SHA256 --guard-sha256 GUARD_SHA256 \
  --backend-policy-store-sha256 BACKEND_POLICY_SHA256 --preflight-only
```

After a successful preflight, replace `--preflight-only` with `--execute`. Passing adds valid-token evidence for the bounded cPanel configuration action and lifecycle of the explicitly selected native backend; it does not establish support across hosts or versions. Remove the test account and stopped instance through the normal test-host cleanup workflow after review.

On 2026-11-20, the current signed ORM `0.1.0-rc.3` package from merged source commit `87331b0` passed the live account identity, query-parameter spoof, and read-only Podman cache assertions. The package updater verified the v3 manifest, WHM registration, broker service state, and socket readiness; the authenticated cPanel entry point matched the signed package. The registered WHM AppConfig was preserved by design. See [`records/2026-11-20-rc3-source-matched-cpanel-smoke.md`](records/2026-11-20-rc3-source-matched-cpanel-smoke.md). This was an HTTP smoke, not an authenticated browser screenshot or visual review.

A live cPanel identity smoke passed on 2026-11-20 against the current entry point and identity classes. The test host was missing the current read-only `ApplicationDiscovery.php` dependency, so that exact file was installed before rerunning the smoke. The existing package manifest and several updater files do not match the current checkout, so this result is not a full install or upgrade validation. See [`records/2026-11-20-cpanel-identity-smoke-after-repair.md`](records/2026-11-20-cpanel-identity-smoke-after-repair.md).

On 2026-11-20, the merged smoke harness also passed exact SSO identity comparison and a read-only query-parameter spoof probe on the same single-account test host. The installed cPanel entry point was not byte-identical to the repository source, and this was not a two-account isolation test. See [`records/2026-11-20-cpanel-query-spoof-smoke.md`](records/2026-11-20-cpanel-query-spoof-smoke.md).

The expanded smoke harness separately tested `user`, `username`, and `account` with two distinct spoof targets on 2026-11-20. The installed page kept the SSO-selected identity for every request. This remains an identity-binding check, not resource-level authorization between two real accounts. See [`records/2026-11-20-cpanel-independent-query-spoof-smoke.md`](records/2026-11-20-cpanel-independent-query-spoof-smoke.md).

Earlier evidence from three private test runs on 2026-11-16 is recorded in [`records/2026-11-16-identity-smoke.md`](records/2026-11-16-identity-smoke.md). That run also observed a Redis container managed by cPanel's Podman integration, but it did not perform Redis/Valkey operations or establish the deployed repository revision.

On 2026-11-20, the opt-in Podman smoke passed on one account with an existing cPanel EA Podman Redis socket. The page's read-only RESP PING fallback reported the socket reachable when the cPanel internal PHP runtime lacked PhpRedis. The candidate PHP files were backed up and restored around this check; no cache keys or values were read. See [`records/2026-11-20-cpanel-podman-live-smoke.md`](records/2026-11-20-cpanel-podman-live-smoke.md).

On 2026-11-17, the repository owner supplied a separate PHP 8.5 CLI/PhpRedis smoke result: the test account connected to its EA Podman Redis Unix socket and `PING` returned `1`. The provenance and exact scope are recorded in [`records/2026-11-17-ea-podman-phpredis-smoke.md`](records/2026-11-17-ea-podman-phpredis-smoke.md). This is a user-supplied result, not a run of the repository smoke harness.

The live two-account broker isolation check passed once on 2026-11-20 on the designated disposable cPanel system; see [`records/2026-11-20-cpanel-two-account-isolation.md`](records/2026-11-20-cpanel-two-account-isolation.md). This single run does not verify fresh installation, the full lifecycle controls, metrics, configuration, restore, migration, recovery, uninstall, reseller ACL behavior, or a supported production matrix. Those remain release gates.

`tests/whm-acl.php` exercises the fail-closed reseller ACL parser with exact-match, missing-`all`, unrelated reseller, malformed record, CRLF, and oversized-input cases. It also checks that privileged WHM controls require a root identity and a valid request guard. This is local policy/parser coverage; it does not establish how a live reseller login is authorized by WHM. Live reseller-ACL behavior remains unverified. Two-account resource isolation has one passing disposable-host run, recorded above.

Other narrowly scoped live test results are recorded separately: the [managed-v1 package upgrade](records/2026-11-20-managed-v1-upgrade.md) passed on one cPanel test system, and the [Jupiter icon registration refresh](records/2026-11-20-cpanel-icon-registration.md) records the accepted flattened-path icon package and sprite regeneration. These checks do not establish host support.

## Authenticated cPanel page visual review

The authenticated Jupiter browser view opened ORM from the cPanel Tools launcher and rendered the cache-instance status, setup preflight, and application-discovery guidance. The sanitized [live page capture](../../screenshots/validation/cpanel-user-preflight-live.png) excludes the browser URL/session path and account/server details; the full temporary capture was deleted. No discovery scan, lifecycle action, or configuration change was performed. See the [visual review record](records/2026-11-21-cpanel-user-page-visual.md). The installed source revision was not established, so this is page-render evidence only.

See the [host compatibility and validation matrix](compatibility-matrix.md) for the remaining scenarios and candidate host combinations, and use the [validation record template](record-template.md) to capture future runs without recording private host or account details.

The test uses cPanel's documented [`create_user_session` single-sign-on flow](https://api.docs.cpanel.net/guides/guide-to-api-authentication/guide-to-api-authentication-single-sign-on).

## WHM security report engine smoke

`tests/whm-live-security-report-engine.php` runs as root with cPanel's PHP CLI on a disposable cPanel & WHM host. It requests the broker's bounded fleet summary, reads normalized ORM journal events, and builds the report in memory. It prints only pass/fail and whether the report is partial. It does not submit the WHM form, write an audit event, consume the one-minute report rate limit, change policy, or read Redis keys.

```sh
/usr/local/cpanel/3rdparty/bin/php tests/whm-live-security-report-engine.php
```

On 2026-11-20, the source-matched rc.3 installation passed the broker, report builder, report-only mode, and audit-source-read checks. The generated report was partial. See [`records/2026-11-20-whm-security-report-engine.md`](records/2026-11-20-whm-security-report-engine.md).

Run `tests/whm-live-security-report-form.php --check-source-match` first to perform the read-only source gate without opening SSO or changing report state. The authenticated form path can be exercised separately with `tests/whm-live-security-report-form.php --confirm-report-write` from the exact source checkout being validated. Before creating an SSO session, the harness compares the installed WHM report entrypoint, its loaded ORM classes, the broker modules, the sampling workers, their systemd units, the release version, and the install map against that checkout. It fails closed on any missing or changed file. When the harness is copied outside the checkout, set `ORM_EXPECTED_SOURCE_ROOT` to the checkout directory. After the source gate passes, this root-only smoke obtains a short-lived WHM SSO session through `whmapi1`, pins HTTPS requests to the local WHM listener, verifies that the root-only form renders, submits a read-only fleet-summary control request, submits the report POST, and checks for its new metadata-only audit event. It intentionally consumes the one-minute report throttle and writes one audit event; it does not change policy, backend selection, Redis/Valkey data, or report thresholds. Its output is limited to sanitized pass/fail diagnostics.

The source gate verifies files on disk; it cannot establish which Perl module versions an already running broker loaded. After a controlled installation or update, verify that systemd has loaded the intended unit and restart the broker through the maintenance procedure before claiming current-source live evidence. Verify broker and socket health, rerun the source gate, and distinguish existing sampler snapshots from measurements produced after the update. A copied form harness must also match the selected checkout. The Podman counter harness runs the form harness directly from that checkout.

On 2026-11-30, the read-only engine and authenticated form smokes passed again after all eight report-path components matched the repository source by SHA-256. The report remained partial and report-only; the form verified its metadata-only success audit event. Both temporary harness copies were removed and their absence verified. See [`records/2026-11-30-whm-security-report-current-source.md`](records/2026-11-30-whm-security-report-current-source.md).

## WHM fixed-diagnostics form smoke

`tests/whm-live-diagnostics-form.php --username=ACCOUNT --confirm-live-reads` exercises eight fixed read-only probes through an authenticated root WHM SSO session, including per-command call and CPU-time counters without command arguments. Use only a disposable ORM-managed Redis account with a running instance. The harness checks the visible root controls, normalized result fields, one success audit record per class, a rapid repeat rejected and audited by the five-second per-account throttle, and an unsupported `flushall` class rejected by the WHM client before it reaches the broker. It waits between classes and does not change configuration or lifecycle state. It sends sixteen read-only diagnostic requests plus one unsupported-class rejection, and prints no account name, host, response body, or diagnostic value.

The host must already have a disposable instance selected for the test. The command is an explicit gate because it sends sixteen authenticated read-only requests and creates success/throttle audit events. Preserve the existing cPanel EA Podman container; remove any temporary ORM direct instance after evidence capture. Passing this single host smoke does not establish production support.

To exercise only the read-only fleet-summary POST without generating a security report or writing an audit event, use `tests/whm-live-security-report-form.php --fleet-summary-only`. The harness waits briefly after the page GET because that request consumes the broker's per-peer `fleet.list` rate slot; this avoids submitting the form against the same one-second rate window. The report-write mode also waits between its summary and report requests because both request the broker's one-per-second `fleet.summary` operation.

To validate the WHM policy-update route and its session-token boundary while preserving effective settings, use `tests/whm-live-security-report-form.php --confirm-policy-roundtrip` on a disposable host. Run it from the reviewed checkout root (or set `ORM_EXPECTED_SOURCE_ROOT`) and set the six expected hashes for the exact source under test:

```sh
export ORM_EXPECTED_WHM_PAGE_SHA256="$(sha256sum packaging/whm/cgi/addon_open_redis_manager.php | awk '{print $1}')"
export ORM_EXPECTED_SESSION_GUARD_SHA256="$(sha256sum src/Orm/Security/SessionRequestGuard.php | awk '{print $1}')"
export ORM_EXPECTED_WHM_ACL_SHA256="$(sha256sum src/Orm/Security/WhmAcl.php | awk '{print $1}')"
export ORM_EXPECTED_REPORT_POLICY_STORE_SHA256="$(sha256sum src/Orm/Security/WhmSecurityReportPolicyStore.php | awk '{print $1}')"
export ORM_EXPECTED_AUDIT_EVENT_WRITER_SHA256="$(sha256sum src/Orm/Security/WhmAuditEventWriter.php | awk '{print $1}')"
export ORM_EXPECTED_WHM_AUDIT_LOG_SHA256="$(sha256sum src/Orm/Security/WhmAuditLog.php | awk '{print $1}')"
```

The harness compares those hashes with installed files before it creates an SSO session or submits a POST; a mismatch exits without running the probe. Requests are pinned to loopback with proxy environment settings disabled.

After the source gate passes, the harness snapshots the report-policy file and submits `security.policy.update` with unchanged current thresholds through routes with the token missing and mismatched. It confirms both requests are rejected, verifies the thresholds and policy file remain unchanged, and checks that neither denied request wrote a policy audit event. These checks fail closed if journal coverage is partial or unavailable. It then submits the same values through the valid SSO route, verifies the single successful metadata audit event, and restores the exact original policy-file state. This does not alter effective report severity, enforce policy, or change backend selection or Redis/Valkey services.

Run the probe only on a disposable host during a quiet maintenance window with no concurrent WHM policy edits. Normal exceptions attempt to restore the original file and report any failure. A forced process termination or host outage can bypass cleanup; effective thresholds remain at the original values, but the policy file may be created or rewritten in canonical form and the private temporary SSO-cookie directory may remain. Inspect those before rerunning. Do not run this probe on a production host.

The source-matched live run on cPanel & WHM 138.0 build 29 passed on 2026-11-29. See [`records/2026-11-29-whm-policy-token-current-source-live.md`](records/2026-11-29-whm-policy-token-current-source-live.md) for the hashes, sanitized scenario results, and limits.

Use `--fleet-summary-fast` to omit the wait intentionally. This exercises a rapid read-only POST while the per-peer fleet inventory may be rate-limited and asserts that the summary and report form still render. `--confirm-report-fast` runs the same rapid sequence through report generation; it consumes the report throttle and writes a metadata-only audit event.

The initial immediate POST smoke raced the broker's per-peer `fleet.list` rate limit. The report result was generated, but the UI only rendered its controls and results inside the fleet-inventory success branch. After moving the fleet-summary and security-report sections outside that branch, the live fast fleet-summary and report POST smokes both passed; the report audit event was verified. See [`records/2026-11-20-whm-security-report-form.md`](records/2026-11-20-whm-security-report-form.md). The live smoke is HTTP-based and does not replace a browser visual review or the broader host matrix.
