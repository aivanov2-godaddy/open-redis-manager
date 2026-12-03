#!/usr/bin/env python3
from pathlib import Path

source = Path("tests/whm-live-update-reconciliation.php").read_text(encoding="utf-8")
required = [
    "--confirm-live-reconciliation",
    "service=whostmgrd",
    "maintenance.journal.json",
    "phase'] ?? null) !== 'complete'",
    "updater_outcome",
    "--verify-complete",
    "LOCK_EX",
    "flock($queue, LOCK_UN)",
    "function assertProtectedRecoveryTool(): void",
    "function recoveryToolStatIsProtected(?array $stat, bool $executable): bool",
    "function runReconciliationSafetySelfTest(): void",
    "--self-test",
    "rootCommandEnvironment()",
    "CURLOPT_PROXY => ''",
    "CURLOPT_RESOLVE",
    ":127.0.0.1",
    "orm_action' => 'update.status'",
    "update history was reconciled",
    "journal_bytes",
    "stableActualRecord !== $stableExpectedRecord",
    "could not confirm that its audit event was recorded",
    "writePrivateAtomic($recordPath, $originalBytes)",
    "Live update reconciliation failed at",
]
missing = [item for item in required if item not in source]
if missing:
    raise SystemExit("WHM update reconciliation live guard missing: " + ", ".join(missing))
request_start = source.find("function requestWhm(")
request_end = source.find("function followWhmSession(", request_start)
if request_start < 0 or request_end < 0 or "CURLOPT_PROXY => ''" not in source[request_start:request_end]:
    raise SystemExit("WHM requests must disable inherited proxies")
verifier_function_start = source.find("function validateCompletedJob")
verifier_start = source.find("$process = proc_open([", verifier_function_start)
verifier_script = source.find("ORM_LIVE_UPDATE_RECOVERY, '--verify-complete'", verifier_start)
verifier_end = source.find("if (!is_resource($process))", verifier_script)
if verifier_function_start < 0 or verifier_start < 0 or verifier_script < 0 or verifier_end < 0:
    raise SystemExit("WHM recovery verifier invocation is missing")
verifier_call = source[verifier_start:verifier_end]
if "assertProtectedRecoveryTool();" not in source[verifier_function_start:verifier_start]:
    raise SystemExit("WHM recovery verifier must be protected before execution")
if "rootCommandEnvironment()" not in verifier_call:
    raise SystemExit("WHM recovery verifier must receive a minimal environment")

for forbidden in ("var_dump(", "print_r(", "echo $jobId", "fwrite(STDOUT, $jobId", "fwrite(STDOUT, $visible"):
    if forbidden in source:
        raise SystemExit("WHM update reconciliation harness may expose private state: " + forbidden)
guide = Path("docs/guides/update-recovery.md").read_text(encoding="utf-8")
if "From a repository checkout on the disposable cPanel host, run this command from a root shell or with sudo:" not in guide:
    raise SystemExit("WHM update reconciliation operator instructions must state the root requirement")
if "sudo php tests/whm-live-update-reconciliation.php" not in guide:
    raise SystemExit("WHM update reconciliation operator command must use sudo")
print("WHM live update reconciliation guard checks passed.")
