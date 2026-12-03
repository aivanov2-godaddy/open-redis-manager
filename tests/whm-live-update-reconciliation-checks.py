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
for forbidden in ("var_dump(", "print_r(", "echo $jobId", "fwrite(STDOUT, $jobId", "fwrite(STDOUT, $visible"):
    if forbidden in source:
        raise SystemExit("WHM update reconciliation harness may expose private state: " + forbidden)
print("WHM live update reconciliation guard checks passed.")
