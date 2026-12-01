#!/usr/bin/env python3
"""Offline assertions for the source-matched WHM policy/CSRF live smoke."""

from pathlib import Path

script = Path(__file__).with_name("whm-live-security-report-form.php").read_text(encoding="utf-8")
checks = {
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

failed = [description for description, passed in checks.items() if not passed]
if failed:
    raise SystemExit("WHM live security-report form assertions failed: " + "; ".join(failed))
print(f"WHM live security-report form assertions passed: {len(checks)} checks.")
