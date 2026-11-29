# RC15 signed preview found installed source drift

Date: 2026-11-29

## Scope

A signed, preview-channel `0.1.0-rc.15` bundle was built from the clean merged source commit `6fb142eb9d7a33ac90a9378ed3d5325a3de652d0`. The installed release verifier checked its RSA/SHA-256 signature, artifact digest, compatibility range, archive structure, and signed `state_migrations|none` declaration against an existing v3 installation reporting `0.1.0-rc.14`.

## Result

The read-only target preview reported 51 unchanged files, 14 replacements, and one conflict. The conflict was the installed broker server source (`broker_server`): its current on-disk digest differed from the digest recorded in the installation manifest. The updater correctly refused the candidate because the installed target had drifted from its recorded package state.

No update was applied. No package file, service state, account instance, Redis/Valkey data, or fixed updater staging artifact was changed. The temporary validation public key and artifacts were removed after the preview. The private signing key remained local and was not published or copied to the host.

## Gate status

Current-source parity remains unverified. Resolve the broker file drift on a disposable baseline or reinstall a known clean candidate package, then repeat the signed preview and complete the required authenticated UI validation before closing the release gate. This preview is evidence that signature verification and fail-closed conflict detection work; it is not a successful upgrade or a production-readiness result.
