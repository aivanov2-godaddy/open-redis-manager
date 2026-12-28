# Native package queue and journal fixture validation

## Source

- Commit: `adf41aa2289d51c66459d84a3f1df11f33937237`
- Git tree: `47b6fc9e889b599bb212f09ecc29857247ae19a0`
- Test: `python3 tests/native-package-cli.py`
- Environment: owner-designated cPanel test host; isolated root-only temporary fixtures.

## Result

The focused fixture passed. It exercised lifecycle-lock contention, update-queue fencing, installed-package preflight, malformed and unsafe journal/update records, recovery-required blocking, ambiguous worker launch, and the new durability check that fsyncs parent directories when the journal directory tree is first created.

The fixture mocks package queries and subprocess launches. It did not invoke the installed ORM files, systemd, DNF, or an RPM transaction, and it did not alter cPanel accounts or Redis/Valkey packages or services. The temporary source checkout and fixture directories were removed after the run.

## Limits

This verifies the native queue and journal fixture on one Linux host. It does not validate the installed WHM-to-helper handoff, repository trust, a live package transaction, or real transaction recovery. Ambiguous package jobs still require qualified administrator review, and the broader broker maintenance gates tracked by #366 remain open.
