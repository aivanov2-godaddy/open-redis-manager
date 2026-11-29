# Current-source WHM policy update token validation — 2026-11-29

## Test identity

- ORM source revision: `ff6aba1` (`codex/issue1-action-route-coverage-20261129`, before this evidence record).
- Live harness: `tests/whm-live-security-report-form.php`, SHA-256 `04616f93a53ea58b75e0e2006518ed440ce221910a6fb967e251f97753bf5c67`.
- Installed WHM entry point during the test: SHA-256 `9a7d5f52d62a642df59a1d65aeb84d9be5c4ddf23a061805351da8902671e121`.
- Installed session guard: SHA-256 `93633f51fcf66f0585b973f6ee3d598781f70f48bd5cd6b994c6dc5f3e20885f`.
- Installed WHM ACL: SHA-256 `744be523d7fa46d867f121ba24f1bcc18ea1515297c27efff90edf0e5bace7b5`.
- Installed policy store: SHA-256 `3f7c151ffde92074710682f98a57787b7036da13f3c7271fa00e632ead6fd74f`.
- Installed audit writer: SHA-256 `1789726d53454d6f4e25432cbfda64d6bab56183e581ad9a2ea11f140cf539d4`.
- Installed audit log reader: SHA-256 `afafb57b69f3048f28ffe3f80a35696bf2cc85ad0c369db34876ee39881f83cc`.
- Runtime: cPanel & WHM 138.0 build 29; cPanel PHP CLI 8.4.28 with cURL and POSIX extensions.
- Host: owner-designated disposable cPanel system; identifying details and raw operational output are omitted.

## Scenario results

| Scenario | Result | Sanitized evidence |
|---|---|---|
| Installed-source gate | PASS | All six installed source files matched their expected SHA-256 values before the harness requested an SSO session or sent a POST. The uploaded harness hash matched the repository source. |
| Missing-token route | PASS | The supported `security.policy.update` action was explicitly denied; rendered thresholds and the policy file remained unchanged, and no policy audit event was added. |
| Mismatched-session-token route | PASS | The supported action was explicitly denied; rendered thresholds and the policy file remained unchanged, and no policy audit event was added. |
| Valid-token route | PASS | The authenticated WHM form accepted an idempotent update with the existing threshold values and rendered its success confirmation. Exactly one successful metadata-only policy audit event was observed with complete, untruncated journal coverage. |
| Policy restoration | PASS | The policy file was absent before the test and absent after it; the harness restored that original state. Independent post-test inspection confirmed the file remained absent. |
| Installed-page cleanup | PASS | The installed entry point differed only by an update-preview documentation paragraph. The exact current repository page was installed temporarily for the hash gate, then the prior entry-point bytes, owner, and mode were restored and verified. |
| Redis/Valkey services or data | NOT USED | The probe changed no backend selection, Redis/Valkey lifecycle or service configuration, keys, or values. |
| Temporary test files | PASS | Uploaded source and harness files were removed after the probe. The harness's normal cleanup path also ran. |

The probe used the unchanged report-only thresholds for both denied requests and the valid-token update. It created one metadata-only audit record; it did not alter effective report severity or invoke Redis/Valkey operations.

## Scope and limitations

This proves one current-source valid-token WHM policy mutation and its missing-token and mismatched-session-token boundaries on one disposable cPanel/WHM build. It does not validate other WHM or cPanel mutations, every operation-specific authorization path, other operating systems or cPanel builds, or production readiness. The broader project validation matrix remains open.

Run this live smoke only on a disposable host during a quiet maintenance window with no concurrent WHM policy edits. Normal failures attempt safe restoration. A forced process termination or host outage can bypass cleanup; the effective thresholds remain the original values, but the policy file may be created or rewritten in canonical form and a private temporary SSO-cookie directory may remain.

## Sanitization

This record contains source hashes and sanitized outcomes only. It contains no host/account identifiers, domains, addresses, session URLs, cookies, credentials, policy values, or raw journal/HTTP output.
