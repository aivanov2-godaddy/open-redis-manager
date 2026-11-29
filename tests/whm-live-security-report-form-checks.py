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
    "checks source hashes before creating an SSO session": script.index("if ($confirmPolicyRoundtrip) {")
    < script.index("'create_user_session'"),
    "posts the supported policy action with unchanged baseline values to both invalid-token routes": (
        "'orm_action' => 'security.policy.update'" in script
        and "'/cgi/addon_open_redis_manager.php'" in script
        and "$mismatchedPath" in script
        and "$policyForm" in script
    ),
    "accepts only an explicit token denial or same-session login redirect": (
        "in_array($response['code'], [401, 403], true)" in script
        and "invalid security token" in script
        and "str_contains($location, 'login')" in script
    ),
    "verifies denied requests preserve all baseline thresholds before the valid update": (
        "$result['csrf_missing_token_denied']" in script
        and "$result['csrf_mismatched_token_denied']" in script
        and "$readThresholds($afterInvalidTokens['body']) === $policyBaseline" in script
    ),
    "restores and verifies the original threshold after the valid-token roundtrip": (
        "$policyRestoreNeeded = true" in script
        and "$policyRestoreNeeded = false" in script
        and "$result['policy_restored']" in script
    ),
    "reports only sanitized live-smoke outcomes": (
        "supported threshold action was not safely denied" in script
        and "original thresholds restored." in script
        and "fwrite(STDOUT, $response['body'])" not in script
    ),
}

failed = [description for description, passed in checks.items() if not passed]
if failed:
    raise SystemExit("WHM live security-report form assertions failed: " + "; ".join(failed))
print(f"WHM live security-report form assertions passed: {len(checks)} checks.")
