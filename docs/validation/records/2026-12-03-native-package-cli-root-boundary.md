# Native package CLI root-boundary fixture — 2026-12-03

## Source and scope

- Code under test: PR #400 commit `8900984115bf5530bb8308610f63274fd767836b`, tree `ebba6126e800ea911dbd9ba7b5e20fb27c17be73`.
- Test: `tests/native-package-cli.py` with its five tracked `bin/native_package_*.py` dependencies. All six staged file hashes were checked against the local source; the test file SHA-256 was `9dce00eb2d772e1bb10a998d5d344f3ec7b5325b582721b15bd0f01fdf922cbf`.
- Environment: the owner-designated shared cPanel host, running the fixture as root in a newly created mode-`0700` directory beneath root-owned `/root`. The host's `/root` mode is `0550`, which prompted the source guard correction in this commit.

## Result

The first attempt stopped at the fixture ancestry check before its test cases ran because that check required `/root` to be exactly `0700`. After the guard was changed to accept root-owned, root-group ancestry with no group write or world access, the source-matched fixture completed with exit code 0 and printed `Native package queue persistence and ambiguous-launch checks passed.`

The fixture places its lock, state, and update journal paths inside a fresh private temporary directory and denies unmocked package queries, worker launches, reconciliation, and subprocess calls. It ran with an empty environment except for fixed `PATH`, `HOME`, private `TMPDIR`, and `LC_ALL`, using Python isolated mode without bytecode writes. The staging tree contained only the six expected source files and an empty temporary directory after the run. No fixture process remained. The verified staging tree and transfer archive were removed; no cPanel account was created, used, or changed for this test.

## Limits

This is a Linux source-fixture result for the specified commit. It does not validate an installed WHM-to-helper request, package trust, DNF/RPM transaction, systemd service effects, interruption recovery, or a supported cPanel release combination. PR #400 remains draft pending those gates on an isolated disposable host.
