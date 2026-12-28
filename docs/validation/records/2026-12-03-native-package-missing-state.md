# Native install incomplete-journal validation

## Source

- Commit: `19f1e16b4939a195170da591fcd49fe09efb7f21`
- Git tree: `aeae64e25635bd54d7223ba2cc3755b011e0cba9`
- Environment: authorized cPanel test host; isolated root-only fixtures.

## Checks

- `python3 tests/native-package-journal.py` — passed.
- `python3 tests/native-package-cli.py` — passed.
- `python3 tests/native-package-worker.py` — passed.
- `python3 tests/native-package-online-worker.py` — passed.

## Result and limits

The journal status reader rejects an existing private journal directory that has a lock but no `state.json`. The CLI reports that state as unknown, refuses another installation request, and does not create or alter journal files or launch a worker. The journal fixture also verifies the read-only status check leaves the incomplete directory unchanged.

These commands use temporary fixtures. Package-manager and service-launch calls are mocked by the tests; they did not run DNF, RPM, or systemd, change installed packages or services, or modify cPanel accounts. The temporary source checkout was removed after validation. This does not validate the installed WHM-to-helper handoff or a live package transaction.
