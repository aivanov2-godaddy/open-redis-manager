# Update signal rollback fixture — 2026-12-01

The signed-release apply fixture passed on a Linux cPanel test system using a synthetic installation and a private mount namespace for the lifecycle lock. The test generated a throwaway signing key and release archive. It did not update the installed ORM plugin or start or stop services. The temporary fixture was removed afterward.

The tested source was based on commit `7eb4eb5e7aa2221b27a87f9f6982cd677e4bf597` with these source file SHA-256 digests:

- `packaging/apply-release.sh`: `ca68aeaa70be3a159ec0bc4037926ca5536bfe8d2261804a42913e032d791d77`
- `tests/packaging-release-apply.sh`: `1b147502f33d4ffb1984c76a538629e743db4a6a12d3b8aeef615e9d8dfe3b77`

The suite exercised handled termination before and after a target rename and after the manifest rename, a fixture-only difference between old and candidate modes, inherited environment values on an early staging failure, and unexpected target and manifest content. It also ran the suite's existing hard-termination and recovery checks. The uploaded source archive and replacement test file were verified by SHA-256 before execution; the two file digests above were checked on the test system after the passing run.

This evidence is limited to the tested fixture and interruption points. It does not establish safe recovery for all SIGKILL or directory-creation windows, power-loss durability, or race-proof parent-directory trust. See the [recovery guide](../../guides/update-recovery.md) for the current limitations.
