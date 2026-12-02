# RC31/RC32 signed update live validation

**Date:** 2026-12-02
**Environment:** Owner-authorized cPanel/WHM test host; host and account identifiers omitted.
**Release source:** `0.1.0-rc.31` from PR #408 commit `35d7a09050499b621dd03b6c265d749986bfbd11`; RC32 canary from `e3d0bd415806b857d9059728261350f3f5d36f7e`.

## RC31 bootstrap

The host initially ran RC29, whose coordinator contained the lock-handoff defect addressed by this PR. Its signed preview verified the RC31 signature, compatibility, and conflict-free managed-file plan: 8 replacements, 72 unchanged files, zero conflicts, and no state migration. The guarded root CLI apply path installed RC31 because the old coordinator could not safely apply the change that replaces it.

The installer reported that managed files, package version, WHM registration, broker state, and broker socket readiness were verified. Redis/Valkey selection and data were not changed.

## RC32 update-job canary

RC32 was built as a preview-only canary from the PR branch after the RC31 bootstrap. Its artifact SHA-256 was `037d681259275d76865f8d4debce0a980b8ecca9ba286cc32d55bc3492befa5f`. The read-only signed preview reported a valid signature, `state_migrations=none`, zero conflicts, 2 replacements, and 78 unchanged files.

The production `ReleaseApplyJob` submission, asynchronous worker, maintenance coordinator, and guarded apply transaction were invoked through a root-only server-side request harness. The job completed with state `succeeded`, installing RC32. The canary changed the package version and WHM AppConfig only, so no service maintenance was required. The installed coordinator matched the signed bundle and passed `perl -c`.

After the update, the broker remained active, the account-scoped metrics timer remained active, a read-only Redis socket `PING` returned success, and no maintenance marker remained. No Redis/Valkey data or backend selection was changed.

## Scope

The live canary exercised the no-maintenance asynchronous update path and the lifecycle-lock handoff fixed by this PR. The cPanel browser session and cpsrvd token-validation layer were not exercised by this harness. The maintenance-required service replacement and recovery branches remain covered by the passing Linux fixtures; they were not triggered by this canary.

The temporary test signing key and staged canary files were removed after validation. No host, account, credential, session, or private-key data is included in this repository record.
