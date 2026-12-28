#!/usr/bin/env python3
"""Offline assertions for the source-matched WHM policy/CSRF live smoke."""

from pathlib import Path

script = Path(__file__).with_name("whm-live-security-report-form.php").read_text(encoding="utf-8")
counter_window = Path(__file__).with_name("whm-live-podman-counter-window.php").read_text(encoding="utf-8")
install_map = {}
for line in (Path(__file__).parents[1] / "packaging" / "release-install-map.txt").read_text(encoding="utf-8").splitlines():
    fields = line.split("|")
    if len(fields) == 4:
        install_map[fields[0]] = (fields[1], fields[2])
broker_sources = {
    path.relative_to(Path(__file__).parents[1]).as_posix()
    for path in (Path(__file__).parents[1] / "src" / "Orm" / "Broker").glob("*.pm")
}
broker_map_sources = {
    source for source, _ in install_map.values() if source.startswith("src/Orm/Broker/")
}
checks = {
    "requires exact installed report-path source matches before report or policy mutation": (
        "if ($checkSourceMatch || $confirmReportWrite || $confirmPolicyRoundtrip)" in script
        and "ORM_EXPECTED_SOURCE_ROOT" in script
        and "packaging/release-install-map.txt" in script
        and "ormReportBrokerSourceMap($sourceRoot)" in script
        and "hash_file('sha256', $path)" in script
        and "hash_equals($sourceHash, $installedHash)" in script
        and "Live WHM mutation smoke requires exact installed/source matches" in script
    ),
    "source gate paths follow the release install map": all(
        install_map.get(key) == (source, target)
        for key, source, target in (
            ("release_version", "VERSION", "/usr/local/cpanel/3rdparty/orm/VERSION"),
            ("release_install_map", "packaging/release-install-map.txt",
             "/usr/local/cpanel/3rdparty/orm/packaging/release-install-map.txt"),
            ("whm_cgi", "packaging/whm/cgi/addon_open_redis_manager.php",
             "/usr/local/cpanel/whostmgr/docroot/cgi/addon_open_redis_manager.php"),
            ("backend_discovery", "src/Orm/Backend/BackendDiscovery.php",
             "/usr/local/cpanel/3rdparty/orm/src/Orm/Backend/BackendDiscovery.php"),
            ("backend_policy_store", "src/Orm/Backend/BackendPolicyStore.php",
             "/usr/local/cpanel/3rdparty/orm/src/Orm/Backend/BackendPolicyStore.php"),
            ("provider_policy_store", "src/Orm/Backend/ProviderPolicyStore.php",
             "/usr/local/cpanel/3rdparty/orm/src/Orm/Backend/ProviderPolicyStore.php"),
            ("broker_client", "src/Orm/Cpanel/BrokerClient.php",
             "/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/BrokerClient.php"),
            ("session_request_guard", "src/Orm/Security/SessionRequestGuard.php",
             "/usr/local/cpanel/3rdparty/orm/src/Orm/Security/SessionRequestGuard.php"),
            ("whm_acl", "src/Orm/Security/WhmAcl.php",
             "/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmAcl.php"),
            ("whm_audit_event_writer", "src/Orm/Security/WhmAuditEventWriter.php",
             "/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmAuditEventWriter.php"),
            ("whm_audit_log", "src/Orm/Security/WhmAuditLog.php",
             "/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmAuditLog.php"),
            ("whm_security_report", "src/Orm/Security/WhmSecurityReport.php",
             "/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmSecurityReport.php"),
            ("whm_security_report_policy", "src/Orm/Security/WhmSecurityReportPolicyStore.php",
             "/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmSecurityReportPolicyStore.php"),
            ("release_apply_ui", "src/Orm/Update/ReleaseApplyJob.php",
             "/usr/local/cpanel/3rdparty/orm/src/Orm/Update/ReleaseApplyJob.php"),
            ("release_preview_ui", "src/Orm/Update/ReleasePreview.php",
             "/usr/local/cpanel/3rdparty/orm/src/Orm/Update/ReleasePreview.php"),
            ("release_signed_index", "src/Orm/Update/SignedReleaseIndex.php",
             "/usr/local/cpanel/3rdparty/orm/src/Orm/Update/SignedReleaseIndex.php"),
            ("broker_bin", "bin/orm-broker.pl", "/usr/local/cpanel/3rdparty/orm/bin/orm-broker.pl"),
            ("metrics_collector", "bin/orm-metrics-collect.pl",
             "/usr/local/cpanel/3rdparty/orm/bin/orm-metrics-collect.pl"),
            ("podman_metrics_collector", "bin/orm-podman-metrics-collect.pl",
             "/usr/local/cpanel/3rdparty/orm/bin/orm-podman-metrics-collect.pl"),
            ("broker_unit", "packaging/systemd/orm-broker.service",
             "/etc/systemd/system/orm-broker.service"),
            ("metrics_service", "packaging/systemd/orm-metrics-collect@.service",
             "/etc/systemd/system/orm-metrics-collect@.service"),
            ("metrics_timer", "packaging/systemd/orm-metrics-collect@.timer",
             "/etc/systemd/system/orm-metrics-collect@.timer"),
            ("podman_metrics_service", "packaging/systemd/orm-podman-metrics.service",
             "/etc/systemd/system/orm-podman-metrics.service"),
            ("podman_metrics_timer", "packaging/systemd/orm-podman-metrics.timer",
             "/etc/systemd/system/orm-podman-metrics.timer"),
        )
    ) and broker_sources == broker_map_sources and all(
        (source, "/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/" + source.rsplit("/", 1)[-1])
        in install_map.values()
        for source in broker_sources
    ),
    "Podman counter smoke source-checks before creating temporary state": (
        "[PHP_BINARY, $formHarness, '--check-source-match']" in counter_window
        and counter_window.index("'--check-source-match'") < counter_window.index("$accountRoot = sys_get_temp_dir()")
        and counter_window.index("'--check-source-match'") < counter_window.index("mkdir(ORM_SAMPLER_STATE")
        and "The installed report path does not match the reviewed ORM source checkout." in counter_window
    ),
    "requires exact installed entrypoint and policy/authorization/audit source hashes before the policy POST": all(
        name in script for name in (
            "ORM_EXPECTED_WHM_PAGE_SHA256",
            "ORM_EXPECTED_SESSION_GUARD_SHA256",
            "ORM_EXPECTED_WHM_ACL_SHA256",
            "ORM_EXPECTED_REPORT_POLICY_STORE_SHA256",
            "ORM_EXPECTED_AUDIT_EVENT_WRITER_SHA256",
            "ORM_EXPECTED_WHM_AUDIT_LOG_SHA256",
        )
    )
    and "hash_file('sha256', $sourceFile)" in script
    and "hash_equals($expectedHash, $actualHash)" in script,
    "pins loopback requests outside all configured HTTP proxies": (
        "CURLOPT_PROXY => ''" in script and "CURLOPT_NOPROXY => '*'" in script
    ),
    "posts the supported policy action with unchanged baseline values to invalid-token and valid-token routes": (
        "'orm_action' => 'security.policy.update'" in script
        and "'/cgi/addon_open_redis_manager.php'" in script
        and "$mismatchedPath" in script
        and "$policyForm" in script
        and "$validUpdate = $submitThresholds($host, $reportPath, $cookieFile, $policyBaseline)" in script
    ),
    "accepts only an explicit HTTP or body token denial": (
        "in_array($response['code'], [401, 403], true)" in script
        and "invalid security token" in script
        and "msg_code:[invalid_token]" in script
        and "str_contains($location, 'login')" not in script
    ),
    "fails closed when policy audit journal coverage is partial or unavailable": (
        "($audit['partial'] ?? true) !== false" in script
        and "($audit['records_truncated'] ?? true) !== false" in script
        and "array_column($sources, 'identifier') !== ['orm-broker', 'orm-whm']" in script
        and "($source['status'] ?? null) !== 'complete'" in script
    ),
    "verifies denied requests preserve baseline thresholds, policy file, and all policy audit events": (
        "$result['csrf_missing_token_denied']" in script
        and "$result['csrf_mismatched_token_denied']" in script
        and "$readThresholds($afterInvalidTokens['body']) === $policyBaseline" in script
        and "$result['csrf_audit_unchanged']" in script
        and "$result['csrf_policy_file_unchanged']" in script
    ),
    "verifies the valid update audit event and restores the exact policy file state": (
        "$policyRestoreNeeded = true" in script
        and "$policyRestoreNeeded = !$result['policy_storage_restored']" in script
        and "$result['policy_audit_written']" in script
        and "$result['policy_storage_restored']" in script
        and "The exact original report policy file state could not be restored safely" in script
    ),
    "reports only sanitized live-smoke outcomes": (
        "supported threshold action was not safely denied" in script
        and "the exact original policy file state was restored" in script
        and "fwrite(STDOUT, $response['body'])" not in script
    ),
    "requires authenticated Valkey evidence to include the anonymous Redis/Valkey attribution split": (
        "&& str_contains($reportBody, '0 Redis and 1 Valkey')" in script
    ),
}

