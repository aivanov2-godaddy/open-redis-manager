# Native install/update queue interlock validation

## Source

- Commit: `7c2bb33136952863e539ce44e5d9936f6520ac05`
- Git tree: `6c06e419b12558805ec8f89e50d1d0a517f953a3`
- Test: `python3 tests/native-package-cli.py`
- Environment: designated cPanel test host; isolated root-only fixture directories.

## Result

The focused native package queue test passed. It exercised lifecycle-lock contention, retained update transactions, verified terminal update history, queued/running/recovery-required updater records, malformed and duplicate-key JSON, a long malformed version string, unsafe symlinked records, a busy updater queue lock, rejection before native journal creation or worker launch, and ambiguous worker-launch outcomes.

The fixture copied the committed queue modules and test into a temporary root-private directory. It did not use the installed ORM files, invoke the production WHM bridge, start a systemd unit, run DNF/RPM, or alter cPanel accounts or services. The temporary source and fixture directory were removed after the run.

## Limits

This verifies the queue interlock logic in an isolated fixture on the designated host. It does not validate the full installed WHM-to-helper handoff, the signed updater's production process boundary, a live DNF transaction, or the broader broker maintenance and recovery workflow tracked by #366. Those release gates remain open.
