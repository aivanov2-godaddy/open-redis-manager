# Native update-gate incomplete-journal validation

## Source

- Commit: `f060df169406f0a10cb1eed81108b8eeabe3874b`
- Git tree: `9dbcb871f1de70603d99c204534942249224ea89`
- Environment: authorized cPanel test host; isolated root-only fixtures.

## Checks

- `pre-commit run --all-files` — passed locally.
- `bash tests/native-job-lifecycle-interlock.sh` — passed on the source commit above.

## Result and limits

The signed-update package gate accepts an absent native-install directory and a valid `succeeded` journal. It rejects an existing empty directory, a lock-only directory, and nonterminal or unsafe journal states. This closes the missing-state exception in the update gate as well as the separate native CLI status/submit path.

The shell fixture creates and removes its own temporary filesystem tree. It does not read or modify installed cPanel accounts, services, packages, or session data, and it does not run DNF, RPM, or systemd. The temporary source checkout was removed after validation.