hash_gate_start = script.index("if ($confirmPolicyRoundtrip) {")
hash_gate_end = script.index("\n}\n\nrequire_once ORM_INSTALL_ROOT", hash_gate_start)
hash_gate = script[hash_gate_start:hash_gate_end]
checks["executes source hash checks before requesting the WHM SSO session"] = (
    "hash_equals($expectedHash, $actualHash)" in hash_gate
    and "exit(2);" in hash_gate
    and hash_gate_end < script.index("'create_user_session'")
)

mutation_gate_start = script.index("if ($checkSourceMatch || $confirmReportWrite || $confirmPolicyRoundtrip) {")
mutation_gate_end = script.index("\n}\n\nif ($confirmPolicyRoundtrip)", mutation_gate_start)
mutation_gate = script[mutation_gate_start:mutation_gate_end]
checks["checks the installed report path before SSO and before loading installed report code"] = (
    "hash_equals($sourceHash, $installedHash)" in mutation_gate
    and mutation_gate_end < script.index("'create_user_session'")
    and mutation_gate_end < script.index("require_once ORM_INSTALL_ROOT")
)

failed = [description for description, passed in checks.items() if not passed]
if failed:
    raise SystemExit("WHM live security-report form assertions failed: " + "; ".join(failed))
print(f"WHM live security-report form assertions passed: {len(checks)} checks.")
